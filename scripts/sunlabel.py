#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Write a Sun (SunOS/Solaris SPARC) disk label into sector 0 of a raw disk
# image, creating or extending the image to the label's physical size:
#
#   sunlabel.py IMAGE CYL HEADS SECTORS [ACYL] PART...
#
# PART is "LETTER:STARTCYL:NCYL[:TAG]" (TAG: root, swap, usr, var, home,
# backup, or a number); c is usually the whole disk.  The label is the
# dk_label of Solaris' <sys/dklabel.h>: ASCII name, VTOC (version 1, 8
# partitions, sanity 0x600DDEEE), geometry, map, magic 0xDABE and the XOR
# checksum of the 255 other 16-bit words.  Stdlib only; run with python3 -I.
#
# From SunLEOEngine's tools/sunlabel.py.

import os
import struct
import sys

TAGS = {"unassigned": 0, "boot": 1, "root": 2, "swap": 3, "usr": 4,
        "backup": 5, "stand": 6, "var": 7, "home": 8}


def label(cyl, heads, sects, acyl, parts):
    b = bytearray(512)
    name = f"SunGXEngine cyl {cyl} alt {acyl} hd {heads} sec {sects}".encode()
    b[0:len(name)] = name
    # dk_vtoc at 128: v_version, v_volume[8], v_nparts, v_part[8] {tag, flag}
    struct.pack_into(">I8sH", b, 128, 1, b"", 8)
    for i, (_, _, tag) in enumerate(parts):
        struct.pack_into(">HH", b, 142 + 4 * i, tag, 0x01 if tag == 5 else 0)
    struct.pack_into(">I", b, 142 + 32 + 12, 0x600DDEEE)            # v_sanity
    struct.pack_into(">HHHHHHHHHH", b, 0x1A4,
                     3600, cyl + acyl, 0, 0, 0, 1, cyl, acyl, heads, sects)
    for i, (start, n, _) in enumerate(parts):
        struct.pack_into(">II", b, 0x1BC + 8 * i, start, n * heads * sects)
    struct.pack_into(">H", b, 0x1FC, 0xDABE)
    ck = 0
    for i in range(0, 510, 2):
        ck ^= struct.unpack_from(">H", b, i)[0]
    struct.pack_into(">H", b, 0x1FE, ck)
    return bytes(b)


def main():
    a = sys.argv[1:]
    if len(a) < 5:
        sys.exit("usage: sunlabel.py IMAGE CYL HEADS SECTORS [ACYL] LETTER:START:NCYL[:TAG]...")
    img, cyl, heads, sects = a[0], int(a[1]), int(a[2]), int(a[3])
    rest = a[4:]
    acyl = 2
    if rest and ":" not in rest[0]:
        acyl = int(rest.pop(0))
    parts = [(0, 0, 0)] * 8
    for p in rest:
        f = p.split(":")
        i = ord(f[0]) - ord("a")
        start, n = int(f[1]), int(f[2])
        tag = f[3] if len(f) > 3 else ("backup" if f[0] == "c" else "unassigned")
        tag = TAGS[tag] if tag in TAGS else int(tag)
        if not 0 <= i < 8 or start + n > cyl:
            sys.exit(f"bad partition {p}")
        parts[i] = (start, n, tag)
    size = (cyl + acyl) * heads * sects * 512
    mode = "r+b" if os.path.exists(img) else "w+b"
    with open(img, mode) as f:
        f.seek(0, 2)
        if f.tell() < size:
            f.truncate(size)
        f.seek(0)
        f.write(label(cyl, heads, sects, acyl, parts))


if __name__ == "__main__":
    main()
