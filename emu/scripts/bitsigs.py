#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The web888-pl model's `bitstreams` property for web888-ng-hw's .bit
# files: which signature each stands for, by the hash of what the FPGA
# manager is given (the .bit's data, 32-bit words byte-swapped). With it
# the model becomes the build the guest loads:
#
#   scripts/bitsigs.py websdr_hf.bit websdr_pfb.bit ...   -> SHA256=SIG,...
import hashlib
import os
import sys

SIGS = {"websdr_hf": 0x0E5D020C, "websdr_vhf": 0x0E5D020D,
        "websdr_pfb": 0x0E5D2010, "websdr_pfb_vhf": 0x0E5D2110}


def payload(b):
    """The `e` field of a .bit file."""
    p = 13
    while b[p:p + 1] != b"e":
        p += 3 + int.from_bytes(b[p + 1:p + 3], "big")
    return b[p + 5:p + 5 + int.from_bytes(b[p + 1:p + 5], "big")]


out = []
for f in sys.argv[1:]:
    name = os.path.splitext(os.path.basename(f))[0]
    if name not in SIGS:
        sys.exit(f"{f}: not one of {', '.join(SIGS)}")
    d = bytearray(payload(open(f, "rb").read()))
    d[0::4], d[1::4], d[2::4], d[3::4] = d[3::4], d[2::4], d[1::4], d[0::4]
    out.append(f"{hashlib.sha256(d).hexdigest()}=0x{SIGS[name]:08X}")
print(",".join(out))
