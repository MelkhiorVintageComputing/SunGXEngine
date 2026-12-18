#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Drive a SPARCstation 5 in QEMU (work/qemu, Inputs/OS/ss5.bin) through its
# serial console, as an expect script would:
#
#   ss5-console.py [-t SECONDS] [-u REGEX] [-m MEM] [--gx] [--nvram FILE]
#                  [--save PREFIX] [--ctl FIFO] [--echo] [--port ttyb]
#                  [--disk IMG]... [--tftp DIR] LOG STEP... [-- QEMU ARGS]
#
# Each STEP is "REGEX=>TEXT": wait until REGEX appears in the console output
# after the previous step's match, then type TEXT and a carriage return.
# TEXT "^break" sends a serial BREAK instead (Stop-A on ttya: into the PROM's
# ok prompt); "^kbd TEXT" types TEXT and Return on the Sun keyboard, through
# QMP (OBP reads the keyboard when it finds one, even with output on ttya);
# "^qmp {JSON}" runs a QMP command ({"execute": ..., "arguments": ...}).
# "^raw TEXT" types TEXT with no carriage return (\x escapes allowed, e.g.
# "^raw \x04" for ^D); "^sleep N" waits N seconds.
# "^quiet N" waits until the GX's VRAM has not changed for N seconds (it is
# read once a second through QMP).  An empty REGEX sends at once (after a
# ^qmp or ^quiet step, which print nothing).
# After the last step, waits for -u REGEX (if given), then stops QEMU; with
# --save, first saves the GX's VRAM (PREFIX.vram) and screen (PREFIX.ppm)
# and has QEMU quit through QMP.  Everything the console prints goes to LOG.
# --ctl FIFO reads more steps from FIFO, one a line, while it runs (for
# exploring by hand: echo 'REGEX=>TEXT' > FIFO; "quit" ends).  Exit status
# 0 if all steps and -u matched, 1 on a timeout (-t, for the whole run), 2 if
# QEMU exited first.
#
# The port driven is ttya (or --port ttyb), on a telnet-mode socket so a
# BREAK can be sent.  --gx puts a TurboGX+ (its PROM, 4 MiB) in SBus slot 3.
# The first --disk is SCSI target 3 (OBP "disk"), the next ones targets 1,
# 2 and 0 ("disk1", "disk2", "disk0"); qcow2 if the name says so, else raw.
# --tftp DIR serves DIR on QEMU's user network (in the guest, from
# 10.0.2.2).  ^raw, ^sleep and --disk are as in SunLEOEngine's sol-console.py.
#
# QEMU's NVRAM is not in OBP's format, so without --nvram OBP starts from its
# defaults every time (auto-boot from the network, diag-switch on, input
# from the keyboard, output on the GX if there is one): the first steps are
# then usually
#   "\nok =>^kbd setenv input-device ttya"  "\nok =>^kbd reset"
# after which (NVRAM survives a reset) ttya is the whole console.  --nvram
# loads one cosim/setup-ss5.sh saved, with the console on ttya.

import argparse
import codecs
import hashlib
import json
import os
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import time
import importlib.util

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SPARC = os.path.join(ROOT, "work/qemu/build/qemu-system-sparc")
PROM = os.path.join(ROOT, "Inputs/OS/ss5.bin")
GX_ROM = os.path.join(ROOT, "Inputs/OS/SUNW,501-2253.bin")
GX_VRAM = 0x50800000                             # slot 3, as scripts/qemu-trace.py
DISK_TARGETS = (3, 1, 2, 0)                      # --disk: SCSI targets, in order

IAC, BRK = 0xFF, 0xF3

# QMP and the key table: scripts/qemu-trace.py's
_spec = importlib.util.spec_from_file_location("qemu_trace", os.path.join(ROOT, "scripts/qemu-trace.py"))
qemu_trace = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(qemu_trace)


def strip_telnet(data, state):
    """Drop telnet commands (IAC sequences) from the stream; state carries
    a sequence cut between two reads."""
    out = bytearray()
    for b in data:
        if state["n"]:
            # option negotiation: IAC WILL/WONT/DO/DONT opt is three bytes
            if state["n"] == 1 and b in (0xFB, 0xFC, 0xFD, 0xFE):
                state["n"] = 2
            else:
                if state["n"] == 1 and b == IAC:
                    out.append(IAC)
                state["n"] = 0
            continue
        if b == IAC:
            state["n"] = 1
            continue
        out.append(b)
    return bytes(out)


def _stop(signum, frame):
    sys.exit(128 + signum)


def main():
    # Terminated, still stop QEMU (the finally below)
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGHUP, _stop)
    ap = argparse.ArgumentParser()
    ap.add_argument("-t", type=float, default=600, help="timeout for the whole run, s")
    ap.add_argument("-u", default=None, help="after the steps, wait for this")
    ap.add_argument("-m", default="64M")
    ap.add_argument("--gx", action="store_true", help="a TurboGX+ in the SBus slot")
    ap.add_argument("--rom", default=None,
                    help="the GX's FCode PROM (implies --gx): Sun's 501-2253 by default, "
                         "or one from cosim/fcode")
    ap.add_argument("--vram", type=int, default=4, choices=[1, 2, 4, 8],
                    help="the GX's VRAM, MiB (8: qemu-patches/0004, and a PROM from cosim/fcode)")
    ap.add_argument("--echo", action="store_true", help="copy the console to stdout")
    ap.add_argument("--ctl", default=None, help="a FIFO to read more steps from")
    ap.add_argument("--nvram", default=None,
                    help="OBP's NVRAM, as cosim/setup-ss5.sh saves it (cosim/qemu-patches/0003)")
    ap.add_argument("--port", default="ttya", choices=["ttya", "ttyb"])
    ap.add_argument("--save", default=None, metavar="PREFIX",
                    help="at the end, the GX's VRAM and screen into PREFIX.vram and .ppm")
    ap.add_argument("--disk", action="append", default=[], help="a disk image (raw or qcow2)")
    ap.add_argument("--tftp", default=None, help="a directory served by TFTP on 10.0.2.2")
    ap.add_argument("log")
    ap.add_argument("steps", nargs="*")
    argv = sys.argv[1:]
    extra = []
    if "--" in argv:
        i = argv.index("--")
        argv, extra = argv[:i], argv[i + 1:]
    a = ap.parse_args(argv)

    steps = []
    for s in a.steps:
        if "=>" not in s:
            ap.error(f"a step is REGEX=>TEXT: {s!r}")
        rx, text = s.split("=>", 1)
        steps.append((re.compile(rx.encode()), text))
    until = re.compile(a.u.encode()) if a.u else None
    ctl = None
    if a.ctl:
        if not os.path.exists(a.ctl):
            os.mkfifo(a.ctl)
        ctl = os.open(a.ctl, os.O_RDWR | os.O_NONBLOCK)   # RDWR: never sees EOF
    ctl_buf = b""

    tmp = tempfile.mkdtemp(prefix="ss5-")
    sock_path = os.path.join(tmp, "console")
    qmp_path = os.path.join(tmp, "qmp")
    machine = "SS-5" + (f",nvram={a.nvram}" if a.nvram else "")
    cmd = [SPARC, "-M", machine, "-m", a.m, "-bios", PROM, "-display", "none",
           "-monitor", "none", "-qmp", f"unix:{qmp_path},server=on,wait=off",
           "-chardev", f"socket,id=con,path={sock_path},server=on,wait=on,telnet=on",
           "-serial", "chardev:con" if a.port == "ttya" else "null",
           "-serial", "chardev:con" if a.port == "ttyb" else "null"]
    if a.gx or a.rom:
        cmd += ["-vga", "cg6", "-global", f"cg6.romfile={a.rom or GX_ROM}",
                "-global", f"cg6.vram-size={a.vram}", "-global", "cg6.fhc-id=0x60B00000"]
    else:
        cmd += ["-vga", "none"]
    if len(a.disk) > len(DISK_TARGETS):
        ap.error("too many disks")
    for img, unit in zip(a.disk, DISK_TARGETS):
        fmt = "qcow2" if img.endswith(".qcow2") else "raw"
        cmd += ["-drive", f"file={img},if=scsi,bus=0,unit={unit},format={fmt}"]
    if a.tftp:
        cmd += ["-nic", f"user,model=lance,tftp={os.path.abspath(a.tftp)}"]
    cmd += extra
    q = subprocess.Popen(cmd, stdin=subprocess.DEVNULL)
    s = None
    for _ in range(200):
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(sock_path)
            break
        except OSError:
            s.close()
            s = None
            time.sleep(0.05)
    if s is None:
        q.kill()
        print("could not connect to QEMU's console", file=sys.stderr)
        return 2

    qmp = None
    log = open(a.log, "wb")
    buf = b""
    pos = 0            # where the next search starts
    st = {"n": 0}
    t_end = time.time() + a.t
    status = 1
    i = 0
    quiet = None       # a ^quiet step in progress: [seconds, last hash, since, next poll]
    vram_tmp = os.path.join(tmp, "vram")
    try:
        while time.time() < t_end:
            if quiet is not None:
                now = time.time()
                if now >= quiet[3]:
                    qmp.cmd("pmemsave", val=GX_VRAM, size=a.vram << 20, filename=vram_tmp)
                    with open(vram_tmp, "rb") as f:
                        h = hashlib.sha1(f.read()).digest()
                    if h != quiet[1]:
                        quiet[1], quiet[2] = h, now
                    elif now - quiet[2] >= quiet[0]:
                        quiet = None
                        i += 1
                        continue
                    quiet[3] = now + 1.0
            elif i < len(steps):
                rx, text = steps[i]
                m = rx.search(buf, pos)
                if m:
                    pos = m.end()
                    if text == "^break":
                        s.sendall(bytes([IAC, BRK]))
                    elif text.startswith("^raw "):
                        raw = codecs.decode(text[5:], "unicode_escape").encode("latin-1")
                        s.sendall(raw.replace(b"\xff", b"\xff\xff"))
                    elif text.startswith("^sleep "):
                        time.sleep(float(text[7:]))
                    elif text.startswith("^quiet "):
                        if qmp is None:
                            qmp = qemu_trace.Qmp(qmp_path)
                        quiet = [float(text[7:]), None, 0.0, 0.0]
                        continue      # i moves on once the VRAM has been still
                    elif text.startswith("^kbd ") or text.startswith("^qmp "):
                        if qmp is None:
                            qmp = qemu_trace.Qmp(qmp_path)
                        if text.startswith("^kbd "):
                            qemu_trace.send_keys(qmp, text[5:] + "\n")
                        else:
                            c = json.loads(text[5:])
                            print(f"qmp {c['execute']}: {qmp.cmd(c['execute'], **c.get('arguments', {}))}",
                                  file=sys.stderr)
                    else:
                        s.sendall(text.encode().replace(b"\xff", b"\xff\xff") + b"\r")
                    i += 1
                    continue
            elif ctl is None and (until is None or until.search(buf, pos)):
                status = 0
                if a.save:
                    if qmp is None:
                        qmp = qemu_trace.Qmp(qmp_path)
                    qmp.cmd("stop")
                    qmp.cmd("pmemsave", val=GX_VRAM, size=a.vram << 20, filename=a.save + ".vram")
                    qmp.cmd("screendump", filename=a.save + ".ppm")
                    qmp.cmd("quit")
                    try:
                        q.wait(60)
                    except subprocess.TimeoutExpired:
                        pass
                break
            r, _, _ = select.select([s] + ([ctl] if ctl is not None else []), [], [], 0.5)
            if ctl is not None and ctl in r:
                ctl_buf += os.read(ctl, 4096)
                while b"\n" in ctl_buf:
                    line, ctl_buf = ctl_buf.split(b"\n", 1)
                    line = line.decode()
                    if line == "quit":
                        status = 0
                        t_end = 0
                    elif "=>" in line:
                        rx, text = line.split("=>", 1)
                        steps.append((re.compile(rx.encode()), text))
            if s in r:
                d = s.recv(65536)
                if not d:
                    status = 2
                    break
                # Bit 7 off: getty's std.9600 (ttyb) sends 7 bits and even parity
                d = bytes(c & 0x7F for c in strip_telnet(d, st))
                log.write(d)
                log.flush()
                if a.echo:
                    sys.stdout.buffer.write(d)
                    sys.stdout.flush()
                buf += d
            if q.poll() is not None:
                status = 2
                break
    finally:
        if status == 1:
            what = f"step {i + 1} ({steps[i][0].pattern.decode()!r})" if i < len(steps) else "the -u pattern"
            print(f"timed out waiting for {what}", file=sys.stderr)
        q.terminate()
        try:
            q.wait(10)
        except subprocess.TimeoutExpired:
            q.kill()
        s.close()
        log.close()
        try:
            for f in os.listdir(tmp):
                os.unlink(os.path.join(tmp, f))
            os.rmdir(tmp)
        except OSError:
            pass
    return status


if __name__ == "__main__":
    sys.exit(main())
