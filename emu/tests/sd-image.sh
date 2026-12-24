#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# web888-ng-os's SD card image in the emulator, booted as the board boots
# it (--bootrom: BOOT.BIN = U-Boot SPL from the FAT, U-Boot, a root slot):
#
#   tests/sd-image.sh IMAGE.wic[.xz] [WORKDIR]
#
# On a writable copy of the image (the guest writes to it as to a card):
#   1. first boot with a web888.txt (hostname, admin password, SSH key):
#      the ADC clock set up by U-Boot, slot A, web888-setup and web888d
#      running, the slot marked good, the tunnel clients there but none
#      running (web888.txt sets none up); after power-off the password
#      line reads "(set)" and web888-setup.log is on the FAT
#      the receiver and the clocks, on the FPGA build web888d loads (the
#      model becomes the slot's bitstream, run.sh --bits): a Kiwi client's
#      audio tone and waterfall carriers; chrony takes the GPS and its PPS
#      (run.sh --gps); web888d trims the ADC clock, 3 ppm off, to it; a
#      keyed carrier falls at the UTC second by the IQ's GPS timestamps
#      (needs python3 numpy and websocket-client)
#   2. static network from web888.txt; the log is rewritten only because
#      it changed
#   3. slot A without a kernel: U-Boot uses up its tries, slot B boots
#      (from os v0.17.0: web888.txt with two SSH keys, a line that is no
#      key and no admin password, none in /config either: both keys log
#      in, the unit makes up a password that logs in;
#      from os v0.14.0: chronyd running, no timesyncd, its socket; after
#      v0.14.0: the Clock tab's NTP for the LAN opens and closes UDP 123;
#      from os v0.20.0: no BusyBox syslogd, [syslog] system starts
#      systemd-netlogd and the journal reaches a receiver on the host,
#      without web888d's lines, and stops it again)
#   SSH host keys (images with ssh_host_key): a new card serves the
#   default type only, ECDSA P-384 from os v0.20.0, ed25519 before (1.);
#   ssh_host_key = rsa serves a new 3072-bit RSA key alone (2.); an
#   unknown type falls back to the default, the default key and the RSA
#   key the unit has, neither made anew, and a client that knows only the RSA key
#   logs in with strict checking (3.)
#   4. safe mode (images from web888-ng-os v0.9.3): asked for in
#      web888.txt, then by the boot loader with no tries left in either
#      slot (web888d without the radio, the SDR driver not loaded, the
#      fixed address 169.254.88.8), and out of it with web888-safe leave
#
# Each root slot gets the emulator's DT changes (scripts/emu-dtb.sh). The
# checks log in over SSH with a key made here. Ports: SSH 22322, web 28173.
# web888.txt without a bitstream line: the channelizer (the default since
# web888-ng-os v0.7.0), web888d loads websdr_pfb.bit; CHANNELIZER=1 sets
# the line too; STANDARD=1 sets bitstream = standard. From os v0.10.0
# only a line in web888.txt goes on web888d's command line (else web888d's
# configuration, default auto: the channelizer).
#
# The boot loader update (os v0.10.0, web888-bootloader): the FAT's
# u-boot.img gets trailing bytes before the first boot (U-Boot's SPL reads
# only the image's length), so it differs from the slot's; once slot A is
# good, web888-bootloader writes the slot's copy, keeps u-boot.img.old,
# and the next boot (2.) starts with it.
set -euo pipefail
EMU=$(cd "$(dirname "$0")/.." && pwd)
[ $# -ge 1 ] || { sed -n '4,34p' "$0" >&2; exit 2; }
IMAGE=$1
W=${2:-$EMU/build/sd-image-test}
SSH_PORT=22322 WEB_PORT=28173
MAC=02:00:5e:88:80:01
export VM_DIR=$W/vm VM_SNAPSHOT=0
VM=$EMU/tests/vm.sh
export MTOOLS_SKIP_CHECK=1

mkdir -p "$W"
fails=0
ok() { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; fails=$((fails + 1)); }
check() { # check DESCRIPTION COMMAND...
	local d=$1
	shift
	if "$@" > /dev/null 2>&1; then ok "$d"; else bad "$d"; fi
}

IMG=$W/sd.img
case $IMAGE in
*.xz) xz -T0 -dc "$IMAGE" > "$IMG" ;;
*) cp --sparse=always "$IMAGE" "$IMG" ;;
esac
truncate -s 2G "$IMG"

# partition N's start (bytes) and size (sectors)
part() {
	sfdisk -d "$IMG" | sed -n "s|^$IMG$1 : start= *\([0-9]*\), size= *\([0-9]*\).*|\1 \2|p"
}
read -r p1 _ < <(part 1)
FAT="$IMG@@$((p1 * 512))"

# debugfs on a root slot: extract, run, put back
slot_debugfs() { # slot_debugfs PARTNO < commands
	local start size
	read -r start size < <(part "$1")
	dd if="$IMG" of="$W/slot.ext4" bs=512 skip="$start" count="$size" status=none
	debugfs -w "$W/slot.ext4" > /dev/null 2>&1
	dd if="$W/slot.ext4" of="$IMG" bs=512 seek="$start" conv=notrunc status=none
	rm -f "$W/slot.ext4"
}

BITS="websdr_hf websdr_pfb"
for p in 2 3; do
	read -r start size < <(part $p)
	dd if="$IMG" of="$W/slot.ext4" bs=512 skip="$start" count="$size" status=none
	debugfs -R "dump /boot/zynq-web888.dtb $W/board.dtb" "$W/slot.ext4" > /dev/null 2>&1
	for b in $BITS; do # (both slots hold the same system)
		debugfs -R "dump /usr/share/web888/$b.bit $W/$b.bit" "$W/slot.ext4" > /dev/null 2>&1
	done
	rm -f "$W/slot.ext4"
	[ -s "$W/board.dtb" ] || { echo "no /boot/zynq-web888.dtb in partition $p" >&2; exit 1; }
	"$EMU/scripts/emu-dtb.sh" "$W/board.dtb" "$W/emu.dtb"
	slot_debugfs $p <<EOF
rm /boot/zynq-web888.dtb
write $W/emu.dtb /boot/zynq-web888.dtb
EOF
done

rm -f "$W/key" "$W/key.pub"
ssh-keygen -q -t ed25519 -N '' -C sd-image-test -f "$W/key"
SSH=(ssh -q -p $SSH_PORT -i "$W/key" -o StrictHostKeyChecking=no
	-o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 root@127.0.0.1)
on() { "${SSH[@]}" "$@"; }

boot() { # boot WAIT_REGEX SECS
	"$VM" start --bootrom --boot-mode sd --sd "$IMG" --mac $MAC --log \
		--ssh-port $SSH_PORT --web-port $WEB_PORT --hpsdr-port 21124 \
		--bits "$(printf "$W/%s.bit," $BITS | sed 's/,$//')" \
		--gps --adc-ppb 3000 \
		--scene 14074000:-40:1000:0.5,7001000:-40,77500:-50:pps
	"$VM" wait "$1" "$2"
}
wait_ssh() {
	for _ in $(seq 300); do
		on true 2> /dev/null && return 0
		sleep 1
	done
	return 1
}
power_off() {
	on poweroff 2> /dev/null || true
	"$VM" wait '(reboot: (Power down|System halted)|System halted)' 120 || true
	"$VM" stop
}
# the power cut where a clean shutdown isn't what's tested: what the
# guest wrote is on the card (sync), and a power-off's ~35 s are saved
cut_power() {
	on sync 2> /dev/null || true
	"$VM" stop
}
# web888-boot-ok done (it marks the slot good a minute after web888d
# starts): instead of a fixed wait
boot_ok_done() {
	on 'for i in $(seq 150); do [ "$(systemctl show -p ExecMainExitTimestampMonotonic --value web888-boot-ok)" != 0 ] && exit 0; sleep 1; done; exit 1'
}
txt() { # web888.txt from lines
	printf '%s\r\n' "$@" | mcopy -o -i "$FAT" - ::web888.txt
}
fat() { mcopy -i "$FAT" "::$1" - 2> /dev/null | tr -d '\r'; }
# (-T 30: each connection starts a dropbear, slow in the emulator)
keyscan() { ssh-keyscan -T 30 -p $SSH_PORT "$@" 127.0.0.1 2> /dev/null | grep -v '^#'; }
# the host key types served, sorted; a type's fingerprint and bits
# (an empty scan is tried again: right after boot dropbear can drop the
# first connection; v0.18.1's run saw it once)
hostkeys() { local k i; for i in 1 2 3; do k=$(keyscan | awk '{print $2}' | sort | tr '\n' ' '); [ -n "$k" ] && break; sleep 5; done; echo "$k"; }
hkfp() { keyscan -t "$1" | ssh-keygen -lf - 2> /dev/null | awk '{print $2}'; }
hkbits() { keyscan -t "$1" | ssh-keygen -lf - 2> /dev/null | awk '{print $1}'; }

echo "== 1. first boot"
# the boot loader update's: u-boot.img changed, still booting
mcopy -i "$FAT" ::u-boot.img "$W/u-boot.img"
head -c 64 /dev/zero >> "$W/u-boot.img"
mcopy -o -i "$FAT" "$W/u-boot.img" ::u-boot.img
bitline=
[ "${CHANNELIZER:-0}" = 1 ] && bitline="bitstream = channelizer"
[ "${STANDARD:-0}" = 1 ] && bitline="bitstream = standard"
txt "hostname = emu888" "admin_password = test-password-1" \
	"ssh_key = $(cat "$W/key.pub")" ${bitline:+"$bitline"}
boot 'login:' 900 || bad "no login prompt"
log=$("$VM" log)
check "U-Boot set the ADC clock" grep -q 'web888: ADC clock 122.88 MHz' <<< "$log"
# the Si5351's registers as the last writes left them (--log), against
# 122.88 MHz from 24.576 MHz: PLLA 30, MultiSynth0 6, CLK0 on, 8 mA
si=$(awk '/si5351: reg/ { r[$3 + 0] = $5 } END {
	n = split("3:0xfe 16:0x4f 26:0xa0 27:0x00 28:0x00 29:0x0d 30:0x00 31:0xf0 32:0x00 33:0x00 42:0x00 43:0x01 44:0x00 45:0x01 46:0x00 47:0x00 48:0x00 49:0x00 183:0xc0", w, " ")
	for (i = 1; i <= n; i++) { split(w[i], kv, ":"); if (r[kv[1]] != kv[2]) print "reg " kv[1] " = " r[kv[1]] ", want " kv[2] }
}' <<< "$log")
check "Si5351 registers for 122.88 MHz${si:+ ($si)}" test -z "$si"
check "Si5351 written at all" grep -q 'si5351: reg' <<< "$log"
check "slot A chosen" grep -q 'web888: slot A' <<< "$log"
wait_ssh || bad "no SSH with the key from web888.txt"
check "root slot A" on 'grep -q rauc.slot=A /proc/cmdline'
check "eth0 (not renamed)" on 'test -e /sys/class/net/eth0'
check "web888-setup ran" on 'systemctl is-active web888-setup'
check "hostname from web888.txt" on 'test "$(hostname)" = emu888'
if on 'grep -q ssh_host_key /usr/sbin/web888-setup'; then
	hostkey=1
	# the default type: ECDSA P-384 from os v0.20.0, ed25519 before
	if on 'grep -q "^HOSTKEY_DEFAULT=ecdsa" /usr/sbin/web888-setup'; then
		hkdef=ecdsa hkalg=ecdsa-sha2-nistp384
	else
		hkdef=ed25519 hkalg=ssh-ed25519
	fi
	check "host key: $hkdef only on a new card" test "$(hostkeys)" = "$hkalg "
	[ $hkdef = ecdsa ] && check "host key: ECDSA on P-384" test "$(hkbits ecdsa)" = 384
	hk1=$(hkfp $hkdef)
	hk_rsa="ssh_host_key = rsa" hk_bad="ssh_host_key = dsa"
else
	hostkey=0 hk_rsa="" hk_bad=""
fi
check "web888d running" on 'systemctl is-active web888d'
# web888d's log names the file it loaded
on 'for i in $(seq 30); do journalctl -b -u web888d | grep -q "bitstream: /" && break; sleep 2; done'
if [ "${STANDARD:-0}" != 1 ]; then
	check "web888d loads the channelizer" on 'journalctl -b -u web888d | grep -q "bitstream: /usr/share/web888/websdr_pfb.bit"'
else
	check "web888d loads the standard bitstream" on 'journalctl -b -u web888d | grep -q "bitstream: /usr/share/web888/websdr_hf.bit"'
fi
if [ -z "$bitline" ] && on 'test -x /usr/sbin/web888-bootloader'; then
	# os v0.10.0: no bitstream line, nothing on the command line
	check "no bitstream on web888d's command line" on '! tr "\0" " " < /proc/$(pidof web888d)/cmdline | grep -q -- --bitstream'
fi
# time sync: chrony instead of systemd-timesyncd (os v0.14.0; the
# emulator has no NTP server to reach, so only the daemon and its socket)
if on 'test -e /usr/lib/systemd/system/chronyd.service' > /dev/null 2>&1; then
	check "chronyd running" on 'systemctl is-active chronyd'
	check "no systemd-timesyncd" on '! test -e /usr/lib/systemd/systemd-timesyncd'
	check "chrony's socket for web888d's time sources" on 'test -S /run/chrony.web888.sock'
	check "chrony's drift directory on /config" on 'test -d /config/chrony'
	# NTP for the LAN (web888d's [timesync] serve_lan, the Clock tab's
	# switch; os after v0.14.0): chrony serves no one until the admin turns
	# it on, then answers on UDP 123, rate-limited, and stops when it's off
	# (the local address column only: chronyd's own client sockets have
	# remote port 123 while it polls a server)
	if on 'grep -q "^ratelimit" /etc/chrony.conf' > /dev/null 2>&1; then
		jar="$W/cookies.txt"
		api() { curl -sk --max-time 20 -b "$jar" -c "$jar" -H 'Content-Type: application/json' "$@"; }
		api -o /dev/null -d '{"password":"test-password-1","admin":true}' "https://127.0.0.1:$WEB_PORT/api/login"
		check "chrony serves no one by default" on '! grep -qE "^ *[0-9]+: [0-9A-F]+:007B " /proc/net/udp /proc/net/udp6'
		check "NTP for the LAN: on" api -f -o /dev/null -d '{"enabled":true}' "https://127.0.0.1:$WEB_PORT/api/admin/clock/serve"
		check "chrony answers on UDP 123" on 'for i in 1 2 3 4 5 6 7 8 9 10; do grep -qE "^ *[0-9]+: [0-9A-F]+:007B " /proc/net/udp /proc/net/udp6 && exit 0; sleep 1; done; exit 1'
		check "the Clock tab shows it applied" grep -q '"applied":true' < <(api "https://127.0.0.1:$WEB_PORT/api/admin/clock")
		# an NTP request from the guest's own LAN address (chronyd -Q asks
		# and sets nothing); answered, not dropped. chrony has to be
		# synchronised itself, ~90 s after the boot here: a client takes
		# no time from it before, and gives up after 8 s. The time limit is
		# generous and it gets a second try: with another test's VM
		# beside it the emulator is slower still
		check "chrony synchronised (needs the Internet)" on 'chronyc waitsync 36 0 0 5'
		on 'a=$(ip -4 -o addr show eth0 | sed -n "s/.* inet \([0-9.]*\).*/\1/p" | sed -n 1p); for i in 1 2; do echo "asking $a, up $(cut -d. -f1 /proc/uptime) s"; chronyd -Q -f /dev/null -t 45 "pidfile /tmp/q.pid" "server $a iburst maxsamples 3" 2>&1 | tee /tmp/q.log; grep -q "System clock wrong by" /tmp/q.log && break; chronyc -n tracking; chronyc -n serverstats; chronyc -n clients; done' > "$W/ntp.log" 2>&1 || true
		check "chrony answers an NTP request from the LAN" grep -q "System clock wrong by" "$W/ntp.log"
		grep -q "System clock wrong by" "$W/ntp.log" || sed 's/^/      /' "$W/ntp.log"
		check "NTP for the LAN: off" api -f -o /dev/null -d '{"enabled":false}' "https://127.0.0.1:$WEB_PORT/api/admin/clock/serve"
		check "chrony serves no one again" on 'for i in 1 2 3 4 5 6 7 8 9 10; do grep -qE "^ *[0-9]+: [0-9A-F]+:007B " /proc/net/udp /proc/net/udp6 || exit 0; sleep 1; done; exit 1'
	fi
fi
# the system log to a syslog server (web888d's [syslog] system, by
# systemd-netlogd; os v0.20.0): no BusyBox syslogd, netlogd idle until
# it's set; then the journal, boot messages included, reaches a UDP
# receiver on the host (the guest's 10.0.2.2) without web888d's own
# lines; off again: netlogd stopped, its settings gone
if on 'test -e /usr/lib/systemd/system/systemd-netlogd.service' > /dev/null 2>&1; then
	check "no BusyBox syslogd or klogd" on '! pidof syslogd klogd'
	check "netlogd idle without the setting" on '! systemctl -q is-active systemd-netlogd'
	jar="$W/cookies.txt"
	api() { curl -sk --max-time 20 -b "$jar" -c "$jar" -H 'Content-Type: application/json' "$@"; }
	api -o /dev/null -d '{"password":"test-password-1","admin":true}' "https://127.0.0.1:$WEB_PORT/api/login"
	rx="$W/syslog-rx.txt"
	: > "$rx"
	rm -f "$W/syslog-port"
	python3 -I -c '
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", 0))
open(sys.argv[2], "w").write(str(s.getsockname()[1]))
s.settimeout(300)
with open(sys.argv[1], "ab") as f:
    try:
        while True:
            f.write(s.recvfrom(65535)[0] + b"\n")
            f.flush()
    except socket.timeout:
        pass
' "$rx" "$W/syslog-port" &
	rxpid=$!
	for _ in $(seq 50); do [ -s "$W/syslog-port" ] && break; sleep 0.1; done
	port=$(cat "$W/syslog-port")
	cfg=$(api "https://127.0.0.1:$WEB_PORT/api/admin/config")
	# [syslog] as in the saved settings ("file" of the GET), with these
	# changes
	set_syslog() {
		python3 -I -c 'import json, sys; c = json.load(sys.stdin)["file"]; c.setdefault("syslog", {}).update(json.loads(sys.argv[1])); print(json.dumps(c))' "$1" <<< "$cfg" |
			api -f -o /dev/null -X PUT --data-binary @- "https://127.0.0.1:$WEB_PORT/api/admin/config"
	}
	check "system log: on" set_syslog "{\"server\": \"10.0.2.2:$port\", \"transport\": \"udp\", \"system\": true, \"events\": []}"
	check "netlogd running" on 'for i in $(seq 30); do systemctl -q is-active systemd-netlogd && exit 0; sleep 1; done; exit 1'
	check "netlogd's settings from web888d" on "grep -qx 'Address=10.0.2.2:$port' /run/systemd/netlogd.conf.d/web888d.conf"
	on 'logger -t emutest netlogd-probe'
	check "the journal reaches the server" bash -c "for i in \$(seq 60); do grep -q netlogd-probe '$rx' && exit 0; sleep 1; done; exit 1"
	check "boot messages too (the kernel's)" grep -q ' kernel ' "$rx"
	# by app-name (RFC 5424's fourth field): systemd's lines may name
	# web888d in their text
	check "web888d's own lines stay out" bash -c "! awk '\$4 == \"web888d\"' '$rx' | grep -q ."
	check "system log: off" set_syslog '{"system": false}'
	check "netlogd stopped" on 'for i in $(seq 30); do systemctl -q is-active systemd-netlogd || exit 0; sleep 1; done; exit 1'
	check "its settings gone" on '! test -e /run/systemd/netlogd.conf.d/web888d.conf'
	kill $rxpid 2> /dev/null || true
	wait $rxpid 2> /dev/null || true
fi
# the receiver and the clocks
# (0x0e5d2010 before 2026-12-24: 32 tuner users)
sig='0x0e5d[24]010'
[ "${STANDARD:-0}" = 1 ] && sig=0x0e5d020c
check "the FPGA is the build web888d loaded ($sig)" grep -q "web888-pl: bitstream .*: signature $sig" <<< "$("$VM" log)"
check "GPS: chrony takes it" on 'for i in $(seq 120); do chronyc -n sources | grep -q "^#[-*+] GPS" && exit 0; sleep 1; done; exit 1'
check "GPS: web888d trims the ADC clock (3 ppm)" on 'for i in $(seq 120); do journalctl -b -u web888d | grep -Eq "ADC clock trimmed \+(29|30)[0-9][0-9]\." && exit 0; sleep 1; done; exit 1'
# v0.23.1 and before went on tuning by the rate before the trim
if on 'v=$(web888d --version | cut -d" " -f2); [ "$(printf "%s\n" 0.23.2 "$v" | sort -V | sed -n 1p)" = 0.23.2 ]'; then
	ppm() { curl -sk --max-time 20 "https://127.0.0.1:$WEB_PORT/api/status" | sed -n 's/.*"clock_ppm":\([-0-9.]*\).*/\1/p'; }
	check "GPS: the channels follow the trim" bash -c "$(declare -f ppm); WEB_PORT=$WEB_PORT; for i in \$(seq 30); do ppm | awk '{ exit !(\$1 < 0.1 && \$1 > -0.1) }' && [ -n \"\$(ppm)\" ] && exit 0; sleep 1; done; exit 1"
fi
if python3 -c 'import numpy, websocket' 2> /dev/null; then
	kiwi() { python3 "$EMU/tests/kiwi-check.py" --port $WEB_PORT "$@"; }
	kiwi --freq 14074 --tone 1000 --secs 5 --expect-wf 7001,14074 > "$W/kiwi.log" 2>&1 && r=0 || r=1
	check "receiver: audio tone and waterfall carriers" test $r = 0
	kiwi --pps 77.5 --secs 8 > "$W/kiwi-pps.log" 2>&1 && r=0 || r=1
	check "receiver: GPS timestamps on the UTC second ($(sed -n 's/^pps: //p' "$W/kiwi-pps.log"))" test $r = 0
else
	echo "skip: receiver checks (python3 numpy, websocket-client)"
fi
check "admin hash in /config" on 'grep -q admin_hash /config/web888d.toml'
check "tunnel clients installed" on 'test -x /usr/bin/frpc -a -x /usr/bin/cloudflared -a -x /usr/bin/rathole -a -x /usr/bin/chisel'
check "no tunnel without its settings" on '! systemctl is-active frpc cloudflared rathole chisel && ! ls /run/web888 | grep -Eq "frpc|cloudflared|rathole|chisel"'
check "/boot read-only again" on 'grep -q " /boot vfat ro," /proc/mounts'
check "web UI answers" curl -sk --max-time 20 "https://127.0.0.1:$WEB_PORT/"
boot_ok_done || bad "web888-boot-ok didn't finish"
on 'systemctl status web888-boot-ok --no-pager' > "$W/boot-ok.txt" 2>&1 || true
check "slot A marked good (tries 3)" on 'test "$(fw_printenv -n BOOT_A_LEFT)" = 3'
if on 'test -x /usr/sbin/web888-bootloader'; then
	bootloader=1
	check "boot loader: an update" on 'web888-bootloader | grep -q "^state=update$"'
	check "boot loader: nothing blocks it" on '! web888-bootloader | grep -q "^blocked="'
	check "boot loader: written" on 'web888-bootloader install'
	check "boot loader: now current" on 'web888-bootloader | grep -q "^state=current$"'
	check "/boot read-only again" on 'grep -q " /boot vfat ro," /proc/mounts'
else
	bootloader=0
fi
power_off
if [ $bootloader = 1 ]; then
	mcopy -i "$FAT" ::u-boot.img.old "$W/u-boot.img.old" 2> /dev/null || true
	check "boot loader: the old u-boot.img kept" cmp -s "$W/u-boot.img" "$W/u-boot.img.old"
	check "boot loader: boot.bin unchanged, no boot.bin.old" test -z "$(fat boot.bin.old)"
fi
check "password line reads (set)" grep -q '^admin_password = (set)$' < <(fat web888.txt)
check "no made-up password file" test -z "$(fat web888-password.txt)"
fat web888-setup.log > "$W/setup1.log"
check "web888-setup.log on the FAT" grep -q 'no problems' "$W/setup1.log"
[ $hostkey = 1 ] && check "log: $hkdef host key made" grep -q "SSH host keys: $hkdef (made now)" "$W/setup1.log"
cat "$W/setup1.log"

echo "== 2. static network"
txt "hostname = emu888" "admin_password = (set)" "network = static" \
	"address = 10.0.2.15/24" "gateway = 10.0.2.2" "dns = 10.0.2.3" \
	"ssh_key = $(cat "$W/key.pub")" ${hk_rsa:+"$hk_rsa"}
boot 'login:' 900 || bad "no login prompt"
[ $bootloader = 1 ] && check "boot loader: the written one boots" grep -q 'web888: slot A' <<< "$("$VM" log)"
wait_ssh || bad "no SSH on the static address"
check "static address" on 'grep -q "^Address=10.0.2.15/24" /run/systemd/network/10-web888.network'
check "no DHCP" on '! grep -q "^DHCP" /run/systemd/network/10-web888.network'
check "admin password unchanged" on 'journalctl -b -u web888-setup | grep -q "admin password: as before"'
if [ $hostkey = 1 ]; then
	check "host key: ssh_host_key = rsa, RSA alone" test "$(hostkeys)" = "ssh-rsa "
	check "host key: RSA 3072 bits" test "$(hkbits rsa)" = 3072
	check "host key: $hkdef kept, unused" on "test -s /config/ssh/dropbear_${hkdef}_host_key"
	rsa1=$(hkfp rsa)
	keyscan -t rsa > "$W/known_rsa"
fi
# from os v0.17.0 (web888-ng-os PRs #6, #7): several ssh_key lines, and a
# made-up admin password that works with the image's BusyBox (od had no
# -A, -t, -N: the password came out empty). For 3.: no admin password.
if on 'grep -q random_hex /usr/sbin/web888-setup'; then
	newsetup=1
	on 'systemctl stop web888d; sed -i "/^[[:space:]]*admin_hash[[:space:]]*=/d" /config/web888d.toml; sync'
else
	newsetup=0
fi
cut_power
fat web888-setup.log > "$W/setup2.log"
check "log says static" grep -q 'network: static 10.0.2.15/24' "$W/setup2.log"

echo "== 3. slot A broken: slot B"
slot_debugfs 2 <<EOF
rm /boot/uImage
rm /boot/zImage
EOF
if [ $newsetup = 1 ]; then
	# two keys, a line that is no key, an empty one; no admin password
	rm -f "$W/key2" "$W/key2.pub"
	ssh-keygen -q -t ed25519 -N '' -C sd-image-test-2 -f "$W/key2"
	txt "hostname = emu888" "ssh_key = $(cat "$W/key.pub")" "ssh_key = not-a-key" \
		"ssh_key = $(cat "$W/key2.pub")" "ssh_key =" ${hk_bad:+"$hk_bad"}
fi
boot '(login:|no slot has tries left)' 1500 || bad "no login prompt"
log=$("$VM" log)
check "slot A failed until out of tries" grep -q 'web888: slot A did not boot' <<< "$log"
check "slot B chosen" grep -q 'web888: slot B' <<< "$log"
wait_ssh || bad "no SSH on slot B"
check "root slot B" on 'grep -q rauc.slot=B /proc/cmdline'
if [ $newsetup = 1 ]; then
	SSH2=("${SSH[@]}")
	SSH2[5]=$W/key2
	check "SSH with the second key" "${SSH2[@]}" true
	check "two keys in authorized_keys" on 'test "$(grep -c . /run/web888/ssh/authorized_keys)" = 2'
	if [ $hostkey = 1 ]; then
		check "host keys: the default, $hkdef and the RSA key" test "$(hostkeys)" = "$hkalg ssh-rsa "
		check "host key: $hkdef the same as at first" test "$(hkfp $hkdef)" = "$hk1"
		check "host key: RSA the same as before" test "$(hkfp rsa)" = "$rsa1"
		check "a client that knows only the RSA key: no warning" ssh -q -p $SSH_PORT -i "$W/key" \
			-o StrictHostKeyChecking=yes -o UserKnownHostsFile="$W/known_rsa" -o ConnectTimeout=5 root@127.0.0.1 true
	fi
	check "admin hash made" on 'grep -q admin_hash /config/web888d.toml'
	pw=$(on 'tr -d "\r" < /boot/web888-password.txt | sed -n "s/^    \([0-9a-f]*\)$/\1/p"')
	check "made-up password: 16 hex digits" grep -Eqx '[0-9a-f]{16}' <<< "$pw"
	check "made-up password logs in" curl -skf --max-time 20 -o /dev/null -H 'Content-Type: application/json' \
		-d "{\"password\":\"$pw\",\"admin\":true}" "https://127.0.0.1:$WEB_PORT/api/login"
fi
# safe mode came with web888-ng-os v0.9.3
if on 'test -x /usr/sbin/web888-safe'; then safe_mode=1; else safe_mode=0; fi
cut_power
if [ $newsetup = 1 ]; then
	fat web888-setup.log > "$W/setup3.log"
	check "log: two keys" grep -q 'SSH: on for root with 2 keys from web888.txt' "$W/setup3.log"
	check "log: the line that is no key" grep -q 'PROBLEM: ssh_key (2.): not a public key line' "$W/setup3.log"
	check "log: password made by the unit" grep -q 'admin password: made by the unit' "$W/setup3.log"
	if [ $hostkey = 1 ]; then
		check "log: the unknown host key type" grep -q 'PROBLEM: ssh_host_key: "dsa" is not' "$W/setup3.log"
		check "log: host keys served" grep -q "SSH host keys: $hkdef, rsa" "$W/setup3.log"
	fi
fi

if [ $safe_mode = 1 ]; then
	echo "== 4. safe mode"
	# asked for in web888.txt
	txt "hostname = emu888" "admin_password = (set)" "ssh_key = $(cat "$W/key.pub")" "safe = yes"
	boot 'login:' 1500 || bad "no login prompt"
	wait_ssh || bad "no SSH in safe mode"
	check "safe mode from web888.txt" on 'grep -q "safe = yes in web888.txt" /run/web888/safe'
	on 'for i in $(seq 30); do systemctl is-active -q web888d-safe && break; sleep 2; done'
	check "web888d runs without the radio" on 'systemctl is-active -q web888d-safe && ! systemctl is-active -q web888d'
	check "web888d says so" on 'wget -qO- http://127.0.0.1:8073/api/safe | grep -q "\"safe\":true"'
	check "the fixed address" on 'ip -4 addr show dev eth0 | grep -q "inet 169.254.88.8/16"'
	check "slot not marked good" on '! journalctl -b -u web888-boot-ok | grep -q "slot . good"'
	# (the os release after v0.21.3)
	if on 'grep -q "keeps its tries" /usr/sbin/web888-boot-ok'; then
		check "the try this boot took is given back" on 'for i in $(seq 30); do journalctl -b -u web888-boot-ok | grep -q "slot B keeps its tries" && exit 0; sleep 2; done; exit 1'
	fi
	check "web888-safe refuses while web888.txt asks" on '! web888-safe leave --no-reboot'
	# the boot loader's: no slot with tries left (A has none since 3.)
	on 'fw_setenv BOOT_B_LEFT 0'
	cut_power
	fat web888-setup.log > "$W/setup4.log"
	check "log says safe mode" grep -q 'SAFE MODE: safe = yes' "$W/setup4.log"
	txt "hostname = emu888" "admin_password = (set)" "ssh_key = $(cat "$W/key.pub")"
	boot 'login:' 1500 || bad "no login prompt"
	log=$("$VM" log)
	check "boot loader: safe mode" grep -q 'web888: no slot has tries left: safe mode' <<< "$log"
	wait_ssh || bad "no SSH in the boot loader's safe mode"
	check "safe mode on the command line" on 'grep -q "web888.safe=1" /proc/cmdline'
	check "the slot that boots (B; A has no kernel)" on 'grep -q rauc.slot=B /proc/cmdline'
	check "the reason" on 'grep -q "no root slot has tries left" /run/web888/safe'
	check "SDR driver not loaded" on '! grep -q "^web888_sdr " /proc/modules'
	on 'for i in $(seq 30); do systemctl is-active -q web888d-safe && break; sleep 2; done'
	check "web888d runs without the radio" on 'systemctl is-active -q web888d-safe'
	check "the fixed address" on 'ip -4 addr show dev eth0 | grep -q "inet 169.254.88.8/16"'
	check "tries stay at 0" on 'test "$(fw_printenv -n BOOT_A_LEFT)$(fw_printenv -n BOOT_B_LEFT)" = 00'
	# leaving: the tries come back, the normal system boots (A fails
	# three times first: it still has no kernel)
	mark=$("$VM" log | wc -l)
	on 'web888-safe leave' || true
	for ((i = 0; i < 3000; i++)); do
		"$VM" log | tail -n +$((mark + 1)) | grep -Eq 'login:' && break
		sleep 0.5
	done
	wait_ssh || bad "no SSH after leaving safe mode"
	check "out of safe mode" on '! test -e /run/web888/safe && ! grep -q web888.safe /proc/cmdline'
	on 'for i in $(seq 45); do systemctl is-active -q web888d && break; sleep 2; done'
	check "web888d with the radio again" on 'systemctl is-active -q web888d && ! systemctl is-active -q web888d-safe'
	cut_power
fi

echo
if [ $fails = 0 ]; then
	echo "all checks passed"
else
	echo "$fails checks failed (console log: $VM_DIR/console.log)"
	exit 1
fi
