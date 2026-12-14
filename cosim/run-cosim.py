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
# running SunOS 4.1.4 from work/ss5 (cosim/setup-ss5.sh), driven through a
# shell on ttyb by cosim/ss5-console.py.
#
# Needs make qemu (which applies cosim/qemu-patches) and make -C cosim/rtl
# (FBC_REV=11 VRAM_LOG2=22 for ss5-*).  Results in
# work/runs/<workload>-{ref,rtl}.*

import argparse
import filecmp
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LIB = os.path.join(ROOT, "work/lib/libgxertl.so")
RUNS = os.path.join(ROOT, "work/runs")
TRACE = os.path.join(ROOT, "scripts/qemu-trace.py")

DISK = os.path.join(ROOT, "work/sunos/disks/sunos411.img")
SUNOS = ["--disk", DISK, "--mem", "24M", "--no-trace", "--settle", "4"]
LOGIN = "@20 b sd()\\n@6 root\\n"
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
}
DEFAULT = ["boot", "scroll"]

# SPARCstation 5 workloads: ss5-console.py steps, and what ends the run (None:
# the last step).  The console is the GX's; root logs in on ttyb, whose
# shell is csh.
CON = os.path.join(ROOT, "cosim/ss5-console.py")
SS5_DISK = os.path.join(ROOT, "work/ss5/sunos414.img")
VRAM_MIB = 4                                     # --vram
SS5_NVRAM = os.path.join(ROOT, "work/ss5/nvram-gx.bin")
SS5_LOGIN = ["login: =>root"]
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
}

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
    if name in SS5:
        steps, until = SS5[name]
        cmd = [sys.executable, CON, "-t", "3600", "--gx", "--port", "ttyb", "--nvram", SS5_NVRAM,
               "--save", out, "--vram", str(VRAM_MIB)] + (["--rom", rom] if rom else []) + (
               ["-u", until] if until else []) + [out + ".console"] + steps + [
               "--", "-drive", f"file={SS5_DISK},if=scsi,bus=0,unit=3,format=raw", "-snapshot"]
    else:
        cmd = [sys.executable, TRACE, out, "--timeout", "1800"] + WORKLOADS[name]
    p = subprocess.run(cmd, env=env, capture_output=True, text=True)
    if p.returncode:
        sys.exit(f"{name}: QEMU run failed:\n{p.stdout}{p.stderr}")
    return out, p.stderr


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
    ap = argparse.ArgumentParser()
    ap.add_argument("workloads", nargs="*", metavar="WORKLOAD", help=" ".join(list(WORKLOADS) + list(SS5)))
    ap.add_argument("--rtl-only", action="store_true",
                    help="cg6test workloads: run the RTL only and judge by cg6test's status (a build "
                         "QEMU cannot match, such as DBUF=1)")
    ap.add_argument("--rom", default=None,
                    help="ss5-* workloads: the GX's FCode PROM, one from cosim/fcode instead of "
                         "Sun's 501-2253")
    ap.add_argument("--vram", type=int, default=4, choices=[4, 8],
                    help="ss5-* workloads: the GX's VRAM, MiB; 8 needs --rom and a library "
                         "built with VRAM_LOG2=23")
    a = ap.parse_args()
    global VRAM_MIB
    VRAM_MIB = a.vram
    if a.rtl_only and any(not w.endswith("cg6test") for w in a.workloads):
        ap.error("--rtl-only is for the cg6test workloads, which check themselves")
    for w in a.workloads:
        if w not in WORKLOADS and w not in SS5:
            ap.error(f"unknown workload {w}")
    a.workloads = a.workloads or DEFAULT
    ss5 = {w in SS5 for w in a.workloads}
    if len(ss5) > 1:
        ap.error("the ss5-* workloads need another build of the library: run them on their own")
    ss5 = ss5.pop()
    if a.rom and not ss5:
        ap.error("--rom is for the ss5-* workloads")
    if a.vram != 4 and not a.rom:
        ap.error("Sun's PROM is for 4 MiB: --vram 8 needs --rom")
    if a.rom and not os.path.exists(a.rom):
        sys.exit(f"{a.rom} missing: make -C cosim/fcode")
    if ss5 and not (os.path.exists(SS5_DISK) and os.path.exists(SS5_NVRAM)):
        sys.exit(f"{SS5_DISK} missing: cosim/setup-ss5.sh")
    if not ss5 and any(w not in ("boot", "scroll") for w in a.workloads) and not os.path.exists(DISK):
        sys.exit(f"{DISK} missing: see cosim/README.md")
    if not os.path.exists(LIB):
        sys.exit(f"{LIB} missing: make -C cosim/rtl")
    with open(os.path.join(ROOT, "work/lib/libgxertl.cfg")) as f:
        cfg = f.read().split()
    v = {4: 22, 8: 23}[a.vram]
    want = [f"v{v}", "r11"] if ss5 else ["v20", "r1"]
    if not all(t in cfg for t in want):
        sys.exit(f"{LIB} is built for {' '.join(cfg)}: make -C cosim/rtl "
                 + (f"FBC_REV=11 VRAM_LOG2={v}" if ss5 else "FBC_REV=1 VRAM_LOG2=20"))
    hdr = os.path.join(ROOT, "work/qemu/hw/display/gxe_rtl.h")
    if not os.path.exists(hdr) or not filecmp.cmp(hdr, os.path.join(ROOT, "cosim/rtl/gxe_rtl.h"),
                                                  shallow=False):
        sys.exit("QEMU's gxe_rtl.h is missing or differs from cosim/rtl's: make qemu")
    os.makedirs(RUNS, exist_ok=True)
    bad = 0
    for name in a.workloads:
        if a.rtl_only:
            rtl, log = run(name, True, a.rom)
            if "SunGXEngine RTL" not in log:
                sys.exit(f"{name}: QEMU did not load the RTL:\n{log}")
            with open(rtl + ".console", errors="replace") as f:
                st = re.findall(r"cg6test status (\d+)", f.read().replace("\r", ""))
            n = 0
            for m in re.finditer(r"0x([0-9a-f]+) differs in 0x([0-9a-f]+), (\d+) times(.*)", log):
                n += 1
                print(f"  {name}: reads of 0x{int(m[1], 16):03x} differ in 0x{m[2]}, {m[3]} times{m[4]}")
            summary = next(l for l in log.splitlines() if "SunGXEngine RTL:" in l)
            print(f"{name}: RTL only ({' '.join(cfg)}), cg6test status {st[-1] if st else 'missing'}; "
                  f"{n} kinds of read differ from QEMU's FBC; {summary.split(': ', 2)[-1]}")
            bad += st[-1:] != ["0"]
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
