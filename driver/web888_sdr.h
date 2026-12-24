/* SPDX-License-Identifier: (GPL-2.0-or-later WITH Linux-syscall-note) OR MIT */
/*
 * web888-sdr: user-space interface of the open Web-888 SDR kernel driver.
 *
 * /dev/zynqsdr keeps the stock driver's ioctl ABI (type 'Z', numbers 0..21,
 * see web888-ng-hw docs/stock-driver.md), so existing servers work
 * unchanged. Numbers from 0x20 up are extensions of this driver.
 *
 * All structures are for 32-bit ARM; buffer addresses are 32-bit user
 * virtual addresses, as in the stock ABI.
 */
#ifndef _UAPI_WEB888_SDR_H
#define _UAPI_WEB888_SDR_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define ZSDR_IOC_TYPE 'Z'

struct zsdr_rx_param {
	__u32 channel;
	__u64 freq;		/* NCO phase increment, f / fs * 2^48 */
} __attribute__((packed));

struct zsdr_rx_read {
	__u32 address;		/* user buffer */
	__u32 length;		/* bytes */
	__u32 readed;		/* out: bytes copied */
} __attribute__((packed));

struct zsdr_wf_param {
	__u16 channel;
	__u16 decimate;		/* 1..8192 */
	__u64 freq;
} __attribute__((packed));

struct zsdr_wf_read {
	__u16 channel;
	__u32 address;
	__u32 length;
	__u32 readed;
} __attribute__((packed));

/* stock ABI: scalar arguments by value, results through a pointer */
#define ZSDR_AD8370_SET		_IOW(ZSDR_IOC_TYPE, 0, __u32)	/* code 0..63 */
#define ZSDR_MODE_SET		_IOW(ZSDR_IOC_TYPE, 1, __u32)	/* HF/VHF switch */
#define ZSDR_CLK_SET		_IOW(ZSDR_IOC_TYPE, 2, __u32)	/* ref clock select */
#define ZSDR_GET_DNA		_IOR(ZSDR_IOC_TYPE, 3, __u64)
#define ZSDR_RX_START		_IOW(ZSDR_IOC_TYPE, 4, __u32)	/* stage-2 decimation */
#define ZSDR_RX_PARAM		_IOW(ZSDR_IOC_TYPE, 5, struct zsdr_rx_param)
#define ZSDR_RX_READ		_IOWR(ZSDR_IOC_TYPE, 6, struct zsdr_rx_read)
#define ZSDR_SET_GPIO		_IOW(ZSDR_IOC_TYPE, 7, __u32)
#define ZSDR_GET_GPIO		_IOR(ZSDR_IOC_TYPE, 8, __u32)
#define ZSDR_GET_SIGNATURE	_IOR(ZSDR_IOC_TYPE, 9, __u32)
#define ZSDR_WF_START		_IOW(ZSDR_IOC_TYPE, 10, __u32)	/* channel | flags */
#define ZSDR_WF_PARAM		_IOW(ZSDR_IOC_TYPE, 11, struct zsdr_wf_param)
#define ZSDR_WF_READ		_IOWR(ZSDR_IOC_TYPE, 12, struct zsdr_wf_read)
#define ZSDR_PPS_START		_IOW(ZSDR_IOC_TYPE, 20, __u32)
#define ZSDR_PPS_READ		_IOR(ZSDR_IOC_TYPE, 21, __u32)	/* EBUSY if none */

/* ZSDR_WF_START flag: continuous ring instead of one 8192-sample block */
#define ZSDR_WF_READ_CONTINUES	(1u << 16)

/* GPIO word (ZSDR_SET_GPIO / ZSDR_GET_GPIO) */
#define ZSDR_GPIO_ANTENNA_MASK	0x3fu
#define ZSDR_GPIO_DITHER	(1u << 6)
#define ZSDR_GPIO_PGA		(1u << 7)
#define ZSDR_GPIO_LED		(1u << 8)

/* ---- extensions of this driver ---- */

/*
 * Counters and status. FPGA fields are zero with a bitstream that has no
 * extension registers (stock); driver fields are always valid.
 */
struct zsdr_stats {
	__u32 size;			/* sizeof(struct zsdr_stats) */
	__u32 signature;
	__u32 ext;			/* 1 if the FPGA fields are valid */
	__u32 build_id;
	__u32 flags;			/* STS 0x20, see register-map.md */
	__u32 adc_overflows;		/* clocks with ADC OVF high */
	__u32 adc_peak;
	__u32 rx_frames;		/* written since RX start */
	__u64 adc_samples;
	__u32 rx_frames_dropped;	/* in the FPGA FIFO */
	__u32 rx_bursts;
	__u32 wf_bursts;		/* [15:0] WF0, [31:16] WF1 */
	__u32 rx_overruns;		/* driver: ring lapped, data skipped */
	__u64 rx_overrun_bytes;
};

#define ZSDR_GET_STATS		_IOR(ZSDR_IOC_TYPE, 0x20, struct zsdr_stats)

/*
 * The channelizer bitstream (signature 0x0E5D0010, register-map.md "The
 * channelizer build"): 2048 bins of 30 kHz at 60 kS/s, up to 64 selected
 * per frame, and a full-band power line. The stock RX/WF ioctls fail with
 * EOPNOTSUPP there; these fail with ENODEV with any other bitstream.
 */
struct zsdr_pfb_info {
	__u32 size;			/* sizeof(struct zsdr_pfb_info) */
	__u32 bins;			/* 2048 */
	__u32 max_selected;		/* 64 */
	__u32 bin_hz;			/* 30000 at 122.88 MHz */
	__u32 frame_hz;			/* 60000 */
	__u32 bins_ring_bytes;
	__u32 power_ring_bytes;
};

/*
 * Bit b of mask[w] selects bin 32w + b (bin 2047 can't be). The next frame
 * after the call uses it and carries gen (1..15) in its header.
 */
struct zsdr_pfb_mask {
	__u32 gen;
	__u32 mask[64];
};

#define ZSDR_PFB_BINS		(1u << 0)
#define ZSDR_PFB_POWER		(1u << 1)

/*
 * Start the streams in `streams`, stop the others; a stream already
 * running keeps its ring position. power_frames: frames summed per power
 * line (1..65535).
 */
struct zsdr_pfb_start {
	__u32 streams;
	__u32 power_frames;
};

/*
 * Ring bytes in order since the last read (frames as in register-map.md;
 * a header starts each). Overruns aren't detected here: a reader that
 * falls a ring behind sees the frame and line numbers jump.
 */
struct zsdr_pfb_read {
	__u32 stream;			/* ZSDR_PFB_BINS or ZSDR_PFB_POWER */
	__u32 address;			/* user buffer */
	__u32 length;
	__u32 readed;			/* out: bytes copied */
};

struct zsdr_pfb_status {
	__u32 size;
	__u32 gen;			/* the gen of the frames now written */
	__u32 flags;			/* STS 0x44 */
	__u32 bins_frames;
	__u32 bins_dropped;
	__u32 power_chunks;		/* 16 a line */
	__u32 power_dropped;
};

#define ZSDR_PFB_INFO		_IOR(ZSDR_IOC_TYPE, 0x21, struct zsdr_pfb_info)
#define ZSDR_PFB_SET_MASK	_IOW(ZSDR_IOC_TYPE, 0x22, struct zsdr_pfb_mask)
#define ZSDR_PFB_START		_IOW(ZSDR_IOC_TYPE, 0x23, struct zsdr_pfb_start)
#define ZSDR_PFB_READ		_IOWR(ZSDR_IOC_TYPE, 0x24, struct zsdr_pfb_read)
#define ZSDR_PFB_STATUS		_IOR(ZSDR_IOC_TYPE, 0x25, struct zsdr_pfb_status)

/*
 * The channelizer's zoom engine (register-map.md "The zoom engine"), in
 * bitstreams that have one: power spectra of runs of bins. A job is the
 * register word {tag[5:0], shift[2:0], logn[3:0], B - 1 [7:0], k0[10:0]};
 * its result comes on the power stream (chunks of type 3), which must run.
 * ZSDR_PFB_ZOOM queues the first `accepted` of `count` jobs (as many as
 * the engine's queue has room for). Without the engine: EOPNOTSUPP, and
 * zsdr_pfb_zoom_info.queue is 0.
 */
#define ZSDR_PFB_ZOOM_MAX	16
struct zsdr_pfb_zoom {
	__u32 count;			/* jobs[] in use, at most 16 */
	__u32 accepted;			/* out */
	__u32 jobs[ZSDR_PFB_ZOOM_MAX];
};

struct zsdr_pfb_zoom_info {
	__u32 size;
	__u32 queue;			/* the queue's depth; 0: no engine */
	__u32 free;			/* places free now */
	__u32 done;			/* jobs done (16 bits, wraps) */
	__u32 flags;			/* bit 0 the queue overflowed, 1 a job out of range was dropped */
};

#define ZSDR_PFB_ZOOM		_IOWR(ZSDR_IOC_TYPE, 0x26, struct zsdr_pfb_zoom)
#define ZSDR_PFB_ZOOM_INFO	_IOR(ZSDR_IOC_TYPE, 0x27, struct zsdr_pfb_zoom_info)

/*
 * What the streams were doing at the last GPS PPS edge (STS 0x5C..0x74,
 * fpga/doc/register-map.md "PPS stamp"), D ADC clocks a frame. Stream 0
 * is RX (the channelizer build's tuner): the edge at frames[0] +
 * phase[0] / D in frames written since RX start. Stream 1 the
 * channelizer's bins (0 in the RX build): at frames[1] - 1 + phase[1] / D
 * in the frames' header numbers. seq counts edges since PPS start and is 0 until the first edge,
 * and with a bitstream older than the stamp. ENODEV without extension
 * registers; EAGAIN if an edge kept moving the words while they were read.
 */
struct zsdr_pps_stamp {
	__u32 size;			/* sizeof(struct zsdr_pps_stamp) */
	__u32 seq;
	__u64 sample;			/* the ADC sample counter (STS 0x28) */
	__u32 frames[2];
	__u32 phase[2];
};

#define ZSDR_PPS_STAMP		_IOR(ZSDR_IOC_TYPE, 0x28, struct zsdr_pps_stamp)

/*
 * The rings mapped instead of read (the open driver from 2026-12-24; ENOTTY
 * and ENODEV before): mmap(PROT_READ, MAP_SHARED) of a ring's bytes
 * (zsdr_pfb_info; RX's 0x7fc00) at offset ZSDR_RING_OFFSET(stream), then
 * ZSDR_RING_NEXT gives back the first `release` bytes of what the call
 * before handed out, and hands out what is new: `length` bytes from
 * `offset`, up to the ring's end at most (then 0 is the next offset; bytes
 * not released are handed out again). Only what is handed out may be read:
 * the rest is stale in the CPU's cache. Don't mix with the stream's read
 * ioctl. A reader more than a ring behind finds new data mixed into the old
 * (RX with the open bitstream skips ahead, counted in rx_overruns, but
 * can't tell for bytes still held).
 */
#define ZSDR_RING_BINS		(1u << 0)
#define ZSDR_RING_POWER		(1u << 1)
#define ZSDR_RING_RX		(1u << 2)
#define ZSDR_RING_OFFSET(s)	((s) << 24)
struct zsdr_ring_next {
	__u32 stream;			/* one ZSDR_RING_* */
	__u32 release;			/* bytes done with */
	__u32 offset;			/* out: in the ring */
	__u32 length;			/* out */
};

#define ZSDR_RING_NEXT		_IOWR(ZSDR_IOC_TYPE, 0x29, struct zsdr_ring_next)

/*
 * The raw ADC samples around an event (register-map.md "The raw ADC
 * capture"), in channelizer bitstreams that have it; without: EOPNOTSUPP.
 * ARM starts filling a ring (allocated at the first ARM, ENOMEM if it
 * can't be), over and over, until a trigger: the ADC's overflow, |sample|
 * >= `level` (0: not), or the TRIGGER op. It goes on for `post` samples more
 * (rounded up to 64) and stops: state DONE. Then the ring, mapped at
 * ZSDR_RING_OFFSET(ZSDR_RING_CAPTURE), holds the samples (s16) in order from
 * offset `next` round to it again (from 0 if not FULL, and stale before
 * DONE); the last one's number is end_sample (zsdr_stats.adc_samples
 * counts them), the trigger's `after` less. ARM again for another. Every op
 * gives back the state. It writes 246 MB/s to memory while armed.
 */
#define ZSDR_RING_CAPTURE	(1u << 3)

#define ZSDR_CAPTURE_STATUS	0
#define ZSDR_CAPTURE_ARM	1
#define ZSDR_CAPTURE_TRIGGER	2
#define ZSDR_CAPTURE_OFF	3

#define ZSDR_CAPTURE_ON_OVERFLOW (1u << 0)	/* triggers */

#define ZSDR_CAPTURE_IS_OFF	0		/* state */
#define ZSDR_CAPTURE_IS_ARMED	1
#define ZSDR_CAPTURE_IS_TRIGGERED 2
#define ZSDR_CAPTURE_IS_DONE	3

#define ZSDR_CAPTURE_FULL	(1u << 0)	/* flags: the ring went round */
#define ZSDR_CAPTURE_BROKEN	(1u << 1)	/* samples missing: don't use it */

struct zsdr_capture {
	__u32 op;
	__u32 triggers;			/* ARM */
	__u32 level;			/* ARM; up to 32767 */
	__u32 post;			/* ARM; less than the ring */
	__u32 state;			/* out, from here */
	__u32 flags;
	__u32 ring_bytes;
	__u32 next;
	__u32 after;
	__u32 reserved;
	__u64 end_sample;
};

#define ZSDR_CAPTURE		_IOWR(ZSDR_IOC_TYPE, 0x2a, struct zsdr_capture)

/*
 * poll()/select() on /dev/zynqsdr: POLLIN when a running RX, WF, bins or
 * power stream has new data, POLLPRI when the PPS FIFO is not empty.
 */

#endif /* _UAPI_WEB888_SDR_H */
