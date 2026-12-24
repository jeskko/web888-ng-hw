// SPDX-License-Identifier: GPL-3.0-or-later
// Bare-metal test of web888-pl's channelizer build: runs its outputs
// through the registers and leaves the rings' starts in RAM for
// tests/pfb-check.py, which computes what should be there. What it says
// on the UART: PASS/FAIL lines, then DUMP lines (name, address, bytes).
// Run by tests/run-baremetal.sh.
#include "common.h"

#define EV 0x43000000u

#define BINS_RING  0x00800000u          /* 4 MB each */
#define POWER_RING 0x01000000u
#define TUNE_RING  0x01800000u
#define BURSTS     0x7ff7u

static void user(int u, uint64_t inc, int on)
{
    int w = (u < 32 ? 64 : 128) + 2 * u;

    R32(EV + 4 * w) = (uint32_t)inc;
    R32(EV + 4 * (w + 1)) = (uint32_t)(inc >> 32 & 0xffff) |
                                 (uint32_t)on << 31;
}

static void job(int tag, int shift, int logn, int bins, int k0)
{
    R32(EV + 4 * 128) = (uint32_t)tag << 26 | shift << 23 | logn << 19 |
                        (bins - 1) << 11 | k0;
}

static void dump(const char *name, uint32_t addr, uint32_t len)
{
    puts_("DUMP ");
    puts_(name);
    puts_(" ");
    hex(addr);
    puts_(" ");
    dec(len);
    puts_("\n");
}

int main(void)
{
    R32(UART0 + 0x00) = 0x14;
    puts_("\nweb888-pl channelizer test\n");
    uint32_t sig = R32(STS);
    puts_("signature ");
    hex(sig);
    puts_("\n");
    check("a channelizer with 64 tuner users",
          sig == 0x0E5D4010 || sig == 0x0E5D4110);
    int vhf = (sig >> 8 & 15) == 1;

    /* the frames count before anything runs; the counters too */
    uint32_t f0 = R32(STS + 0x48);
    check("no bins frames before the start", f0 == 0);
    check("zoom engine there, its queue free", R32(STS + 0x58) == 0x10100000);

    /* mask: bins 0, 332 .. 335, 700; the last bin can't be had */
    for (int i = 0; i < 64; i++)
        R32(EV + 4 * i) = 0;
    R32(EV + 4 * 0) = 1;
    R32(EV + 4 * 10) = 15u << 12;
    R32(EV + 4 * 21) = 1u << 28;
    R32(EV + 4 * 63) = 1u << 31;
    R16(CFG + 0xAA) = 20;
    R32(CFG + 0xA4) = BINS_RING;
    R16(CFG + 0xA8) = BURSTS;
    R32(CFG + 0xAC) = POWER_RING;
    R16(CFG + 0xB0) = BURSTS;
    R16(CFG + 0xA0) = 1 << 4 | 7;       /* gen 1: bins, power, zoom */
    wait_ms(1);
    check("gen 1 in use, not truncated", (R32(STS + 0x44) & 0x1f) == 1);

    /* two users round the tones at 10.02 MHz (HF; VHF: 8.016 at
     * baseband), one far off, one off */
    user(0, nco(10019000), 1);
    user(1, nco(10024000), 1);
    user(2, nco(21000000), 1);
    user(3, nco(10019000), 0);
    user(40, nco(10019000), 1);
    R32(CFG + 0x8C) = TUNE_RING;
    R16(CFG + 0x90) = BURSTS;
    R16(CFG + 0x00) = 0x0081;           /* RX and the PPS */

    job(5, 3, 7, 5, 332);               /* 128 points of 5 bins */
    job(6, 3, 10, 3, 333);              /* 1024 of 3: both contexts */
    job(7, 3, 3, 1, 334);
    job(8, 3, 12, 1, 334);              /* n too long */
    wait_ms(60);
    uint32_t z = R32(STS + 0x58);
    puts_("zoom status ");
    hex(z);
    puts_("\n");
    check("three jobs done, the bad one dropped", z == 0x12100003);

    uint32_t b0 = R32(STS + 0x48), t0 = R32(STS + 0x30), p0 = R32(STS + 0x50);
    uint64_t c0 = adc_clocks();
    wait_ms(100);
    uint32_t b1 = R32(STS + 0x48), t1 = R32(STS + 0x30), p1 = R32(STS + 0x50);
    uint64_t c1 = adc_clocks();
    double fr = (double)(c1 - c0) / 2048;
    puts_("in 100 ms: bins ");
    dec(b1 - b0);
    puts_(" tuner ");
    dec(t1 - t0);
    puts_(" power chunks ");
    dec(p1 - p0);
    puts_("\n");
    check("a bins frame every 2048 clocks",
          b1 - b0 > fr - 250 && b1 - b0 < fr + 250);
    double tf = fr / (vhf ? 4 : 5);
    check("a tuner frame every 5 (VHF 4)",
          t1 - t0 > tf - 60 && t1 - t0 < tf + 60);
    check("16 chunks a line of 20 frames",
          p1 - p0 > fr / 20 * 16 - 250 && p1 - p0 < fr / 20 * 16 + 250);
    check("nothing dropped", R32(STS + 0x4C) == 0 && R32(STS + 0x34) == 0 &&
                                 R32(STS + 0x54) == 0);
    check("no error flags", (R32(STS + 0x44) & 0x1f0) == 0);

    /* the PPS stamp: the streams move by the PPS period between edges */
    uint32_t s[2][7];
    for (int e = 0; e < 2; e++) {
        uint32_t was = R32(STS + 0x5C);
        do {
            do {
                s[e][0] = R32(STS + 0x5C);
            } while (s[e][0] == was);
            for (int i = 1; i < 7; i++)
                s[e][i] = R32(STS + 0x5C + 4 * i);
        } while (R32(STS + 0x5C) != s[e][0]);
    }
    uint64_t sa = (uint64_t)s[0][2] << 32 | s[0][1];
    uint64_t sb = (uint64_t)s[1][2] << 32 | s[1][1];
    int64_t ds = sb - sa;
    uint32_t step = vhf ? 8192 : 10240;
    int64_t dt = (int64_t)(uint32_t)(s[1][3] - s[0][3]) * step +
                 (int32_t)(s[1][4] - s[0][4]);
    int64_t db = (int64_t)(uint32_t)(s[1][5] - s[0][5]) * 2048 +
                 (int32_t)(s[1][6] - s[0][6]);
    puts_("PPS stamp: samples ");
    dec(ds);
    puts_(" tuner ");
    dec(dt);
    puts_(" bins ");
    dec(db);
    puts_(" last period ");
    dec(R32(STS + 0x14));
    puts_("\n");
    uint32_t hz = vhf ? 98304000 : 122880000;
    check("stamp: a second of samples", ds > hz - 100 && ds < hz + 100 &&
                                            s[1][0] == s[0][0] + 1);
    check("stamp: the streams moved as far", dt == ds && db == ds);
    check("the PPS counter agrees", R32(STS + 0x14) == (uint32_t)ds);
    check("phases inside a frame", s[1][4] < step && s[1][6] < 2048);

    /* everything still, then what the rings held at their starts: they
     * lap every ~1 s (bins), so start over and stop in time */
    R16(CFG + 0xA0) = 1 << 4;
    R16(CFG + 0x00) = 0x0080;
    R16(CFG + 0xA0) = 1 << 4 | 7;
    R16(CFG + 0x00) = 0x0081;
    job(9, 3, 7, 5, 332);
    job(10, 4, 10, 3, 333);
    wait_ms(100);
    R16(CFG + 0xA0) = 1 << 4;
    R16(CFG + 0x00) = 0x0080;
    dump("bins", BINS_RING, 200 * 1024);
    dump("power", POWER_RING, 1024 * 1024);
    dump("tune", TUNE_RING, 256 * 1024);
    puts_(fails ? "RESULT: FAIL\n" : "RESULT: PASS\n");
    return 0;
}
