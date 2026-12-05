#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# An os release's emulator checks, side by side: the new card image
# (sd-image.sh) and the update to the new bundle from the previous
# release's published image (ota.sh).
#
#   tests/release.sh NEW_IMAGE.wic[.xz] NEW.raucb PREVIOUS_IMAGE.img[.xz] [WORKDIR]
#
# Each test has its own work directory, ports and boot ROM files (run.sh
# keeps them in VM_DIR), so they no longer share anything; the two QEMUs
# take about 4 host cores. The logs: WORKDIR/sd-image.log and ota.log;
# lines are printed as they come, prefixed with the test's name.
set -uo pipefail
EMU=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 3 ] || { sed -n '4,13p' "$0" >&2; exit 2; }
NEW=$1 BUNDLE=$2 PREV=$3
W=${4:-$EMU/build/release-test}
mkdir -p "$W"
start=$SECONDS

run() { # run NAME COMMAND...
	local name=$1
	shift
	"$@" 2>&1 | tee "$W/$name.log" | sed -u "/^$/d; s/^/$name: /"
	echo "exit ${PIPESTATUS[0]}" >> "$W/$name.log"
}
run sd-image "$EMU/tests/sd-image.sh" "$NEW" "$W/sd-image" &
run ota "$EMU/tests/ota.sh" "$PREV" "$BUNDLE" "$W/ota" &
wait

echo
rc=0
for t in sd-image ota; do
	okn=$(grep -c '^ok:' "$W/$t.log")
	failn=$(grep -c '^FAIL:' "$W/$t.log")
	echo "$t: $okn ok, $failn failed, $(tail -n 1 "$W/$t.log")"
	grep -q '^exit 0$' "$W/$t.log" || rc=1
done
echo "$(((SECONDS - start) / 60)) min $(((SECONDS - start) % 60)) s"
exit $rc
