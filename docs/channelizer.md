# Channelizer bitstream (design note)

Status: **released, and what web888-ng-os runs** (`websdr_pfb.bit`; on
hardware since 2026-10-29). The datapath, its outputs (bin selector,
power line, ring DMAs) and the bins tuner are bit-exact to the model in
simulation; timing is met with the guardband.

| release | added | |
|---|---|---|
| v0.3.0 (2026-10-30) | the channelizer with a tuner for 32 users | §3.8 |
| v0.4.0 (2026-11-11) | the zoom engine | §3.9 |
| v0.5.0 (2026-11-12) | the VHF build, `websdr_pfb_vhf.bit` | §3.10 |
| v0.6.0 (2026-12-03) | the PPS stamp (GPS sample times) | `fpga/doc/register-map.md` |
| v0.7.0 (2026-12-24) | 64 tuner users, the raw ADC capture, a FIR chain that recovers by itself | §3.8, §3.11 |

The sections keep the numbers of their time: the newest build's are in
§3.11, the progress notes in §5. The design drops compatibility with the
stock server's FPGA interface (server design §11, M6); the stock-compatible
bitstreams stay usable with their own backend.

## 1. Why

Today, stock and open alike, every RX channel is a tuned receiver at the
full ADC rate: NCO, two multipliers and a first CIC, then decimation.
That costs about 2 DSP48 slices and a block of LUTs per channel before
any rate reduction.

| design | RX channels | LUT | DSP | BRAM36 | timing |
|---|---|---|---|---|---|
| vendor HF | 12 (13 VHF) | 84 % | 75 % | 55 % | met |
| open HF (`fpga/`) | 12 | 68 % | 71 % (57) | 21 % | met at 122.88 MHz with 0.06 ns to spare beyond a 0.4 ns guard |

With 80 DSP and 17.6 k LUTs, that architecture tops out at roughly 16–20
channels, and each channel makes timing harder. The waterfall is two more
tuned receivers whose I/Q the CPU turns into spectra: our biggest CPU cost
(server `doc/m3-multi-user.md` §4).

## 2. The idea

One channelizer splits the whole band at once, and the CPU only finishes
the channels that are in use:

```mermaid
flowchart TD
  adc["ADC: 122.88 MS/s, real"] --> pfb["polyphase filter bank<br/>M = 4096 branches, T taps each"]
  pfb --> fft["4096-point real FFT<br/>every D = 2048 samples"]
  fft --> bins["2048 bins, 30 kHz apart<br/>each a 60 kS/s complex stream (2× oversampled)"]
  bins --> sel["bin selector"] --> dma1["DMA: only the bins<br/>users or decoders asked for"]
  bins --> acc["|X|² accumulator"] --> dma2["DMA: full-band 0–61.44 MHz<br/>power spectrum"]
```

(The real FFT gives 2049 bins; the hardware drops the Nyquist bin, which
is real and half above fs/2, so a frame of 2048 clocks gives exactly 2048
bins, one per clock.)

* **Real input, no real→complex stage.** The filter bank works on the
  real ADC samples and the FFT is real-to-complex. Its band edges are at
  DC and Nyquist, as the ADC's are. A complex intermediate (fs/4 mix +
  half-band) would have put 0–3 MHz (LF/MF/160 m) into a transition band.
* **2× oversampling** (D = M/2) makes every bin flat to ±21 kHz. Each
  bin's output is the band around its centre, sampled at 60 kS/s, with
  everything beyond ±39 kHz rejected. So any channel up to ±6 kHz wide
  whose centre lies within ±15 kHz of a bin centre (always true for one
  bin) is entirely inside that bin. The phase correction for D = M/2 is
  a sign flip of odd bins on odd frames.
* **Per user, on the CPU:**
  * shift by the offset from the bin centre (at most ±15 kHz)
  * decimate 60 → 12 kS/s (the existing audio chain, ×5 instead of ×4)
  * HPSDR at 48 kS/s by a 4/5 resampler

  This is about the work done today per user on 48 kS/s.
* **Channels are limited by CPU and network, not the FPGA:** maybe 24–32
  users on two A9 cores after the planned NEON/decimator work. Bins cost
  60 kS/s × 8 bytes = 480 kB/s each; 64 bins are about 31 MB/s of DMA.
* **Full-band waterfall for free:** |X|² summed per bin over a line
  gives the whole 0–61 MHz at 30 kHz resolution, at any line rate. A
  zoomed view is a CPU zoom-FFT over the bins it covers: one bin per
  30 kHz of span, e.g. 17 bins for a 480 kHz view. That replaces the WF
  slots and their time-sharing.
* **Wide slices are adjacent bins:** CW/RTTY skimmers over 50–100 kHz,
  FT8 on every band, wideband I/Q export (a few MHz) for SDR++ or
  ka9q-radio.

Prior art: ka9q-radio (GPL) runs hundreds of channels from one large FFT
(fast convolution) on a PC with the RX-888; wsprdaemon builds on it.
Polyphase channelizers are standard on FPGAs (CASPER, radio astronomy).

## 3. Numbers

### 3.1 Measured with the float model (2026-10-23)

`cargo run --release -p web888-dsp --example pfbmodel` (server repo):
M = 4096, pass ±21 kHz, stop ±39 kHz. "Worst alias" is the strongest
stopband tone (39–150 kHz from the bin centre) that folds into the
passband, relative to the tone. Ripple is across ±21 kHz.

| T | design | worst alias | ripple |
|---|---|---|---|
| 8 | 90 dB | −52.5 dB | 0.021 dB |
| 9 | 90 dB | −70.1 dB | 0.003 dB |
| 10 | 90 dB | −90.5 dB | 0.0003 dB |
| 11 | 100 dB | **−101.2 dB** | 0.0001 dB |
| 12 | 110 dB | −112.0 dB | < 0.0001 dB |

The Web-888's ADC (LTC2208, 16 bit, about 77 dB SNR over 61 MHz) has a noise
floor near −121 dBFS in a 2.4 kHz SSB channel. A signal at −20 dBFS
aliased 100 dB down stays under it.
* **T = 11** (100 dB) is the default.
* **T = 10** (90 dB) is the fallback if BRAM runs short.

The design attenuation has to match T: asking for more than T taps can
give makes it worse (the 110 dB rows at T ≤ 11).

**Noise floor against today's chain** (`examples/chancompare.rs`): the
same ADC samples go through the channelizer (T = 11) and an exact model
of the FPGA RX chain (NCO, CIC N=3 R=256, CIC N=5 R=10,
`web888_iq::ddc`). The samples are white noise at the LTC2208's SNR
plus strong carriers at each path's worst aliasing offsets around six
FT8 dials (3.5–21 MHz). The table gives the USB 300–2700 Hz floor in dB
re full-scale sine:

| case | tuned chain | channelizer |
|---|---|---|
| noise only | −121.5 to −121.7 | −121.5 to −121.6 |
| + 36 carriers at −26 dBFS | +0.1 dB | ≤ +0.1 dB |
| + one carrier per dial at −10 dBFS, worst offset | +0.1 dB | **up to +2 dB** (+61.5 kHz; +1.5 dB in a transition-band case) |

So T = 11 equals today's chain for carriers up to about −20 dBFS. At
−10 dBFS (very strong for HF on this ADC) its aliases sit about 115 dB
down, right at the floor. **T = 12** (110 dB, measured −112) would close
that gap for 3 more BRAM, but the first synthesis (§5) needs 51.5 of 60
for the datapath alone at T = 11, so **T = 11** stays (the model and the
RTL use it).

The harness has to wait out the carriers' switch-on (200 ms, longer than
the audio filter's ~60 ms block); measuring earlier showed onset
splatter as a fake +30 dB floor.

**Per-user CPU** (`examples/bench.rs`, the `pfb fine stage` line, one A9
core at nice 19 on the production unit, three runs):

| path | per user |
|---|---|
| shift + USB chain from a 60 kS/s bin | **4.4–4.6 %** |
| today's USB chain from a 48 kS/s channel | 3.5–3.7 % |

About 25 % more, from the higher rate plus the shift. Two cores less the
server's other threads leave roughly 30 plain users, or about 25 with
NB/NR on, before the NEON/decimator work.

The waterfall's CPU cost goes away with this design: the full-band
power line comes from the FPGA, and zoom-FFTs run over a few bins.

BRAM: estimated at about 47 of 60 at T = 11 (§3.2) before the RTL
existed; the synthesised datapath uses 51.5 (§5). The first float-only
estimate (~43) assumed perfect packing.

### 3.2 Fixed-point widths (2026-10-23)

`crates/dsp/src/pfbfx.rs` models the integer datapath, sweeping widths
with `examples/pfbfxmodel.rs`. The 4096-point real FFT is done the FPGA
way: the real branch sums packed into 2048 complex values, a radix-2 FFT,
then a split stage. The model runs on the same 16-bit samples as the
float model and compares the two. The input is a tone at −1 dBFS or
eight tones near full scale, both with ADC noise of 3 LSB rms. The
measure is how far the fixed-point error stays below the ADC noise in a
bin (bins away from the tones).

| choice | error below noise (−1 dBFS tone / 8 tones) | saturations |
|---|---|---|
| 25-bit data, 18-bit twiddles, 18-bit coefficients, halving in all 11 stages | 13.8 / 16.5 dB | 0 |
| same, halving in 5–7 stages | — | yes (tone) |
| 22-bit data, best scaling | ≤ 9 dB | 0 |
| 25-bit data, 18-bit twiddles, 18-bit coefficients, halving 4 first + 4 last | 16.2 / 23.9 dB | 0 |
| **25-bit data, 18-bit twiddles, 20-bit coefficients, halving 4 first + 4 last** | **23.8 / 28.3 dB** | 0 |
| same with 22- or 25-bit coefficients | 25.3 / 28.8 dB | 0 |

* **Chosen** (`FixedSpec::recommended`):
  * 16-bit ADC samples on the DSP48 B port, 20-bit coefficients on A
  * branch sums exact (48-bit accumulators), rounded to 25-bit FFT data
  * 18-bit twiddles
  * a rounded halving after FFT stages 1–4 and 8–11
* The fixed-point error is then ~24 dB below the ADC noise, about +0.02
  dB on the floor. Nothing saturates for a −1 dBFS tone.
* At least 8 halvings are needed: fewer saturate on a near-full-scale
  tone. 16-bit twiddles cost 3–6 dB.
* Output: bins as 32-bit I/Q, scaled so a full-scale sine reads 2^29,
  like today's RX samples, so the server's `rx_to_c32` applies
  unchanged. The 25 significant bits fit easily.
* The table above was measured with the radix-2 arithmetic. The chosen
  Verilog FFT is radix-2², which rounds at other points; the model has
  it too (`FftArch::Radix22`, §3.6), with the same floor, and it is the
  reference for the bit-exact tests.

**BRAM recount** at T = 12 (before the RTL; the synthesised numbers are
in §5). A BRAM36 holds 2K×18, 16K×2 or 1K×36, so widths don't pack
perfectly:

| memory | layout | BRAM36 |
|---|---|---|
| sample history, 49 152 × 16 bit | 2K×18 | 24 |
| coefficients, 24 576 × 20 bit (symmetric half) | 2K×18 + 16K×2 | ~13.5 |
| FFT delay lines and twiddles, reorder buffer | | ~8 |
| power accumulator, DMA FIFOs | | ~5 |
| **total** | | **~50 of 60** |

At T = 11 it is about 47. That fits, but leaves little for extras.
Keeping the history in DDR doesn't work: every frame reads all M × T
samples, 22 × the input rate, about 5 GB/s.

### 3.3 On a real recording (2026-10-23)

`examples/pfbwav.rs` runs a HackRF recording (7.68 MS/s around 8.6 MHz,
40 m / 31 m / 41 m) through both paths:
* today's iq-backend chain: NCO, CIC to 480 kS/s, CIC R=10, audio chain
  at 48 kS/s
* the complex channelizer: `PfbComplex`, 256 branches, the same 30 kHz
  bins at 60 kS/s, then `PfbChannel`

The two outputs are compared after aligning delay, gain and carrier
phase, with fixed gain so the AGCs don't differ:

| channel | where in its bin | level | difference left |
|---|---|---|---|
| FT8 7074 kHz, USB | +4.2 kHz | equal | **−62.8 dB** (16-bit WAV limit) |
| AM 9540 kHz | +10.3 kHz | equal | −26.5 dB (400–3000 Hz) |
| AM 7300 kHz | −10.3 kHz | equal | −29.3 dB |

* The channelizer path is 2.7 samples (0.2 ms) earlier.
* Its carrier phase differs by a constant (−11.3° here). In SSB that is
  an inaudible all-pass phase.
* AM's envelope detection mixes the 3–5 kHz sidebands, where the two
  chains' filters differ slightly. The residual is audibly nothing, but
  worth a look when the audio filters are tuned. **Accepted for v1.0**
  (decided 2026-11-14, the v1.0 checklist's item 11): −26 to −29 dB of
  a difference between two correct chains, not an error against the
  signal; SSB and CW agree to the WAV's limit. Revisit with the audio
  filters (v1.x).
* With AGC the levels agree within 0.2 dB and the spectra within
  ±0.3 dB per 500 Hz.

### 3.4 First estimates (before the model)

Prototype filter (Kaiser): pass ±21 kHz, stop ±39 kHz. The transition is
18 kHz at 122.88 MS/s = 1.46·10⁻⁴ cycles/sample; for 100 dB that needs
≈ 44 k taps, so **T ≈ 11 taps per branch**.

| block | DSP | BRAM36 | LUT | notes |
|---|---|---|---|---|
| polyphase FIR | ~24 | ~22 data + ~12 coeffs (symmetric) | ~2 k | 24 MAC per input sample (4096 × 11 per 2048 samples) |
| 4096-pt real FFT, streaming | ~15 | ~6 | ~3 k | as a 2048-pt complex FFT, 1 point/clock |
| power accumulator, bin selector, DMA | 2 | ~6 | ~2 k | |
| registers, PPS, DNA, GPIO (from `fpga/`) | 1 | 0 | ~1.5 k | |
| **total** | **~42** | **~46** | **~8.5 k** | of 80 DSP / 60 BRAM / 17.6 k LUT |

BRAM is the tight resource, more than first guessed: the delay lines hold
M × T input samples. Ways to trade it:
* 90 dB instead of 100 dB (T ≈ 10)
* narrower guaranteed passband (smaller channels near bin edges)
* 14-bit stored samples
* 18-bit coefficient symmetry
* DDR instead of BRAM for the history (the HP ports have bandwidth to
  spare; latency is irrelevant here)

The model gives the real T, word lengths and ripple.

### 3.5 Wideband I/Q streaming to a PC (prospect)

Streaming a large slice of the band to a separate server or SDR program
(SDR++, GQRX, ka9q-radio, a recorder) over Ethernet.

**The link limits it, not the FPGA.** The unit has gigabit Ethernet on
the PS side: Cadence GEM with an RTL8211E PHY on MIO pins, 1 Gbps, no
jumbo frames. The PL can't reach the PHY, so every byte goes
FPGA → DDR → Linux → GEM.

| stream | rate | over GbE (~940 Mb/s payload) |
|---|---|---|
| whole band, 122.88 MS/s × 16 bit real | 1.97 Gb/s | no (12-bit packed: 1.47 Gb/s, still no) |
| 30.72 MS/s complex (all of HF, ~0.5–28 MHz), 16 bit | 983 Mb/s | no |
| same, 12-bit packed | 737 Mb/s | barely; ~5 dB worse floor (12 bits cuts into the ADC noise of ~3 LSB16 rms) |
| 15.36 MS/s complex (~13 MHz slice), 16 bit | 492 Mb/s | yes, full quality |
| 7.68 MS/s complex (~6.5 MHz), 16 bit | 246 Mb/s | comfortably |

Lossless compression doesn't close the gap: real HF signals carry about
10–12 bits of entropy per sample.

**What the A9 can send is unknown.** 500 Mb/s is about 40 k
packets/s through the Linux stack on 667 MHz cores. **Measure first on
the test unit:** iperf3, then a UDP sender reading from a DMA ring
(`sendmmsg`, maybe zero-copy).

**Not from the channelizer's bins.** Bins are 2× oversampled, so
streaming a contiguous run of them doubles the rate. The receiver would
also have to re-synthesise them, which no common SDR program does. That
is fine for narrow slices to a custom client, wrong for "the band to
SDR++".

**A wideband DDC:**
* NCO, fs/4 real→complex step, then a cascade of half-band decimators
  down to 30.72 / 15.36 / 7.68 / … MS/s complex, 16 bit (or 12 packed)
* its own DMA ring
* half-bands are cheap (most taps are zero, each stage at half the
  rate): roughly 8–14 DSP, 2–3 k LUT, 1–2 BRAM

Two ways to ship it:

1. **In the channelizer bitstream:** about 54/80 DSP, ~11 k/17.6 k LUT,
   ~50/60 BRAM together. One unit then serves web users from bins and a
   PC from the wideband stream at once. In the lease model the stream is
   one Protocol-class lease on the single wideband slot. Watch BRAM and
   timing.
2. **As its own loadable bitstream**, or its own firmware mode: the
   whole FPGA for the wideband path, with no web receiver while it runs.
   * **Simpler:** no resource or timing pressure from the channelizer.
     BRAM to spare for a deep FIFO (smoothing the Linux side) and a
     longer, sharper decimator chain. It could have several parallel
     slices if the link allows, e.g. two 7.68 MS/s slices on different
     bands.
   * **Switching:** web888d loads bitstreams already (`bitstream =`,
     via devcfg/fpga_manager). A mode switch (config or admin page)
     stops the receiver service, loads the wideband bitstream and
     starts the streaming server. A separate small daemon could do the
     same.
   * It can be built and tested independently of the channelizer, and
     earlier, since it is much smaller.

Which way depends on the throughput measurement and on whether
"receiver for web users" and "front end for a PC" are wanted at the
same time on one unit.

**Protocols on the PC side:**
* **SoapyRemote** first: SDR++, GQRX and CubicSDR use it through
  SoapySDR, and it has a native 12-bit packed format (CS12).
* **VITA-49 (VRT)** later: the standard for wideband I/Q, with real
  sample timestamps from the GPS PPS (TDoA, research).
* ka9q-radio: unclear whether it takes network I/Q as its front end;
  to check.

### 3.6 FFT architecture: radix-2² SDF (chosen 2026-10-28)

The bank delivers one frame of 4096 real branch sums every D = 2048
samples, so at the ADC clock (122.88 MHz) the FFT has to take **one
complex point per clock without pause**: the 4096 real sums packed as
2048 complex values (even branch + j·odd branch), then a split stage
into the 2049 bins. A single-path delay-feedback (SDF) pipeline does
exactly that. Radix-2² (He and Torkelson) keeps radix-2's simple
butterflies but needs a non-trivial complex multiplier only after every
second stage.

```mermaid
flowchart LR
  pfb["polyphase FIR<br/>2 branch sums / clock<br/>2T DSP"] --> pk["pack<br/>even + j·odd"]
  pk --> pairs["5 stage pairs<br/>BF2I + BF2II, then ×W<br/>L = 2048, 512, 128, 32, 8"]
  pairs --> b11["BF2<br/>L = 2"]
  b11 --> sp["reorder + split<br/>pairs k, n − k"]
  sp --> out["2049 bins<br/>selector, |X|²"]
```

* **2048 points = 5 radix-2² stage pairs + one radix-2 stage.** Each
  pair: BF2I (x0 ± x2, x1 ± x3), BF2II (the same with a trivial −j on
  one difference), then one twiddle multiply, W_L^{0, 2r, r, 3r} for the
  four outputs (bypassed where the twiddle is 1, which 18-bit twiddles
  can't hold exactly). The last stage (L = 2) has no twiddle.
* **Multipliers:** 5 complex multiplies of 25 × 18 bits, 3 DSP48 each:
  **15 DSP**, against about 30 for radix-2 SDF (10 non-trivial
  multipliers). The split stage needs one more (3 DSP).
* **Delay lines:** 1024 + 512 + … + 1 = 2047 complex words of 2 × 25
  bits in total: the long ones (1024, 512, 256) in BRAM (about 3 BRAM36),
  the rest in SRL/LUT RAM. Twiddles: each multiplier has its own table,
  W_L^e for e < 3L/4 (1536, 384, 96, 24 and 6 entries of 2 × 18 bits,
  `fpga/rtl/gen/pfb_tw_*.mem`); a shared quarter-wave table would save
  about 2 BRAM36 more.
* **Output order:** bit-reversed. The split stage needs X[k] and
  X[n − k] together anyway, so one frame buffer (2048 × 50 bits,
  double-buffered: about 6 BRAM36) does the reorder and the pairing. The
  bin selector and the power accumulator then see natural order. The
  split drops bin n (Nyquist), so it gives one bin per clock.
* **Rounding** (the fixed-point model's `FftArch::Radix22`, which is
  the bit-exact reference): every butterfly output gets the stage's
  rounded halving if it has one (stages 1–4 and 8–11), then saturates;
  each twiddle product is rounded once (round half up: add 2^16, shift
  by 17). At the chosen widths the error is 22.8 dB below the ADC noise
  for a −1 dBFS tone and 29.6 dB for eight tones (radix-2: 23.8 / 28.3),
  with no saturation: the same floor, +0.02 dB.
* **Polyphase FIR:** 4096 branch sums per 2048 samples is two per clock,
  each T taps: 2T multiply-accumulates per clock (**22 DSP** at T = 11).
  The history goes from tap to tap: each tap has a RAM of two half-blocks
  (2048 samples each, two per 32-bit word: 2 BRAM36 a tap). A word is
  read twice, in the first half of one frame and the second half of the
  next; the second time it moves on into the next tap's RAM, at the
  address where that tap has just read its own word for the last time. So
  only tap 0 (three half-blocks: written in ascending order, read in
  descending) chooses between RAMs. The sums are two DSP cascades, tap t
  running t clocks behind tap 0, and the rounding is a constant in the
  first DSP. Coefficients: 6 ROMs, taps t and T − 1 − t sharing one (the
  prototype is symmetric) and its single port: a word serves a tap for two
  clocks, so t reads at even positions and T − 1 − t at odd ones (Vivado
  2026.1 builds a ROM read on two ports twice). A ROM word holds
  four coefficients as h[4m + f] = c + f·d + r_f (35 bits, exact:
  `fpga/scripts/pack_coef.py`), one BRAM36 a ROM.
  * Until 2026-12-24 the history was 2T + 1 = 23 banks in rotation, all
    read at the same word, each tap picking its bank: two thirds of the
    FIR's 3300 LUTs were those muxes, the rest mostly the adder tree. It
    also relied on each tap's bank counter staying in step with the
    write counter: a clock too short for its paths (before the PLL locks,
    or when it loses its lock) could part them, and every bin was wrong
    until the next bitstream load. The chain has no such relation: after
    any upset it is right again once its history has been filled anew,
    23 half-blocks or 0.4 ms (`make sim-heal`).
* **Not Xilinx FFT IP:** the design stays our own GPL RTL, simulated
  with Icarus against the model, like the rest of `fpga/`.

**Test vectors:** `cargo run --release -p web888-dsp --example
pfbvectors -- DIR [FRAMES]` (server repo) writes `$readmemh` files from
the model: the ADC input and per frame the FFT input, its bit-reversed
output and the bins (`fpga/sim/vectors`), and the ROM tables
(coefficients, twiddles: `fpga/rtl/gen/pfb_*.mem`). Each Verilog block
is checked bit for bit against them: the FFT on `packed.hex` →
`fft.hex`, the split on `fft.hex` → `bins.hex`, the polyphase FIR on
`adc.hex` → `packed.hex`, and the whole chain on `adc.hex` → `bins.hex`
(`make sim-fft sim-split sim-fir sim-chain`).

### 3.7 Outputs: bin selector, power line, DMA (2026-10-28)

`rtl/fft/pfb_top.v` puts the chain's bins (one per clock, k = 0..2047)
into two DDR rings, each through an `axi_ring_writer` (AXI3, 64-bit,
16-beat bursts, ring of 128-byte bursts, `ptr` = bursts done). Frames
start with a header word, which the writer takes as a frame's start
(its `VARLEN` mode): a frame is accepted whole or dropped whole, by
the room for the longest one.

| stream | words |
|---|---|
| bins (`pfb_select.v`) | header `{0x5042, 1, gen[3:0], 0[7:0], frame[31:0]}`, then each selected bin `{Q[31:0], I[31:0]}` (I low, as RX samples; a full-scale sine reads 2^29: the 25-bit bin << 5) |
| power (`pfb_power.v`) | per line, 16 chunks: header `{0x5042, 2, chunk[3:0], 0[7:0], line[31:0]}`, then 64 words `{f32[2j+1], f32[2j]}` (128 bins, the even one low) |

* **Selection**: a 2048-bit mask in two banks of LUT RAM (64 × 32 bits).
  Software writes the bank not in use, then a new `gen`; the next frame
  switches banks and carries that gen in its header, so software knows
  which mask a frame used. At most NSEL = 64 bins a frame (the lowest set;
  more sets `truncated`): 64 bins are 31 MB/s. Bin 2047 can't be
  selected: bins go out a clock after they come, and its slot is the next
  frame's header (it is the band edge below Nyquist anyway).
* **Power**: |X|² exact, summed per bin over `frames` frames (one line:
  60 000 / frames lines a second, e.g. 3000 for 20) in a 2048 × 64-bit
  RAM (read, add, write back; the line's first frame starts from zero,
  its last sends the sums out). Each sum goes out as an IEEE float32
  with the mantissa truncated (`pfbfx::power_f32`), so software reads
  floats directly and the model stays bit-exact. A line is 33 KB.
* **Tests**: `make sim-out` (the two blocks on `bins.hex`: masks
  switched between frames, truncation, every word; the power line
  against `power.hex`) and `make sim-top` (ADC samples to both rings in
  AXI memory models with random backpressure, read back and compared).

### 3.8 The bins tuner (2026-10-29)

On the A9, web888d on bins tops out at 10-14 listeners with waterfalls
(server `doc/m6-channelizer.md` §6): reading 64 bins at 60 kS/s, and
turning and decimating each user's bin, take most of both cores. The
tuner (`rtl/fft/pfb_tune.v`, `TUNE` = 64 users, 32 until 2026-12-24) does
the per-user part in the PL and hands 12 kS/s receivers to the stock RX
ring, so the CPU gets the audio rate (64 users: 6 MB/s) instead of the
bins. The numbers below are the 32-user tuner's; 64 take twice the
history (8 BRAM36, in two banks of 4096 × 36), 7680 of the 10 240 clocks
between outputs (of 8192 at 98.304 MHz), and one more bit in the EV
window (users 32..63 at words 192..255).

* **Tuning**: a user is a 48-bit frequency word (the stock RX NCO's,
  f / fs × 2^48). Its bin is k = round(inc / 2^36), its offset from the
  bin's centre a 32-bit phase step at the 60 kHz frame rate, pinc =
  (inc − k·2^36) >> 5. Written through the EV window after the mask;
  the high word commits and restarts the user's phase.
* **Capture**: each user's comparator keeps its bin's sample as the
  chain's bins stream past (no frame buffer); at the frame's end all go
  to a shift register.
* **Mixer** (a user a clock, 32 clocks a frame): `sincos32.v` (`nco.v`'s
  table and Taylor step on a 32-bit phase), x · e^−jp, rounded at 2^−23
  and saturated to 18 bits (headroom to −6 dBFS; the step 2^6 bin units:
  −128 dBFS in 2.4 kHz, under the ADC's floor), into a 128-sample history
  per user ({user, frame mod 128}: 4096 × 36 bits, 4 BRAM36).
* **Decimator**: after every 5th frame, 120 taps per user (Kaiser, pass
  4.8 kHz, stop 7.2 kHz, ~76 dB; `tune_fir.mem`, DC gain 2^18) on two
  multipliers, one tap a clock: 3840 clocks of the 10 240 between
  outputs. out = (acc + 2^6) >> 7: a full-scale sine reads 2^29, as RX
  samples. AM's ±5 kHz edges fall in the transition band (a fraction of
  a dB down).
* **Out**: a frame of 32 `{Q, I}` words per output instant to an
  `axi_ring_writer` on HP2 (idle in the channelizer build), through the
  stock RX registers; irq 2. Whole frames only: a pass emits if the ring
  was running when it began.
* **Model and tests**: `fpga/scripts/tune_model.py` is bit-exact; `make
  sim-tune` (32 users, edge cases, random bins, a ring restart mid-pass:
  every word equal, whole frames) and `make sim-core-pfb` (through the
  registers: the −12 dBFS tone's user reads 2^29 · 10^(−12/20), an empty
  one 0).
* **Capture as built**: a 64-deep LUT-RAM queue of {users matching,
  sample}, the users handed to the mixer one a clock as their bins come
  (a first version with 32 sample registers and a loadable shift
  register took 5177 LUTs: the build at 118 %). The tuner: 1021 LUTs, 4
  BRAM36 (its history), 0.5 (sincos), 8 DSP.
* **Fitting the xc7z010**: with the tuner, synthesis moved the FIR's
  history banks, then the ring FIFOs and the 1024-word FFT delay lines,
  from block RAM to LUT RAM (over the 6000 there; global synthesis put
  all banks there: 225 % LUTs). Pinned by `ram_style`: 22 of 23 FIR
  banks, the bins and power FIFOs (`sync_fifo` STYLE), delay lines of
  512 words and more; the tuner's FIFO 64 words in LUT RAM. The build:
  LUT 87.5 % (synthesis), BRAM 56.5 of 60, LUT RAM 1855; WNS −0.316 ns
  against the 7.6 ns guarded constraint (+0.22 ns against 8.138 ns), the
  worst path a FIR bank's block RAM into a DSP.
* **Timing closed** (hw c9401b0, CI 40919658723): the FIR's RAM and ROM
  outputs registered twice (−0.316 → −0.194 ns), then the FFT's twiddle
  exponent registered before the table, the selector's mask bits
  registered with the bin, and `cfg_r` started from its initial value
  instead of `rst`'s fan-out. WNS +0.058 ns with the guardband (the ADC
  input pins, as in the stock HF build; the worst internal path +0.065
  ns, in the tuner); LUT 83.8 %, BRAM 56.5 of 60.
* **Memories back in block RAM** (hw ae7a7a5, CI 43018104116,
  2026-11-11): the split stage's double buffer was built twice (one
  array read on two ports and written on a third: 12 BRAM36); as two
  memories, the one not being written read on both ports, it is 6. The
  split's twiddles and the FFT's first table are quarter waves (1 and
  0.5 BRAM36, the latter out of LUT logic). The room went to what
  synthesis had built from LUTs: the FIR's coefficient ROMs 0 and 1 and
  the FFT's 510- and 254-word delay lines (the 512-word pin missed them:
  the butterfly passes D - 2). The tuner's 64-word ring FIFO, which
  synthesis then put in a block RAM of its own, is pinned to LUT RAM
  (hw a6e1f68, CI 43023497505). **LUT 83.8 % -> 65.4 %** (14 748 ->
  11 515), **BRAM 54.5 of 60**, DSP 65; WNS +0.058 ns with the guardband
  (the ADC input pins, as before); bit-exact as before (`make sim`).
  **On the unit** since 2026-11-11 (web888d v0.8.0): signature
  0x0e5d2010, RX 12 020 frames/s, FT8 decodes on eight bands at the rate
  of the build before, 8 web sessions with distinct zoomed views clean.
* **On the unit** (2026-10-29, `private/tune-test-kit`): 32 users at
  12 kS/s, FT8 decodes, 20 mixed-view web sessions + 2 skimmers clean
  (server `doc/m6-channelizer.md` §6). A ring restart mid-pass first
  left the headerless ring a part-frame off (every channel another's
  samples): fixed both in web888d and in the RTL.

### 3.9 Zoom spectra (2026-11-11: built, timing met, on the unit)

A zoomed waterfall view is today the server's largest cost per session:
on the unit, a session's own 240-480 kHz view adds 7-9 % of a core on
the DSP pool and about 1 % on the hw thread, two to three times its
audio (server `doc/m6-channelizer.md` §6). The CPU reads the view's bins
in bursts and puts each through an FFT. The bins are all there in the
PL every frame, so the FFTs can be too: the zoom engine (`pfb_zoom`)
takes jobs, "bins k0 .. k0 + B − 1, FFT length n", and puts each job's
power spectrum on the power ring. The device has the room since §3.8's
last step (LUT 65 %, BRAM 54.5 of 60, 15 DSP free).

```mermaid
flowchart TD
  bins["the chain's bins<br/>one per clock, k = 0..2047"] --> cap["capture: n frames of B bins<br/>22-bit I/Q, bit-reversed order"]
  jobs["job queue (EV window)<br/>k0, B, n, shift, tag"] --> cap
  cap --> ram["work RAM<br/>4096 x 44 bits, two contexts"]
  ram --> fft["one FFT processor, in place:<br/>window pass, log2 n radix-2 passes,<br/>block floating point per bin"]
  fft --> ram
  ram --> out["the middle n/2 points of each bin:<br/>power, float32"]
  out --> ring["power ring (HP1)<br/>chunks of type 3, between the power line's"]
```

**The numbers that shape it.**

* A view's FFT length is the server's today (`binview.rs`): bins no
  wider than a display pixel, n = 2^ceil(log2(60 000 · px / span)), and
  of each bin's spectrum the middle n/2 points (±15 kHz), side by side.
  So a view of px points takes about 2 · px samples a spectrum,
  whatever its span:

  | span (1024 px) | bins B | n | samples B · n | capture |
  |---|---|---|---|---|
  | 7.68 MHz | 257 (two jobs: B ≤ 256) | 8 | 2056 | 0.13 ms |
  | 960 kHz | 33 | 64 | 2112 | 1.1 ms |
  | 480 kHz | 17 | 128 | 2176 | 2.1 ms |
  | 240 kHz | 9 | 256 | 2304 | 4.3 ms |
  | 60 kHz | 3 | 1024 | 3072 | 17 ms |
  | 30 kHz | 2 | 2048 | 4096 | 34 ms |

* **Memory is the limit, by time.** A spectrum of resolution df takes
  1/df seconds of every bin it covers: B · n samples held for n frames.
  The arithmetic is nothing next to that (a 480 kHz job's FFTs take 0.15
  ms). So the engine is one work RAM of 4096 samples, and its capacity
  is 60 000 / n spectra a second for views that fill it: 468 a second
  at n = 128, 234 at n = 256.
* **No overlap, no averaging in the PL.** The CPU overlaps its FFTs by
  half to read fewer frames; here the frames are free, so blocks don't
  overlap (no samples kept between FFTs). Averaging A spectra a line
  would need an accumulator per view in flight (16 views: 15 BRAM36), so
  each job is one spectrum and the server sums a line's jobs: 4.4 KB a
  job against the 2 MB/s of bins a 480 kHz view reads today.
* **What that buys**, at 20 lines/s and n = 128 (480 kHz views at 1024
  px): 4 distinct views with 5.8 spectra a line (today's budget is 6), 8
  with 2.9, 16 with 1.5; at 10 lines/s twice the views. Under load the
  server may take n one step lower (FFT bins two pixels wide): half the
  capture time and half the samples, so four times the spectra. Views
  several sessions share count once; views wider than 7.68 MHz stay on
  the power line, and views inside a channel (12 kHz and under) on the
  RX channel's samples, as now.

**Jobs.** One 32-bit word through the EV window (word 128):
`{tag[5:0], shift[2:0], logn[3:0], B − 1 [7:0], k0[10:0]}`, logn 3..11,
B · n ≤ 4096. A 16-deep queue (LUT RAM); CFG 0xA0 bit 2 turns the engine
on (off: the queue and both contexts cleared). STS 0x58: `{capability
(1) [31:28], sticky queue-overflow [24], queue free [20:16], jobs done
[15:0]}` (bit 25: a job out of range was dropped); it reads 0 on
bitstreams without the engine, so software can ask.

**Work RAM and contexts.** One true dual-port RAM, 4096 x 44 bits (5
BRAM36). Two contexts, the halves: a job of up to 2048 samples takes
one, a larger job both (it waits for both). A context goes capture →
FFT → output → idle; capture starts at a frame's start.

**Capture.** As the bins stream past, bin k0 + b of the job's frame t
is written to `{b, bitrev(t)}` (b · n + the bit-reversed t: the FFT then
runs in place with its output in order). The sample is the 25-bit bin
shifted right by `shift` (rounded), saturated to 22 bits; a saturation
sets the job's flag. Shift 3 keeps the ADC's noise in a bin at 6.6 LSB
rms (53 LSB of the 25-bit bin) with room up to a full-scale sine in one
bin, just; the server takes 4 for a job whose bins the power line shows
above −6 dBFS. No multiplier here: two contexts may capture the same
clock.

**FFT processor** (one, serving the context that finished capturing;
both ports, stalled in the clocks a capture writes):

* **Window pass**: each sample times the 4-term Blackman-Harris window
  the server uses (periodic, so length n is the 2048-point table at
  stride 2048/n; symmetric: 1024 entries x 17 bits, a RAMB18, the peak a
  constant), on the butterfly's four multipliers (two samples every
  two clocks, as a butterfly).
* **Passes**: radix-2, decimation in time, a butterfly every two clocks
  (two reads, two writes): n · log2 n clocks an FFT. Twiddles from the
  split stage's quarter-wave table through its free port (W_4096^k, 18
  bits; pass p uses every 4096/2^p th).
* **Block floating point per bin**: the words can't hold both a
  carrier's growth (n) and the noise's (√n) with a fixed scaling. Each
  pass halves or quarters its outputs (rounded) by the largest top five
  bits m of any component the pass before wrote for the bin (the first
  pass: the window pass): no shift for m < 13, one for m < 26, else two
  (a butterfly grows a component by at most 1 + √2, so nothing
  overflows); the bin's exponent e counts the shifts. A bin of noise is
  never scaled; a carrier costs only its own bin precision.
* **22 bits, by the model** (`scripts/zoom_model.py quality`: the floor
  beside a carrier against a float FFT of the same bins, 40 spectra).
  Noise alone: +0.1 dB at any n. With 18-bit words a −30 dBFS carrier
  raised its own bin's floor by 2.6 dB at n = 128 and 12 dB at n = 2048
  (17 dB with thresholds at 2^15 and 2^16): a brighter 30 kHz stripe
  around every strong station. With 22: +0.35 dB at most up to −30 dBFS;
  a −10 dBFS carrier +2 dB at n = 128 and +11 dB at n = 2048, in its
  own bin only; the next bin +0.1 to 0.4 dB throughout.

**Output.** For each bin, lowest first, points j = −n/4 .. n/4 − 1 (the
middle 30 kHz, ascending): re² + im² (exact), as a float32 with 2 · (e
+ shift) added to its exponent, mantissa truncated (as the power line's
`power_f32`). The server divides by the window's gain. On the power
ring in the power line's framing: chunks of a header `{0x5042, 3,
chunk[3:0], 2'd0, tag[5:0], number}` and up to 64 words `{f32[2i + 1],
f32[2i]}`, number = `{saturated, 11'd0, chunks − 1 [3:0], frame[15:0]}`
(the capture's first frame). At most 16 chunks a job. A chunk starts
only while the power line isn't sending and the ring writer's FIFO has
room for it (the results wait in the work RAM), so the power line's
timing is untouched.

**Cost** (hw CI 43068822343): the engine 2174 LUTs, 5.5 BRAM36 (the work
RAM and the window), 6 DSP at synthesis; the build LUT 77.5 % (13 637),
BRAM 59 of 60 (the FFT's 254-word delay line back in LUT RAM), DSP 71 of
80; **WNS +0.058 ns** with the guardband (the ADC input pins, as
before). A first run missed it by 6 ps in the tuner, not the engine:
a user's phase read, restarted and stepped in one clock; now two (the
tuner still bit-exact). No new AXI master, ring or interrupt.

**Driver and server.**

* Driver: one ioctl, `ZSDR_PFB_ZOOM` (up to 16 job words; returns how
  many the queue took), and the capability and counters in
  `zsdr_pfb_info`/`zsdr_pfb_status` (both carry their size). The power
  stream's read is unchanged: type 3 chunks come with the lines.
* web888d: the power ring's parser hands type 3 chunks on by tag. A
  zoomed view becomes jobs instead of bursts: per line, A jobs spread
  over the line's period (two jobs each for views above 4096 samples
  or 256 bins),
  A from a budget shared by all views (the work RAM's time: Σ n · jobs/s
  ≤ about 50 000), then the line rate, as the pool sheds today. The view
  sums its jobs' spectra, takes dB and rebins, as it does with its own
  FFTs' output. The iq backend gets the same job interface from its
  software bank, so the server side is built and tested without the
  bitstream; bitstreams without the engine keep the bursts.

**Expected gain**: the pool's 7-9 % a view goes down to summing and
rebinning about 1100 floats a job, and the bins read to 4.4 KB a job;
both to be measured (step 2 below) before the RTL is written.

**Steps.**

1. `fpga/scripts/zoom_model.py`, bit-exact reference (capture, window,
   passes with their scaling, power) ✓ (2026-11-11): against a float FFT
   of the same bins it settled 22-bit words and the scaling thresholds
   (above).
2. ✓ (server `doc/m6-channelizer.md` §6): on the A9 a 480 kHz view on
   jobs costs 0.83 % of a core, 8.3 % on its own FFTs.
3. `rtl/fft/pfb_zoom.v` ✓: `make sim-zoom` (24 jobs equal to the model:
   n 8 to 2048, 1 to 256 bins, both contexts, concurrent captures,
   saturation, a full queue, bad jobs, the engine switched off mid-run)
   and `make sim-top` (six jobs sharing the ring with a power line every
   second frame: the stream whole, every line and spectrum right). Not
   simulated: a reset mid-run, the engine switched off during an FFT.
4. Driver ioctls (`ZSDR_PFB_ZOOM`, `ZSDR_PFB_ZOOM_INFO`) ✓ and the
   zynqsdr backend ✓. **On the unit** (2026-11-11, hw CI 43068822343's
   bitstream, the driver with the unit kernel's symbol CRCs, web888d
   af628da): a 480 kHz view's averaged spectrum through the engine and
   through the CPU's FFTs (the engine switched off) agree: median
   difference 0.04 to 0.18 dB, the floor −97.1 against −97.2 dB, the
   same carriers. Load (server `doc/m6-channelizer.md` §6): 16 distinct
   480 kHz views at 20 lines/s without a gap, the pool at 60 % of a core
   (before: shedding to 17 lines/s at 99 %).

**Open.**

* 4096 samples serve 16 distinct 480 kHz views at 1.5 spectra a line. A
  second work RAM would double that; it doesn't fit beside the tuner
  today (it would with T = 10 or a narrower power accumulator).
* Float32 points; 16-bit log points would halve the ring's bytes (only
  worth it if step 2 shows the read matters).
* Dragging: a job is 2-34 ms old when it arrives, so a moved view needs
  no margin bins or held spectra; the server's settle logic can go for
  job-fed views.

### 3.10 VHF by undersampling (2026-11-12: built, ran on the unit)

The board's VHF input (the RF switch, `MODE_SET`) feeds the same ADC.
The stock firmware's airband mode clocks the ADC at 98.304 or 110.592
MHz and tunes the third Nyquist zone (fs..1.5 fs, upright): the band
lands at 0..fs/2 as HF does. The channelizer doesn't care what band its
input came from, so the same datapath serves VHF; only the rates move
with the clock.

| ADC clock | zone 2 (RF) | bins | frames | tuner to 12 kS/s |
|---|---|---|---|---|
| 122.88 MHz (HF) | (122.88..184.32, no filter for it) | 30 kHz | 60 kS/s | ÷5 |
| **98.304 MHz** | **98.304..147.456 MHz** | **24 kHz** | **48 kS/s** | **÷4** |
| 110.592 MHz | 110.592..165.888 MHz | 27 kHz | 54 kS/s | ÷4.5: no |

* **98.304 MHz** (the stock airband profile 0): airband 118-137 MHz and
  2 m 144-146 MHz inside, and every rate a whole multiple of 12 kS/s.
  The frames at 48 kS/s are 4 × 12 k (web888d's audio chain and HPSDR's
  48 kS/s need that); 110.592 MHz's 54 kS/s aren't. At 122.88 MHz the
  airband would straddle fs (118-122.88 MHz folds onto 122.88-127.76
  MHz).
* **Everything scales with the clock**: a bin is flat to ±16.8 kHz and
  rejects beyond ±31.2 kHz (±21 / ±39 at HF), so a channel up to ±4.8
  kHz wide within ±12 kHz of a bin's centre is clean. The zoom engine,
  the power line and the bin mask count frames and bins, not Hz.
* **The tuner** decimates by 4 (`pfb_tune` `DEC`), its FIR designed for
  48 kS/s with the same edges (pass 4.8 kHz, stop 7.2 kHz; 120 taps:
  0.0005 dB ripple, 87 dB stopband, against 0.003 / 74 dB at ÷5). A pass
  takes 3840 of the 8192 clocks between outputs. Frequency words, bins
  and offsets are in units of fs, so its tuning is unchanged.
* **The build**: `make pfb_vhf` (`web888_core` `PFB_VHF = 1`, the VHF
  PLL setup, constrained as the vhf build at 9.0 ns with 0.5 ns guard
  for 110.592 MHz: 8.5 ns against 98.304 MHz's 10.17). The signature's
  [11:8] (no WF channels in this build) is the clock plan: 0 HF, 1 VHF,
  so web888d knows the tuner's rate and refuses a bitstream that doesn't
  match the clock (signature `0x0E5D2110`). The driver needs no change:
  `RX_START` takes 40 for the tuner at either clock (R2 feeds nothing in
  this build; the driver accepts only 40 there). CI (hw aab5230): **WNS
  +0.456 ns** with the guardband, LUT 77.5 %, BRAM 59 of 60, DSP 71.
* **Simulated**: `make sim-tune` runs the tuner at ÷5 and ÷4, both
  bit-exact to `fpga/scripts/tune_model.py`; `make sim-core-pfb` runs the
  whole build both ways through its registers (at 98.304 MHz: the
  −12 dBFS tone in bin 100 at 2.4 MHz, its tuner user at 2^29 ·
  10^(−12/20)).
* **Server** (web888-ng `crates/zynqsdr`): `[radio] band = "vhf"`
  programs the Si5351 to 98.304 MHz before loading, sets the RF switch,
  and maps RF to baseband (RF = fs + baseband) for the tuner's words,
  the bins (`first_hz` = fs) and the tunable range; NBFM for 2 m.
* **On the unit** (2026-11-12, web888d 1abb5f2 `--band vhf`, the VHF
  connector open, the antenna on HF only): the Si5351 at 98.304 MHz,
  signature 0x0e5d2110, **RX 12 035 frames/s** (the tuner's 12 kS/s:
  the clock is right); no overloads or drops. The power line's median
  -99.8 dB in 48 kHz display bins (HF with its antenna: -91.6 dB in 60
  kHz), the ADC's DC in the zone's first bin, one spur 3 dB over the
  floor (125.004 MHz). HF's strongest carriers don't show where they
  would land (>55 dB: the RF switch is on the VHF path). The zoom
  engine's 384 kHz view: 375 Hz points at the line's floor scaled.
  Back to HF by restarting the service: 122.88 MHz again, RX and FT8 as
  before.
* **On an antenna** (2026-12-03, another unit): airband ATIS and
  controllers, APRS and a 2 m repeater. Strong signals between 148 and
  196 MHz fold in: images of 152.9-154.5 MHz were seen.
* **Not known yet**: the VHF input's filter, measured with a generator
  (FM broadcast 88-98.3 MHz would land mirrored on 98.3-108.6 MHz), its
  gain, the noise figure.

### 3.11 The raw ADC samples around an event (2026-12-24)

What overloads the ADC is often over in microseconds, and none of the
streams shows it: the power line says which band rose, 0.3 ms at a time.
`rtl/adc_capture.v` keeps the ADC's own samples, all of them, in a DDR ring
through the port the channelizer left free (HP3): four samples a word,
246 MB/s, a quarter of what the port takes. A trigger (the ADC's overflow
pin, a level, or software) lets it go on for a set number of bursts and
then stops the feed at a burst's end, so the ring freezes with what came
before and after. The driver gives it 4 MB: 2^21 samples, 17 ms.

It writes only while armed, and takes no block RAM (the writer's FIFO is 64
words of LUT RAM). A word lost to a slow memory, or the ADC clock's PLL
unlocking, ends the capture and marks it `broken`: a gap in it would be
invisible. `make sim-capture` runs 240 captures with every sample its own
number: each ring in order, its end and its trigger where the registers say;
then a PLL unlock and a memory that stops.

**Cost and result** (2026-12-24, hw CI 51494202802; with the shorter FIR
chain, whose coefficient ROMs and history take less, and 64 tuner users):
LUT 66 % (11 697), slices 98 %, **BRAM 59 of 60**, DSP 64 of 80; WNS +0.058 ns
with the guardband, the VHF build +0.570 ns.

**On the unit** (the same day): `zsdr-test` all passed five times in a row on
the HF build, both builds ran web888d with 64 receivers. The first two
overloads of the ADC caught were 12 and 95 samples at full scale, as many as
the overflow counter said. The ADC clock taken away for 10-90 ms, 31 times:
the chain came back each time (267 unlocks counted), FT8 as before.

## 4. Server side

* New backend next to the stock-driver one: the `Radio` trait gains (or
  a new trait offers) "bin streams" and a "full-band power line" instead
  of tuned channels. The lease manager leases bins: two users in the
  same bin share its stream, and CPU cost follows users, not bins.
* The fine stage per user is `Shifter` + `AudioChain` at 60 kS/s
  (`crates/dsp/src/pfb.rs`, `PfbChannel`).
* The waterfall becomes zoom-FFTs over bins plus the full-band power
  line. The WF scheduler and slot time-sharing go away for this backend.
* The iq backend can run the same model (complex input), so the whole
  server can be developed against it without the bitstream.

## 5. Plan

1. **Software model** (server `crates/dsp/src/pfb.rs`): float reference
   and tests done; T sweep, noise floor against today's chain and the
   A9 fine-stage bench in §3.1. Recordings (8 bit, ~48 dB) can't show
   effects at −100 dB; they got a comparison and a listening check
   through the complex bank instead (§3.3).
   * float reference: prototype design, analysis filter bank, per-user
     fine stage ✓
   * tests: bin placement, flatness, alias rejection, noise floor
     against the current tuned chain
   * A9 bench of the fine stage per user
2. **Fixed-point model**: word lengths chosen (§3.2,
   `crates/dsp/src/pfbfx.rs`). FFT architecture chosen: radix-2² SDF
   (§3.6), modelled bit-exact; reference vectors from
   `examples/pfbvectors.rs` ✓ (2026-10-28).
3. **Verilog**: polyphase FIR, streaming real FFT, accumulator, bin
   selector, ring DMA; simulated (Icarus/Verilator) against the
   fixed-point vectors; synthesis in CI for resources and timing.
   * R2²SDF FFT (`fpga/rtl/fft/`, `make sim-fft`): bit-exact to the
     model on two frames ✓ (2026-10-28), with per-stage twiddle ROMs.
   * Split stage (`pfb_split.v`, `make sim-split`): bit-exact ✓. It
     drops bin N (Nyquist: real, half of it above fs/2), so a frame of
     2048 clocks gives exactly 2048 bins, one per clock.
   * Polyphase FIR (`pfb_fir.v`, `make sim-fir`): bit-exact ✓. The
     history is 2T + 1 = 23 half-blocks of 2048 samples, two per 32-bit
     word: one BRAM36 each; every bank reads the same word, each tap
     muxes its bank. Coefficients: 6 ROMs (taps t and T - 1 - t share
     one through its two ports, the prototype being symmetric).
   * The whole chain, ADC samples to bins (`pfb_chain.v`, `make
     sim-chain`): bit-exact ✓ (2026-10-28).
   * ROM tables in `fpga/rtl/gen/pfb_*.mem`, written by the model's
     `examples/pfbvectors.rs`: coefficients, and per-stage twiddles
     (W_L^e for e < 3L/4: 2046 entries in all instead of 5 × 2048).
   * BRAM estimate, before synthesis: history 23, coefficients 18 (2K ×
     40 bits takes 3 BRAM36), split buffer ~6, FFT delay lines ~4,
     twiddles ~3: ~54 of 60, before the register file and DMA FIFOs.
     Tight; T = 10 (90 dB) saves 5. Measured: 51.5 (next item).
   * First CI run of `make pfb` (out of context, 29c725c): LUT 8440
     (48 %), registers 2551 (7 %), **BRAM 51.5 of 60 (86 %)**; timing
     **WNS −10.07 ns**: the FIR summed its 11 products in one clock (a
     16.2 ns chain of 8 DSPs). Now a registered pairwise tree (4 levels),
     still bit-exact.
   * Second run (aeba121): **WNS −4.56 ns**, now the FFT's twiddle
     multipliers (products, sum, rounding and saturation in one clock:
     11.5–12 ns). Those and the split's multiply are now pipelined one
     carry chain per clock (twiddle stages 5 clocks, split 8); still
     bit-exact. Same BRAM (51.5) and LUTs (8513).
   * Third run (54a1220): **WNS −2.72 ns**, now the butterflies: the
     exact sum, the rounded halving and the saturation compare were three
     carry chains in one clock (plus the −j negation in the BF2II stages
     and the BRAM's 2.45 ns clock-to-out on the delay-line loop). Now four
     clocks per butterfly: the input, the exact sums, the halving, then a
     saturation on the top three bits (no compare) and the output select.
     For D > 32 the feedback delay line is two shorter (the two registers
     are inside its loop); for D ≤ 32 the input and the differences get a
     shift register each, so the D = 1 stage pipelines too. Still
     bit-exact.
   * Fourth run (bc36069): **timing met, WNS +0.064 ns** at 122.88 MHz
     with the 0.4 ns guardband; BRAM 51.5 of 60, LUT 7764 (44 %). The
     channelizer datapath is ready for a test build with the register
     file and DMA around it.
   * Outputs (§3.7): bin selector, power line, two ring writers
     (`pfb_top.v`); `make sim-out`, `make sim-top` (ADC to DDR) pass.
     The out-of-context run now synthesises `pfb_top`.
   * First `pfb_top` run (96b8058): BRAM 51.5, LUT 13 026 (74 %; Vivado
     moved some chain memories to LUT RAM), DSP 56; **WNS −0.74 ns** in
     the power line's line bookkeeping (a 16-bit add and compare at a
     frame's start) and the FIR's tap → bank modulo (−0.33). Now: the
     power line's tests come from registers computed during the frame
     before, and each tap's bank is a register stepped with the block
     (`base`, the second half one less). Still bit-exact.
   * Second `pfb_top` run (3b66e52): **timing met, WNS +0.073 ns**; BRAM
     51.5 of 60, LUT 12 846 (73 %), DSP 56 of 80.
4. **Driver and backend**: registers for bin masks and the power line,
   the server backend, the iq-backend variant.
   * The bitstream: `web888_core` with `PFB = 1` (`make pfb`,
     `websdr_pfb.bit`, signature 0x0E5D0010; register map in
     `fpga/doc/register-map.md`), `tb_core_pfb` through the registers. CI
     (b86b1fe): **timing met in context, WNS +0.058 ns**, LUT 78 %, BRAM
     51.5 of 60 ✓ (2026-10-29).
   * The driver's `ZSDR_PFB_*` ioctls (`driver/`), `BinRadio` for web888d's
     zynqsdr backend (web888-ng `crates/zynqsdr/src/pfb.rs`) ✓.
   * **On the production unit** (2026-10-29, web888-ng-os, `zsdr-test`):
     no bus fault; 59 998 frames/s; the power line's strongest bin 43.9 dB
     over its weakest and 44.0 dB in the bins stream; masks, gens,
     truncation; 64 bins for 2 s without a gap or drop, 31 % CPU to read
     them ✓. (A first run had the board on its external clock input, by
     the test's own `CLK_SET 0`: 187.85 MHz, and it ran fault-free that
     far above the timing target too.)
5. **On the test unit**: noise floor, spurs, alias rejection on the air
   against the stock bitstream; CPU per user.

## 6. Open questions

* ~~Exact T, and the bin count~~ T = 11, 4096 branches (30 kHz bins): it
  fits.
* ~~Do the VHF airband modes carry over?~~ Yes, at 98.304 MHz (§3.10);
  110.592 MHz's 54 kS/s frames don't divide into 12 kS/s.
* ~~GPS timestamps for TDoA-grade I/Q~~ Done in v0.6.0: the PPS stamp.
* Wideband streaming (§3.5): in the channelizer bitstream or its own
  bitstream/firmware mode? First, the A9's sustained UDP send rate.
