/*
 * The channelizer build of the Web-888 PL (signature 0x0E5D2010 for HF,
 * 0x0E5D2110 for VHF), part of web888_pl.c.
 *
 * After hw/fpga/doc/register-map.md and hw/docs/channelizer.md §3.7-3.10
 * in web888-ng-hw: 2048 bins, a frame every 2048 ADC clocks, and
 *
 *   bins   the selected bins of every frame       (CFG 0xA0 bit 0)
 *   power  |X|^2 of all bins summed over a line   (bit 1)
 *   zoom   jobs' power spectra on the power ring  (bit 2)
 *   tuner  32 receivers at 12 kS/s from the bins, on the RX ring (64 from
 *          2026-12-24: 0x0E5D4010, 0x0E5D4110)
 *   capture  the raw ADC samples around a trigger   (bit 3; with 64 users)
 *
 * Nothing runs at the ADC's rate. The scene is a sum of tones, and what a
 * tone gives in each output has a closed form: frame m of bin k is
 *
 *   X_k[m] = A H(t) exp(2 pi j (phase(2048 m) - k m / 2 - t (L - 1) / 2))
 *
 * with phase(n) the tone's at ADC sample n (turns), t = its frequency less
 * the bin's (turns a sample), H the prototype's response (L = 45056 taps).
 * All outputs use it, so they agree with each other, bins with their
 * neighbours, in level, frequency and phase. Noise is drawn per output
 * at the right density; it is white within a bin, not shaped by H.
 *
 * Not modelled: rounding and clipping inside the datapath, the bins' stop
 * band (tones beyond 45 kHz of a bin's centre leave nothing), the RF
 * switch (a tone lands wherever the ADC clock folds it).
 *
 * Copyright (c) 2026 web888-ng contributors
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#define PFB_M           4096            /* branches: bins are fs / M apart */
#define PFB_D           2048            /* ADC clocks a frame */
#define PFB_T           11              /* prototype taps a branch */
#define PFB_L           (PFB_M * PFB_T)
#define PFB_LAST_BIN    (WEB888_PFB_BINS - 1)   /* can't be selected */
#define PFB_FS          16777216.0      /* 2^24: a full-scale sine's bin */
#define TUNE_TAPS       120
/*
 * ADC clocks from a frame's last sample to its header, and from there to
 * the tuner's frame of it: as the server takes them (web888_radio's
 * PFB_DELAY_CLOCKS, TUNER_PASS_CLOCKS). Estimates there, so a
 * wrong one doesn't show here.
 */
#define PFB_LATENCY     2048
#define TUNE_LATENCY(p) ((p)->users * TUNE_TAPS + (p)->users + 16)

#define PCTRL_BINS      (1 << 0)
#define PCTRL_POWER     (1 << 1)
#define PCTRL_ZOOM      (1 << 2)
#define PCTRL_CAP       (1 << 3)
#define PCTRL_CAP_NOW   (1 << 9)

#define CFG_PFB_CTRL    0xA0
#define CFG_BINS_ADDR   0xA4
#define CFG_BINS_LEN    0xA8
#define CFG_POWER_FR    0xAA
#define CFG_POWER_ADDR  0xAC
#define CFG_POWER_LEN   0xB0
#define CFG_CAP_ADDR    0xB4
#define CFG_CAP_LEN     0xB8
#define CFG_CAP_POST    0xBA
#define CFG_CAP_LEVEL   0xBC

#define EV_TUNE         64
#define EV_ZOOM         128

#define HDR(type, sub, tag, n) \
    (0x5042ULL << 48 | (uint64_t)(type) << 44 | (uint64_t)(sub) << 40 | \
     (uint64_t)(tag) << 32 | (uint32_t)(n))

/* ------------------------------------------------------------- filters */

static double bessel_i0(double x)
{
    double sum = 1, t = 1;

    for (int k = 1; k < 200 && t > sum * 1e-17; k++) {
        t *= (x / (2 * k)) * (x / (2 * k));
        sum += t;
    }
    return sum;
}

/* A Kaiser-windowed low-pass of n taps, cutoff fc (cycles a sample),
 * unity gain at DC. */
static void lowpass(double *h, int n, double fc, double atten_db)
{
    double beta = 0.1102 * (atten_db - 8.7), sum = 0;
    double mid = (n - 1) / 2.0;

    for (int i = 0; i < n; i++) {
        double t = i - mid, r = t / mid;
        double s = t == 0 ? 2 * fc : sin(2 * M_PI * fc * t) / (M_PI * t);

        h[i] = s * bessel_i0(beta * sqrt(MAX(0.0, 1 - r * r)));
        sum += h[i];
    }
    for (int i = 0; i < n; i++) {
        h[i] /= sum;
    }
}

/* The response of a symmetric filter at f (cycles a sample), its delay
 * taken out: a real number. */
static double response(const double *h, int n, double f)
{
    double c = cos(M_PI * f), cd = cos(2 * M_PI * f);
    double prev = c, sum = 0;

    /* cos(2 pi f (j + 1/2)) by recursion, from the middle outwards */
    for (int j = 0; j < n / 2; j++) {
        double next = 2 * cd * c - prev;

        sum += 2 * h[n / 2 + j] * c;
        prev = c;
        c = next;
    }
    return sum;
}

/* H at an offset from the bin's centre, in bins (30 kHz at HF). */
static double bin_response(const Web888Pfb *p, double bins)
{
    double x = fabs(bins) / PFB_H_SPAN * (PFB_H_POINTS - 1);
    int i = x;

    if (i >= PFB_H_POINTS - 1) {
        return 0;
    }
    return p->h[i] + (p->h[i + 1] - p->h[i]) * (x - i);
}

static void pfb_tables(Web888PLState *s)
{
    Web888Pfb *p = &s->pfb;
    g_autofree double *h = g_new(double, PFB_L);

    /* flat to 21 kHz, stop from 39 kHz at 122.88 MHz; 100 dB */
    lowpass(h, PFB_L, 30e3 / 122.88e6, 100);
    for (int i = 0; i < PFB_H_POINTS; i++) {
        p->h[i] = response(h, PFB_L,
                           PFB_H_SPAN * i / (PFB_H_POINTS - 1) / PFB_M);
    }
    /* the tuner's: pass 4.8 kHz, stop 7.2 kHz, at 60 and at 48 kS/s */
    lowpass(p->ht[0], TUNE_TAPS, 6e3 / 60e3, 76);
    lowpass(p->ht[1], TUNE_TAPS, 6e3 / 48e3, 87);
    for (int i = 0; i < PFB_ZMAX; i++) {
        double a = 2 * M_PI * i / PFB_ZMAX;

        p->win[i] = 0.35875 - 0.48829 * cos(a) + 0.14128 * cos(2 * a) -
                    0.01168 * cos(3 * a);
        p->tw[i][0] = cos(a);
        p->tw[i][1] = -sin(a);
    }
    /* noise: unit variance a component, and its power summed */
    p->nsum[0] = 0;
    for (int i = 0; i < PFB_NOISE; i++) {
        double a, b;

        rng_gauss2(s, &a, &b);
        p->noise[i][0] = a;
        p->noise[i][1] = b;
        p->nsum[i + 1] = p->nsum[i] + a * a + b * b;
    }
}

/* --------------------------------------------------------------- tones */

static double turns(uint64_t phase)
{
    return (double)(int64_t)phase / TWO64;
}

static uint64_t from_turns(double t)
{
    t -= floor(t);
    return t >= 1.0 ? 0 : (uint64_t)(t * TWO64);
}

/* How much of a keyed tone is there at ADC clock `clk`: a second's first
 * 100 ms at 15 %, as DCF77's; the edges `ramp` clocks wide. */
static double key_level(const Web888PLState *s, double clk, double ramp)
{
    double lev = 1;

    for (int i = 0; i < WEB888_PPS_CLKS; i++) {
        double d, in;

        if (!s->pps_clk[i]) {
            continue;
        }
        d = clk - (double)s->pps_clk[i];
        in = MIN(d, 0.1 * s->fs - d) / ramp + 0.5;
        if (in > 0) {
            lev = MIN(lev, 1 - 0.85 * MIN(in, 1.0));
        }
    }
    return lev;
}

/* The tones' lines in the bins, for this scene, gain and ADC rate. */
static void pfb_rebuild(Web888PLState *s)
{
    Web888Pfb *p = &s->pfb;

    p->nlines = 0;
    memset(p->nof, 0, sizeof(p->nof));
    for (int k = 0; k < WEB888_PFB_BINS; k++) {
        p->first[k] = p->nlines;
        for (int t = 0; t < s->ntones; t++) {
            for (int sign = 1; sign >= -1; sign -= 2) {
                const Web888Tone *tn = &s->tones[t];
                uint64_t w = sign * tn->w;
                /* turns a sample from the bin's centre */
                double d = turns(w - ((uint64_t)k << 52));
                double a;
                Web888PfbLine *l;

                if (fabs(d) * PFB_M >= PFB_H_SPAN) {
                    continue;
                }
                a = s->gain * pow(10.0, tn->dbfs / 20.0) *
                    bin_response(p, d * PFB_M);
                if (fabs(a) < 1e-8 || p->nlines == PFB_MAX_LINES) {
                    continue;
                }
                l = &p->lines[p->nlines++];
                l->amp = a;
                l->step = w * PFB_D + ((uint64_t)(k & 1) << 63);
                l->ph = sign * tn->ph + from_turns(-d * (PFB_L - 1) / 2.0);
                l->keyed = tn->keyed;
                p->nof[k]++;
            }
        }
    }
    for (int u = 0; u < WEB888_PFB_USERS; u++) {
        p->user[u].stale = true;
    }
}

/*
 * Frames m .. m + n - 1 of bin k into z[0], z[stride], ... (a full-scale
 * sine: 1).
 */
static void pfb_synth(Web888PLState *s, int k, uint64_t m, int n,
                      double (*z)[2], int stride)
{
    Web888Pfb *p = &s->pfb;
    double sigma = p->sigma;

    if (sigma > 0) {
        for (int i = 0; i < n; ) {
            uint32_t r = rng_next(s) >> 40;

            for (int j = 0; j < 64 && i < n; j++, i++) {
                const float *e = p->noise[(r + j) & (PFB_NOISE - 1)];

                z[i * stride][0] = e[0] * sigma;
                z[i * stride][1] = e[1] * sigma;
            }
        }
    } else {
        for (int i = 0; i < n; i++) {
            z[i * stride][0] = z[i * stride][1] = 0;
        }
    }
    for (int j = 0; j < p->nof[k]; j++) {
        const Web888PfbLine *l = &p->lines[p->first[k] + j];
        double a = 2 * M_PI * turns(l->ph + l->step * m);
        double w = 2 * M_PI * turns(l->step);
        double re = l->amp * cos(a), im = l->amp * sin(a);
        double cr = cos(w), ci = sin(w);

        for (int i = 0; i < n; i++) {
            double x = re * cr - im * ci;
            double g = 1;

            if (l->keyed) {
                g = key_level(s, p->clk0 + (double)(m + i) * PFB_D -
                              (PFB_L - 1) / 2.0, 2 * PFB_D);
            }
            z[i * stride][0] += g * re;
            z[i * stride][1] += g * im;
            im = re * ci + im * cr;
            re = x;
        }
    }
}

/* --------------------------------------------------------------- frames */

/* Frames whose header has left by clock clk (since configuration): the
 * next header's number. */
static uint64_t pfb_frames_at(const Web888Pfb *p, uint64_t clk)
{
    uint64_t c = clk - p->clk0;

    return c < PFB_LATENCY ? 0 : (c - PFB_LATENCY) / PFB_D + 1;
}

/* Tuner outputs (instants dec - 1, 2 dec - 1, ... frames) by clock clk. */
static uint64_t tune_frames_at(const Web888Pfb *p, uint64_t clk)
{
    uint64_t c = clk - p->clk0;
    uint64_t first = (uint64_t)(p->dec - 1) * PFB_D + PFB_LATENCY +
                     TUNE_LATENCY(p);

    return c < first ? 0 : (c - first) / ((uint64_t)p->dec * PFB_D) + 1;
}

static void put64(uint8_t *p, uint64_t v)
{
    put32(p, v);
    put32(p + 4, v >> 32);
}

static uint32_t f32_bits(double x)
{
    union { float f; uint32_t u; } v = { .f = x };

    return v.u;
}

/* a bin's component on the ring: 25 bits, 5 up */
static uint32_t bin_word(double x)
{
    x = rint(x * PFB_FS);
    x = MIN(MAX(x, -PFB_FS), PFB_FS - 1);
    return (uint32_t)(int32_t)x << 5;
}

static void bins_select(Web888Pfb *p)
{
    p->nsel = 0;
    for (int k = 0; k < PFB_LAST_BIN; k++) {
        if (p->mask[p->bank][k / 32] >> (k % 32) & 1) {
            if (p->nsel == WEB888_PFB_SEL) {
                p->truncated = true;
                break;
            }
            p->sel[p->nsel++] = k;
        }
    }
}

#define BINS_BLOCK 64

static uint32_t bins_produce(Web888PLState *s, uint64_t m, uint64_t end)
{
    Web888Pfb *p = &s->pfb;
    Web888Stream *st = &p->bins;
    size_t fb = 8 * (1 + p->nsel);
    uint64_t fit = (uint64_t)st->nbursts * BURST / fb;
    uint32_t bursts = 0;

    if (end - m > fit) {
        /* a ring behind: the header numbers show the gap */
        st->drops += end - m - fit;
        st->ovf = true;
        m = end - fit;
    }
    while (m < end) {
        int n = MIN(end - m, BINS_BLOCK);
        uint8_t *b = p->buf;

        for (int j = 0; j < p->nsel; j++) {
            pfb_synth(s, p->sel[j], m, n, p->z + j, WEB888_PFB_SEL);
        }
        for (int i = 0; i < n; i++) {
            put64(b, HDR(1, p->gen, 0, m + i));
            b += 8;
            for (int j = 0; j < p->nsel; j++) {
                const double *z = p->z[i * WEB888_PFB_SEL + j];

                put32(b, bin_word(z[0]));
                put32(b + 4, bin_word(z[1]));
                b += 8;
            }
        }
        bursts += stream_put(st, p->buf, b - p->buf);
        st->frames += n;
        m += n;
    }
    return bursts;
}

/* One bin's |X|^2 summed over the n frames from m, in 25-bit bins'
 * units. */
static double bin_power(Web888PLState *s, int k, uint64_t m, uint32_t n)
{
    Web888Pfb *p = &s->pfb;
    double sum = 0;

    if (!p->nof[k]) {
        uint32_t r, rest = n % PFB_NOISE;

        if (p->sigma <= 0) {
            return 0;
        }
        r = rng_next(s) >> 48;
        sum = (n / PFB_NOISE) * p->nsum[PFB_NOISE];
        if (r + rest <= PFB_NOISE) {
            sum += p->nsum[r + rest] - p->nsum[r];
        } else {
            sum += p->nsum[PFB_NOISE] - p->nsum[r] +
                   p->nsum[r + rest - PFB_NOISE];
        }
        return sum * p->sigma * p->sigma * PFB_FS * PFB_FS;
    }
    while (n) {
        double z[256][2];
        int c = MIN(n, 256);

        pfb_synth(s, k, m, c, z, 1);
        for (int i = 0; i < c; i++) {
            sum += z[i][0] * z[i][0] + z[i][1] * z[i][1];
        }
        m += c;
        n -= c;
    }
    return sum * PFB_FS * PFB_FS;
}

static uint32_t power_line(Web888PLState *s)
{
    Web888Pfb *p = &s->pfb;
    uint8_t *b = p->buf;

    for (int k = 0; k < WEB888_PFB_BINS; k++) {
        if (k % 128 == 0) {
            put64(b, HDR(2, k / 128, 0, p->line));
            b += 8;
        }
        put32(b, f32_bits(bin_power(s, k, p->line_start, p->line_frames)));
        b += 4;
    }
    p->power.frames += 16;      /* counted in chunks */
    return stream_put(&p->power, p->buf, b - p->buf);
}

/* ---------------------------------------------------------------- zoom */

/* In-place radix-2 FFT of n = 2^logn points. */
static void fft(const Web888Pfb *p, double (*z)[2], int logn)
{
    int n = 1 << logn;

    for (int i = 0, j = 0; i < n; i++) {
        if (i < j) {
            double t0 = z[i][0], t1 = z[i][1];

            z[i][0] = z[j][0];
            z[i][1] = z[j][1];
            z[j][0] = t0;
            z[j][1] = t1;
        }
        for (int b = n >> 1; b && (j ^= b) < b; b >>= 1) {
            /* the bit-reversed counter's carry */
        }
    }
    for (int len = 2; len <= n; len <<= 1) {
        int step = PFB_ZMAX / len;

        for (int i = 0; i < n; i += len) {
            for (int j = 0; j < len / 2; j++) {
                const double *w = p->tw[j * step];
                double *a = z[i + j], *c = z[i + j + len / 2];
                double r = c[0] * w[0] - c[1] * w[1];
                double q = c[0] * w[1] + c[1] * w[0];

                c[0] = a[0] - r;
                c[1] = a[1] - q;
                a[0] += r;
                a[1] += q;
            }
        }
    }
}

/* A captured job's points, ready to go out as chunks. */
static void zoom_compute(Web888PLState *s, Web888Zoom *z)
{
    Web888Pfb *p = &s->pfb;
    int n = 1 << z->logn;
    double full = 2097152.0 * (1 << z->shift);  /* 22 bits after the shift */
    double (*x)[2] = p->z;

    z->npoints = 0;
    z->sat = false;
    for (int b = 0; b < z->bins; b++) {
        pfb_synth(s, z->k0 + b, z->start, n, x, 1);
        for (int i = 0; i < n; i++) {
            double w = p->win[i * (PFB_ZMAX / n)] * PFB_FS;

            z->sat |= fabs(x[i][0]) * PFB_FS >= full ||
                      fabs(x[i][1]) * PFB_FS >= full;
            x[i][0] *= w;
            x[i][1] *= w;
        }
        fft(p, x, z->logn);
        for (int j = -n / 4; j < n / 4; j++) {
            const double *v = x[j & (n - 1)];

            z->points[z->npoints++] = v[0] * v[0] + v[1] * v[1];
        }
    }
    z->chunks = DIV_ROUND_UP(z->npoints, 128);
    z->sent = 0;
    z->ready = true;
}

static uint32_t zoom_chunk(Web888PLState *s, Web888Zoom *z)
{
    Web888Pfb *p = &s->pfb;
    uint8_t *b = p->buf;
    int i = z->sent * 128, end = MIN(i + 128, z->npoints);

    put64(b, HDR(3, z->sent, z->tag, (uint32_t)z->sat << 31 |
                 (z->chunks - 1) << 16 | (z->start & 0xffff)));
    b += 8;
    for (; i < end; i++) {
        put32(b, f32_bits(z->points[i]));
        b += 4;
    }
    z->sent++;
    return stream_put(&p->power, p->buf, b - p->buf);
}

static void zoom_clear(Web888Pfb *p)
{
    p->nqueue = 0;
    p->q_ovf = false;
    p->bad_job = false;
    p->njobs = 0;
}

/* The queue's head into its context(s), if they are free and its first
 * frame has begun. */
static void zoom_dispatch(Web888PLState *s, uint64_t frames)
{
    Web888Pfb *p = &s->pfb;

    while (p->nqueue) {
        uint32_t w = p->queue[0];
        Web888Zoom z = {
            .tag = w >> 26, .shift = w >> 23 & 7, .logn = w >> 19 & 15,
            .bins = (w >> 11 & 255) + 1, .k0 = w & 2047,
            .start = p->queue_frame[0],
        };
        bool bad = z.logn < 3 || z.logn > 11 || z.bins << z.logn > 4096 ||
                   z.k0 + z.bins > WEB888_PFB_BINS;

        if (!bad) {
            uint32_t size = z.bins << z.logn;
            uint64_t clocks;

            /* two halves of the work RAM: a job over one takes both */
            for (int i = 0; i < p->njobs; i++) {
                if (p->jobs[i].bins << p->jobs[i].logn > 2048 ||
                    size > 2048) {
                    return;
                }
            }
            if (p->njobs == 2) {
                return;
            }
            z.start = MAX(z.start, p->ctx_free);
            if (z.start >= frames) {
                return;
            }
            /* captured, then the one FFT processor: a window pass and
             * logn others, a point a clock */
            clocks = (z.start + (1u << z.logn)) * PFB_D + PFB_LATENCY;
            clocks = MAX(clocks, p->fft_free) + size * (z.logn + 1);
            p->fft_free = clocks;
            z.done = clocks;
            p->jobs[p->njobs++] = z;
        } else {
            p->bad_job = true;
        }
        p->nqueue--;
        memmove(p->queue, p->queue + 1, p->nqueue * sizeof(p->queue[0]));
        memmove(p->queue_frame, p->queue_frame + 1,
                p->nqueue * sizeof(p->queue_frame[0]));
    }
}

/* Results' chunks up to clock `clk` (since configuration). */
static uint32_t zoom_flush(Web888PLState *s, uint64_t clk, uint64_t frames)
{
    Web888Pfb *p = &s->pfb;
    uint32_t bursts = 0;

    for (;;) {
        Web888Zoom *z = &p->jobs[0];

        zoom_dispatch(s, frames);
        /* (jobs leave the one FFT in order) */
        if (!p->njobs || z->done > clk) {
            return bursts;
        }
        if (!z->ready) {
            zoom_compute(s, z);
        }
        bursts += zoom_chunk(s, z);
        z->done += 140;
        if (z->sent == z->chunks) {
            p->ctx_free = (z->done - MIN(z->done, PFB_LATENCY)) / PFB_D + 1;
            p->jobs_done++;
            p->njobs--;
            memmove(p->jobs, p->jobs + 1, p->njobs * sizeof(p->jobs[0]));
        }
    }
}

/* ---------------------------------------------------------- power ring */

static uint32_t power_produce(Web888PLState *s, uint64_t clk)
{
    Web888Pfb *p = &s->pfb;
    uint64_t frames = pfb_frames_at(p, clk), c = clk - p->clk0;
    bool run = p->power.run;
    bool zoom = run && (cfg_get(s, CFG_PFB_CTRL, 2) & PCTRL_ZOOM);
    uint16_t len = cfg_get(s, CFG_POWER_FR, 2);
    uint32_t bursts = 0;

    for (;;) {
        uint64_t end;

        if (!p->line_on) {
            if (!run || !len) {
                p->line_next = frames;
                break;
            }
            p->line_on = true;
            p->line_start = p->line_next;
            p->line_frames = len;
        }
        end = p->line_start + p->line_frames;
        if (end >= frames) {
            break;
        }
        /* a line goes out in its last frame, the results around it */
        if (run) {
            uint32_t fit = p->power.nbursts * BURST / (16 * 65 * 8);

            if (zoom) {
                bursts += zoom_flush(s, (end - 1) * PFB_D + PFB_LATENCY,
                                     frames);
            }
            if ((frames - end) / p->line_frames >= fit) {
                p->power.drops += 16;
                p->power.ovf = true;
            } else {
                bursts += power_line(s);
            }
        }
        p->line++;
        p->line_on = false;
        p->line_next = end;     /* the next begins where it ended */
    }
    if (zoom) {
        /* not into the frame a line goes out in */
        if (p->line_on) {
            c = MIN(c, (p->line_start + p->line_frames - 1) * PFB_D +
                    PFB_LATENCY);
        }
        bursts += zoom_flush(s, c, frames);
    }
    return bursts;
}

/* --------------------------------------------------------------- tuner */

static void user_build(Web888PLState *s, Web888PfbUser *u)
{
    Web888Pfb *p = &s->pfb;
    uint64_t inc = u->inc & MASK48;
    int k = MIN((inc + (1ULL << 35)) >> 36, PFB_LAST_BIN);
    const double *h = p->ht[p->vhf];

    /* the offset's phase step a frame: 32 bits */
    u->pinc = ((inc - ((uint64_t)k << 36)) >> 5) << 32;
    u->nlines = 0;
    u->stale = false;
    if (!u->on) {
        return;
    }
    for (int j = 0; j < p->nof[k] && u->nlines < PFB_USER_LINES; j++) {
        const Web888PfbLine *l = &p->lines[p->first[k] + j];
        double nu = turns(l->step - u->pinc);
        double a = l->amp * response(h, TUNE_TAPS, nu);
        Web888PfbLine *o = &u->lines[u->nlines];

        if (fabs(a) < 1e-8) {
            continue;
        }
        o->amp = a;
        o->step = l->step - u->pinc;
        o->ph = l->ph + u->pinc * u->frame0 +
                from_turns(-nu * (TUNE_TAPS - 1) / 2.0);
        o->keyed = l->keyed;
        u->nlines++;
    }
}

#define TUNE_BLOCK 64

/* The tuner's outputs due by clk, into the RX ring. */
static uint32_t tune_produce(Web888PLState *s, uint64_t clk)
{
    Web888Pfb *p = &s->pfb;
    Web888Stream *st = &s->rx;
    uint64_t end = tune_frames_at(p, clk), q = p->tune_next;
    uint64_t fit = (uint64_t)st->nbursts * BURST / (8 * p->users);
    double sigma = noise_sigma(s, s->fs / (PFB_D * p->dec), RX_SINE_FS);
    uint32_t bursts = 0;

    if (end > q && end - q > fit) {
        st->drops += end - q - fit;
        st->ovf = true;
        q = end - fit;
    }
    while (q < end) {
        int n = MIN(end - q, TUNE_BLOCK);

        memset(p->buf, 0, n * 8 * p->users);
        for (int v = 0; v < p->users; v++) {
            Web888PfbUser *u = &p->user[v];
            uint32_t r = rng_next(s) >> 40;
            uint64_t m = q * p->dec + p->dec - 1;       /* its last frame */
            double z[TUNE_BLOCK][2];

            if (!u->on) {
                continue;
            }
            if (u->stale) {
                user_build(s, u);
            }
            for (int i = 0; i < n; i++) {
                const float *e = p->noise[(r + i) & (PFB_NOISE - 1)];

                z[i][0] = e[0] * sigma;
                z[i][1] = e[1] * sigma;
            }
            for (int j = 0; j < u->nlines; j++) {
                const Web888PfbLine *l = &u->lines[j];
                double a = 2 * M_PI * turns(l->ph + l->step * m);
                double w = 2 * M_PI * turns(l->step * p->dec);
                double re = RX_SINE_FS * l->amp * cos(a);
                double im = RX_SINE_FS * l->amp * sin(a);
                double cr = cos(w), ci = sin(w);

                for (int i = 0; i < n; i++) {
                    double x = re * cr - im * ci, g = 1;

                    if (l->keyed) {
                        g = key_level(s, p->clk0 + (double)
                                      (m + i * p->dec) * PFB_D -
                                      (PFB_L - 1) / 2.0 -
                                      (TUNE_TAPS - 1) / 2.0 * PFB_D,
                                      10 * PFB_D);
                    }
                    z[i][0] += g * re;
                    z[i][1] += g * im;
                    im = re * ci + im * cr;
                    re = x;
                }
            }
            for (int i = 0; i < n; i++) {
                uint8_t *b = p->buf + 8 * (i * p->users + v);

                put32(b, q32(z[i][0]));
                put32(b + 4, q32(z[i][1]));
            }
        }
        bursts += stream_put(st, p->buf, n * 8 * p->users);
        st->frames += n;
        q += n;
    }
    p->tune_next = MAX(p->tune_next, end);
    return bursts;
}

/* ------------------------------------------------- the raw ADC capture */

#define CAP_SAMPLES     (BURST / 2)     /* a burst's */

/*
 * The scene never overflows the ADC, so only the level and software
 * trigger. Nothing is written before the end is known: then the whole ring,
 * as it would lie (a keyed tone at its full level, the noise white).
 */
static void cap_synth(Web888PLState *s, uint64_t clk, double *x)
{
    Web888Pfb *p = &s->pfb;
    double sigma = noise_sigma(s, s->fs / 2, 32767.0);
    /* the same noise each time the same burst is looked at */
    uint32_t e = clk * 0x9E3779B97F4A7C15ULL >> 40;

    for (int i = 0; i < CAP_SAMPLES; i++) {
        x[i] = sigma * p->noise[(e + i) & (PFB_NOISE - 1)][0];
    }
    for (int t = 0; t < s->ntones; t++) {
        const Web888Tone *tn = &s->tones[t];
        double amp = 32767.0 * s->gain * pow(10.0, tn->dbfs / 20.0);
        double a = 2 * M_PI * turns(tn->ph + tn->w * (clk - p->clk0));
        double w = 2 * M_PI * turns(tn->w);

        for (int i = 0; i < CAP_SAMPLES; i++) {
            x[i] += amp * cos(a + w * i);
        }
    }
}

static void cap_trigger(Web888PLState *s, uint64_t clk)
{
    Web888Pfb *p = &s->pfb;
    uint64_t at = clk - p->cap.t0;

    p->cap.trig = clk;
    p->cap.bursts = at / CAP_SAMPLES + 1 + cfg_get(s, CFG_CAP_POST, 2);
    p->cap.state = 2;
}

/* The level: a look at half a millisecond of every update's samples. */
static void cap_level(Web888PLState *s, uint64_t clk)
{
    Web888Pfb *p = &s->pfb;
    uint32_t level = cfg_get(s, CFG_CAP_LEVEL, 2);
    uint64_t end = MIN(clk, p->cap.seen + 65536);

    /* (whole bursts) */
    for (uint64_t c = p->cap.t0 + ROUND_UP(p->cap.seen - p->cap.t0,
                                           CAP_SAMPLES); level && c + CAP_SAMPLES <= end;
         c += CAP_SAMPLES) {
        double x[CAP_SAMPLES];

        cap_synth(s, c, x);
        for (int i = 0; i < CAP_SAMPLES; i++) {
            if (fabs(x[i]) >= level + 1.0) {
                cap_trigger(s, c + i);
                return;
            }
        }
    }
    p->cap.seen = clk;
}

static void cap_update(Web888PLState *s, uint64_t clk)
{
    Web888Pfb *p = &s->pfb;
    uint32_t ring = cfg_get(s, CFG_CAP_LEN, 2) + 1;
    uint32_t base = cfg_get(s, CFG_CAP_ADDR, 4);
    uint64_t first;

    if (p->cap.state == 1) {
        uint64_t n = (clk - p->cap.t0) / CAP_SAMPLES;

        p->cap.at = n % ring;
        p->cap.full = n >= ring;
        cap_level(s, clk);
    }
    if (p->cap.state != 2 ||
        clk < p->cap.t0 + p->cap.bursts * CAP_SAMPLES + 64) {
        return;
    }
    first = p->cap.bursts > ring ? p->cap.bursts - ring : 0;
    for (uint64_t b = first; b < p->cap.bursts; b++) {
        double x[CAP_SAMPLES];
        uint8_t out[BURST];

        cap_synth(s, p->cap.t0 + b * CAP_SAMPLES, x);
        for (int i = 0; i < CAP_SAMPLES; i++) {
            int v = MIN(MAX(lrint(x[i]), -32768), 32767);

            out[2 * i] = v;
            out[2 * i + 1] = v >> 8;
        }
        if (address_space_write(&address_space_memory,
                                base + (hwaddr)(b % ring) * BURST,
                                MEMTXATTRS_UNSPECIFIED, out, BURST)
            != MEMTX_OK) {
            p->cap.berr = true;
        }
    }
    p->cap.full = p->cap.bursts >= ring;
    p->cap.at = p->cap.bursts % ring;
    p->cap.end = p->cap.t0 + p->cap.bursts * CAP_SAMPLES - 1;
    p->cap.state = 3;
}

static void cap_changed(Web888PLState *s, uint16_t old, uint16_t ctrl)
{
    Web888Pfb *p = &s->pfb;

    if (p->users <= 32) {
        return;                 /* the bitstreams before it */
    }
    if (!(ctrl & PCTRL_CAP)) {
        memset(&p->cap, 0, sizeof(p->cap));
        return;
    }
    if (!(old & PCTRL_CAP)) {
        p->cap.t0 = p->cap.seen = s->clk;
        p->cap.state = 1;
    }
    if (p->cap.state == 1 && (ctrl & PCTRL_CAP_NOW)) {
        cap_trigger(s, s->clk);
    }
}

/* -------------------------------------------------------------- engine */

static void pfb_update(Web888PLState *s, uint64_t clk)
{
    Web888Pfb *p = &s->pfb;
    uint64_t frames = pfb_frames_at(p, clk);

    if (frames > p->bins_next) {
        uint8_t gen = cfg_get(s, CFG_PFB_CTRL, 2) >> 4 & 15;

        /* a new generation switches banks at a frame's start */
        if (gen != p->gen) {
            p->gen = gen;
            p->bank ^= 1;
            bins_select(p);
        }
        if (p->bins.run && bins_produce(s, p->bins_next, frames)) {
            qemu_irq_pulse(s->irq[0]);
        }
        p->bins_next = frames;
    }
    if (power_produce(s, clk)) {
        qemu_irq_pulse(s->irq[1]);
    }
    if (s->rx.run && tune_produce(s, clk)) {
        qemu_irq_pulse(s->irq[2]);
    }
    if (p->cap.state) {
        cap_update(s, clk);
    }
}

static void pfb_ctrl_changed(Web888PLState *s, uint16_t old, uint16_t ctrl)
{
    Web888Pfb *p = &s->pfb;
    uint16_t rise = ctrl & ~old, fall = old & ~ctrl;

    if (fall & PCTRL_BINS) {
        p->bins.run = false;
    }
    if (rise & PCTRL_BINS) {
        stream_start(&p->bins, cfg_get(s, CFG_BINS_ADDR, 4),
                     cfg_get(s, CFG_BINS_LEN, 2), s->clk, PFB_D, 0);
    }
    if (fall & PCTRL_POWER) {
        p->power.run = false;
    }
    if (rise & PCTRL_POWER) {
        stream_start(&p->power, cfg_get(s, CFG_POWER_ADDR, 4),
                     cfg_get(s, CFG_POWER_LEN, 2), s->clk, PFB_D, 0);
    }
    if (fall & (PCTRL_ZOOM | PCTRL_POWER)) {
        zoom_clear(p);
    }
    if ((ctrl | old) & PCTRL_CAP) {
        cap_changed(s, old, ctrl);
    }
    if (s->log_regs && (rise | fall) & 7) {
        qemu_log("web888-pl: channelizer:%s%s%s, gen %u, %u frames a line\n",
                 ctrl & PCTRL_BINS ? " bins" : "",
                 ctrl & PCTRL_POWER ? " power" : "",
                 ctrl & PCTRL_ZOOM ? " zoom" : "", ctrl >> 4 & 15,
                 (unsigned)cfg_get(s, CFG_POWER_FR, 2));
    }
}

/* The RX enable's rising edge: the tuner's ring from the next instant. */
static void tune_start(Web888PLState *s)
{
    Web888Pfb *p = &s->pfb;

    stream_start(&s->rx, cfg_get(s, CFG_RX_ADDR, 4),
                 cfg_get(s, CFG_RX_LEN, 2), s->clk, PFB_D * p->dec, 0);
    p->tune_next = p->tune_first = tune_frames_at(p, s->clk);
    p->rx_on = s->clk;
}

static void pfb_reset(Web888PLState *s, uint64_t clk)
{
    Web888Pfb *p = &s->pfb;

    memset(&p->reset_from, 0, sizeof(*p) - offsetof(Web888Pfb, reset_from));
    p->on = SIG_PFB(s->sig) == 1 && s->sig >> 16 == SIG_OPEN;
    p->vhf = (s->sig >> 8 & 15) == 1;
    p->dec = p->vhf ? 4 : 5;
    p->users = MIN((s->sig >> 8 & 0xf0) | (s->sig & 0xf), WEB888_PFB_USERS);
    p->clk0 = clk;
}

static uint32_t pfb_sts(Web888PLState *s, unsigned off)
{
    const Web888Pfb *p = &s->pfb;

    switch (off) {
    case 0x40:
        return (p->bins.ptr & 0xffff) | (p->power.ptr & 0xffff) << 16;
    case 0x44:
        return p->gen | p->truncated << 4 | p->bins.ovf << 5 |
               p->bins.bresp_err << 6 | p->power.ovf << 7 |
               p->power.bresp_err << 8;
    case 0x48:
        return p->bins.frames;
    case 0x4C:
        return p->bins.drops;
    case 0x50:
        return p->power.frames;
    case 0x54:
        return p->power.drops;
    case 0x58:
        return 1u << 28 | p->bad_job << 25 | p->q_ovf << 24 |
               (16 - p->nqueue) << 16 | p->jobs_done;
    case 0x78:
        return p->users <= 32 ? 0 :
               1u << 28 | p->cap.berr << 20 | p->cap.full << 18 |
               p->cap.state << 16 | p->cap.at;
    case 0x7C:
        return p->cap.state == 3 ? p->cap.end - p->cap.trig : 0;
    case 0x80:
        return p->cap.state == 3 ? p->cap.end - s->count0 : 0;
    case 0x84:
        return p->cap.state == 3 ? (p->cap.end - s->count0) >> 32 : 0;
    default:
        return 0;
    }
}

static uint64_t ev_read(void *opaque, hwaddr addr, unsigned size)
{
    return 0;
}

static void ev_write(void *opaque, hwaddr addr, uint64_t val, unsigned size)
{
    Web888PLState *s = opaque;
    Web888Pfb *p = &s->pfb;
    unsigned w = addr / 4;

    if (!p->on) {
        return;
    }
    pl_update(s);
    if (w < EV_TUNE) {
        p->mask[p->bank ^ 1][w] = val;
    } else if (w < 256 && (w & EV_TUNE)) {
        /* users 0..31 at words 64..127, 32..63 at 192..255 */
        int v = (w >> 7) * 32 + (w % 64) / 2;
        Web888PfbUser *u = &p->user[v];

        if (v >= p->users) {
            return;
        }

        if (w & 1) {
            /* commits, and the phase starts over */
            u->inc = (uint64_t)(val & 0xffff) << 32 | u->lo;
            u->on = val >> 31 & 1;
            u->frame0 = pfb_frames_at(p, s->clk);
            u->stale = true;
        } else {
            u->lo = val;
        }
    } else if (w == EV_ZOOM) {
        if (!(cfg_get(s, CFG_PFB_CTRL, 2) & PCTRL_ZOOM)) {
            return;
        }
        if (p->nqueue == WEB888_PFB_QUEUE) {
            p->q_ovf = true;
            return;
        }
        p->queue[p->nqueue] = val;
        p->queue_frame[p->nqueue++] = pfb_frames_at(p, s->clk);
    }
}

static const MemoryRegionOps ev_ops = {
    .read = ev_read,
    .write = ev_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 4, .max_access_size = 4 },
    .impl = { .min_access_size = 4, .max_access_size = 4 },
};
