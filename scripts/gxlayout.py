#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# Flatten the register database (SunGX_Analysis generated/gx-registers.json)
# into "key,value" lines for the layout_ tests:
#
#   BLOCK.REG               byte offset (arrays: REG0, REG1, ...)
#   BLOCK.REG.FIELD         least significant bit
#   BLOCK.REG.FIELD.WIDTH   width in bits
#   BLOCK.REG.FIELD=NAME    enum value
#   MAP.NAME                card offset (MAP.NAME.BUS when it depends on the bus)
#
# usage: gxlayout.py gx-registers.json > gx_layout.csv

import json
import sys


def bits(spec):
    parts = str(spec).split(":")
    msb = int(parts[0])
    lsb = int(parts[-1])
    return msb, lsb


def main():
    d = json.load(open(sys.argv[1]))
    out = []
    for b in d["blocks"]:
        for r in b["registers"]:
            names = [r["name"]]
            offs = [r["offset"]]
            arr = r.get("array")
            if arr:
                names = [f'{r["name"]}{i}' for i in range(arr["count"])]
                offs = [r["offset"] + i * arr["stride"] for i in range(arr["count"])]
            for n, o in zip(names, offs):
                out.append((f'{b["name"]}.{n}', o))
            for f in r.get("fields", []) or []:
                if "name" not in f or "bits" not in f:
                    continue
                msb, lsb = bits(f["bits"])
                key = f'{b["name"]}.{r["name"]}.{f["name"]}'
                out.append((key, lsb))
                out.append((key + ".WIDTH", msb - lsb + 1))
                for v, e in (f.get("enum") or {}).items():
                    out.append((f"{key}={e}", int(v)))
    for m in d["memory_map"]:
        key = f'MAP.{m["name"]}' + (f'.{m["bus"]}' if m.get("bus") else "")
        out.append((key, m["offset"]))
    for k, v in out:
        print(f"{k},{v}")


if __name__ == "__main__":
    main()
