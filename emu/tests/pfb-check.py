#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
#
# The web888-pl model's channelizer build against a reference that shares
# nothing with it: tests/baremetal/pfbtest.elf runs its outputs, and what
# the rings then hold is compared with
#
#   bins    the filter bank's sum over the ADC's samples of the scene, with
#           the gateware's coefficients (fpga/rtl/gen/pfb_coef_*.mem)
#   power   those bins' |X|^2, summed
#   zoom    a windowed FFT of the ring's bins (zoom_win.mem)
#   tuner   the ring's bins turned and filtered (tune_fir*.mem)
#
#   tests/pfb-check.py [hf] [vhf] [noise]     (default all, side by side)
#
# hf, vhf: tones without noise, at either ADC clock; noise: no tones, the
# levels. Needs numpy. Exit status 0 if all is as it should be.
import os
import re
import socket
import subprocess
import sys
import tempfile
import time

import numpy as np

EMU = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
QEMU = os.environ.get("QEMU", os.path.join(EMU, "build/qemu-system-arm"))
GEN = os.path.join(EMU, "../fpga/rtl/gen")
M, D, T = 4096, 2048, 11
BINS = [0, 332, 333, 334, 335, 700]
SCENES = {
    # two tones 1.5 kHz apart in bin 334, one between two bins, one whose
    # negative frequency is in bin 0 too, a weak one
    "hf": (122.88e6, 0x0E5D4010, 5,
           [(10020500, -20), (10022000, -30), (10008000, -10), (20000, -26),
            (21001000, -60)]),
    # the same by undersampling: fs + 8.016 MHz ...
    "vhf": (98.304e6, 0x0E5D4110, 4,
            [(106320400, -20), (106321600, -30), (106311000, -10),
             (98320000, -26), (115104800, -60)]),
    "noise": (122.88e6, 0x0E5D4010, 5, []),
}
NOISE = -140    # dBFS/Hz
fails = 0


def check(what, ok):
    global fails
    print(("PASS " if ok else "FAIL ") + what)
    fails += not ok


def db(x):
    return 20 * np.log10(max(x, 1e-30))


def mem(name, bits):
    v = np.array([int(x, 16) for x in open(os.path.join(GEN, name))])
    return np.where(v >> (bits - 1), v - (1 << bits), v)


def prototype():
    """h[0..M*T) from the ROMs: word k of ROM t = {h[2k+1+tM], h[2k+tM]};
    the prototype is symmetric."""
    h = np.zeros(M * T)
    for t in range(T // 2 + 1):
        w = [int(x, 16) for x in open(os.path.join(GEN, f"pfb_coef_{t}.mem"))]
        c = np.array([[x & 0xFFFFF, x >> 20] for x in w]).ravel()
        c = np.where(c >> 19, c - (1 << 20), c)
        n = min(M, len(c))
        h[t * M:t * M + n] = c[:n]
        h[M * T - t * M - n:M * T - t * M] = c[:n][::-1]
    return h / h.sum()


def run(name):
    fs, sig, _, tones = SCENES[name]
    scene = ",".join(f"{f}:{a}" for f, a in tones)
    with tempfile.TemporaryDirectory() as d:
        mon = os.path.join(d, "mon")
        g = {"signature": hex(sig), "adc-hz": int(fs), "scene": scene,
             "noise": NOISE if name == "noise" else ""}
        q = subprocess.Popen(
            [QEMU, "-M", "web888", "-smp", "1", "-display", "none",
             "-serial", "stdio", "-monitor", f"unix:{mon},server=on,wait=off",
             "-kernel", os.path.join(EMU, "tests/baremetal/pfbtest.elf")] +
            [a for k, v in g.items()
             for a in ("-global", f"web888-pl.{k}={v}")],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        try:
            out, t0 = "", time.time()
            for line in q.stdout:
                out += line
                if line.startswith("RESULT") or time.time() - t0 > 60:
                    break
            s = socket.socket(socket.AF_UNIX)
            s.connect(mon)
            dumps = {}
            for n, a, ln in re.findall(r"DUMP (\w+) (0x\w+) (\d+)", out):
                f = os.path.join(d, n)
                s.sendall(f'pmemsave {a} {ln} "{f}"\n'.encode())
                for _ in range(100):
                    if os.path.exists(f) and os.path.getsize(f) == int(ln):
                        break
                    time.sleep(.05)
                dumps[n] = open(f, "rb").read()
            s.sendall(b"quit\n")
            s.close()
            q.wait(10)
        finally:
            q.kill()
    return out, dumps


def headers(w, typ):
    return np.flatnonzero((w >> np.uint64(44)) == (0x5042 << 4 | typ))


def iq(w):
    w = w.view("<i4").reshape(-1, 2)
    return (w[:, 0] + 1j * w[:, 1]) / 2.0 ** 29


def verify(name, out, dumps):
    fs, _, dec, tones = SCENES[name]
    print(f"== {name}")
    print("\n".join(l for l in out.splitlines()
                    if l and not l.startswith("DUMP")))
    check("the guest's checks", "RESULT: PASS" in out)
    if len(dumps) != 3:
        return check("the rings' contents", False)

    # ---- bins
    w = np.frombuffer(dumps["bins"], "<u8")
    n = len(BINS) + 1
    h = headers(w, 1)
    nf = len(w) // n
    fr = w[:nf * n].reshape(nf, n)
    num = (fr[:, 0] & np.uint64(0xFFFFFFFF)).astype(np.int64)
    check("bins: headers every 7 words, frames in order, gen 1",
          np.array_equal(h[:nf], np.arange(nf) * n) and
          np.all(np.diff(num) == 1) and
          np.all((fr[:, 0] >> np.uint64(32)) == 0x50421100))
    x = iq(fr[:, 1:].copy()).reshape(nf, -1)
    if tones:
        p = prototype()
        j = np.arange(M * T)
        worst = 0
        for i in list(range(6)) + [101, nf - 1]:
            t = num[i] * D - j
            a = sum(10 ** (lv / 20) * np.cos(2 * np.pi * ((f % fs) / fs * t % 1))
                    for f, lv in tones)
            for c, k in enumerate(BINS):
                ref = 2 * np.sum(a * p * np.exp(2j * np.pi * (k * j % M) / M))
                ref *= (-1) ** (k * num[i])
                worst = max(worst, abs(ref - x[i, c]))
        print(f"bins against the filter bank's sum: off by {db(worst):.1f} dBFS")
        check("bins: level and phase", worst < 10 ** (-95 / 20))
    else:
        lv = 10 * np.log10(np.mean(np.abs(x) ** 2, axis=0) / (fs / D))
        print("bins: noise", np.round(lv, 2), "dBFS/Hz")
        check(f"bins: noise {NOISE} dBFS/Hz", np.all(abs(lv - NOISE) < .3))
        c = np.corrcoef(x.T) - np.eye(len(BINS))
        check("bins: their noise is independent", np.max(np.abs(c)) < .1)

    # ---- power lines and zoom results
    w = np.frombuffer(dumps["power"], "<u8")
    pos, lines, zoom, cur = 0, [], {}, []
    order = True
    while pos < len(w):
        hd = int(w[pos])
        typ, sub = hd >> 44 & 15, hd >> 40 & 15
        if hd >> 48 != 0x5042 or typ not in (2, 3):
            break
        ln = 64
        if typ == 3:
            tag = hd >> 32 & 63
            z = zoom.setdefault(tag, [hd & 0xFFFFFFFF, []])
            pts = {9: 5 * 64, 10: 3 * 512}.get(tag, 0)
            ln = min(64, pts // 2 - 64 * sub)
            order &= sub == len(z[1]) and z[0] == hd & 0xFFFFFFFF
        if ln <= 0 or pos + 1 + ln > len(w):
            break
        v = w[pos + 1:pos + 1 + ln].copy().view("<f4").astype(float)
        if typ == 3:
            z[1].append(v)
        else:
            order &= sub == len(cur)
            cur.append(v)
            if len(cur) == 16:
                lines.append((hd & 0xFFFFFFFF, np.concatenate(cur)))
                cur = []
        pos += 1 + ln
    check(f"power ring: {len(lines)} lines and {len(zoom)} results, "
          "chunks in order",
          order and len(lines) > 20 and sorted(zoom) == [9, 10] and
          [len(zoom[t][1]) for t in (9, 10)] == [3, 12] and
          all(b[0] == a[0] + 1 for a, b in zip(lines, lines[1:])))
    pw = np.array([l[1] for l in lines]) / 2.0 ** 48
    if tones:
        # which frames a line sums isn't on the ring: one offset for all
        # (from the second line on: the first was running when the rings
        # started, some of its frames aren't on the bins ring)
        mine = np.abs(x) ** 2

        def off(o):
            a = mine[o:o + 400].reshape(20, 20, -1).sum(axis=1)
            return np.max(np.abs(a - pw[1:21, BINS]) / np.maximum(a, 1e-9))

        worst, best = min((off(o), o) for o in range(21))
        print(f"power: the second line from bins frame +{best}, off by {worst:.1e}")
        check("power: the sum of 20 frames' bins", worst < 1e-3)
    else:
        lv = 10 * np.log10(pw.mean() / 20 / (fs / D))
        dof = pw.mean() ** 2 / pw.var()
        print(f"power: noise {lv:.2f} dBFS/Hz, spread as of {dof:.1f} frames")
        check("power: noise level and spread",
              abs(lv - NOISE) < .1 and 18 < dof < 22)
    win = np.append(mem("zoom_win.mem", 18), 131071) / 131071
    for tag, lg, k0, nb in ((9, 7, 332, 5), (10, 10, 333, 3)):
        if tag not in zoom:
            continue
        num0, ch = zoom[tag]
        pts = np.concatenate(ch) / 2.0 ** 48
        i0 = ((num0 & 0xFFFF) - num[0]) & 0xFFFF
        N = 1 << lg
        wn = win[np.minimum(np.arange(N), N - np.arange(N)) * (2048 // N)]
        if tones:
            if i0 + N > nf:
                check(f"zoom {tag}: its frames are in the dump", False)
                continue
            worst = 0
            for b in range(nb):
                if k0 + b not in BINS:
                    continue        # (336)
                c = BINS.index(k0 + b)
                f = np.fft.fftshift(np.fft.fft(x[i0:i0 + N, c] * wn))
                a = np.abs(f[N // 4:3 * N // 4]) ** 2
                worst = max(worst, np.max(np.abs(
                    np.sqrt(a) - np.sqrt(pts[b * N // 2:(b + 1) * N // 2]))))
            worst /= wn.sum()
            print(f"zoom {tag}: {N} points, off by {db(worst):.1f} dBFS")
            check(f"zoom {tag}: the FFT of the ring's bins",
                  worst < 10 ** (-95 / 20) and not num0 >> 31)
        else:
            lv = 10 * np.log10(pts.mean() / np.sum(wn ** 2) / (fs / D))
            print(f"zoom {tag}: noise {lv:.2f} dBFS/Hz")
            # four sigma of a mean of |X|^2 (the window's neighbours alike)
            tol = 4 * 4.34 * (2 / len(pts)) ** .5
            check(f"zoom {tag}: noise level", abs(lv - NOISE) < tol)

    # ---- the tuner
    y = iq(np.frombuffer(dumps["tune"], "<u8").copy()).reshape(-1, 64)
    fir = mem("tune_fir.mem" if dec == 5 else "tune_fir_d4.mem", 18)
    fir = np.concatenate([fir, fir[::-1]]) if len(fir) == 60 else fir
    fir = fir / fir.sum()
    incs = [int(f * 2.0 ** 48 / 122880000 + .5)
            for f in (10019000, 10024000, 21000000)]
    on = [0, 1, 2, 40]
    check("tuner: the other users are off",
          not np.any(np.delete(y, on, axis=1)))
    # user 40, in the second block of words, is tuned as user 0
    if tones:
        a = np.vdot(y[40:, 40], y[40:, 0])
        d = np.max(np.abs(y[40:, 0] - a / abs(a) * y[40:, 40]))
        check("tuner: user 40 as user 0", d < 10 ** (-90 / 20))
    for u, inc in enumerate(incs):
        k = (inc + (1 << 35)) >> 36
        if not tones:
            lv = 10 * np.log10(np.mean(np.abs(y[:, u]) ** 2) /
                               (fs / D / dec))
            check(f"tuner: user {u}'s noise {lv:.2f} dBFS/Hz",
                  abs(lv - NOISE) < .4)
            continue
        c = BINS.index(k)
        pinc = (inc - (k << 36)) / 2.0 ** 37
        turned = x[:, c] * np.exp(-2j * np.pi * (pinc * np.arange(nf) % 1))
        # the ring has no numbers: find the frame, take out the phase the
        # user's own oscillator started at
        full = np.convolve(turned, fir)
        i = np.arange(40, 440)
        best = (9, 0)
        for o in range(-3 * dec, 3 * dec):
            r = full[o + dec * i]
            a = np.vdot(r, y[i, u])
            a /= abs(a)
            best = min(best, (np.max(np.abs(y[i, u] - a * r)), o))
        top = np.max(np.abs(y[i, u]))
        print(f"tuner: user {u} up to {db(top):.1f} dBFS, off by "
              f"{db(best[0]):.1f} dBFS (frame {best[1]:+d})")
        check(f"tuner: user {u} is its bin turned and filtered",
              best[0] < 10 ** (-90 / 20) and top > 10 ** (-70 / 20))


def main():
    names = sys.argv[1:] or list(SCENES)
    if any(n not in SCENES for n in names):
        sys.exit(f"which of {', '.join(SCENES)}?")
    from concurrent.futures import ThreadPoolExecutor
    with ThreadPoolExecutor() as ex:
        for name, r in zip(names, ex.map(run, names)):
            verify(name, *r)
    print("all checks passed" if not fails else f"{fails} checks failed")
    sys.exit(bool(fails))


if __name__ == "__main__":
    main()
