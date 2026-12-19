#!/bin/bash
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# NetBSD 11.1/sparc for a SPARCstation 5 with the TurboGX+ in QEMU, from the
# release's CD (downloaded once, checked against its SHA512), unattended:
#
#   work/netbsd/NetBSD-11.1-sparc.iso  the CD
#   work/netbsd/netbsd.img     2 GB SCSI disk, target 3 (sd0)
#   work/netbsd/nvram.bin      OBP's NVRAM, console on ttya, no auto-boot
#   work/netbsd/nvram-gx.bin   console on the GX's keyboard and screen, auto-boot
#
# Both NVRAMs boot from the disk, and their nvramrc renames OBP's SUNW,bpp
# node (nobpp): QEMU's SPARCstation 5 has no parallel port behind it, and
# GENERIC's bpp driver faults on its first register read.  OBP 2.15 runs
# nvramrc before its probe unless nvramrc probes itself, and spells
# encode-string and property xdrstring and attribute.
#
# The install is done by hand, from the CD's microroot shell (sysinst wants
# a screen): newfs, the sets base etc kern-GENERIC modules xbase xetc xfont
# xserver, the device nodes, the configuration, the boot block.  The label
# is written from the host (scripts/sunlabel.py):
#
#   a  cyl    0, 3584 cyl = 1.75 GB  /
#   b  cyl 3584,  512 cyl = 256 MB   swap
#   c  cyl    0, 4096 cyl            whole disk
#
# The host is "nbsdqemu"; root has no password and /bin/sh, and has a login
# on ttyb (local: no carrier), so that a workload can have the GX as its
# console and a shell on ttyb.  The CD is on target 6 (cd1: the microroot
# has no node for it, so one is made); target 2 is QEMU's empty CD-ROM.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
S="$ROOT/work/netbsd"
CON="$ROOT/cosim/ss5-console.py"
REL=11.1
ISO="$S/NetBSD-$REL-sparc.iso"
URL="https://cdn.netbsd.org/pub/NetBSD/NetBSD-$REL/images"

[ -x "$ROOT/work/qemu/build/qemu-system-sparc" ] || { echo "run make qemu first" >&2; exit 1; }
[ -e "$ROOT/Inputs/OS/ss5.bin" ] || { echo "Inputs/OS/ss5.bin is missing" >&2; exit 1; }
if [ -f "$S/netbsd.img" ] && [ -f "$S/nvram-gx.bin" ]; then
    echo "$S/netbsd.img exists"
    exit 0
fi
mkdir -p "$S"
DISK="$S/netbsd.img.new"
NV="$S/nvram.bin"
NVGX="$S/nvram-gx.bin"
DONE1="$S/stage-1.done"
OK='\nok '
SH='\n# '
CD=(-- -drive "file=$ISO,if=scsi,bus=0,unit=6,media=cdrom,format=raw,readonly=on")

if [ ! -f "$ISO" ]; then
    echo "== the CD, from $URL"
    sum=$(curl -sfL "$URL/SHA512" | sed -n "s/^SHA512 (NetBSD-$REL-sparc.iso) = //p")
    [ -n "$sum" ] || { echo "error: no SHA512 for the CD" >&2; exit 1; }
    curl -fL -o "$ISO.part" "$URL/NetBSD-$REL-sparc.iso"
    echo "$sum  $ISO.part" | sha512sum -c --quiet
    mv "$ISO.part" "$ISO"
fi

# The NVRAM (8 KiB at 0x71200000) into a file, by QMP
dump() {
    echo "{\"execute\": \"pmemsave\", \"arguments\": {\"val\": $((0x71200000)), \"size\": 8192, \"filename\": \"$1\"}}"
}

if [ ! -f "$NV" ] || [ ! -f "$NVGX" ]; then
echo "== stage 0: OBP's NVRAMs"
rm -f "$DISK" "$DONE1"
"$CON" -t 600 -u 'XX3' "$S/setup-0.log" \
    "$OK=>^kbd setenv input-device ttya" \
    "$OK=>^kbd reset" \
    "$OK=>setenv output-device ttya" \
    "$OK=>setenv auto-boot? false" \
    "$OK=>setenv diag-switch? false" \
    "$OK=>setenv boot-device disk" \
    "$OK=>nvedit" \
    '0: =>probe-all install-console banner' \
    '1: =>cd /iommu/sbus/SUNW,bpp' \
    '2: =>" nobpp" xdrstring " name" attribute device-end' \
    '3: =>^raw \x03' \
    "$OK=>nvstore" \
    "$OK=>setenv use-nvramrc? true" \
    "$OK=>^qmp $(dump "$NV.new")" \
    "=>setenv input-device keyboard" \
    "$OK=>setenv output-device screen" \
    "$OK=>setenv auto-boot? true" \
    "$OK=>^qmp $(dump "$NVGX.new")" \
    "=>.( XX) 1 2 + ."
mv "$NV.new" "$NV"
mv "$NVGX.new" "$NVGX"
fi

if [ ! -f "$DONE1" ] || [ ! -f "$DISK" ]; then
rm -f "$DISK" "$DONE1"
echo "== disk"
python3 -I "$ROOT/scripts/sunlabel.py" "$DISK" 4096 16 64 2 \
    a:0:3584:root b:3584:512:swap c:0:4096

echo "== stage 1: file system, sets, configuration (about 15 minutes)"
E=/mnt/etc
"$CON" -t 3600 -m 128M --gx --nvram "$NV" -u 'fsck status [0-9]+\r?\n# ' \
    --disk "$DISK" "$S/setup-1.log" \
    "$OK=>boot cdrom" \
    'utilities from: =>1' \
    'device to use \[/dev/cd0a\]: =>/dev/cd1a' \
    'instfs.tgz\]=>' \
    'Terminal type\? \[vt100\]=>' \
    '\(S\)hell\? =>s' \
    "$SH=>newfs -O 1 /dev/rsd0a > /tmp/newfs.log 2>&1; echo newfs status \$?" \
    "$SH=>mount /dev/sd0a /mnt; echo mount status \$?" \
    "$SH=>mknod /dev/cd1a b 18 8; mkdir -p /cdrom; mount_cd9660 /dev/cd1a /cdrom; echo mount status \$?" \
    "$SH=>cd /mnt; for s in base etc kern-GENERIC modules xbase xetc xfont xserver; do gzcat /cdrom/sparc/binary/sets/\$s.tgz | tar xpf -; echo set \$s status \$?; done" \
    "$SH=>chroot /mnt sh -c 'cd /dev && sh ./MAKEDEV all'; echo makedev status \$?" \
    "$SH=>sed -e '/^ttyb/s/unknown.off/vt100 on local/' $E/ttys > /tmp/ttys && cp /tmp/ttys $E/ttys; echo ttys status \$?" \
    "$SH=>sed -e 's/^rc_configured=NO/rc_configured=YES/' $E/rc.conf > /tmp/rc && cp /tmp/rc $E/rc.conf; echo rc status \$?" \
    "$SH=>for v in hostname=nbsdqemu postfix=NO cron=NO savecore=NO update_motd=NO; do echo \$v >> $E/rc.conf; done" \
    "$SH=>echo '/dev/sd0a / ffs rw 1 1' > $E/fstab; echo '/dev/sd0b none swap sw 0 0' >> $E/fstab" \
    "$SH=>echo 'ptyfs /dev/pts ptyfs rw' >> $E/fstab; echo 'tmpfs /tmp tmpfs rw' >> $E/fstab" \
    "$SH=>chroot /mnt chpass -s /bin/sh root; echo chpass status \$?" \
    "$SH=>cp /mnt/usr/mdec/boot /mnt/boot; /usr/sbin/installboot /dev/rsd0a /mnt/usr/mdec/bootxx /boot; echo installboot status \$?" \
    "$SH=>cd /; umount /cdrom; sync; umount /mnt; echo umount status \$?" \
    "$SH=>fsck -y /dev/rsd0a > /tmp/fsck.log 2>&1; echo fsck status \$?" \
    "${CD[@]}"

fails=$(tr -d '\r' < "$S/setup-1.log" | grep -aE '^(set .*|newfs|mount|makedev|ttys|rc|chpass|installboot|umount|fsck) status [1-9]' || true)
if [ -n "$fails" ]; then
    echo "error: some steps failed (see $S/setup-1.log):" >&2
    echo "$fails" >&2
    exit 1
fi
touch "$DONE1"
fi

# The first boot sets things up (entropy, fontconfig's cache)
echo "== stage 2: boot from the disk"
"$CON" -t 1800 -m 128M --gx --nvram "$NV" --disk "$DISK" -u 'halted|Program terminated|\nok $' "$S/setup-2.log" \
    "$OK=>boot" \
    'login: =>root' \
    "\nnbsdqemu# =>uname -a; dmesg | grep -i cgsix; grep ttyb /etc/ttys" \
    "\nnbsdqemu# =>halt"
log2=$(tr -d '\r\0' < "$S/setup-2.log")
for want in 'NetBSD nbsdqemu 11\.1' 'cgsix0 at sbus0 slot 3' 'nobpp at sbus0' 'ttyb.*vt100 on local'; do
    if ! grep -aq "$want" <<< "$log2"; then
        echo "error: '$want' is missing from $S/setup-2.log" >&2
        exit 1
    fi
done

rm -f "$DONE1"
mv "$DISK" "$S/netbsd.img"
echo "== done: $S/netbsd.img"
