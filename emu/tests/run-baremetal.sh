#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Bare-metal tests of the web888-pl model: the standard build's registers,
# DMA and PPS, then the channelizer's outputs against a reference
# (pfb-check.py, needs numpy).
set -euo pipefail
EMU=$(cd "$(dirname "$0")/.." && pwd)
QEMU=${QEMU:-$EMU/build/qemu-system-arm}
make -s -C "$EMU/tests/baremetal"
log=$(mktemp)
trap 'kill $pid 2> /dev/null || true; rm -f "$log"' EXIT
"$QEMU" -M web888 -smp 1 -display none -serial stdio \
    -monitor none -kernel "$EMU/tests/baremetal/pltest.elf" \
    -global web888-pl.scene=10001000:-20 -global web888-pl.noise= \
    < /dev/null > "$log" 2>&1 &
pid=$!
check=0
"$EMU/tests/pfb-check.py" || check=1
for _ in $(seq 60); do      # (it doesn't end by itself)
    grep -q '^RESULT' "$log" && break
    sleep 0.5
done
echo "== the standard build"
tr -d '\r' < "$log"
grep -q '^RESULT: PASS' "$log" && [ $check = 0 ]
