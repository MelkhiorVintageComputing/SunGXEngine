#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Record what a Sun-3/60 with a GX does to the card, in QEMU (built by
# scripts/setup-qemu.sh), for the trace_ tests to replay into the RTL.
#
#   qemu-trace.py OUT_PREFIX [--keys "kb\n?\n"] [--settle 3] [--timeout 120]
#                 [--disk IMG] [--mem 24M] [--no-trace] [--card p4|tgx|tgxplus]
#                 [--disk-target N] [--nvram FILE]
#
# --card tgx / tgxplus: a SPARCstation 5 (Inputs/OS/ss5.bin) with an SBus
# TurboGX (1 MiB, PROM 501-2325) or TurboGX+ (4 MiB, 501-2253) instead, its
# own FCode PROM from Inputs/OS (cosim/qemu-patches/0002).  The trace then
# has alt and dhc accesses too, and the .vram is the card's whole VRAM.
# --nvram gives its OBP the NVRAM cosim/setup-ss5.sh saved (qemu-patches/0003).
#
# Boots PROM 3.0.1 headless with the cg6 trace events on, waits until the card
# has been quiet for --settle seconds, optionally types --keys on QEMU's
# keyboard (waiting for quiet after each line), then saves:
#
# A line of --keys may start with "@N " to wait for N seconds of quiet after
# it instead of --settle.  --disk boots with a SCSI disk at target 0 (or
# --disk-target), which QEMU's -snapshot keeps unchanged.  --no-trace saves no .trace (long runs).
#
# A line starting with "!" is a mouse step instead of text: "!move DX DY"
# (relative, in steps of at most 4 pixels, each sent only once the guest has
# dealt with the one before: the card has been accessed since, then been
# quiet for a moment, up to 2 s.  Pointer acceleration depends on how steps
# are grouped, so this keeps the pointer's path the same however fast the
# guest runs), "!jump DX DY" (in large fast steps, for moving into a
# corner, where the screen's edge stops the pointer anyway), "!down B",
# "!up B", "!click B", with B one of left, middle, right.  It may carry
# "@N " too.  A line starting with "^" presses QEMU key codes together:
# "^stop a" is Stop-A (SPARC: into the PROM's ok prompt).
#
#   OUT_PREFIX.trace   one register access per line (scripts/README: format)
#   OUT_PREFIX.vram    QEMU's VRAM, 1 MiB
#   OUT_PREFIX.ppm     QEMU's screen
#
# Trace format, one access per line:
#   W|R  BLOCK  OFFSET  SIZE  VALUE     (hex; BLOCK dac, fhc, fbc; OFFSET in
#                                         the block's QEMU region; VALUE as a
#                                         32-bit register value, big-endian
#                                         lanes for byte accesses)
# Consecutive identical reads (polling loops) are folded to two.

import argparse
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
QEMU = os.path.join(ROOT, "work/qemu/build/qemu-system-m68k")
PROM = os.path.join(ROOT, "work/roms/sun3_60_v3.0.1.bin")
P4_BASE = 0xFF000000
VRAM_OFF = 0x800000
VRAM_SIZE = 1 << 20

# SBus boards on a SPARCstation 5: the GX sits where QEMU puts its TCX
SPARC = os.path.join(ROOT, "work/qemu/build/qemu-system-sparc")
OS_DIR = os.path.join(ROOT, "Inputs/OS")
SS5_PROM = os.path.join(OS_DIR, "ss5.bin")
SS5_SLOT = 0x50000000
# FHC CONFIG 31:20: board ID 6, monitor sense 7 (bits 27:24 = 7 - sense:
# 1152x900@66), chip revision 11 (TGX)
CARDS = {
    "tgx": {"rom": "SUNW,501-2325.bin", "vram": 1, "fhc_id": 0x60B00000},
    "tgxplus": {"rom": "SUNW,501-2253.bin", "vram": 4, "fhc_id": 0x60B00000},
}

LINE = re.compile(
    r"cg6_(read|write) (\w+) addr:0x([0-9a-f]+) val:0x([0-9a-f]+) size:(\d)")

# QEMU's key names for send-key
KEYS = {" ": "spc", "\n": "ret", "\t": "tab", ".": "dot", ",": "comma",
        "-": "minus", "/": "slash", "=": "equal", ";": "semicolon",
        "'": "apostrophe", "`": "grave_accent", "[": "bracket_left",
        "]": "bracket_right", "\\": "backslash"}
for _plain, _shifted in zip("1234567890-=;',./`[]\\", '!@#$%^&*()_+:"<>?~{}|'):
    KEYS[_shifted] = ("shift", KEYS.get(_plain, _plain))
for _c in "abcdefghijklmnopqrstuvwxyz":
    KEYS[_c.upper()] = ("shift", _c)


class Qmp:
    def __init__(self, path):
        for _ in range(100):
            try:
                self.s = socket.socket(socket.AF_UNIX)
                self.s.connect(path)
                break
            except OSError:
                time.sleep(0.1)
        else:
            raise RuntimeError("QMP socket did not appear")
        self.f = self.s.makefile("rw")
        self.f.readline()
        self.cmd("qmp_capabilities")

    def cmd(self, name, **args):
        self.f.write(json.dumps({"execute": name, "arguments": args}) + "\n")
        self.f.flush()
        while True:
            r = json.loads(self.f.readline())
            if "return" in r or "error" in r:
                if "error" in r:
                    raise RuntimeError(f"{name}: {r['error']}")
                return r["return"]


def wait_quiet(log, settle, timeout):
    t0 = time.time()
    last, since = -1, time.time()
    while time.time() - t0 < timeout:
        n = os.path.getsize(log) if os.path.exists(log) else 0
        if n != last:
            last, since = n, time.time()
        elif n > 0 and time.time() - since >= settle:
            return True
        time.sleep(0.2)
    return False


def send_keys(q, text):
    for ch in text:
        k = KEYS.get(ch, ch)
        keys = list(k) if isinstance(k, tuple) else [k]
        q.cmd("send-key", keys=[{"type": "qcode", "data": x} for x in keys])
        time.sleep(0.05)


def wait_taken(log, quiet=0.15, timeout=2.0):
    """After a mouse step: wait for card traffic (the guest moving its
    pointer), then for `quiet` seconds without any, at most `timeout`."""
    size = lambda: os.path.getsize(log) if os.path.exists(log) else 0
    t0, n0 = time.time(), size()
    last, since = n0, time.time()
    while time.time() - t0 < timeout:
        time.sleep(0.02)
        n = size()
        if n != last:
            last, since = n, time.time()
        elif n != n0 and time.time() - since >= quiet:
            return


def mouse(q, cmd, log):
    w = cmd.split()
    if w[0] in ("move", "jump"):
        dx, dy = int(w[1]), int(w[2])
        step = 4 if w[0] == "move" else 100
        while dx or dy:
            sx = max(-step, min(step, dx))
            sy = max(-step, min(step, dy))
            q.cmd("input-send-event", events=[
                {"type": "rel", "data": {"axis": "x", "value": sx}},
                {"type": "rel", "data": {"axis": "y", "value": sy}}])
            dx, dy = dx - sx, dy - sy
            if w[0] == "move":
                wait_taken(log)
            else:
                time.sleep(0.05)
    elif w[0] in ("down", "up", "click"):
        for down in ([True, False] if w[0] == "click" else [w[0] == "down"]):
            q.cmd("input-send-event", events=[
                {"type": "btn", "data": {"down": down, "button": w[1]}}])
            time.sleep(0.2)
    else:
        raise ValueError(f"unknown mouse step {cmd!r}")


def convert(log, out):
    n_in = n_out = 0
    prev, rep = None, 0
    with open(log) as f, open(out, "w") as o:
        for line in f:
            m = LINE.search(line)
            if not m:
                continue
            n_in += 1
            rw, blk, addr, val, size = m.groups()
            addr, val, size = int(addr, 16), int(val, 16), int(size)
            # Reads log the whole register; writes the bytes written.
            if size < 4:
                sh = 8 * (4 - size - (addr & 3))
                lanes = ((1 << (8 * size)) - 1) << sh
                if rw == "read":
                    val &= lanes
                else:
                    val = (val << sh) & lanes
            key = (rw, blk, addr, val, size)
            if rw == "read" and key == prev:
                rep += 1
                if rep >= 2:
                    continue
            else:
                rep = 0
            prev = key
            o.write(f"{'W' if rw == 'write' else 'R'} {blk} {addr:04x} {size} {val & 0xffffffff:08x}\n")
            n_out += 1
    return n_in, n_out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--keys", default="", help="typed after boot, \\n = return")
    ap.add_argument("--settle", type=float, default=3.0)
    ap.add_argument("--timeout", type=float, default=120.0)
    ap.add_argument("--disk", help="SCSI disk image, target 0, kept unchanged")
    ap.add_argument("--disk-target", type=int, default=0, help="its SCSI target")
    ap.add_argument("--nvram", help="SPARCstation 5: OBP's NVRAM, as cosim/setup-ss5.sh saves it")
    ap.add_argument("--mem", help="default 4M (Sun-3), 32M (SPARCstation 5)")
    ap.add_argument("--card", default="p4", choices=["p4"] + sorted(CARDS))
    ap.add_argument("--serial-log", help="the first serial port into this file")
    ap.add_argument("--no-trace", action="store_true", help="save no .trace")
    ap.add_argument("--qemu-arg", action="append", default=[], help="passed to QEMU")
    a = ap.parse_args()
    keys = a.keys.encode().decode("unicode_escape")

    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    tmp = tempfile.mkdtemp(prefix="gxe-trace-")
    qmp_path = os.path.join(tmp, "qmp")
    log = os.path.join(tmp, "cg6.log")
    common = ["-nic", "none", "-display", "none", "-monitor", "none",
              "-qmp", f"unix:{qmp_path},server=on,wait=off",
              "-trace", "cg6_read", "-trace", "cg6_write", "-D", log]
    if a.card == "p4":
        vram_base, vram_size = P4_BASE + VRAM_OFF, VRAM_SIZE
        cmd = [QEMU, "-M", "sun3,cg6=on", "-m", a.mem or "4M", "-bios", PROM,
               "-serial", "null", "-serial", "null", "-serial", "null", "-serial", "null"]
    else:
        c = CARDS[a.card]
        vram_base, vram_size = SS5_SLOT + VRAM_OFF, c["vram"] << 20
        machine = "SS-5" + (f",nvram={a.nvram}" if a.nvram else "")
        cmd = [SPARC, "-M", machine, "-m", a.mem or "32M", "-bios", SS5_PROM, "-vga", "cg6",
               "-global", f"cg6.romfile={os.path.join(OS_DIR, c['rom'])}",
               "-global", f"cg6.vram-size={c['vram']}",
               "-global", f"cg6.fhc-id={c['fhc_id']:#x}",
               "-serial", "null"]
    cmd[cmd.index("-serial") + 1] = f"file:{a.serial_log}" if a.serial_log else "null"
    cmd += common
    if a.disk:
        where = f",if=scsi,bus=0,unit={a.disk_target}" if a.disk_target else ""
        cmd += ["-drive", f"file={a.disk}{where},format=raw", "-snapshot"]
    cmd += a.qemu_arg
    p = subprocess.Popen(cmd, stdin=subprocess.DEVNULL)
    try:
        q = Qmp(qmp_path)
        if not wait_quiet(log, a.settle, a.timeout):
            print("warning: the card never went quiet", file=sys.stderr)
        for line in keys.splitlines(keepends=True):
            settle = a.settle
            m = re.match(r"@([0-9.]+) ", line)
            if m:
                settle, line = float(m[1]), line[m.end():]
            if line.startswith("!"):
                mouse(q, line[1:].strip(), log)
            elif line.startswith("^"):
                q.cmd("send-key", keys=[{"type": "qcode", "data": k} for k in line[1:].split()])
            else:
                send_keys(q, line)
            if not wait_quiet(log, settle, a.timeout):
                print(f"warning: the card never went quiet after {line!r}", file=sys.stderr)
        q.cmd("stop")
        q.cmd("pmemsave", val=vram_base, size=vram_size, filename=a.out + ".vram")
        q.cmd("screendump", filename=a.out + ".ppm")
        q.cmd("quit")
    finally:
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
    if a.no_trace:
        with open(log) as f:
            n = sum(1 for line in f if LINE.search(line))
        print(f"{a.out}: {n} card accesses")
    else:
        n_in, n_out = convert(log, a.out + ".trace")
        print(f"{a.out}.trace: {n_out} accesses ({n_in} before folding polls)")
    shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
