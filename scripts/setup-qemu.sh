#!/bin/bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Build the patched Sun-3 QEMU (Inputs/ref/qemu-sun3) under work/, without
# writing anything into Inputs/ (which is read-only for this project): the
# Sun-3 (m68k) and, for the SBus GX (cosim/qemu-patches), sun4m (sparc).
#
#   work/tools   Python venv with ninja
#   work/qemu    QEMU at the base commit of qemu-sun3/QEMU-BASE, with its
#                original and local patch sets applied, plus ours from
#                cosim/qemu-patches/ if any
#   work/roms    boot PROM 3.0.1, unpacked and checked
#
# Safe to re-run: the branch is rebuilt from scratch each time.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUN3="$ROOT/Inputs/ref/qemu-sun3"
WORK="$ROOT/work"
JOBS="${JOBS:-4}"          # the host is shared

# shellcheck disable=SC1091
source <(grep -E '^[A-Z_]+=' "$SUN3/QEMU-BASE" | sed 's/^\([A-Z_]*\)=\(.*\)$/\1="\2"/')

mkdir -p "$WORK"
if [ ! -x "$WORK/tools/bin/ninja" ]; then
    echo "=== ninja into $WORK/tools"
    python3 -m venv "$WORK/tools"
    "$WORK/tools/bin/pip" install -q ninja
fi
export PATH="$WORK/tools/bin:$PATH"

QEMU="$WORK/qemu"
if [ ! -d "$QEMU/.git" ]; then
    echo "=== Cloning QEMU (blobless) into $QEMU"
    git clone --filter=blob:none --no-checkout "$QEMU_GIT_URL" "$QEMU"
fi
cd "$QEMU"
git cat-file -e "${QEMU_BASE_COMMIT}^{commit}" 2>/dev/null || git fetch origin
git am --abort 2>/dev/null || true
git checkout -q -f --detach "$QEMU_BASE_COMMIT"
git branch -f sun3 "$QEMU_BASE_COMMIT"
git checkout -q -f sun3
# git am needs an identity; keep it local to this clone
git config user.name  >/dev/null || git config user.name  "SunGXEngine build"
git config user.email >/dev/null || git config user.email "build@localhost"

echo "=== Applying qemu-sun3 patches"
git am -q --keep-non-patch "$SUN3"/patches/original/*.patch
shopt -s nullglob
for d in "$SUN3"/patches/local/*/ "$ROOT"/cosim/qemu-patches/; do
    p=("$d"*.patch)
    [ ${#p[@]} -gt 0 ] || continue
    echo "    $(basename "$d")"
    git am -q --keep-non-patch "${p[@]}"
done
shopt -u nullglob

echo "=== Configuring"
mkdir -p build
cd build
TARGETS=m68k-softmmu,sparc-softmmu
if [ ! -f build.ninja ] || ! grep -q 'sparc-softmmu' config-host.mak 2>/dev/null; then
    ../configure --target-list=$TARGETS --disable-docs --disable-werror \
        --enable-trace-backends=log ${QEMU_EXTRA_CONFIG:-}
fi
echo "=== Building (-j$JOBS)"
ninja -j"$JOBS" qemu-system-m68k qemu-system-sparc qemu-img

echo "=== PROM 3.0.1 (the only one with cg6 support) into $WORK/roms"
mkdir -p "$WORK/roms"
gunzip -c "$SUN3/roms/archive/sun3_60_v3.0.1.gz" > "$WORK/roms/sun3_60_v3.0.1.bin"
echo "b562aa5d7bc51eed732fbafde1fd6ea1340977d2b04fb826201c079f699212c6  $WORK/roms/sun3_60_v3.0.1.bin" \
    | sha256sum -c --quiet
echo "=== Done: $QEMU/build/qemu-system-m68k, $QEMU/build/qemu-system-sparc"
