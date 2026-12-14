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
#
# Needs make qemu (which applies cosim/qemu-patches) and
# make -C cosim/rtl.  Results in work/runs/<workload>-{ref,rtl}.*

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

# Differences known and explained (doc/errata.md), as (register, bits).
KNOWN = {
    (0x010, 0x00000018): "errata #7: STATUS DRAW_HW/SW for leftover vertices (HAS_POLY=0)",
}


def run(name, rtl):
    out = os.path.join(RUNS, f"{name}-{'rtl' if rtl else 'ref'}")
    env = dict(os.environ)
    env.pop("GXE_RTL", None)
    if rtl:
        env["GXE_RTL"] = LIB
        env["GXE_RTL_CHECK"] = "1"
    p = subprocess.run([sys.executable, TRACE, out, "--timeout", "1800"] + WORKLOADS[name],
                       env=env, capture_output=True, text=True)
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
    ap.add_argument("workloads", nargs="*", metavar="WORKLOAD", help=" ".join(WORKLOADS))
    a = ap.parse_args()
    for w in a.workloads:
        if w not in WORKLOADS:
            ap.error(f"unknown workload {w}")
    a.workloads = a.workloads or DEFAULT
    if any(w not in ("boot", "scroll") for w in a.workloads) and not os.path.exists(DISK):
        sys.exit(f"{DISK} missing: see cosim/README.md")
    if not os.path.exists(LIB):
        sys.exit(f"{LIB} missing: make -C cosim/rtl")
    hdr = os.path.join(ROOT, "work/qemu/hw/display/gxe_rtl.h")
    if not os.path.exists(hdr) or not filecmp.cmp(hdr, os.path.join(ROOT, "cosim/rtl/gxe_rtl.h"),
                                                  shallow=False):
        sys.exit("QEMU's gxe_rtl.h is missing or differs from cosim/rtl's: make qemu")
    os.makedirs(RUNS, exist_ok=True)
    bad = 0
    for name in a.workloads:
        ref, _ = run(name, False)
        rtl, log = run(name, True)
        if "SunGXEngine RTL" not in log:
            sys.exit(f"{name}: QEMU did not load the RTL:\n{log}")
        same = {ext: filecmp.cmp(ref + ext, rtl + ext, shallow=False) for ext in (".ppm", ".vram")}
        summary = next(l for l in log.splitlines() if "SunGXEngine RTL:" in l)
        unexplained = []
        for m in re.finditer(r"0x([0-9a-f]+) differs in 0x([0-9a-f]+), (\d+) times(.*)", log):
            reg, bits, n = int(m[1], 16), int(m[2], 16), int(m[3])
            why = KNOWN.get((reg, bits))
            print(f"  {name}: reads of 0x{reg:03x} differ in 0x{bits:08x}, {n} times: "
                  f"{why or 'UNEXPLAINED' + m[4]}")
            if not why:
                unexplained.append(reg)
        # The engine draws VRAM; the screen adds QEMU's palette and cursor.
        cursor = not same[".ppm"] and cursor_only(ref + ".ppm", rtl + ".ppm")
        ok = same[".vram"] and (same[".ppm"] or cursor) and not unexplained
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
