#!/bin/bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# SunOS 4.1.4 (Solaris 1.1.2) for a SPARCstation 5 in QEMU, from the CD
# image in Inputs/OS, unattended (about 30 minutes):
#
#   work/ss5/sunos414.img   1 GB SCSI disk, target 3 (sd0)
#   work/ss5/nvram.bin      OBP's NVRAM: console on ttya, no auto-boot,
#                           diagnostics off, boot-device "net disk"
#                           (QEMU: -M SS-5,nvram=FILE, cosim/qemu-patches/0003)
#   work/ss5/nvram-gx.bin   the same with the console on the keyboard and
#                           the screen (a GX), booting from the disk: the
#                           co-simulation's (cosim/run-cosim.py ss5-*)
#
# Boot it with
#   cosim/ss5-console.py --nvram work/ss5/nvram.bin [--gx] LOG '\nok =>boot' \
#       -- -drive file=work/ss5/sunos414.img,if=scsi,bus=0,unit=3,format=raw
# and log in as root, no password.  --gx puts a TurboGX+ in SBus slot 3
# (cgsix0); the console stays on ttya.  ttyb has a login too: with
# nvram-gx.bin the console is the GX's (keyboard and screen, as xnews needs),
# and cosim/ss5-console.py --port ttyb drives a shell on ttyb.
#
# Like the Sun-3's (cosim/setup-sunos.sh), this is not suninstall but what
# it does, from the miniroot's shell:
#
#   0  OBP's NVRAM: QEMU's is not in OBP's format, so OBP starts from its
#      defaults (input from the keyboard, output on the screen, boot from the
#      network); the input device is set from the keyboard, through QMP, the
#      rest from ttya, and the NVRAM saved with pmemsave; then again with
#      the console's defaults and auto-boot.  SunOS hangs in rc.boot (100%
#      CPU, before "le0: AUI Ethernet") unless OBP has tried the network
#      first, as its defaults do (diag-switch? true boots from "net"), which
#      leaves the Ethernet as the kernel's le driver expects: hence
#      boot-device "net disk", whose network boot fails at once (QEMU's
#      LANCE fails OBP's loopback test).
#   1  The CD's sun4m miniroot (slice d): format labels the disk, the
#      miniroot goes to sd0b.  The CD must answer in 512-byte blocks, as Sun's
#      drives did (scsi-cd physical_block_size=512).
#   2  The miniroot from sd0b (it has no halt, and the kernel ignores a
#      serial BREAK: QEMU is stopped once the disk is unmounted): newfs, the root and every set of the CD's
#      sun4 tree but Versatec and RFS unpacked with tar (the CD's sets are
#      plain tar), the sun4m kernel, the boot block, fstab, host name, a
#      login on ttyb, device nodes, /sbin.
#   3  Boot from the disk, log in, halt.
#
#   a  cyl    0, 1800 cyl = 1843200 blocks = 900 MB   /, with /usr in it
#   b  cyl 1800,  200 cyl =  204800 blocks = 100 MB   swap, and the miniroot
#   c  cyl    0, 2000 cyl = 2048000 blocks            whole disk
#
# 2000 data cylinders, 2 alternates, 16 heads, 64 sectors ("QEMU1G").  The
# host is "ss5qemu", 10.0.2.15 (QEMU's user-mode network).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="$ROOT/work/ss5"
CON="$ROOT/cosim/ss5-console.py"
ISO="$ROOT/Inputs/OS/Solaris1_1_2.iso"

[ -x "$ROOT/work/qemu/build/qemu-system-sparc" ] || { echo "run make qemu first" >&2; exit 1; }
for f in "$ISO" "$ROOT/Inputs/OS/ss5.bin"; do
    [ -f "$f" ] || { echo "$f is missing" >&2; exit 1; }
done
if [ -f "$S/sunos414.img" ] && [ -f "$S/nvram.bin" ]; then
    echo "$S/sunos414.img exists"
    exit 0
fi
mkdir -p "$S"
DISK="$S/sunos414.img.new"
NV="$S/nvram.bin"
NVGX="$S/nvram-gx.bin"
rm -f "$DISK" "$NV" "$NVGX"
truncate -s $((2002 * 16 * 64 * 512)) "$DISK"
HD=(-drive "file=$DISK,if=scsi,bus=0,unit=3,format=raw")
CD=(-drive "if=none,id=cd,file=$ISO,format=raw,readonly=on"
    -device scsi-cd,drive=cd,scsi-id=6,physical_block_size=512)
OK='\nok '
SH='\n# '

# The NVRAM (8 KiB at 0x71200000) into a file, by QMP
dump() {
    echo "{\"execute\": \"pmemsave\", \"arguments\": {\"val\": $((0x71200000)), \"size\": 8192, \"filename\": \"$1\"}}"
}

echo "== stage 0: OBP's NVRAM"
"$CON" -t 600 -u 'XX3' "$S/setup-0.log" \
    "$OK=>^kbd setenv input-device ttya" \
    "$OK=>^kbd reset" \
    "$OK=>setenv output-device ttya" \
    "$OK=>setenv auto-boot? false" \
    "$OK=>setenv diag-switch? false" \
    "$OK=>setenv boot-device net disk" \
    "$OK=>^qmp $(dump "$NV.new")" \
    "=>setenv input-device keyboard" \
    "$OK=>setenv output-device screen" \
    "$OK=>setenv auto-boot? true" \
    "$OK=>^qmp $(dump "$NVGX.new")" \
    "=>.( XX) 1 2 + ."
mv "$NV.new" "$NV"
mv "$NVGX.new" "$NVGX"

# The sets of the CD's sun4 tree, all unpacked in /usr
SETS1="install networking system_v text demo"
SETS2="openwindows_users openwindows_fonts openwindows_demo"
SETS3="openwindows_programmers sunview_users sunview_programmers sunview_demo"
SETS4="user_diag graphics debugging shlib_custom tli uucp games security"

echo "== stages 1 and 2: label, miniroot, root file system, sets, configuration"
"$CON" -t 5400 --nvram "$NV" -u 'fsck status [0-9]+\r?\n# ' "$S/setup-1.log" \
    "$OK=>boot cdrom" \
    'Enter a 1 or 2: =>1' \
    'Enter a 1, 2, or 3: =>1' \
    'format> =>type' \
    'disk type \(enter its number\): =>14' \
    'data cylinders: =>2000' \
    'alternate cylinders.*: =>2' \
    'physical cylinders.*: =>2002' \
    'number of heads: =>16' \
    'sectors/track: =>64' \
    'rpm of drive.*: =>' \
    'disk type name.*: =>"QEMU1G"' \
    'format> =>partition' \
    'partition> =>a' 'starting cyl.*: =>0' 'blocks.*: =>1843200' \
    'partition> =>b' 'starting cyl.*: =>1800' 'blocks.*: =>204800' \
    'partition> =>c' 'starting cyl.*: =>0' 'blocks.*: =>2048000' \
    'partition> =>name' 'table name.*: =>"qemu1g"' \
    'partition> =>label' 'continue\? =>y' \
    'partition> =>quit' \
    'format> =>quit' \
    'Mini-root installation complete[^$]*Enter a 1 or 2: =>1' \
    "$SH=>newfs /dev/rsd0a > /tmp/newfs.log 2>&1; echo newfs status \$?" \
    "$SH=>mkdir -p /a /cdrom; mount /dev/sd0a /a && mount -r -t hsfs /dev/sr0 /cdrom; echo mount status \$?" \
    "$SH=>D=/cdrom/export/exec; x() { for s in \$*; do tar xpf \$D/sun4_sunos_4_1_4/\$s; echo set \$s status \$?; done; }" \
    "$SH=>cd /a; tar xpf \$D/proto_root_sunos_4_1_4; echo set root status \$?" \
    "$SH=>mkdir -p /a/usr/kvm; cd /a/usr; x usr" \
    "$SH=>cd /a/usr/kvm; for s in kvm sys; do tar xpf \$D/kvm/sun4m_sunos_4_1_4/\$s; echo set \$s status \$?; done" \
    "$SH=>cd /a/usr; x $SETS1" \
    "$SH=>x $SETS2" \
    "$SH=>x $SETS3" \
    "$SH=>x $SETS4" \
    "$SH=>cd /; cp /a/usr/kvm/stand/vmunix /a/vmunix; cp /a/usr/kvm/stand/boot.sun4m /a/boot" \
    "$SH=>/a/usr/kvm/mdec/installboot -vlh /a/boot /a/usr/kvm/mdec/bootsd /dev/rsd0a; echo installboot status \$?" \
    "$SH=>echo '/dev/sd0a / 4.2 rw 1 1' > /a/etc/fstab; echo '/dev/sd0b swap swap rw 0 0' >> /a/etc/fstab" \
    "$SH=>sed -e 's/exit 2 ; fi/echo no separate usr ; fi/' /a/etc/rc.single > /tmp/rs; cp /tmp/rs /a/etc/rc.single" \
    "$SH=>echo ss5qemu > /a/etc/hostname.le0; echo '10.0.2.15 ss5qemu loghost' >> /a/etc/hosts" \
    "$SH=>sed -e '/^ttyb/s/off/on/' /a/etc/ttytab > /tmp/tt; cp /tmp/tt /a/etc/ttytab" \
    "$SH=>cp -p /a/usr/kvm/boot/* /a/usr/bin/sh /a/usr/bin/hostname /a/sbin" \
    "$SH=>cd /a/dev; sh MAKEDEV std sd0 sr0 pty0 pty1 win0 win1 win2 cgsix0 audio fd0 > /dev/null 2>&1" \
    "$SH=>ls -l /a/dev/cgsix0 /a/vmunix /a/sbin/init" \
    "$SH=>cd /; sync; umount /cdrom; umount /a; sync; fsck /dev/rsd0a; echo fsck status \$?" \
    -- "${HD[@]}" "${CD[@]}"

fails=$(tr -d '\r' < "$S/setup-1.log" | grep -aE '^(set .*|newfs|mount|installboot|fsck) status [1-9]' || true)
if [ -n "$fails" ]; then
    echo "error: some steps failed (see $S/setup-1.log):" >&2
    echo "$fails" >&2
    exit 1
fi

echo "== stage 3: boot from the disk"
"$CON" -t 900 --nvram "$NV" -u 'Program terminated' "$S/setup-3.log" \
    "$OK=>boot" \
    'login: =>root' \
    '# =>/usr/etc/halt' \
    -- "${HD[@]}"
if tr -d '\r' < "$S/setup-3.log" | grep -aq "Can't invoke /sbin/init"; then
    echo "error: /sbin is incomplete (see $S/setup-3.log)" >&2
    exit 1
fi

mv "$DISK" "$S/sunos414.img"
echo "== done: $S/sunos414.img"
