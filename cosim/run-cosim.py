#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# M5 co-simulation: run a workload in QEMU twice, once with QEMU's own FBC
# and once with the SunGXEngine RTL as the FBC/TEC (GXE_RTL), and compare
# the screens and the VRAM.  The RTL run also has GXE_RTL_CHECK on: QEMU's
# FBC runs alongside it and register reads that differ are listed.
#
#   cosim/run-cosim.py [WORKLOAD ...]     default: boot scroll
#
# The SunOS workloads boot work/sunos/disks/sunos411.img (see
# cosim/README.md for how it is made); QEMU's -snapshot keeps it unchanged.
# The ss5-* ones are a SPARCstation 5 with a TurboGX+ (FBC_REV 11, 4 MiB)
# running SunOS 4.1.4 from work/ss5 (cosim/setup-ss5.sh), the sol24-* ones
# the same machine with Solaris 2.4 from work/sol24 (cosim/setup-sol24.sh,
# cosim/setup-denizen.sh), the netbsd-* ones NetBSD 11.1 from work/netbsd
# (cosim/setup-netbsd.sh); all are driven through a shell on ttyb by
# cosim/ss5-console.py.  The xgl-* ones (SunOS 4.1.1's XGL demos) run on the
# RTL alone, built with HAS_TEC_XFORM=1, and record its register trace into
# work/traces for the trace_xgl_* tests: QEMU's GX cannot draw them.
#
# Needs make qemu (which applies cosim/qemu-patches) and make -C cosim/rtl
# (FBC_REV=11 VRAM_LOG2=22 for ss5-*, sol24-* and netbsd-*, and
# HAS_TEC_XFORM=1 for sol24-denizen).  Results in work/runs/<workload>-{ref,rtl}.*

import argparse
import filecmp
import importlib.util
import os
import re
import shutil
import signal
import struct
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LIB = os.path.join(ROOT, "work/lib/libgxertl.so")
RUNS = os.path.join(ROOT, "work/runs")
TRACE = os.path.join(ROOT, "scripts/qemu-trace.py")

DISK = os.path.join(ROOT, "work/sunos/disks/sunos411.img")
SUNOS = ["--disk", DISK, "--mem", "24M", "--no-trace", "--settle", "4"]
LOGIN = "@20 b sd()\\n@6 root\\n"
# /.openwin-init that starts one XGL demo from its directory
XGL_INIT = ("setenv OPENWINHOME /usr/openwin\\n"
            "echo cd /usr/demo/XGL/SRCS > /.openwin-init\\n"
            "echo ./{} \\\\& >> /.openwin-init\\n"
            "chmod +x /.openwin-init\\n")
WORKLOADS = {
    "boot": [],
    "scroll": ["--keys", "kb\\n" * 12],     # 12 unknown commands: the screen scrolls
    # SunOS 4.1.1 console: boot, log in, two listings that scroll
    "sunos": SUNOS + ["--keys", LOGIN + "ls -l /\\nls -l /usr/bin\\n"],
    # SunView with a console and a shelltool (no clock: it would differ),
    # listings typed into the shelltool, which is under the pointer
    "sunview": SUNOS + ["--keys", LOGIN +
                        "echo shelltool -C -Wp 0 0 -Ws 670 70 > /.sunview\\n"
                        "echo shelltool -Wp 56 155 -Ws 648 564 >> /.sunview\\n"
                        "@15 sunview\\n"
                        "ls -l /etc\\nls -l /usr/bin\\n"],
    # The mouse in SunView (qemu-trace.py's ! steps; SunView doubles 4-pixel
    # moves): from the top-left corner to the shelltool's frame, drag it down
    # with the middle button, then hold the root menu open over the background
    "sunview-mouse": SUNOS + ["--keys", LOGIN +
                              "echo shelltool -C -Wp 0 0 -Ws 670 70 > /.sunview\\n"
                              "echo shelltool -Wp 56 155 -Ws 648 564 >> /.sunview\\n"
                              "@15 sunview\\n"
                              "ls -l /etc\\n"
                              "!jump -1200 -1000\\n!move 150 82\\n"
                              "!down middle\\n!move 100 60\\n!up middle\\n"
                              "!move 300 -100\\n!down right\\n"],
    # sundiag's cg6 test from the console: registers, rops, fb to fb, blits,
    # lines, the hourglass, colour map, sine; each section compares the card
    # with pixrect's memory model and stops on the first difference
    "cg6test": SUNOS + ["--settle", "30", "--keys", LOGIN +
                        "clear; /usr/diag/sundiag/cg6test v; echo cg6test status $status\\n"],
    # OpenWindows 2.0: xnews, olwm, a cmdtool and the File Manager
    "openwin": SUNOS + ["--keys", LOGIN + "setenv OPENWINHOME /usr/openwin\\n"
                        "@30 /usr/openwin/bin/openwin\\n"],
    # The mouse in OpenWindows (xnews doubles 4-pixel moves, one at a time):
    # drag the File Manager by its title bar, then hold olwm's workspace
    # menu open over the background
    "openwin-mouse": SUNOS + ["--keys", LOGIN + "setenv OPENWINHOME /usr/openwin\\n"
                              "@30 /usr/openwin/bin/openwin\\n"
                              "!jump -1200 -1000\\n!move 150 65\\n"
                              "!down left\\n!move 150 100\\n!up left\\n"
                              "!move 200 -100\\n!down right\\n"],
    # SunOS 4.1.1's XGL 1.1 demos (/usr/demo/XGL/SRCS), one each in
    # OpenWindows 2.0.  XGL's cg6 pipeline sends every point through the
    # TEC's transforms, which QEMU's GX does not do (errata #16): QEMU draws
    # none of the demos.  So these run on the RTL alone (HAS_TEC_XFORM=1),
    # which records its register trace into work/traces for the trace_xgl_
    # tests to check against the reference model (RECORDED below).
    # mandelbrot: the set at its coarsest sample size, rectangles
    "xgl-mandelbrot": SUNOS + ["--keys", LOGIN + XGL_INIT.format("mandelbrot") + "@60 /usr/openwin/bin/openwin\\n"],
    # test_sphere: 648 triangles; then facet shading from its menu, redrawn
    "xgl-sphere": SUNOS + ["--keys", LOGIN + XGL_INIT.format("test_sphere") + "@60 /usr/openwin/bin/openwin\\n"
                           "!jump -1200 -1000\\n!move 150 120\\n!down right\\n@2 !move 0 18\\n@2 !move 60 0\\n"
                           "@2 !move 20 16\\n@5 !up right\\n"
                           "@2 !down right\\n@2 !move 12 10\\n@60 !up right\\n"],
    # xgl_logo: the logo's wire frame, two steps of its rotation
    "xgl-logo": SUNOS + ["--keys", LOGIN + XGL_INIT.format("xgl_logo") + "@60 /usr/openwin/bin/openwin\\n"
                         "!jump -1200 -1000\\n!move 76 20\\n@10 !click left\\n@20 !click left\\n"
                         "@20 !click left\\n"],
}
DEFAULT = ["boot", "scroll"]

# SPARCstation 5 workloads: ss5-console.py steps, and what ends the run (None:
# the last step).  The console is the GX's; root logs in on ttyb.  ss5-* run
# SunOS 4.1.4 (root's shell is csh), sol24-* Solaris 2.4 (sh).
CON = os.path.join(ROOT, "cosim/ss5-console.py")
VRAM_MIB = 4                                     # --vram
DENIZEN_AREAS = "line"                           # --denizen
# Per system: the disk, the NVRAM (the GX as console), what makes them, and
# the memory
SYSTEMS = {
    "ss5": ("work/ss5/sunos414.img", "work/ss5/nvram-gx.bin", "cosim/setup-ss5.sh", "64M"),
    "sol24": ("work/sol24/sol24.img", "work/sol24/nvram-gx.bin", "cosim/setup-sol24.sh", "64M"),
    "netbsd": ("work/netbsd/netbsd.img", "work/netbsd/nvram-gx.bin", "cosim/setup-netbsd.sh", "128M"),
}
SS5_LOGIN = ["login: =>root"]
SH = r"\n# =>"
NB = r"\nnbsdqemu# =>"                            # NetBSD's root prompt
# OpenWindows 3.4 on Solaris, as ss5-openwin's OW3 below; the X server's GX
# module is ddxSUNWcg6
OW34 = [SH + "OPENWINHOME=/usr/openwin; export OPENWINHOME; "
        "grep -v helpviewer $OPENWINHOME/lib/openwin-init > /.openwin-init",
        SH + "echo 'echo owready > /dev/ttyb' >> /.openwin-init; chmod +x /.openwin-init; "
        "$OPENWINHOME/bin/openwin > /tmp/ow.log 2>&1 &",
        r"owready\r?\n=>^quiet 10",
        "=>DISPLAY=:0; export DISPLAY"]
# XGL's denizen tests (cosim/setup-denizen.sh), as the suite's setup_cg6 sets
# them up, with XGL 3.1's runtime and Solaris' device name; lines under the
# tty's 256 characters
DENIZEN = [SH + "DENIZENHOME=/opt/SUNWddk/xgl/src/test_suite/denizen; XGLHOME=/opt/SUNWits/Graphics-sw/xgl; "
           "export DENIZENHOME XGLHOME",
           SH + "LD_LIBRARY_PATH=$DENIZENHOME/lib:$XGLHOME/lib:$OPENWINHOME/lib; FB_NAME=cg6; "
           "FB_DEV=/dev/fbs/cgsix0; DENIZEN_DESTDIR=/tmp; export LD_LIBRARY_PATH FB_NAME FB_DEV DENIZEN_DESTDIR",
           SH + "REFIMAGE=$DENIZENHOME/images/refimages-cg6; CURIMAGE=$DENIZENHOME/images/curimages-cg6; "
           "PATH=$DENIZENHOME:$PATH; export REFIMAGE CURIMAGE PATH; cd /tmp",
           SH + "sh $DENIZENHOME/run_denizen.sh -nointro {areas}",
           # then the images of the tests that failed, and Sun's, uuencoded
           r"denizen run completed[^#]*# =>cd $CURIMAGE; for f in *; do [ -f $f ] || continue; echo @@ $f; "
           "uuencode c < $f; [ -f $REFIMAGE/$f ] && uuencode r < $REFIMAGE/$f; done; echo cur''done"]
# Tests that failed in Sun's own denizen run on a cg6 (the suite's
# logs/cg6/run_denizenlog.cg6, June 1994: 614 passed, these 4 failed)
DENIZEN_SUN_FAILED = {"nurbs1", "win_backing_store", "sf_extent5", "sf_extent6"}
SS5 = {
    # sundiag's cg6 test on /dev/cgsix0, then (4 MiB, hardware double
    # buffering) dbuf.c's tests in buffer 1 and 100 flips
    "ss5-cg6test": (SS5_LOGIN + ["ss5qemu# =>/usr/diag/sundiag/cg6test v; echo cg6test status $status"],
                    r"cg6test status \d+"),
    # OpenWindows 3: xnews, olwm, the console cmdtool and the File Manager
    # (OW3's openwin-init without its Help Viewer, which renders its page
    # through Display PostScript at its own pace).  The init file tells ttyb
    # once its tools are up (toolwait); then a third cmdtool lists /etc and
    # /usr/bin (its own: whether the console's has taken the console yet is
    # a matter of timing), and the run ends once the VRAM has been still for
    # 20 s
    "ss5-openwin": (SS5_LOGIN + ["ss5qemu# =>setenv OPENWINHOME /usr/openwin; "
                                 "grep -v helpviewer $OPENWINHOME/lib/openwin-init > /.openwin-init",
                                 "ss5qemu# =>echo 'echo owready > /dev/ttyb' >> /.openwin-init; "
                                 "chmod +x /.openwin-init",
                                 "ss5qemu# =>$OPENWINHOME/bin/openwin >& /tmp/ow.log &",
                                 r"owready\r?\n=>^quiet 10",
                                 "=>setenv DISPLAY :0; $OPENWINHOME/bin/cmdtool -Wp 600 120 -Ws 540 640 "
                                 "/bin/sh -c 'ls -l /etc /usr/bin; echo listed > /dev/ttyb; exec sleep 9999' &",
                                 r"listed\r?\n=>^quiet 20"], None),
    # Solaris 2.4's console: the boot, then two listings on /dev/console
    "sol24-console": (SS5_LOGIN + [SH + "ls -l /etc /usr/bin > /dev/console; echo lis''ted",
                                   r"\nlisted\r?\n=>^quiet 5"], None),
    # OpenWindows 3.4 (ddxSUNWcg6) as ss5-openwin: olwm, the console cmdtool,
    # the File Manager, then a cmdtool listing /etc and /usr/bin
    "sol24-openwin": (SS5_LOGIN + OW34 + [
        SH + "$OPENWINHOME/bin/cmdtool -Wp 600 120 -Ws 540 640 "
        "/bin/sh -c 'ls -l /etc /usr/bin; echo listed > /dev/ttyb; exec sleep 9999' &",
        r"listed\r?\n=>^quiet 20"], None),
    # NetBSD 11.1's console (cgsix.c, wsdisplay): Gallant 12x22, a FONT
    # write in COLOR1 a glyph row with INCY 1 (sparc's GENERIC has no
    # anti-aliased font, whose COLOR8 path X's uploads take instead),
    # scrolling by BLIT, erasing by ARECT, the cursor by an ALU flip.  The
    # console's tty has onlcr only once someone has logged in on it
    "netbsd-console": (SS5_LOGIN + [NB + "stty -f /dev/console opost onlcr; "
                                    "ls -l /bin /usr/bin > /dev/console; echo lis''ted",
                                    r"\nlisted\r?\n=>^quiet 5"], None),
    # X11 on NetBSD (xf86-video-suncg6 with EXA: fills by ARECT and RRECT,
    # copies, pixmaps off-screen, uploads by COLOR8 FONT): an xterm lists
    # /bin and /usr/bin, then ctwm starts (/tmp/go): started together, the
    # two take colour cells in either order, and the VRAM's pixel values
    # then differ though the screens do not
    "netbsd-x11": (SS5_LOGIN + [NB + "echo 'xsetroot -solid rgb:00/22/44' > .xinitrc",
                                NB + "echo \"xterm -geometry 80x50+420+60 -e sh -c 'ls -l /bin /usr/bin; "
                                "echo listed > /dev/ttyb; exec sleep 9999' &\" >> .xinitrc",
                                NB + "echo 'read x < /tmp/go; exec ctwm -W' >> .xinitrc; mkfifo /tmp/go",
                                NB + "startx > /tmp/x.log 2>&1 &",
                                r"listed\r?\n=>echo go > /tmp/go",
                                NB + "^quiet 20"], None),
    # XGL 3.1 through its GX pipeline (xglSUNWcg6, DGA), which draws through
    # the TEC: QEMU's TEC only stores, so this one is the RTL's alone (built
    # with HAS_TEC_XFORM=1), judged by the tests themselves against images
    # taken on a cg6.  The areas: --denizen
    "sol24-denizen": (SS5_LOGIN + OW34 + DENIZEN, r"\ncurdone\r?\n"),
}
# Workloads that judge themselves, run on the RTL alone with --rtl-only
# (sol24-denizen always)
SELF_CHECKING = ("ss5-cg6test", "sol24-denizen", "cg6test")
# Workloads QEMU cannot draw: the RTL alone, its register trace recorded
# into work/traces/<name>.trace (and its VRAM, .vram) for the trace_ tests
RECORDED = ("xgl-mandelbrot", "xgl-sphere", "xgl-logo")
TRACES = os.path.join(ROOT, "work/traces")
RTL_TRACE_LINE = re.compile(r"gxe_rtl: (?:([RW]) ([0-9a-f]{4}) (\d) (?:<-|->) ([0-9a-f]{8})|C ([0-9a-f]{8}))")


def record_trace(stderr_path, name):
    """The library's GXE_RTL_TRACE log into the trace_ tests' format, as
    qemu-trace.py writes it: FBC/TEC accesses, and FHC.CONFIG's changes as
    FHC writes.  Returns the number of accesses."""
    n, prev, rep = 0, None, 0
    with open(stderr_path, errors="replace") as f, open(os.path.join(TRACES, name + ".trace"), "w") as o:
        for line in f:
            m = RTL_TRACE_LINE.match(line)
            if not m:
                continue
            if m[5]:
                o.write(f"W fhc 0000 4 {m[5]}\n")
                n, prev = n + 1, None
                continue
            key = m.group(1, 2, 3, 4)
            if m[1] == "R" and key == prev:      # polls folded to two, as qemu-trace.py
                rep += 1
                if rep >= 2:
                    continue
            else:
                rep = 0
            prev = key
            o.write(f"{m[1]} fbc {m[2]} {m[3]} {m[4]}\n")
            n += 1
    return n

# Differences known and explained (doc/errata.md), as (register, bits).
KNOWN = {
    (0x010, 0x00000018): "errata #7: STATUS DRAW_HW/SW for leftover vertices (HAS_POLY=0)",
}
# On the SPARCstation 5, as (register, bits that may differ): QEMU's MISC has
# the 1988 buffer fields, the engine dbuf.c's (FBC_REV >= 5)
KNOWN_SS5 = {
    0x004: (0x03c07f80, "errata #22: the single-chip MISC buffer fields"),
}


def run(name, rtl, rom=None):
    tag = f"-{os.path.splitext(os.path.basename(rom))[0]}" if rom else ""
    out = os.path.join(RUNS, f"{name}{tag}-{'rtl' if rtl else 'ref'}")
    env = dict(os.environ)
    env.pop("GXE_RTL", None)
    if rtl:
        env["GXE_RTL"] = LIB
        env["GXE_RTL_CHECK"] = "1"
    if rtl and name in RECORDED:
        env["GXE_RTL_TRACE"] = "1"
        env.pop("GXE_RTL_CHECK")
    if name in SS5:
        steps, until = SS5[name]
        steps = [t.replace("{areas}", DENIZEN_AREAS) for t in steps]
        disk, nvram, _, mem = SYSTEMS[name.split("-")[0]]
        disk, nvram = os.path.join(ROOT, disk), os.path.join(ROOT, nvram)
        hours = 12 if name == "sol24-denizen" else 1
        cmd = [sys.executable, CON, "-t", str(3600 * hours), "-m", mem, "--gx", "--port", "ttyb", "--nvram", nvram,
               "--save", out, "--vram", str(VRAM_MIB)] + (["--rom", rom] if rom else []) + (
               ["-u", until] if until else []) + [out + ".console"] + steps + [
               "--", "-drive", f"file={disk},if=scsi,bus=0,unit=3,format=raw", "-snapshot"]
    else:
        cmd = [sys.executable, TRACE, out, "--timeout", "1800"] + WORKLOADS[name]
    # Stopped, the child is terminated, not killed, so that it stops QEMU
    # A recorded workload's stderr is its trace, hundreds of MB: into a file
    errf = open(out + ".stderr", "w+") if name in RECORDED and rtl else None
    p = subprocess.Popen(cmd, env=env, stdout=subprocess.PIPE, stderr=errf or subprocess.PIPE, text=True)
    try:
        stdout, stderr = p.communicate()
    except BaseException:
        p.terminate()
        p.wait(30)
        raise
    if errf:
        errf.seek(0)
        stderr = "".join(l for l in errf if not RTL_TRACE_LINE.match(l))
        errf.close()
    if p.returncode:
        sys.exit(f"{name}: QEMU run failed:\n{stdout}{stderr}")
    return out, stderr


def self_check(name, console):
    """A self-checking workload's verdict, from its console: (ok, text)."""
    console = console.replace("\r", "")
    if name.endswith("cg6test"):
        st = re.findall(r"cg6test status (\d+)", console)
        return st[-1:] == ["0"], f"cg6test status {st[-1] if st else 'missing'}"
    # Each test's section runs from its "[name" line to the next; its verdict
    # is the first PASSED or FAILED there, whatever name it prints (gc_nurbs0
    # says "nurbs1", qm_hlhsr2_rgb "qm_hlhsr2_rgb.c")
    parts = re.split(r"^\[(\w+)$", console, flags=re.M)
    started = parts[1::2]
    verdict = {}
    for t, body in zip(parts[1::2], parts[2::2]):
        m = re.search(r"^[\w.]+: (PASSED|FAILED)", body, re.M)
        verdict[t] = m.group(1) if m else None
    failed = [t for t in started if verdict.get(t) != "PASSED"]
    new = [t for t in failed if t not in DENIZEN_SUN_FAILED]
    done = "denizen run completed" in console
    text = (f"denizen ({DENIZEN_AREAS}): {len(started)} tests, {len(started) - len(failed)} passed"
            + (f", {len(failed) - len(new)} failed as on Sun's cg6" if len(failed) > len(new) else "")
            + (f", FAILED: {' '.join(new)}" if new else "") + ("" if done else ", run INCOMPLETE"))
    return done and bool(started) and not new, text


def uu_line(l):
    """One uuencoded line.  Solaris' uuencode fills a short last group with
    whatever follows the data, which binascii refuses: only the bytes the
    count gives are kept."""
    n = (ord(l[0]) - 32) % 64
    v = bytearray()
    for i in range(1, 1 + (n + 2) // 3 * 4, 4):
        c = [(ord(ch) - 32) % 64 for ch in l[i:i + 4].ljust(4)]
        v += bytes([(c[0] << 2 | c[1] >> 4) & 255, (c[1] << 4 | c[2] >> 2) & 255, (c[2] << 6 | c[3]) & 255])
    return bytes(v[:n])


def denizen_images(out, console):
    """The images sol24-denizen's failures left (uuencoded on the console),
    each with Sun's, into OUT.img/; one line per image: what differs."""
    spec = importlib.util.spec_from_file_location("denizen_img", os.path.join(ROOT, "cosim/denizen-img.py"))
    dimg = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(dimg)
    d = out + ".img"
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    lines = []
    for m in re.finditer(r"^@@ (\S+)\n(.*?)(?=^@@ |^curdone)", console.replace("\r", ""), re.M | re.S):
        name, body = m[1], m[2]
        got = {}
        for u in re.finditer(r"^begin \d+ ([cr])\n(.*?)^end$", body, re.M | re.S):
            got[u[1]] = b"".join(uu_line(l) for l in u[2].splitlines() if l)
        for k, v in got.items():
            with open(os.path.join(d, f"{name}.{'cur' if k == 'c' else 'ref'}.img"), "wb") as f:
                f.write(v)
        if "c" not in got or "r" not in got:
            lines.append(f"{name}: {'no reference image' if 'c' in got else 'no image'}")
            continue
        try:
            a, b = dimg.decode(got["r"]), dimg.decode(got["c"])
        except (ValueError, IndexError, struct.error) as e:
            lines.append(f"{name}: unreadable ({e})")
            continue
        n, box = dimg.compare(a, b)
        dimg.diff_ppm(a, b, os.path.join(d, f"{name}.diff.ppm"))
        lines.append(f"{name}: {n} of {a[1] * a[2]} pixels differ from Sun's"
                     + (f", in ({box[0]},{box[1]})-({box[2]},{box[3]})" if box else ""))
    return lines


def cursor_only(a, b):
    """True if two PPM screens differ only within a 32x32 box: the THC's
    hardware cursor, which is QEMU's, not the engine's."""
    def load(p):
        with open(p, "rb") as f:
            data = f.read()
        parts = data.split(maxsplit=4)       # P6 w h max pixels
        return int(parts[1]), parts[4]
    w, pa = load(a)
    _, pb = load(b)
    xs, ys = [], []
    for i in range(0, min(len(pa), len(pb)), 3):
        if pa[i:i + 3] != pb[i:i + 3]:
            xs.append((i // 3) % w)
            ys.append((i // 3) // w)
    return bool(xs) and max(xs) - min(xs) < 32 and max(ys) - min(ys) < 32


def main():
    signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(128 + signum))
    signal.signal(signal.SIGHUP, lambda signum, frame: sys.exit(128 + signum))
    ap = argparse.ArgumentParser()
    ap.add_argument("workloads", nargs="*", metavar="WORKLOAD", help=" ".join(list(WORKLOADS) + list(SS5)))
    ap.add_argument("--rtl-only", action="store_true",
                    help="cg6test workloads: run the RTL only and judge by cg6test's status (a build "
                         "QEMU cannot match, such as DBUF=1)")
    ap.add_argument("--rom", default=None,
                    help="SPARCstation 5 workloads (ss5-*, sol24-*, netbsd-*): the GX's FCode PROM, one from cosim/fcode "
                         "instead of Sun's 501-2253")
    ap.add_argument("--vram", type=int, default=4, choices=[4, 8],
                    help="SPARCstation 5 workloads (ss5-*, sol24-*, netbsd-*): the GX's VRAM, MiB; 8 needs --rom and a "
                         "library built with VRAM_LOG2=23")
    ap.add_argument("--denizen", default="line", metavar="AREAS",
                    help="sol24-denizen: the test areas, space-separated, or ALL (default: line)")
    a = ap.parse_args()
    global VRAM_MIB, DENIZEN_AREAS
    VRAM_MIB = a.vram
    DENIZEN_AREAS = "" if a.denizen == "ALL" else a.denizen
    if not re.fullmatch(r"[a-z_ ]*", DENIZEN_AREAS):
        ap.error("--denizen: area names, or ALL")
    if a.rtl_only and any(w not in SELF_CHECKING + RECORDED for w in a.workloads):
        ap.error(f"--rtl-only is for the workloads that check themselves: {' '.join(SELF_CHECKING)}")
    if any(w in RECORDED for w in a.workloads) and any(w not in RECORDED for w in a.workloads):
        ap.error(f"{' '.join(RECORDED)} need a library built with HAS_TEC_XFORM=1: run them on their own")
    for w in a.workloads:
        if w not in WORKLOADS and w not in SS5:
            ap.error(f"unknown workload {w}")
    a.workloads = a.workloads or DEFAULT
    ss5 = {w in SS5 for w in a.workloads}
    if len(ss5) > 1:
        ap.error("the SPARCstation 5 workloads (ss5-*, sol24-*, netbsd-*) need another build of the library: run them on their own")
    ss5 = ss5.pop()
    if a.rom and not ss5:
        ap.error("--rom is for the SPARCstation 5 workloads (ss5-*, sol24-*, netbsd-*)")
    if a.vram != 4 and not a.rom:
        ap.error("Sun's PROM is for 4 MiB: --vram 8 needs --rom")
    if a.rom and not os.path.exists(a.rom):
        sys.exit(f"{a.rom} missing: make -C cosim/fcode")
    for w in a.workloads if ss5 else []:
        disk, nvram, setup, _ = SYSTEMS[w.split("-")[0]]
        if not (os.path.exists(os.path.join(ROOT, disk)) and os.path.exists(os.path.join(ROOT, nvram))):
            sys.exit(f"{disk} missing: {setup}" + (" and cosim/setup-denizen.sh" if "denizen" in w else ""))
    if not ss5 and any(w not in ("boot", "scroll") for w in a.workloads) and not os.path.exists(DISK):
        sys.exit(f"{DISK} missing: see cosim/README.md")
    if not os.path.exists(LIB):
        sys.exit(f"{LIB} missing: make -C cosim/rtl")
    with open(os.path.join(ROOT, "work/lib/libgxertl.cfg")) as f:
        cfg = f.read().split()
    v = {4: 22, 8: 23}[a.vram]
    xform = "sol24-denizen" in a.workloads
    xform = xform or any(w in RECORDED for w in a.workloads)
    want = ([f"v{v}", "r11"] if ss5 else ["v20", "r1"]) + (["t1"] if xform else [])
    if not all(t in cfg for t in want):
        sys.exit(f"{LIB} is built for {' '.join(cfg)}: make -C cosim/rtl "
                 + (f"FBC_REV=11 VRAM_LOG2={v}" if ss5 else "FBC_REV=1 VRAM_LOG2=20")
                 + (" HAS_TEC_XFORM=1" if xform else ""))
    hdr = os.path.join(ROOT, "work/qemu/hw/display/gxe_rtl.h")
    if not os.path.exists(hdr) or not filecmp.cmp(hdr, os.path.join(ROOT, "cosim/rtl/gxe_rtl.h"),
                                                  shallow=False):
        sys.exit("QEMU's gxe_rtl.h is missing or differs from cosim/rtl's: make qemu")
    os.makedirs(RUNS, exist_ok=True)
    bad = 0
    for name in a.workloads:
        if name in RECORDED:
            rtl, log = run(name, True)
            if "SunGXEngine RTL" not in log:
                sys.exit(f"{name}: QEMU did not load the RTL:\n{log}")
            os.makedirs(TRACES, exist_ok=True)
            n = record_trace(rtl + ".stderr", name)
            shutil.copyfile(rtl + ".vram", os.path.join(TRACES, name + ".vram"))
            os.unlink(rtl + ".stderr")
            summary = next(l for l in log.splitlines() if "SunGXEngine RTL:" in l)
            print(f"{name}: RTL only ({' '.join(cfg)}), screen in {os.path.relpath(rtl, ROOT)}.ppm; "
                  f"{n} accesses recorded into work/traces/{name}.trace, for "
                  f"make test T=trace_{name.replace('-', '_')} HAS_TEC_XFORM=1; {summary.split(': ', 2)[-1]}")
            continue
        if a.rtl_only or name == "sol24-denizen":
            rtl, log = run(name, True, a.rom)
            if "SunGXEngine RTL" not in log:
                sys.exit(f"{name}: QEMU did not load the RTL:\n{log}")
            with open(rtl + ".console", errors="replace") as f:
                console = f.read()
            ok, verdict = self_check(name, console)
            if name == "sol24-denizen":
                for l in denizen_images(rtl, console):
                    print(f"  {name}: {l}")
            n = 0
            for m in re.finditer(r"0x([0-9a-f]+) differs in 0x([0-9a-f]+), (\d+) times(.*)", log):
                n += 1
                print(f"  {name}: reads of 0x{int(m[1], 16):03x} differ in 0x{m[2]}, {m[3]} times{m[4]}")
            summary = next(l for l in log.splitlines() if "SunGXEngine RTL:" in l)
            print(f"{name}: RTL only ({' '.join(cfg)}), {verdict}; "
                  f"{n} kinds of read differ from QEMU's FBC; {summary.split(': ', 2)[-1]}")
            bad += not ok
            continue
        ref, _ = run(name, False, a.rom)
        rtl, log = run(name, True, a.rom)
        if "SunGXEngine RTL" not in log:
            sys.exit(f"{name}: QEMU did not load the RTL:\n{log}")
        same = {ext: filecmp.cmp(ref + ext, rtl + ext, shallow=False) for ext in (".ppm", ".vram")}
        summary = next(l for l in log.splitlines() if "SunGXEngine RTL:" in l)
        unexplained = []
        for m in re.finditer(r"0x([0-9a-f]+) differs in 0x([0-9a-f]+), (\d+) times(.*)", log):
            reg, bits, n = int(m[1], 16), int(m[2], 16), int(m[3])
            why = KNOWN.get((reg, bits))
            if 0x1100 <= reg < 0x1200 and "first RTL 0x00000000," in m[4]:
                why = ("errata #16: a TEC DATA register's other word (VDC INTERNAL1), never written, "
                       "read by the kernel's context save")
            if ss5 and reg in KNOWN_SS5 and not bits & ~KNOWN_SS5[reg][0]:
                why = KNOWN_SS5[reg][1]
            print(f"  {name}: reads of 0x{reg:03x} differ in 0x{bits:08x}, {n} times: "
                  f"{why or 'UNEXPLAINED' + m[4]}")
            if not why:
                unexplained.append(reg)
        # The engine draws VRAM; the screen adds QEMU's palette and cursor.
        cursor = not same[".ppm"] and cursor_only(ref + ".ppm", rtl + ".ppm")
        ok = same[".vram"] and (same[".ppm"] or cursor) and not unexplained
        if name == "ss5-cg6test":
            for r in (ref, rtl):
                with open(r + ".console", errors="replace") as f:
                    st = re.findall(r"cg6test status (\d+)", f.read().replace("\r", ""))
                if st[-1:] != ["0"]:
                    print(f"  {name}: {os.path.basename(r)}: cg6test status {st[-1:] or 'missing'}")
                    ok = False
        bad += not ok
        screen = "identical" if same[".ppm"] else (
            "identical but for the hardware cursor (QEMU's THC)" if cursor else "DIFFERS")
        print(f"{name}: screen {screen}, "
              f"VRAM {'identical' if same['.vram'] else 'DIFFERS'}; "
              f"{summary.split(': ', 2)[-1]}")
    print("co-simulation", "FAILED" if bad else "passed")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
