#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Drive the emulator's serial console from scripts.
#   tests/vm.sh start [run.sh options]   boot in the background
#   tests/vm.sh send 'command'           type a line on the console
#   tests/vm.sh wait 'regex' [secs]      wait for output matching regex
#   tests/vm.sh run 'command' [secs]     run, print output, exit with its status
#   tests/vm.sh log                      console log so far
#   tests/vm.sh stop
# The SD image is used as a snapshot (changes are dropped) unless
# VM_SNAPSHOT=0: then the guest writes to it, as to a real card.
set -euo pipefail
EMU=$(cd "$(dirname "$0")/.." && pwd)
D=${VM_DIR:-$EMU/build/vm}
mkdir -p "$D"

clean() { tr -d '\r' < "$D/console.log" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g'; }

case "${1:-}" in
start)
    shift
    "$0" stop 2>/dev/null || true
    rm -f "$D/in" "$D/console.log"
    mkfifo "$D/in"
    # keep the fifo open for writing so qemu never sees EOF
    snap=--snapshot
    [ "${VM_SNAPSHOT:-1}" = 0 ] && snap=
    (exec 3<>"$D/in"; exec "$EMU/run.sh" $snap "$@" <&3 \
        >"$D/console.log" 2>&1) &
    echo $! > "$D/pid"
    ;;
send)
    printf '%s\r' "$2" > "$D/in"
    ;;
wait)
    t=${3:-120}
    for ((i = 0; i < t * 2; i++)); do
        clean | grep -E -- "$2" > /dev/null && exit 0
        sleep 0.5
    done
    echo "timeout waiting for: $2" >&2
    exit 1
    ;;
run)
    # Bracket the output with markers that only appear on a line of their
    # own once executed (ash redraws the prompt on long lines, so counting
    # prompts is unreliable). Exit status: the command's.
    m=vm$$_$RANDOM
    "$0" send "echo ${m}_B; $2; echo ${m}_E\$?"
    t=${3:-60}
    for ((i = 0; i < t * 2; i++)); do
        clean | grep -E "^${m}_E[0-9]+\$" > /dev/null && break
        sleep 0.5
    done
    clean | awk -v b="${m}_B" -v e="^${m}_E" \
        '$0 ~ e { sub(e, ""); rc = $0; exit } p { print } $0 == b { p = 1 }
         END { exit rc == "" ? 124 : rc }'
    ;;
log)
    clean
    ;;
stop)
    if [ -f "$D/pid" ]; then
        pkill -P "$(cat "$D/pid")" 2>/dev/null || true
        kill "$(cat "$D/pid")" 2>/dev/null || true
        rm -f "$D/pid"
    fi
    ;;
*)
    sed -n '3,10p' "$0"
    exit 1
    ;;
esac
