#!/bin/bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Solaris 2.4 (HW 3/95, with the CD's own patches) for a SPARCstation 5 with
# the TurboGX+ in QEMU, from Inputs/OS/solaris_2.4_sparc.iso, unattended:
#
#   work/sol24/sol24.img    2 GB SCSI disk, target 3 (c0t3d0)
#   work/sol24/nvram.bin    OBP's NVRAM, console on ttya (from cosim/setup-ss5.sh)
#   work/sol24/nvram-gx.bin console on the GX's keyboard and screen
#
# After SunLEOEngine's cosim/setup-sol24.sh, which works out the hard parts
# (from its comments):
#
#   - The CD image is a disk on target 1 (c0t1d0), behind a qcow2 overlay
#     as large as its label says (2048 cylinders of 640 sectors): Solaris
#     2.4's sd cannot set up the label read for a CD on target 6.  Booted
#     single-user from its sun4m slice (disk1:d), whose shell has the CD's
#     hsfs slice on /cdrom.
#   - boot-device "net disk": the 2.4 le driver never sets the LANCE DMA's
#     address register, so its DVMA faults unless OBP has tried the network
#     first (cosim/setup-ss5.sh's NVRAMs do).
#   - The label is written from the host (scripts/sunlabel.py); the
#     installer's work is done by hand: newfs, every package of the CD's
#     .order (sun4m variants), the device trees and path_to_inst of the CD's
#     environment, configuration files instead of sysidtool, the boot block.
#
# Here, in addition: the CD's 36 patches (Patches/install_patches, as
# suninstall would apply them; it reads the release from
# /var/sadm/softinfo/INST_RELEASE: among them the XGL jumbo patch 101753-01,
# with the GX pipeline), root logins allowed off the console, and a login
# on ttyb (zsmon's entry from the CD has ttymon's I flag, initialise only:
# it is replaced), so that a workload can have the GX as its console and a
# shell on ttyb.  The GX is in the slot throughout (Sun's TurboGX+ PROM).
#
#   a  cyl    0, 3584 cyl = 3670016 blocks = 1.75 GB  /, with /usr in it
#   b  cyl 3584,  512 cyl =  524288 blocks = 256 MB   swap
#   c  cyl    0, 4096 cyl                             whole disk
#
# A patch leaves a process on /a: it is killed before the unmount.  Stage
# 1's disk is kept (stage-1.done) if stage 2 fails.
#
# The host is "ss5qemu", 10.0.2.15; root has no password.  Lines typed to
# the guest stay under 256 characters (its tty's canonical limit).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="$ROOT/work/sol24"
CON="$ROOT/cosim/ss5-console.py"
ISO="$ROOT/Inputs/OS/solaris_2.4_sparc.iso"
QIMG="$ROOT/work/qemu/build/qemu-img"

[ -x "$ROOT/work/qemu/build/qemu-system-sparc" ] && [ -x "$QIMG" ] \
    || { echo "run make qemu first" >&2; exit 1; }
for f in "$ISO" "$ROOT/Inputs/OS/ss5.bin" "$ROOT/work/ss5/nvram.bin" "$ROOT/work/ss5/nvram-gx.bin"; do
    [ -e "$f" ] || { echo "$f is missing (the NVRAMs: cosim/setup-ss5.sh)" >&2; exit 1; }
done
if [ -f "$S/sol24.img" ]; then
    echo "$S/sol24.img exists"
    exit 0
fi
mkdir -p "$S"
DISK="$S/sol24.img.new"
NV="$S/nvram.bin"
CDD="$S/cd-as-disk.qcow2"
DONE1="$S/stage-1.done"
if [ ! -f "$DONE1" ] || [ ! -f "$DISK" ]; then
    rm -f "$DISK" "$CDD" "$DONE1"
    cp "$ROOT/work/ss5/nvram.bin" "$NV"
    cp "$ROOT/work/ss5/nvram-gx.bin" "$S/nvram-gx.bin"
fi
OK='\nok '
SH='\n# '

if [ ! -f "$DONE1" ]; then
echo "== disks"
python3 -I "$ROOT/scripts/sunlabel.py" "$DISK" 4096 16 64 2 \
    a:0:3584:root b:3584:512:swap c:0:4096
"$QIMG" create -q -f qcow2 -b "$ISO" -F raw "$CDD" $((2048 * 640 * 512))

echo "== stage 1: file system, packages, patches, configuration (about 20 minutes)"
E=/a/etc
"$CON" -t 5400 --gx --nvram "$NV" -u 'fsck status [0-9]+\r?\n# ' \
    --disk "$DISK" --disk "$CDD" "$S/setup-1.log" \
    "$OK=>boot net" \
    "$OK=>boot disk1:d -s" \
    "INIT: SINGLE USER MODE[^#]*# =>echo y | newfs /dev/rdsk/c0t3d0s0 > /tmp/newfs.log 2>&1; echo newfs status \$?" \
    "$SH=>mount /dev/dsk/c0t3d0s0 /a; echo mount status \$?" \
    "$SH=>cd /tmp; echo mail= > admin; echo instance=overwrite >> admin; echo basedir=default >> admin" \
    "$SH=>for k in partial runlevel idepend rdepend space setuid conflict action; do echo \$k=nocheck; done >> admin" \
    "$SH=>cd /cdrom/Solaris_2.4; for p in \`cat .order\`; do [ -d \$p.m ] && p=\$p.m; [ -d \$p ] && echo \$p; done > /tmp/pk; wc -w /tmp/pk" \
    "$SH=>A='-n -a /tmp/admin -R /a -d /cdrom/Solaris_2.4'" \
    "$SH=>for p in \`cat /tmp/pk\`; do pkgadd \$A \$p > /tmp/l.\$p 2>&1; echo pkgadd \$p status \$?; done" \
    "$SH=>R=/a/var/sadm/system/admin; mkdir -p \$R /a/var/sadm/install_data; echo SUNWCall > \$R/CLUSTER" \
    "$SH=>echo OS=Solaris > \$R/INST_RELEASE; echo VERSION=2.4 >> \$R/INST_RELEASE; echo REV=0 >> \$R/INST_RELEASE" \
    "$SH=>mkdir -p /a/var/sadm/softinfo; cp \$R/INST_RELEASE /a/var/sadm/softinfo" \
    "$SH=>cd /cdrom/Patches; ./install_patches /a > /tmp/ip.log 2>&1; echo install_patches status \$?" \
    "$SH=>tail -3 /tmp/ip.log; cd /devices; find . -print | cpio -pdmu /a/devices; echo cpio status \$?" \
    "$SH=>cd /dev; find . -print | cpio -pdmu /a/dev; echo cpio status \$?; cp /etc/path_to_inst $E" \
    "$SH=>echo ss5qemu > $E/nodename; echo ss5qemu > $E/hostname.le0; echo '10.0.2.15 ss5qemu loghost' >> $E/hosts" \
    "$SH=>echo 10.0.2.2 > $E/defaultrouter; cp $E/nsswitch.files $E/nsswitch.conf; echo TZ=GMT > $E/TIMEZONE; rm -f $E/.UNCONFIGURED" \
    "$SH=>echo '/dev/dsk/c0t3d0s0 /dev/rdsk/c0t3d0s0 / ufs 1 no -' >> $E/vfstab; echo '/dev/dsk/c0t3d0s1 - - swap - no -' >> $E/vfstab" \
    "$SH=>sed 's/^CONSOLE=/#CONSOLE=/' $E/default/login > /tmp/login; cp /tmp/login $E/default/login; grep CONSOLE $E/default/login" \
    "$SH=>/a/usr/sbin/installboot /a/usr/lib/fs/ufs/bootblk /dev/rdsk/c0t3d0s0; echo installboot status \$?" \
    "$SH=>cd /; sync; fuser -cuk /a; sleep 2; umount /a; echo umount status \$?" \
    "$SH=>fsck -y /dev/rdsk/c0t3d0s0 > /tmp/fsck.log 2>&1; echo fsck status \$?"

fails=$(tr -d '\r' < "$S/setup-1.log" | grep -aE '^(pkgadd .*|newfs|mount|install_patches|cpio|installboot|umount|fsck) status [1-9]' || true)
if [ -n "$fails" ]; then
    echo "error: some steps failed (see $S/setup-1.log):" >&2
    echo "$fails" >&2
    exit 1
fi
touch "$DONE1"
fi

echo "== stage 2: boot from the disk, the GX attached"
"$CON" -t 1800 --gx --nvram "$NV" --disk "$DISK" -u 'Program terminated|\nok $' "$S/setup-2.log" \
    "$OK=>boot -r" \
    'login: =>root' \
    "$SH=>uname -a; showrev -p | wc -l; modinfo | grep -i cgsix; ls -l /dev/fbs" \
    "$SH=>pmadm -r -p zsmon -s ttyb; pmadm -l -p zsmon -s ttyb" \
    "$SH=>pmadm -a -p zsmon -s ttyb -i root -fu -v \`ttyadm -V\` -m \"\`ttyadm -l 9600 -d /dev/term/b -m ldterm,ttcompat -s /usr/bin/login -T sun -S y\`\" -y 'ttyb'" \
    "$SH=>pmadm -l -p zsmon -s ttyb" \
    "$SH=>/usr/sbin/halt"
log2=$(tr -d '\r\0' < "$S/setup-2.log")
for want in 'cgsix0' 'zsmon .* ttyb .* /dev/term/b - '; do
    if ! grep -aq "$want" <<< "$log2"; then
        echo "error: '$want' is missing from $S/setup-2.log" >&2
        exit 1
    fi
done

rm -f "$CDD" "$DONE1"
mv "$DISK" "$S/sol24.img"
echo "== done: $S/sol24.img"
