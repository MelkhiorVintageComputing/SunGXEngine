#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# XGL denizen's .img files (cosim/setup-denizen.sh), as read from the
# suite's own images: the window a test drew, run-length encoded.
#
#   denizen-img.py A.img [B.img [DIFF.ppm]]
#
# One file: its description, size and colour map.  Two: how many pixels
# differ and where, and optionally a picture of B with the differing pixels
# in magenta and the rest dimmed.  run-cosim.py imports it for
# sol24-denizen's failures.
#
# Layout (little-endian): 0x01, the description's length n (16 bits) and
# its n bytes; width and height (16 bits each); the number of
# colour map entries m (16 bits) and m entries of index, red, green, blue
# (a byte each); the length of the pixel data (32 bits), then pairs of
# count (a byte) and colour index, row after row.

import struct
import sys


def decode(data):
    """(description, width, height, {index: (r, g, b)}, bytes of indices)"""
    if data[0] != 1:
        raise ValueError("not a denizen image")
    (n,) = struct.unpack_from("<H", data, 1)
    desc = data[3:3 + n].decode("latin-1")
    o = 3 + n
    w, h, m = struct.unpack_from("<HHH", data, o)
    o += 6
    cmap = {}
    for _ in range(m):
        i, r, g, b = data[o:o + 4]
        cmap[i] = (r, g, b)
        o += 4
    (size,) = struct.unpack_from("<I", data, o)
    o += 4
    run = data[o:o + size]
    if len(run) != size or size % 2:
        raise ValueError("truncated pixel data")
    pix = bytearray()
    for k in range(0, size, 2):
        pix += bytes([run[k + 1]]) * run[k]
    if len(pix) != w * h:
        raise ValueError(f"{len(pix)} pixels for {w}x{h}")
    return desc, w, h, cmap, bytes(pix)


def rgb(cmap, i):
    return cmap.get(i, (i, i, i))


def compare(a, b):
    """Pixels of two decoded images that differ in colour: (count, bbox or
    None).  Sizes must match."""
    _, w, h, ca, pa = a
    _, w2, h2, cb, pb = b
    if (w, h) != (w2, h2):
        return w * h, (0, 0, w - 1, h - 1)
    n, x0, y0, x1, y1 = 0, w, h, -1, -1
    for k in range(w * h):
        if pa[k] != pb[k] and rgb(ca, pa[k]) != rgb(cb, pb[k]):
            n += 1
            x, y = k % w, k // w
            x0, y0, x1, y1 = min(x0, x), min(y0, y), max(x1, x), max(y1, y)
    return n, (x0, y0, x1, y1) if n else None


def diff_ppm(a, b, path):
    """b, dimmed, with the pixels that differ from a in magenta."""
    _, w, h, ca, pa = a
    _, _, _, cb, pb = b
    out = bytearray()
    for k in range(w * h):
        if pa[k] != pb[k] and rgb(ca, pa[k]) != rgb(cb, pb[k]):
            out += b"\xff\x00\xff"
        else:
            out += bytes(c // 3 for c in rgb(cb, pb[k]))
    with open(path, "wb") as f:
        f.write(b"P6\n%d %d\n255\n" % (w, h) + out)


def main():
    if not 2 <= len(sys.argv) <= 4:
        sys.exit(__doc__ or "usage: denizen-img.py A.img [B.img [DIFF.ppm]]")
    a = decode(open(sys.argv[1], "rb").read())
    if len(sys.argv) == 2:
        print(f"{a[0]!r}: {a[1]}x{a[2]}, colours {sorted(a[3].items())}")
        return 0
    b = decode(open(sys.argv[2], "rb").read())
    n, box = compare(a, b)
    print(f"{n} pixels differ" + (f", in ({box[0]},{box[1]})-({box[2]},{box[3]})" if box else ""))
    if len(sys.argv) == 4:
        diff_ppm(a, b, sys.argv[3])
    return 1 if n else 0


if __name__ == "__main__":
    sys.exit(main())
