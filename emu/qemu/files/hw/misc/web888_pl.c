/*
 * Web-888 SDR programmable-logic (PL) model.
 *
 * Models the register contract of the Web-888 FPGA as used by the stock
 * `zynqsdr` kernel driver and by the open web888-ng bitstream
 * (see hw/fpga/doc/register-map.md in web888-ng-hw):
 *
 *   CFG  @ 0x40000000  read/write, byte/halfword/unaligned access
 *   STS  @ 0x41000000  read only
 *   PPS  @ 0x42000000  read pops the PPS period FIFO
 *   EV   @ 0x43000000  write only: the channelizer's mask, tuner and jobs
 *
 * Instead of an ADC and DDC chain the model synthesises the samples a
 * channel would produce for a configurable scene of real tones (and white
 * noise) and writes them into the guest's DMA rings in whole 128-byte
 * bursts, paced by QEMU's virtual clock:
 *
 *   RX: NRX channels, frame = NRX x {I s32, Q s32}, rate fs/(256*R2),
 *       full-scale real sine -> |I+jQ| = 2^29, CIC1 N=3 R=256 and
 *       CIC2 N=5 R=R2 magnitude response applied per line.
 *   WF: 2 slots, {I s16, Q s16}, rate fs/R, full-scale sine -> 2^14,
 *       CIC N=5 R; one-shot (8192 samples, CFG 0x9e bit set) or continuous ring.
 *
 * Mixing is x * exp(-j w n): a tone at f_nco + d appears at +d.
 *
 * The channelizer build (signature bits [7:4] = 1) has other outputs:
 * web888_pfb.c.inc. Which build it is comes from the signature property,
 * or, with the bitstreams property, from what the guest loads through the
 * PS's configuration port, as on the board.
 *
 * Time is counted in ADC clocks: the rate is the Si5351's CLK0 as the
 * guest programmed it (its crystal adc-ppb off), or adc-hz until it has.
 *
 * Copyright (c) 2026 web888-ng contributors
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "qemu/osdep.h"
#include "qemu/log.h"
#include "qemu/module.h"
#include "qemu/timer.h"
#include "qapi/error.h"
#include "hw/core/irq.h"
#include "hw/core/sysbus.h"
#include "hw/core/qdev-clock.h"
#include "hw/core/qdev-properties.h"
#include "migration/vmstate.h"
#include "system/address-spaces.h"
#include "system/memory.h"
#include "hw/misc/web888_pl.h"

#include <math.h>

#define BURST 128
#define MASK48 ((1ULL << 48) - 1)
#define TWO48 281474976710656.0
#define TWO64 18446744073709551616.0
#define SIG_OPEN 0x0E5D             /* signature [31:16] */
#define SIG_PFB(sig) (((sig) >> 4) & 0xf)
#define RX_SINE_FS 536870912.0      /* 2^29 */
#define WF_SINE_FS 16384.0          /* 2^14 */
#define WF_ONESHOT_SAMPLES 8192

/*
 * Default scene: an AM carrier with 1 kHz tone at 10 MHz, a weak carrier
 * at 7.074 MHz, beacons at 14.2 and 15 MHz, over a -150 dBFS/Hz floor.
 */
#define WEB888_DEFAULT_SCENE \
    "10000000:-30:1000:0.5,7074000:-50,14200000:-60,15000000:-40"
#define WEB888_DEFAULT_NOISE "-150"

/* CFG offsets */
#define CFG_CTRL      0x00
#define CFG_R2        0x02
#define CFG_RX_NCO    0x04
#define CFG_WF0_NCO   0x6C
#define CFG_WF0_DEC   0x74
#define CFG_WF1_NCO   0x78
#define CFG_WF1_DEC   0x80
#define CFG_GPIO      0x84
#define CFG_RX_ADDR   0x8C
#define CFG_RX_LEN    0x90
#define CFG_WF0_ADDR  0x92
#define CFG_WF0_LEN   0x96
#define CFG_WF1_ADDR  0x98
#define CFG_WF1_LEN   0x9C
#define CFG_WF_MODE   0x9E

#define CTRL_RX   (1 << 0)
#define CTRL_WF0  (1 << 1)
#define CTRL_WF1  (1 << 2)
#define CTRL_PPS  (1 << 7)

static const uint32_t wf_nco_off[WEB888_NWF] = { CFG_WF0_NCO, CFG_WF1_NCO };
static const uint32_t wf_dec_off[WEB888_NWF] = { CFG_WF0_DEC, CFG_WF1_DEC };
static const uint32_t wf_addr_off[WEB888_NWF] = { CFG_WF0_ADDR, CFG_WF1_ADDR };
static const uint32_t wf_len_off[WEB888_NWF] = { CFG_WF0_LEN, CFG_WF1_LEN };

/* ------------------------------------------------------------------ util */

static uint64_t cfg_get(Web888PLState *s, unsigned off, unsigned size)
{
    uint64_t v = 0;
    for (unsigned i = 0; i < size; i++) {
        if (off + i < WEB888_CFG_BYTES) {
            v |= (uint64_t)s->cfg[off + i] << (8 * i);
        }
    }
    return v;
}

/* The ADC clock at virtual time `now` (a rate change starts a new base). */
static uint64_t clk_at(const Web888PLState *s, int64_t now)
{
    long double t = now - s->clk_t0_ns;

    return s->clk_base + (t > 0 ? (uint64_t)(t * s->fs * 1e-9L) : 0);
}

/* and when it gets to `clk` (just after) */
static int64_t clk_when(const Web888PLState *s, uint64_t clk)
{
    return s->clk_t0_ns +
           (int64_t)((clk - s->clk_base) * 1e9L / s->fs) + 1;
}

static uint64_t rng_next(Web888PLState *s)
{
    /* xorshift64* */
    uint64_t x = s->rng;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    s->rng = x;
    return x * 0x2545F4914F6CDD1DULL;
}

static double rng_uniform(Web888PLState *s)
{
    return ((rng_next(s) >> 11) + 0.5) * (1.0 / 9007199254740992.0);
}

static void rng_gauss2(Web888PLState *s, double *a, double *b)
{
    double u1 = rng_uniform(s), u2 = rng_uniform(s);
    double r = sqrt(-2.0 * log(u1));
    *a = r * cos(2.0 * M_PI * u2);
    *b = r * sin(2.0 * M_PI * u2);
}

static double cic_mag(double f, double fs_in, double r, int n)
{
    double x = M_PI * f / fs_in;
    double den = r * sin(x);
    if (fabs(den) < 1e-300) {
        return 1.0;
    }
    return pow(fabs(sin(x * r) / den), n);
}

static double fold(double d, double fs)
{
    double h = fs / 2.0;
    double y = fmod(d + h, fs);
    if (y < 0) {
        y += fs;
    }
    return y - h;
}

static int32_t q32(double x)
{
    x = round(x);
    if (x > 2147483647.0) {
        return INT32_MAX;
    }
    if (x < -2147483648.0) {
        return INT32_MIN;
    }
    return (int32_t)x;
}

static int16_t q16(double x)
{
    x = round(x);
    if (x > 32767.0) {
        return INT16_MAX;
    }
    if (x < -32768.0) {
        return INT16_MIN;
    }
    return (int16_t)x;
}

static void put32(uint8_t *p, uint32_t v)
{
    p[0] = v;
    p[1] = v >> 8;
    p[2] = v >> 16;
    p[3] = v >> 24;
}

/* ------------------------------------------------------------- channels */

static void chan_build(Web888PLState *s, Web888Chan *c, bool is_rx,
                       unsigned decim)
{
    double fs = s->fs, fs_out = fs / decim;
    double f_nco = (double)(c->word & MASK48) / TWO48 * fs;
    double full = is_rx ? RX_SINE_FS : WF_SINE_FS;

    c->nlines = 0;
    for (int t = 0; t < s->ntones; t++) {
        for (int sign = 1; sign >= -1; sign -= 2) {
            double fl = sign * s->tones[t].f_hz;
            double d = fold(fl - f_nco, fs);
            double m;
            if (is_rx) {
                m = cic_mag(d, fs, 256, 3) *
                    cic_mag(d, fs / 256.0, s->r2, 5);
            } else {
                m = cic_mag(d, fs, decim, 5);
            }
            if (m < 1e-9) {
                continue;
            }
            double amp = full * pow(10.0, s->tones[t].dbfs / 20.0) * m *
                         s->gain;
            double w = 2.0 * M_PI * d / fs_out;
            Web888Line *l = &c->lines[c->nlines++];
            l->keyed = s->tones[t].keyed;
            l->pr = amp;
            l->pi = 0;
            l->rr = cos(w);
            l->ri = sin(w);
            l->amp = amp;
        }
    }
}

/* The next sample; key: the keyed tones' level in it. */
static inline void chan_step(Web888Chan *c, double key, double *re,
                             double *im)
{
    double zr = 0, zi = 0;
    for (int i = 0; i < c->nlines; i++) {
        Web888Line *l = &c->lines[i];
        double g = l->keyed ? key : 1;
        zr += g * l->pr;
        zi += g * l->pi;
        double nr = l->pr * l->rr - l->pi * l->ri;
        double ni = l->pr * l->ri + l->pi * l->rr;
        l->pr = nr;
        l->pi = ni;
    }
    *re = zr;
    *im = zi;
}

static void chan_renorm(Web888Chan *c)
{
    for (int i = 0; i < c->nlines; i++) {
        Web888Line *l = &c->lines[i];
        double m = hypot(l->pr, l->pi);
        if (m > 0) {
            l->pr *= l->amp / m;
            l->pi *= l->amp / m;
        }
    }
}

static double noise_sigma(Web888PLState *s, double fs_out, double full)
{
    if (!s->has_noise) {
        return 0;
    }
    return sqrt(pow(10.0, s->noise_dbfs_hz / 10.0) * fs_out / 2.0) * full;
}

static uint32_t rx_decim(const Web888PLState *s)
{
    return 256 * s->r2;
}

static void rx_rebuild(Web888PLState *s, int ch)
{
    s->rxch[ch].word = cfg_get(s, CFG_RX_NCO + 8 * ch, 8) & MASK48;
    chan_build(s, &s->rxch[ch], true, rx_decim(s));
}

static void wf_rebuild(Web888PLState *s, int n)
{
    unsigned d = cfg_get(s, wf_dec_off[n], 2);
    if (d == 0) {
        d = 1;
    }
    s->wf_decim[n] = d;
    s->wfch[n].word = cfg_get(s, wf_nco_off[n], 8) & MASK48;
    chan_build(s, &s->wfch[n], false, d);
}

static void pfb_rebuild(Web888PLState *s);
static void pl_update(Web888PLState *s);

static void rebuild_all(Web888PLState *s)
{
    if (s->pfb.on) {
        s->pfb.sigma = noise_sigma(s, s->fs / 2048, 1);
        pfb_rebuild(s);
        return;
    }
    for (int ch = 0; ch < s->nrx; ch++) {
        rx_rebuild(s, ch);
    }
    for (int n = 0; n < WEB888_NWF; n++) {
        wf_rebuild(s, n);
    }
}

/* -------------------------------------------------------------- streams */

static void stream_start(Web888Stream *st, uint32_t addr, uint32_t len_m1,
                         uint64_t clk, uint32_t decim, uint64_t limit)
{
    st->run = true;
    st->addr = addr & ~(BURST - 1);
    st->nbursts = len_m1 + 1;
    st->ptr = 0;
    st->bytes = 0;
    st->samples = 0;
    st->limit = limit;
    st->oneshot = limit != 0;
    st->t0 = clk;
    st->decim = decim;
    st->frames = 0;
    st->drops = 0;
    st->bursts = 0;
    st->ovf = false;
    st->bresp_err = false;
    st->carry_len = 0;
}

/*
 * Append bytes to a stream; whole bursts go to guest memory, the
 * remainder waits in the carry buffer. Returns the bursts written.
 */
static uint32_t stream_put(Web888Stream *st, const uint8_t *buf, size_t len)
{
    uint32_t done = 0;

    while (len) {
        size_t n;

        if (!st->carry_len && len >= BURST) {
            /* whole bursts, up to the ring's end, as they lie */
            uint32_t k = MIN(len / BURST, st->nbursts - st->ptr);

            n = (size_t)k * BURST;
            if (address_space_write(&address_space_memory,
                                    st->addr + (hwaddr)st->ptr * BURST,
                                    MEMTXATTRS_UNSPECIFIED, buf, n)
                != MEMTX_OK) {
                st->bresp_err = true;
            }
            st->ptr = (st->ptr + k) % st->nbursts;
            st->bursts += k;
            st->bytes += n;
            done += k;
            buf += n;
            len -= n;
            continue;
        }
        n = MIN(len, BURST - st->carry_len);
        memcpy(st->carry + st->carry_len, buf, n);
        st->carry_len += n;
        buf += n;
        len -= n;
        if (st->carry_len == BURST) {
            hwaddr a = st->addr + (hwaddr)st->ptr * BURST;
            MemTxResult r = address_space_write(&address_space_memory, a,
                                                MEMTXATTRS_UNSPECIFIED,
                                                st->carry, BURST);
            if (r != MEMTX_OK) {
                st->bresp_err = true;
            }
            st->carry_len = 0;
            st->ptr = (st->ptr + 1) % st->nbursts;
            st->bursts++;
            done++;
        }
        st->bytes += n;
    }
    return done;
}

/* Samples due on a stream at ADC clock `clk` (bounded). */
static uint64_t stream_due(Web888Stream *st, uint64_t clk, uint64_t max)
{
    uint64_t due = (clk - st->t0) / st->decim;
    uint64_t n;

    if (st->limit && due > st->limit) {
        due = st->limit;
    }
    n = due > st->samples ? due - st->samples : 0;
    if (n > max) {
        /* reader of the ring can't have kept up anyway: skip time */
        st->drops += n - max;
        st->ovf = true;
        st->samples += n - max;
        n = max;
    }
    return n;
}

#define CHUNK_FRAMES 256

#include "web888_pfb.c.inc"

/* The RX chain's group delay: its CICs' (ADC clocks). */
static double rx_delay(const Web888PLState *s)
{
    return 3 * 255 / 2.0 + 5 * (s->r2 - 1) / 2.0 * 256;
}

static void rx_produce(Web888PLState *s)
{
    Web888Stream *st = &s->rx;
    unsigned fb = 8 * s->nrx;
    uint64_t ring_frames = (uint64_t)st->nbursts * BURST / fb;
    uint64_t n = stream_due(st, s->clk, ring_frames);
    double sigma = noise_sigma(s, s->fs / st->decim, RX_SINE_FS);
    uint8_t buf[CHUNK_FRAMES * 8 * WEB888_MAX_RX];
    uint32_t bursts = 0;

    while (n) {
        unsigned k = MIN(n, CHUNK_FRAMES);
        uint8_t *p = buf;
        for (unsigned f = 0; f < k; f++) {
            double key = 1;
            if (s->has_keyed) {
                /* sample n leaves the chain at the end of its frame, when
                 * the counter moves to n + 1 */
                key = key_level(s, st->t0 +
                                (double)(st->samples + 1) * st->decim -
                                rx_delay(s), 2 * st->decim);
            }
            for (int ch = 0; ch < s->nrx; ch++) {
                double re, im;
                chan_step(&s->rxch[ch], key, &re, &im);
                if (sigma > 0) {
                    double a, b;
                    rng_gauss2(s, &a, &b);
                    re += a * sigma;
                    im += b * sigma;
                }
                put32(p, q32(re));
                put32(p + 4, q32(im));
                p += 8;
            }
            st->samples++;
            st->frames++;
            if ((st->samples & 4095) == 0) {
                for (int ch = 0; ch < s->nrx; ch++) {
                    chan_renorm(&s->rxch[ch]);
                }
            }
        }
        bursts += stream_put(st, buf, p - buf);
        n -= k;
    }
    if (bursts) {
        qemu_irq_pulse(s->irq[0]);
    }
}

static void wf_produce(Web888PLState *s, int w)
{
    Web888Stream *st = &s->wf[w];
    Web888Chan *c = &s->wfch[w];
    uint64_t max = (uint64_t)st->nbursts * BURST / 4;
    uint64_t n;
    double fs_out = s->fs / st->decim;
    double sigma = noise_sigma(s, fs_out, WF_SINE_FS);
    uint8_t buf[4 * 1024];
    uint32_t bursts = 0;

    if (!st->oneshot && s->wf_cont_max && fs_out > s->wf_cont_max) {
        /*
         * Continuous streaming faster than the HP port / CPU could take:
         * only deliver at the capped rate and flag an overflow.
         */
        max = MIN(max, (uint64_t)(s->wf_cont_max * (s->tick_us * 1e-6)) + 1);
    }
    n = stream_due(st, s->clk, max);
    while (n) {
        unsigned k = MIN(n, sizeof(buf) / 4);
        uint8_t *p = buf;
        for (unsigned i = 0; i < k; i++) {
            double re, im;
            chan_step(c, 1, &re, &im);
            if (sigma > 0) {
                double a, b;
                rng_gauss2(s, &a, &b);
                re += a * sigma;
                im += b * sigma;
            }
            uint16_t ii = q16(re), qq = q16(im);
            put32(p, ii | ((uint32_t)qq << 16));
            p += 4;
            st->samples++;
            if ((st->samples & 4095) == 0) {
                chan_renorm(c);
            }
        }
        bursts += stream_put(st, buf, p - buf);
        n -= k;
    }
    if (bursts) {
        qemu_irq_pulse(s->irq[1 + w]);
    }
    if (st->oneshot && st->samples >= st->limit) {
        st->run = false;     /* one block done */
    }
}

/* ------------------------------------------------------------------ PPS */

static void pps_push(Web888PLState *s, uint32_t v)
{
    if (s->pps_count < WEB888_PPS_DEPTH) {
        s->pps_fifo[(s->pps_head + s->pps_count) % WEB888_PPS_DEPTH] = v;
        s->pps_count++;
    }
    s->pps_last = v;
}

/* Host UTC less the virtual clock (gettimeofday between two readings of
 * the virtual clock: the closest of a few). */
static int64_t utc_offset_ns(void)
{
    int64_t best = INT64_MAX, off = 0;

    for (int i = 0; i < 5; i++) {
        int64_t a = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
        int64_t u = qemu_clock_get_ns(QEMU_CLOCK_HOST);
        int64_t b = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);

        if (b - a < best) {
            best = b - a;
            off = u - (a + b) / 2;
        }
    }
    return off;
}

/* The next edge after `now`: on the host's UTC second. */
static void pps_align(Web888PLState *s, int64_t now)
{
    int64_t utc;

    s->pps_offset_ns = utc_offset_ns();
    utc = now + s->pps_offset_ns;
    s->pps_next_ns = now + NANOSECONDS_PER_SECOND -
                     utc % NANOSECONDS_PER_SECOND;
}

/* What the core latches at an edge at ADC clock `clk`. */
static void pps_stamp(Web888PLState *s, uint64_t clk)
{
    Web888Pfb *p = &s->pfb;
    uint64_t f = 0, ph = 0;

    s->stamp.seq++;
    s->stamp.sample = clk - s->count0;
    if (s->rx.run) {
        if (p->on) {
            uint64_t step = (uint64_t)p->dec * PFB_D;
            uint64_t q = tune_frames_at(p, clk);

            /* (moved last at the q-th output: its clock) */
            f = q - p->tune_first;
            ph = f ? clk - p->clk0 - (q * step - PFB_D + PFB_LATENCY +
                                      TUNE_LATENCY(p)) : clk - p->rx_on;
        } else {
            f = (clk - s->rx.t0) / s->rx.decim;
            ph = (clk - s->rx.t0) % s->rx.decim;
        }
        f -= s->rx.drops;
    }
    s->stamp.frames[0] = f;
    s->stamp.phase[0] = ph;
    if (p->on) {
        uint64_t c = clk - p->clk0;

        s->stamp.frames[1] = pfb_frames_at(p, clk);
        s->stamp.phase[1] = c < PFB_LATENCY ? c : (c - PFB_LATENCY) % PFB_D;
    }
}

static void pps_update(Web888PLState *s, int64_t now)
{
    if (!s->pps_present) {
        return;
    }
    if (s->pps_level && now >= s->pps_low_ns) {
        s->pps_level = false;
        qemu_set_irq(s->pps_out, 0);
    }
    while (now >= s->pps_next_ns) {
        /* rising PPS edge */
        uint64_t clk = clk_at(s, s->pps_next_ns);

        s->pps_clk[s->pps_clk_i++ % WEB888_PPS_CLKS] = clk;
        s->pps_level = true;
        s->pps_low_ns = s->pps_next_ns + 100 * SCALE_MS;
        qemu_set_irq(s->pps_out, 1);
        qemu_irq_pulse(s->irq[3]);
        if (s->pps_en) {
            if (s->pps_armed) {
                pps_push(s, clk - s->pps_edge);
            }
            s->pps_armed = true;
            pps_stamp(s, clk);
        }
        s->pps_edge = clk;
        s->pps_next_ns += NANOSECONDS_PER_SECOND;
        /* the two clocks run alike; a step of the host's, or a stopped VM,
         * moves the edges */
        if (s->pps_utc &&
            llabs(utc_offset_ns() - s->pps_offset_ns) > 200 * SCALE_US) {
            pps_align(s, now);
        }
    }
}

/* -------------------------------------------------------------- engine */

static void pl_update(Web888PLState *s)
{
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);

    /* (first: the edges key the tones) */
    pps_update(s, now);
    s->clk = clk_at(s, now);
    if (s->pfb.on) {
        pfb_update(s, s->clk);
        return;
    }
    if (s->rx.run) {
        rx_produce(s);
    }
    for (int w = 0; w < WEB888_NWF; w++) {
        if (s->wf[w].run) {
            wf_produce(s, w);
        }
    }
}

static void pl_schedule(Web888PLState *s)
{
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);
    int64_t next = now + (int64_t)s->tick_us * 1000;

    for (int w = 0; w < WEB888_NWF; w++) {
        Web888Stream *st = &s->wf[w];
        if (st->run && st->oneshot) {
            /* wake up right when the one-shot block is complete */
            int64_t end = clk_when(s, st->t0 + st->limit * st->decim) + 1000;
            if (end > now && end < next) {
                next = end;
            }
        }
    }
    if (s->pps_present) {
        int64_t e = s->pps_level ? s->pps_low_ns : s->pps_next_ns;
        if (e < next) {
            next = MAX(e, now + 1000);
        }
    }
    timer_mod(s->timer, next);
}

static void pl_tick(void *opaque)
{
    Web888PLState *s = opaque;

    if (s->pps_next_ns == INT64_MAX) {
        /* the virtual clock runs from here (it stood still at reset) */
        pps_align(s, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL));
    }
    pl_update(s);
    pl_schedule(s);
}

static void ctrl_changed(Web888PLState *s, uint16_t old, uint16_t ctrl)
{
    uint16_t rise = ctrl & ~old, fall = old & ~ctrl;

    pl_update(s);       /* finish what was due under the old settings */

    if (fall & CTRL_RX) {
        s->rx.run = false;
    }
    if (rise & CTRL_RX) {
        uint16_t r2 = cfg_get(s, CFG_R2, 2);
        s->r2 = r2 ? MIN(r2, 63) : 1;
        if (s->pfb.on) {
            tune_start(s);
        } else {
            stream_start(&s->rx, cfg_get(s, CFG_RX_ADDR, 4),
                         cfg_get(s, CFG_RX_LEN, 2), s->clk, rx_decim(s), 0);
        }
        /* test hook: start STS 0x38 near its wrap */
        s->rx.bursts = s->rx_bursts_start;
        for (int ch = 0; ch < s->nrx && !s->pfb.on; ch++) {
            rx_rebuild(s, ch);
        }
        if (s->log_regs) {
            qemu_log("web888-pl: RX start ring 0x%08x bursts %u r2 %u "
                     "(%.1f S/s, %d ch)\n", s->rx.addr, s->rx.nbursts,
                     s->r2, s->fs / s->rx.decim, s->nrx);
        }
    }
    for (int w = 0; w < WEB888_NWF && !s->pfb.on; w++) {
        uint16_t bit = w ? CTRL_WF1 : CTRL_WF0;
        if (fall & bit) {
            s->wf[w].run = false;
        }
        if (rise & bit) {
            /* CFG 0x9e bit n: 1 = one-shot (plain WF_START), 0 = continuous */
            bool cont = !(cfg_get(s, CFG_WF_MODE, 2) & (1u << w));
            wf_rebuild(s, w);
            stream_start(&s->wf[w], cfg_get(s, wf_addr_off[w], 4),
                         cfg_get(s, wf_len_off[w], 2),
                         s->clk, s->wf_decim[w],
                         cont ? 0 : WF_ONESHOT_SAMPLES);
            if (s->log_regs) {
                qemu_log("web888-pl: WF%d start ring 0x%08x decim %u %s\n",
                         w, s->wf[w].addr, s->wf_decim[w],
                         cont ? "continuous" : "one-shot");
            }
        }
    }
    if (fall & CTRL_PPS) {
        s->pps_en = false;
        s->pps_armed = false;
        memset(&s->stamp, 0, sizeof(s->stamp));
    }
    if (rise & CTRL_PPS) {
        s->pps_en = true;
        s->pps_armed = false;
        s->pps_count = 0;
        s->pps_head = 0;
    }
    pl_schedule(s);
}

/* ------------------------------------------------------------------ MMIO */

static uint64_t cfg_read(void *opaque, hwaddr addr, unsigned size)
{
    Web888PLState *s = opaque;
    return cfg_get(s, addr, size);
}

static void cfg_write(void *opaque, hwaddr addr, uint64_t val, unsigned size)
{
    Web888PLState *s = opaque;
    uint16_t old = cfg_get(s, CFG_CTRL, 2);
    uint16_t pold = cfg_get(s, CFG_PFB_CTRL, 2);

    if (s->log_regs) {
        qemu_log("web888-pl: cfg[0x%02x] <- 0x%" PRIx64 " (%u)\n",
                 (unsigned)addr, val, size);
    }
    if (addr >= WEB888_CFG_BYTES) {
        return;
    }
    /* stage the write: let due samples finish with the old parameters */
    pl_update(s);
    for (unsigned i = 0; i < size && addr + i < WEB888_CFG_BYTES; i++) {
        s->cfg[addr + i] = val >> (8 * i);
    }

    hwaddr end = addr + size;
    if (addr < CFG_CTRL + 2) {
        uint16_t ctrl = cfg_get(s, CFG_CTRL, 2);
        if (ctrl != old) {
            ctrl_changed(s, old, ctrl);
        }
    }
    if (s->pfb.on) {
        uint16_t ctrl = cfg_get(s, CFG_PFB_CTRL, 2);
        if (ctrl != pold) {
            pfb_ctrl_changed(s, pold, ctrl);
        }
        return;
    }
    /* RX NCO words: retune on the fly */
    for (int ch = 0; ch < s->nrx; ch++) {
        hwaddr o = CFG_RX_NCO + 8 * ch;
        if (addr < o + 8 && end > o) {
            rx_rebuild(s, ch);
        }
    }
    for (int w = 0; w < WEB888_NWF; w++) {
        hwaddr o = wf_nco_off[w];
        if (addr < o + 12 && end > o) {
            unsigned d_old = s->wf_decim[w];
            wf_rebuild(s, w);
            if (s->wf[w].run && s->wf_decim[w] != d_old) {
                /* new rate: restart the timebase, keep the ring position */
                s->wf[w].decim = s->wf_decim[w];
                s->wf[w].t0 = s->clk;
                s->wf[w].samples = 0;
            }
        }
    }
}

static uint32_t sts_word(Web888PLState *s, unsigned w)
{
    switch (w) {
    case 0x00 / 4:
        return s->sig;
    case 0x04 / 4:
        return (s->rx.ptr & 0xffff) | (s->wf[0].ptr & 0xffff) << 16;
    case 0x08 / 4:
        return (s->wf[1].ptr & 0xffff) | (s->pps_count & 0xffff) << 16;
    case 0x0C / 4:
        return s->dna & 0xffffffff;
    case 0x10 / 4:
        return (s->dna >> 32) & 0x1ffffff;
    case 0x14 / 4:
        return s->pps_last;
    case 0x18 / 4:
        return s->build_id;
    case 0x1C / 4:
        return 0;                       /* ADC overflow counter */
    case 0x20 / 4: {
        uint32_t f = 0;
        f |= s->rx.ovf ? 1 << 0 : 0;
        f |= s->wf[0].ovf ? 1 << 1 : 0;
        f |= s->wf[1].ovf ? 1 << 2 : 0;
        f |= s->rx.bresp_err ? 1 << 4 : 0;
        f |= s->wf[0].bresp_err ? 1 << 5 : 0;
        f |= s->wf[1].bresp_err ? 1 << 6 : 0;
        f |= 1 << 8;                    /* PLL locked */
        f |= 1 << 9;                    /* DNA valid */
        f |= s->rx.run ? 1 << 10 : 0;
        f |= s->wf[0].run ? 1 << 11 : 0;
        f |= s->wf[1].run ? 1 << 12 : 0;
        return f | (uint32_t)s->unlocks << 16;
    }
    case 0x24 / 4: {
        double a = 0;
        for (int t = 0; t < s->ntones; t++) {
            a += pow(10.0, s->tones[t].dbfs / 20.0);
        }
        a *= 32767.0 * s->gain;
        return a > 32767 ? 32767 : (uint32_t)a;
    }
    case 0x28 / 4:
    case 0x2C / 4: {
        uint64_t c = clk_at(s, qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL)) -
                     s->count0;
        return w == 0x28 / 4 ? (uint32_t)c : (uint32_t)(c >> 32);
    }
    case 0x30 / 4:
        return s->rx.frames;
    case 0x34 / 4:
        return s->rx.drops;
    case 0x38 / 4:
        return s->rx.bursts;
    case 0x3C / 4:
        return (s->wf[0].bursts & 0xffff) | (s->wf[1].bursts & 0xffff) << 16;
    case 0x5C / 4:
        return s->stamp.seq;
    case 0x60 / 4:
        return s->stamp.sample;
    case 0x64 / 4:
        return s->stamp.sample >> 32;
    case 0x68 / 4:
    case 0x70 / 4:
        return s->stamp.frames[w / 2 - 0x68 / 8];
    case 0x6C / 4:
    case 0x74 / 4:
        return s->stamp.phase[w / 2 - 0x68 / 8];
    default:
        return s->pfb.on && w >= 0x40 / 4 ? pfb_sts(s, 4 * w) : 0;
    }
}

static uint64_t sts_read(void *opaque, hwaddr addr, unsigned size)
{
    Web888PLState *s = opaque;
    uint64_t v = 0;

    if ((addr >= 0x04 && addr < 0x0C) || (addr >= 0x40 && addr < 0x60) ||
        (addr >= 0x78 && addr < 0x7C)) {
        /* pointer poll: bring the rings (and the stamp) up to date first */
        pl_update(s);
    }
    for (unsigned i = 0; i < size; i++) {
        hwaddr a = addr + i;
        if (a < WEB888_STS_BYTES) {
            uint32_t w = sts_word(s, a / 4);
            v |= (uint64_t)((w >> (8 * (a & 3))) & 0xff) << (8 * i);
        }
    }
    return v;
}

static void sts_write(void *opaque, hwaddr addr, uint64_t val, unsigned size)
{
    qemu_log_mask(LOG_GUEST_ERROR, "web888-pl: write to STS 0x%x ignored\n",
                  (unsigned)addr);
}

static uint64_t pps_read(void *opaque, hwaddr addr, unsigned size)
{
    Web888PLState *s = opaque;
    uint32_t v = 0;

    pl_update(s);
    if (s->pps_count) {
        v = s->pps_fifo[s->pps_head];
        s->pps_head = (s->pps_head + 1) % WEB888_PPS_DEPTH;
        s->pps_count--;
    }
    return v;
}

static void pps_write(void *opaque, hwaddr addr, uint64_t val, unsigned size)
{
}

static const MemoryRegionOps cfg_ops = {
    .read = cfg_read,
    .write = cfg_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 1, .max_access_size = 8, .unaligned = true },
    .impl = { .min_access_size = 1, .max_access_size = 8, .unaligned = true },
};

static const MemoryRegionOps sts_ops = {
    .read = sts_read,
    .write = sts_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 1, .max_access_size = 8, .unaligned = true },
    .impl = { .min_access_size = 1, .max_access_size = 8, .unaligned = true },
};

static const MemoryRegionOps pps_ops = {
    .read = pps_read,
    .write = pps_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 1, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};

/* ------------------------------------------- the ADC clock, bitstreams */

/* The tones' phase steps at this ADC rate, their phases kept. */
static void tones_rate(Web888PLState *s)
{
    for (int t = 0; t < s->ntones; t++) {
        Web888Tone *tn = &s->tones[t];
        uint64_t old = tn->w;

        tn->w = from_turns(tn->f_hz / s->fs);
        tn->ph += (old - tn->w) * (s->clk - s->pfb.clk0);
    }
}

static void adc_rate(Web888PLState *s, double hz)
{
    double was = s->fs;
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);

    if (hz == was) {
        return;
    }
    pl_update(s);
    s->clk_base = s->clk = clk_at(s, now);
    s->clk_t0_ns = now;
    s->fs = hz;
    if (fabs(hz / was - 1) > 1e-3) {
        /* the core's PLL lost it and locked again */
        s->unlocks += s->unlocks < 0xffff;
        s->count0 = s->clk;
    }
    if (s->log_regs) {
        qemu_log("web888-pl: ADC clock %.3f Hz\n", hz);
    }
    tones_rate(s);
    if (s->pfb.on) {
        rebuild_all(s);
        return;
    }
    for (int ch = 0; ch < s->nrx; ch++) {
        Web888Chan old = s->rxch[ch];

        rx_rebuild(s, ch);
        /* a trim moves the frequencies, not the phases */
        for (int i = 0; i < old.nlines && i < s->rxch[ch].nlines; i++) {
            s->rxch[ch].lines[i].pr = old.lines[i].pr;
            s->rxch[ch].lines[i].pi = old.lines[i].pi;
        }
    }
    for (int n = 0; n < WEB888_NWF; n++) {
        wf_rebuild(s, n);
    }
}

static void adc_in_changed(void *opaque, ClockEvent event)
{
    Web888PLState *s = opaque;
    uint64_t period = clock_get(s->adc_in);

    if (period) {
        /* the period's unit is 2^-32 ns: 0.03 ppb of 122.88 MHz */
        adc_rate(s, 1e9 * 4294967296.0 / period * (1.0 + s->adc_ppb * 1e-9));
    }
}

/* A bitstream starts up: registers and streams as after power-on. */
static void pl_configure(Web888PLState *s, uint32_t sig)
{
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);

    s->sig = sig;
    s->nrx = sig & 0xf;
    memset(s->cfg, 0, sizeof(s->cfg));
    memset(&s->rx, 0, sizeof(s->rx));
    memset(s->wf, 0, sizeof(s->wf));
    memset(&s->stamp, 0, sizeof(s->stamp));
    s->r2 = 40;
    s->pps_en = false;
    s->pps_armed = false;
    s->pps_count = 0;
    s->pps_head = 0;
    s->pps_last = 0;
    s->unlocks = 0;
    s->clk = clk_at(s, now);
    s->count0 = s->clk;
    for (int t = 0; t < s->ntones; t++) {
        s->tones[t].ph = 0;
    }
    pfb_reset(s, s->clk);
    tones_rate(s);
    rebuild_all(s);
}

/* The configuration port's data (web888.c, from the devcfg model). */
void web888_pl_bits(void *opaque, uint32_t addr, uint32_t len, bool last)
{
    Web888PLState *s = opaque;
    g_auto(GStrv) list = NULL;
    const char *sum;
    uint8_t buf[4096];

    if (!s->bitstreams || !*s->bitstreams) {
        return;
    }
    if (!s->bits) {
        s->bits = g_checksum_new(G_CHECKSUM_SHA256);
    }
    while (len) {
        uint32_t n = MIN(len, sizeof(buf));

        address_space_read(&address_space_memory, addr,
                           MEMTXATTRS_UNSPECIFIED, buf, n);
        g_checksum_update(s->bits, buf, n);
        addr += n;
        len -= n;
    }
    if (!last) {
        return;
    }
    sum = g_checksum_get_string(s->bits);
    list = g_strsplit(s->bitstreams, ",", -1);
    for (int i = 0; list[i]; i++) {
        g_auto(GStrv) f = g_strsplit(list[i], "=", 2);

        if (f[0] && f[1] && !g_ascii_strcasecmp(f[0], sum)) {
            pl_configure(s, strtoul(f[1], NULL, 0));
            qemu_log("web888-pl: bitstream %.12s: signature 0x%08x\n", sum,
                     s->sig);
            sum = NULL;
            break;
        }
    }
    if (sum) {
        qemu_log("web888-pl: unknown bitstream %s: still 0x%08x\n", sum,
                 s->sig);
    }
    g_checksum_free(s->bits);
    s->bits = NULL;
}

/* ---------------------------------------------------------- GPIO inputs */

static void gpio_in(void *opaque, int n, int level)
{
    Web888PLState *s = opaque;
    bool old = s->gpio_in[n];

    s->gpio_in[n] = level;
    if (n == WEB888_GPIO_IN_ATT_LATCH && !old && level) {
        /* latch rising: the last 8 bits clocked in are the code */
        if (s->att_bits >= 6) {
            double g;
            s->att_code = s->att_shift;
            g = pow(10.0, -(s->att_code & 0x3f) * 0.5 / 20.0);
            if (g != s->gain) {
                pl_update(s);
                s->gain = g;
                rebuild_all(s);
            }
            if (s->log_regs) {
                qemu_log("web888-pl: attenuator code 0x%02x (%.1f dB)\n",
                         s->att_code, (s->att_code & 0x3f) * 0.5);
            }
        }
        s->att_bits = 0;
        s->att_shift = 0;
    } else if (n == WEB888_GPIO_IN_ATT_CLK && !old && level) {
        s->att_shift = (s->att_shift << 1) |
                       (s->gpio_in[WEB888_GPIO_IN_ATT_DATA] ? 1 : 0);
        s->att_bits++;
    }
}

/* ---------------------------------------------------------------- setup */

static void parse_scene(Web888PLState *s, Error **errp)
{
    s->ntones = 0;
    if (!s->scene || !*s->scene) {
        return;
    }
    g_auto(GStrv) items = g_strsplit(s->scene, ",", -1);
    for (int i = 0; items[i]; i++) {
        char *it = g_strstrip(items[i]);
        if (!*it) {
            continue;
        }
        g_auto(GStrv) f = g_strsplit(it, ":", -1);
        int nf = g_strv_length(f);
        bool keyed = nf == 3 && !strcmp(f[2], "pps");
        if (nf < 2 || nf > 4) {
            error_setg(errp, "web888-pl: bad scene item '%s' "
                       "(want freq:dBFS[:am_hz[:depth]] or freq:dBFS:pps)",
                       it);
            return;
        }
        double fc = g_ascii_strtod(f[0], NULL);
        double db = g_ascii_strtod(f[1], NULL);
        int need = nf >= 3 && !keyed ? 3 : 1;
        if (s->ntones + need > WEB888_MAX_TONES) {
            error_setg(errp, "web888-pl: too many tones (max %d)",
                       WEB888_MAX_TONES);
            return;
        }
        s->tones[s->ntones++] = (Web888Tone){ fc, db, keyed };
        s->has_keyed |= keyed;
        if (need == 3) {
            /* AM: carrier plus two sidebands at depth/2 each */
            double fm = g_ascii_strtod(f[2], NULL);
            double depth = nf == 4 ? g_ascii_strtod(f[3], NULL) : 0.5;
            double sb = db + 20.0 * log10(depth / 2.0);
            s->tones[s->ntones++] = (Web888Tone){ fc - fm, sb };
            s->tones[s->ntones++] = (Web888Tone){ fc + fm, sb };
        }
    }
}

static void web888_pl_realize(DeviceState *dev, Error **errp)
{
    Web888PLState *s = WEB888_PL(dev);
    Error *err = NULL;

    s->nrx = s->signature & 0xf;
    if (SIG_PFB(s->signature) != 1 &&
        (s->nrx < 1 || s->nrx > WEB888_MAX_RX)) {
        error_setg(errp, "web888-pl: signature 0x%08x: RX channel count %d "
                   "not in 1..%d", s->signature, s->nrx, WEB888_MAX_RX);
        return;
    }
    if (!s->adc_hz) {
        error_setg(errp, "web888-pl: adc-hz must be > 0");
        return;
    }
    if (!s->tick_us) {
        s->tick_us = 2000;
    }
    s->fs = s->adc_hz * (1.0 + s->adc_ppb * 1e-9);
    if (!s->scene) {
        s->scene = g_strdup(WEB888_DEFAULT_SCENE);
    }
    if (!s->noise) {
        s->noise = g_strdup(WEB888_DEFAULT_NOISE);
    }
    parse_scene(s, &err);
    if (err) {
        error_propagate(errp, err);
        return;
    }
    s->has_noise = s->noise && *s->noise;
    if (s->has_noise) {
        s->noise_dbfs_hz = g_ascii_strtod(s->noise, NULL);
    }
    s->rng = s->seed ? s->seed : 1;
    pfb_tables(s);
    s->timer = timer_new_ns(QEMU_CLOCK_VIRTUAL, pl_tick, s);
}

static void web888_pl_reset_hold(Object *obj, ResetType type)
{
    Web888PLState *s = WEB888_PL(obj);
    int64_t now = qemu_clock_get_ns(QEMU_CLOCK_VIRTUAL);

    s->gain = 1.0;
    s->att_bits = 0;
    s->fs = s->adc_hz * (1.0 + s->adc_ppb * 1e-9);
    s->clk_base = 0;
    s->clk_t0_ns = now;
    s->pps_level = false;
    memset(s->pps_clk, 0, sizeof(s->pps_clk));
    if (s->pps_utc) {
        s->pps_next_ns = INT64_MAX;     /* pl_tick */
    } else {
        s->pps_next_ns = now + NANOSECONDS_PER_SECOND;
    }
    pl_configure(s, s->signature);
    if (s->timer) {
        pl_schedule(s);
    }
}

static void web888_pl_init(Object *obj)
{
    Web888PLState *s = WEB888_PL(obj);
    SysBusDevice *sbd = SYS_BUS_DEVICE(obj);

    memory_region_init_io(&s->cfg_mr, obj, &cfg_ops, s, "web888.cfg",
                          WEB888_WIN_SIZE);
    memory_region_init_io(&s->sts_mr, obj, &sts_ops, s, "web888.sts",
                          WEB888_WIN_SIZE);
    memory_region_init_io(&s->pps_mr, obj, &pps_ops, s, "web888.pps",
                          WEB888_WIN_SIZE);
    sysbus_init_mmio(sbd, &s->cfg_mr);
    sysbus_init_mmio(sbd, &s->sts_mr);
    memory_region_init_io(&s->ev_mr, obj, &ev_ops, s, "web888.ev",
                          WEB888_WIN_SIZE);
    sysbus_init_mmio(sbd, &s->pps_mr);
    sysbus_init_mmio(sbd, &s->ev_mr);
    s->adc_in = qdev_init_clock_in(DEVICE(obj), "adc", adc_in_changed, s,
                                   ClockUpdate);
    for (int i = 0; i < 4; i++) {
        sysbus_init_irq(sbd, &s->irq[i]);
    }
    qdev_init_gpio_out_named(DEVICE(obj), &s->pps_out, "pps", 1);
    qdev_init_gpio_in(DEVICE(obj), gpio_in, WEB888_GPIO_IN_NUM);
}

static const Property web888_pl_props[] = {
    DEFINE_PROP_UINT32("signature", Web888PLState, signature, 0x0E5D020C),
    DEFINE_PROP_UINT64("dna", Web888PLState, dna, 0x0123456789ABCDULL),
    DEFINE_PROP_UINT32("build-id", Web888PLState, build_id, 0x20261016),
    DEFINE_PROP_UINT64("adc-hz", Web888PLState, adc_hz, 122880000),
    DEFINE_PROP_INT32("adc-ppb", Web888PLState, adc_ppb, 0),
    DEFINE_PROP_STRING("scene", Web888PLState, scene),
    DEFINE_PROP_STRING("noise", Web888PLState, noise),
    DEFINE_PROP_UINT32("tick-us", Web888PLState, tick_us, 2000),
    DEFINE_PROP_BOOL("pps", Web888PLState, pps_present, true),
    DEFINE_PROP_BOOL("pps-utc", Web888PLState, pps_utc, true),
    DEFINE_PROP_STRING("bitstreams", Web888PLState, bitstreams),
    DEFINE_PROP_UINT32("wf-cont-max", Web888PLState, wf_cont_max, 4000000),
    DEFINE_PROP_UINT32("rx-bursts-start", Web888PLState, rx_bursts_start, 0),
    DEFINE_PROP_UINT64("seed", Web888PLState, seed, 1),
    DEFINE_PROP_BOOL("log", Web888PLState, log_regs, false),
};

static const VMStateDescription vmstate_web888_pl = {
    .name = TYPE_WEB888_PL,
    .unmigratable = 1,
};

static void web888_pl_class_init(ObjectClass *klass, const void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);
    ResettableClass *rc = RESETTABLE_CLASS(klass);

    dc->desc = "Web-888 SDR programmable logic (synthetic DDC)";
    dc->realize = web888_pl_realize;
    dc->vmsd = &vmstate_web888_pl;
    rc->phases.hold = web888_pl_reset_hold;
    device_class_set_props(dc, web888_pl_props);
}

static const TypeInfo web888_pl_info = {
    .name = TYPE_WEB888_PL,
    .parent = TYPE_SYS_BUS_DEVICE,
    .instance_size = sizeof(Web888PLState),
    .instance_init = web888_pl_init,
    .class_init = web888_pl_class_init,
};

static void web888_pl_register_types(void)
{
    type_register_static(&web888_pl_info);
}

type_init(web888_pl_register_types)
