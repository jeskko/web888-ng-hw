#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""The channelizer's coefficient ROMs packed for pfb_fir.v: from
rtl/gen/pfb_coef_t.mem (word k = {h[2k + 1], h[2k]}, 20 bits each) to
rtl/gen/pfb_cpk_t.mem, a word per four coefficients, exactly:

  h[4m + f] = c + f d + r_f    f = 0..3, r_0 = 0
  word m = {r_3[1:0], r_2[1:0], r_1[1:0], d[8:0], c[19:0]}   (35 bits)

The prototype is smooth enough (d of at most 175 LSB) for the r_f to fit
-2..1. Fails if a group does not fit.

  pack_coef.py [--check]     write the files, or compare them
"""
import os
import sys

GEN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "rtl", "gen")


def signed(v, bits):
    return v - (1 << bits) if v >> (bits - 1) else v


def pack(h):
    c = h[0]
    guess = round((h[3] - c) / 3)
    for d in (guess, guess - 1, guess + 1):
        r = [h[f] - c - f * d for f in (1, 2, 3)]
        if all(-2 <= x <= 1 for x in r) and -256 <= d <= 255:
            w = c & 0xFFFFF | (d & 0x1FF) << 20
            for f in (1, 2, 3):
                w |= (r[f - 1] & 3) << (27 + 2 * f)
            return w
    raise SystemExit(f"pack_coef.py: {h} doesn't fit")


def main():
    bad = 0
    for t in range(6):
        words = [int(x, 16) for x in open(os.path.join(GEN, f"pfb_coef_{t}.mem"))]
        h = []
        for w in words:
            h += [signed(w & 0xFFFFF, 20), signed(w >> 20, 20)]
        text = "".join(f"{pack(h[i:i + 4]):09x}\n" for i in range(0, len(h), 4))
        path = os.path.join(GEN, f"pfb_cpk_{t}.mem")
        if "--check" in sys.argv[1:]:
            if open(path).read() != text:
                print(f"{path} is not what pfb_coef_{t}.mem packs to")
                bad = 1
        else:
            open(path, "w").write(text)
    return bad


if __name__ == "__main__":
    sys.exit(main())
