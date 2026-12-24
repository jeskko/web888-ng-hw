#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The web888-pl model's `bitstreams` property for web888-ng-hw's .bit
# files: which signature each stands for, by the hash of what the FPGA
# manager is given (the .bit's data, 32-bit words byte-swapped). The
# signature is the .bit's UserID; builds before 2026-12-24 have none and go
# by their names (the channelizers with 32 tuner users). With it
# the model becomes the build the guest loads:
#
#   scripts/bitsigs.py websdr_hf.bit websdr_pfb.bit ...   -> SHA256=SIG,...
import hashlib
import os
import re
import sys

SIGS = {"websdr_hf": 0x0E5D020C, "websdr_vhf": 0x0E5D020D,
        "websdr_pfb": 0x0E5D2010, "websdr_pfb_vhf": 0x0E5D2110}


def user_id(b):
    """The `UserID=` of a .bit file's `a` field (the unset one: None)."""
    m = re.search(rb"UserID=(?:0X)?([0-9A-Fa-f]{8})\b", b[:512])
    u = int(m[1], 16) if m else 0xFFFFFFFF
    return u if u >> 16 == 0x0E5D else None


def payload(b):
    """The `e` field of a .bit file."""
    p = 13
    while b[p:p + 1] != b"e":
        p += 3 + int.from_bytes(b[p + 1:p + 3], "big")
    return b[p + 5:p + 5 + int.from_bytes(b[p + 1:p + 5], "big")]


out = []
for f in sys.argv[1:]:
    name = os.path.splitext(os.path.basename(f))[0]
    b = open(f, "rb").read()
    sig = user_id(b) or SIGS.get(name)
    if not sig:
        sys.exit(f"{f}: no signature in it, and not one of {', '.join(SIGS)}")
    d = bytearray(payload(b))
    d[0::4], d[1::4], d[2::4], d[3::4] = d[3::4], d[2::4], d[1::4], d[0::4]
    out.append(f"{hashlib.sha256(d).hexdigest()}=0x{sig:08X}")
print(",".join(out))
