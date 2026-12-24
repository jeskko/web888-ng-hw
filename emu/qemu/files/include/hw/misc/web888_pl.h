/*
 * Web-888 SDR programmable-logic (PL) model: register hub, RX/WF DMA
 * rings with synthetic DDC data, PPS counter.
 *
 * Copyright (c) 2026 web888-ng contributors
 *
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef HW_MISC_WEB888_PL_H
#define HW_MISC_WEB888_PL_H

#include "hw/core/sysbus.h"
#include "qom/object.h"

#define TYPE_WEB888_PL "web888-pl"
OBJECT_DECLARE_SIMPLE_TYPE(Web888PLState, WEB888_PL)

#define WEB888_CFG_BASE   0x40000000
#define WEB888_STS_BASE   0x41000000
#define WEB888_PPS_BASE   0x42000000
#define WEB888_WIN_SIZE   0x1000

#define WEB888_EV_BASE    0x43000000
#define WEB888_CFG_BYTES  0xC0
#define WEB888_STS_BYTES  0x88
#define WEB888_MAX_RX     13
#define WEB888_NWF        2
#define WEB888_PPS_DEPTH  16
#define WEB888_MAX_TONES  32
#define WEB888_PPS_CLKS   4

/* the channelizer build (web888_pfb.c.inc) */
#define WEB888_PFB_BINS   2048
#define WEB888_PFB_SEL    64        /* bins a frame carries at most */
#define WEB888_PFB_USERS  64        /* the tuner's, at most */
#define WEB888_PFB_QUEUE  16        /* zoom jobs */
#define PFB_MAX_LINES     256
#define PFB_USER_LINES    32
#define PFB_NOISE         65536     /* a power of two */
#define PFB_ZMAX          2048
#define PFB_H_SPAN        1.5       /* bins from the centre */
#define PFB_H_POINTS      1025

/* GPIO input lines of the device (from the PS GPIO block, MIO pins). */
enum {
    WEB888_GPIO_IN_HFVHF,     /* MIO 10: HF / VHF switch       */
    WEB888_GPIO_IN_ATT_CLK,   /* MIO 13: AD8370 CLK            */
    WEB888_GPIO_IN_ATT_LATCH, /* MIO 12: AD8370 LATCH          */
    WEB888_GPIO_IN_ATT_DATA,  /* MIO 11: AD8370 DATA           */
    WEB888_GPIO_IN_REFCLK,    /* MIO 49: reference clock select */
    WEB888_GPIO_IN_NUM
};

typedef struct Web888Line {
    double pr, pi;      /* phasor */
    double rr, ri;      /* per-sample rotation */
    double amp;         /* nominal |phasor| (renormalisation) */
    bool keyed;
} Web888Line;

typedef struct Web888Chan {
    uint64_t word;      /* 48-bit NCO increment as programmed */
    int nlines;
    Web888Line lines[2 * WEB888_MAX_TONES];
} Web888Chan;

typedef struct Web888Tone {
    double f_hz;
    double dbfs;
    bool keyed;         /* down for each UTC second's first 100 ms */
    uint64_t w, ph;     /* turns (2^64) an ADC clock, and at pfb.clk0 */
} Web888Tone;

/* One DMA stream (RX or a WF slot). */
typedef struct Web888Stream {
    bool run;
    bool oneshot;
    uint32_t addr;          /* ring base */
    uint32_t nbursts;       /* ring length in 128-byte bursts */
    uint32_t ptr;           /* completed bursts mod nbursts */
    uint64_t bytes;         /* bytes produced since start */
    uint64_t samples;       /* output samples produced since start */
    uint64_t limit;         /* one-shot sample limit (0 = none) */
    uint64_t t0;            /* ADC clock of (re)start */
    uint32_t decim;         /* ADC clocks an output sample */
    uint32_t frames;        /* ext counters */
    uint32_t drops;
    uint32_t bursts;
    bool ovf;
    bool bresp_err;
    uint8_t carry[128];     /* partial burst not yet written */
    uint32_t carry_len;
} Web888Stream;

/* A tone in a bin (or in a tuner user's output). */
typedef struct Web888PfbLine {
    double amp;             /* 1: a full-scale sine */
    uint64_t step;          /* turns (2^64) a frame */
    uint64_t ph;            /* at frame 0 */
    bool keyed;
} Web888PfbLine;

typedef struct Web888PfbUser {
    uint32_t lo;            /* the word's low half, until the high one */
    uint64_t inc;
    bool on;
    bool stale;             /* lines to work out again */
    uint64_t frame0;        /* its phase is 0 at this frame */
    uint64_t pinc;
    int nlines;
    Web888PfbLine lines[PFB_USER_LINES];
} Web888PfbUser;

typedef struct Web888Zoom {
    uint8_t tag, shift, logn;
    uint16_t bins, k0;
    uint64_t start;         /* the first frame */
    uint64_t done;          /* clock the (next) chunk goes out */
    bool ready, sat;
    int npoints, chunks, sent;
    float points[2048];
} Web888Zoom;

typedef struct Web888Pfb {
    /* tables, made once */
    double h[PFB_H_POINTS]; /* the bins' response by offset */
    double ht[2][120];      /* the tuner's filters, HF and VHF */
    double win[PFB_ZMAX];
    double tw[PFB_ZMAX][2];
    float noise[PFB_NOISE][2];
    double nsum[PFB_NOISE + 1];
    double z[4096][2];      /* scratch */
    uint8_t buf[64 * 65 * 8];

    /* all below is cleared by a configuration */
    bool reset_from;
    bool on;                /* the loaded bitstream is a channelizer */
    bool vhf;
    unsigned dec;           /* the tuner's */
    int users;
    uint64_t clk0;          /* ADC clock of the configuration */

    double sigma;           /* noise a bin's component (full scale 1) */
    int nlines;
    uint16_t first[WEB888_PFB_BINS], nof[WEB888_PFB_BINS];
    Web888PfbLine lines[PFB_MAX_LINES];

    uint32_t mask[2][64];
    int bank;
    uint8_t gen;
    bool truncated;
    int nsel;
    uint16_t sel[WEB888_PFB_SEL];
    Web888Stream bins;
    uint64_t bins_next;     /* the next frame to make */

    Web888Stream power;
    bool line_on;
    uint32_t line, line_frames;
    uint64_t line_start, line_next;

    Web888PfbUser user[WEB888_PFB_USERS];
    uint64_t tune_next;     /* the next output instant */
    uint64_t tune_first, rx_on; /* at RX start: the same, and the clock */

    int nqueue;
    uint32_t queue[WEB888_PFB_QUEUE];
    uint64_t queue_frame[WEB888_PFB_QUEUE];
    int njobs;
    Web888Zoom jobs[2];
    uint64_t ctx_free, fft_free;
    bool q_ovf, bad_job;
    uint16_t jobs_done;

    struct {                /* the raw ADC capture */
        int state;          /* 0 off, 1 armed, 2 triggered, 3 done */
        uint64_t t0, seen, trig, end;   /* ADC clocks */
        uint64_t bursts;    /* from t0 to the end */
        uint32_t at;
        bool full, berr;
    } cap;
} Web888Pfb;

struct Web888PLState {
    SysBusDevice parent_obj;

    MemoryRegion cfg_mr;
    MemoryRegion sts_mr;
    MemoryRegion pps_mr;
    MemoryRegion ev_mr;
    qemu_irq irq[4];        /* IRQ_F2P[3:0] */
    qemu_irq pps_out;       /* EMIO GPIO 54 */
    QEMUTimer *timer;
    Clock *adc_in;          /* the Si5351's CLK0 (0: not programmed) */

    uint8_t cfg[WEB888_CFG_BYTES];
    uint16_t ctrl_prev;

    /* properties */
    uint32_t signature;
    uint64_t dna;
    uint32_t build_id;
    uint64_t adc_hz;
    int32_t adc_ppb;
    char *scene;
    char *noise;
    char *bitstreams;       /* SHA256=SIGNATURE,... */
    uint32_t tick_us;
    bool pps_present;
    bool pps_utc;           /* edges on the host's UTC seconds */
    uint32_t wf_cont_max;   /* max continuous WF rate, samples/s */
    uint32_t rx_bursts_start; /* STS 0x38 value at RX start (test hook) */
    uint64_t seed;
    bool log_regs;

    /* the bitstream being loaded, and the one in use */
    GChecksum *bits;
    uint32_t sig;

    /* derived */
    int nrx;
    double fs;              /* true ADC rate */
    uint64_t clk;           /* ADC clocks (of the last update) */
    uint64_t clk_base;      /* and at clk_t0_ns, when fs last changed */
    int64_t clk_t0_ns;
    uint64_t count0;        /* where the sample counter started */
    uint16_t unlocks;
    int ntones;
    Web888Tone tones[WEB888_MAX_TONES];
    bool has_noise;
    bool has_keyed;
    double noise_dbfs_hz;
    double gain;            /* front-end gain from the attenuator */
    uint64_t rng;

    /* RX */
    uint16_t r2;
    Web888Stream rx;
    Web888Chan rxch[WEB888_MAX_RX];

    /* WF */
    Web888Stream wf[WEB888_NWF];
    Web888Chan wfch[WEB888_NWF];
    uint16_t wf_decim[WEB888_NWF];

    Web888Pfb pfb;

    /* PPS */
    bool pps_en;
    bool pps_armed;
    int64_t pps_next_ns;
    int64_t pps_low_ns;
    uint32_t pps_fifo[WEB888_PPS_DEPTH];
    unsigned pps_head, pps_count;
    uint32_t pps_last;
    bool pps_level;
    int64_t pps_offset_ns;  /* host UTC less the virtual clock */
    uint64_t pps_edge;      /* ADC clock of the last edge */
    uint64_t pps_clk[WEB888_PPS_CLKS];  /* and of the last few */
    unsigned pps_clk_i;
    struct {                /* the PPS stamp, STS 0x5C.. */
        uint32_t seq;
        uint64_t sample;
        uint32_t frames[2], phase[2];
    } stamp;

    /* AD8370 bit-bang decoder (driver AD8370_SET) */
    bool gpio_in[WEB888_GPIO_IN_NUM];
    uint8_t att_shift;
    uint8_t att_code;
    int att_bits;
};

/* Configuration data on its way to the PL: `len` bytes at `addr`, `last`
 * the bitstream's end (opaque: the web888-pl device). */
void web888_pl_bits(void *opaque, uint32_t addr, uint32_t len, bool last);

#endif
