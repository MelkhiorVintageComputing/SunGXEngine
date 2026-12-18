#!/bin/bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# XGL's "denizen" test suite (SUNWxglts, from the Solaris 2.4 DDK in
# Inputs/OS/Sun_Solaris_2.4_x86_SPARC_DDK.tar.gz) onto cosim/setup-sol24.sh's
# disk, in /opt/SUNWddk/xgl/src/test_suite/denizen: 620 prebuilt SPARC
# tests, their driver run_denizen.sh, and reference images taken on a cg6,
# against which each test reports PASSED or FAILED.  Sun's own run on a
# cg6 (logs/cg6/run_denizenlog.cg6, June 1994) passed 614 and failed 4.
#
# The package reaches the guest as a cpio archive in slice a of a small
# second disk (target 1), as SunLEOEngine passes its patch; boot -r makes
# its device nodes.  Lines typed stay under the tty's 256 characters.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="$ROOT/work/sol24"
CON="$ROOT/cosim/ss5-console.py"
DDK="$ROOT/Inputs/OS/Sun_Solaris_2.4_x86_SPARC_DDK.tar.gz"
[ -f "$S/sol24.img" ] || { echo "$S/sol24.img is missing: cosim/setup-sol24.sh" >&2; exit 1; }
[ -f "$DDK" ] || { echo "$DDK is missing" >&2; exit 1; }
PD="$S/denizen-disk.img"
T="$S/denizen-pkg"
rm -rf "$T" "$PD"
mkdir -p "$T"
tar xzf "$DDK" -C "$T" DDK_2_4/SUNWxglts
# Solaris 2.4's tar ignores USTAR's name prefix and the package's paths are
# up to 119 characters: a cpio archive in the portable ASCII format (magic
# 070707, cpio -c) instead
python3 -I - "$T/DDK_2_4/SUNWxglts" "$PD.cpio" <<'EOF'
import os, stat, sys
src, out = sys.argv[1], sys.argv[2]
ino = 0
def entry(f, name, st, data):
    global ino
    ino += 1
    mode = st.st_mode | (0o200 if stat.S_ISREG(st.st_mode) else 0)
    n = name.encode() + b"\0"
    f.write(b"070707%06o%06o%06o%06o%06o%06o%06o%011o%06o%011o" % (
        0, ino & 0o777777, mode, 0, 3, 1, 0, int(st.st_mtime), len(n), len(data)) + n + data)
with open(out, "wb") as f:
    for d, dirs, files in os.walk(src):
        dirs.sort()
        rel = os.path.relpath(d, os.path.dirname(src))
        entry(f, rel, os.lstat(d), b"")
        for x in sorted(files + [y for y in dirs if os.path.islink(os.path.join(d, y))]):
            p = os.path.join(d, x)
            st = os.lstat(p)
            data = os.readlink(p).encode() if stat.S_ISLNK(st.st_mode) else open(p, "rb").read()
            entry(f, os.path.join(rel, x), st, data)
    entry(f, "TRAILER!!!", os.stat_result((0,) * 10), b"")
EOF
rm -rf "$T"
cyl=$(( ($(stat -c %s "$PD.cpio") + 32767) / 32768 + 2 ))
python3 -I "$ROOT/scripts/sunlabel.py" "$PD" "$cyl" 1 64 2 a:1:$((cyl - 1)) c:0:"$cyl"
dd if="$PD.cpio" of="$PD" bs=32768 seek=1 conv=notrunc status=none
rm -f "$PD.cpio"

D=/opt/SUNWddk/xgl/src/test_suite/denizen
SH='\n# '
"$CON" -t 1800 --gx --nvram "$S/nvram.bin" --disk "$S/sol24.img" --disk "$PD" \
    -u 'Program terminated|\nok $' "$S/setup-denizen.log" \
    '\nok =>boot -r' \
    'login: =>root' \
    "$SH=>mkdir /tmp/pk; cd /tmp/pk; cpio -icdmu -B < /dev/rdsk/c0t1d0s0; echo cpio status \$?" \
    "$SH=>cd /tmp; echo mail= > admin; echo instance=overwrite >> admin; echo basedir=default >> admin" \
    "$SH=>for k in partial runlevel idepend rdepend space setuid conflict action; do echo \$k=nocheck; done >> admin" \
    "$SH=>pkgadd -n -a /tmp/admin -d /tmp/pk SUNWxglts > /tmp/pkg.log 2>&1; echo pkgadd status \$?; tail -3 /tmp/pkg.log" \
    "$SH=>D=$D; mkdir -p \$D/images/curimages-cg6; chmod -R a+w \$D/images \$D/logs; rm -rf /tmp/pk" \
    "$SH=>ls \$D/testcases/*/* | wc -l; ls \$D/images/refimages-cg6 | wc -l" \
    "$SH=>/usr/sbin/halt"
for want in 'cpio status 0' 'pkgadd status 0'; do
    if ! tr -d '\r' < "$S/setup-denizen.log" | grep -aq "$want"; then
        echo "error: '$want' is missing from $S/setup-denizen.log" >&2
        exit 1
    fi
done
rm -f "$PD"
echo "== done: denizen in $D on $S/sol24.img"
