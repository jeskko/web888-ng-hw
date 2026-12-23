#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The board's GPS receiver for the emulator (run.sh --gps): NMEA on the
# guest's second UART, a burst for each UTC second of the host's clock,
# 60 ms after it. The model's PPS edges are on the same seconds, so the
# guest gets the host's time by GPS. A 3D fix in the middle of grid
# square FN42aa, eight satellites.
#
#   scripts/gps.py SOCKET     connects to the UART's socket, ends with it
import fcntl
import socket
import struct
import sys
import termios
import time


def line(body):
    c = 0
    for b in body.encode():
        c ^= b
    return f"${body}*{c:02X}\r\n"


def burst(t):
    g = time.gmtime(t)
    hms, dmy = time.strftime("%H%M%S.000", g), time.strftime("%d%m%y", g)
    pos = "4202.5000,N,07157.5000,W"
    prn = [2, 5, 7, 12, 15, 20, 25, 29]
    sv = [f"{p:02d},{20 + 8 * i},{40 * i:03d},{35 + i}"
          for i, p in enumerate(prn)]
    return "".join(map(line, [
        f"GNGGA,{hms},{pos},1,08,1.0,100.0,M,-33.0,M,,",
        "GNGSA,A,3," + ",".join(f"{p:02d}" for p in prn) + ",,,,,1.8,1.0,1.5,1",
        "GPGSV,2,1,08," + ",".join(sv[:4]) + ",0",
        "GPGSV,2,2,08," + ",".join(sv[4:]) + ",0",
        f"GNRMC,{hms},A,{pos},0.00,0.00,{dmy},,,A,V",
        "GPTXT,01,01,01,ANTENNA OK"]))


s = socket.socket(socket.AF_UNIX)
for _ in range(100):
    try:
        s.connect(sys.argv[1])
        break
    except OSError:
        time.sleep(.1)
else:
    sys.exit("no socket")


def unread():
    """Bytes QEMU hasn't taken: the guest isn't reading its UART."""
    return struct.unpack("i", fcntl.ioctl(s, termios.TIOCOUTQ, b"\0" * 4))[0]


s.settimeout(0.01)
try:
    while True:
        t = time.time()
        due = int(t - 0.06) + 1.06
        time.sleep(due - t)
        try:
            if not s.recv(4096):    # commands to the receiver: not obeyed
                break
        except TimeoutError:
            pass
        if not unread():            # else this burst is lost, as on a wire
            s.sendall(burst(int(due)).encode())
except (OSError, KeyboardInterrupt):
    pass
