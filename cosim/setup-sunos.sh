#!/bin/bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# SunOS 4.1.1 on a SCSI disk image for the sunos and sunview co-simulation
# workloads: work/sunos/disks/sunos411.img (300 MB, about 6 minutes).
#
# qemu-sun3's own unattended installer does the work, from the distribution
# in its Run-Sun3-SunOS-4.1.1 submodule.  Its scripts write the tapes, the
# disk and their logs into their own tree, and Inputs/ is read-only, so they
# run from work/sunos: a tree of links to the scripts, the distribution, the
# PROM and the QEMU built by make qemu.  The scripts find their tree from
# their own path, without resolving links, so everything lands in work/sunos.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUN3="$ROOT/Inputs/ref/qemu-sun3"
S="$ROOT/work/sunos"

[ -x "$ROOT/work/qemu/build/qemu-system-m68k" ] || { echo "run make qemu first" >&2; exit 1; }
[ -d "$SUN3/Inputs/Run-Sun3-SunOS-4.1.1/sunos411" ] || {
    echo "the SunOS distribution is missing: git -C $SUN3 submodule update --init" >&2; exit 1; }
if [ -f "$S/disks/sunos411.img" ]; then
    echo "$S/disks/sunos411.img exists"
    exit 0
fi
mkdir -p "$S/scripts" "$S/Inputs" "$S/roms" "$S/qemu/build"
for f in "$SUN3"/scripts/*; do ln -sfn "$f" "$S/scripts/"; done
ln -sfn "$SUN3/Inputs/Run-Sun3-SunOS-4.1.1" "$S/Inputs/Run-Sun3-SunOS-4.1.1"
ln -sfn "$ROOT/work/roms/sun3_60_v3.0.1.bin" "$S/roms/sun3_60_v3.0.1.bin"
ln -sfn "$ROOT/work/qemu/build/qemu-system-m68k" "$S/qemu/build/qemu-system-m68k"
exec "$S/scripts/sunos411-install.sh"
