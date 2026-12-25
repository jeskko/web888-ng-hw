# Hardware test plan

Sections 0-3 and 5 are about the first step, the open bitstream on the stock
firmware (October 2026; the stock-compatible bitstreams are frozen since).
Section 4 is the open driver, section 6 GPS. The project's units run
web888-ng-os from their SD cards since 2026-12-03.

## 0. Safety net on a remote unit: the watchdog

A unit nobody can power-cycle (the production unit) must not hang for
good. A hard hang (e.g. an AXI access nothing answers) stalls the CPU. The
Zynq's hardware watchdog then resets the board, if something armed it.
Nothing does on the stock firmware. `tools/wdt` (static ARMv7) arms it for
a test:

    wdt info                    # identity, options; disarms at once
    wdt keep 30 0 &             # kick every 7 s until /tmp/wdt.stop exists
    ...test...
    touch /tmp/wdt.stop         # disarm (magic close)
    wdt hang 30                 # simulate a hang: reset after 30 s

Facts on the stock firmware (production unit, 2026-10-28):
* `cdns_wdt` with `reset-on-timeout` in the DT (a timeout resets the
  board, not just an interrupt), `nowayout=0` (the magic close disarms
  it), and a 10 s default timeout. Options 0x8180: settable timeout,
  keepalive, magic close.
* `info` and `keep 30 40` disarm cleanly; the unit stays up.
* `hang 30`: ping is lost 30 s after arming. The board answers ping again
  25 s later, and ssh a second after that. sdrd, gpsd, chronyd and the
  stock web UI come back by themselves, and chrony sets the clock within
  about a minute (no RTC: the clock starts in the past).
* The SD's FAT partition is mounted read-only but remounted rw when stock
  saves its config. Run `sync` and check `mount` shows `ro` before
  anything that may reset the board.
* Kernel `panic=120` reboots 120 s after a panic; `panic_on_oops=0`.

Limits: the watchdog only runs while `wdt keep` runs. A hang during boot
(before anyone arms it) still needs a power cycle. So on a remote unit,
load test bitstreams at run time (`web888d serve --bitstream PATH`, with
`wdt keep` running) rather than by replacing `websdr_hf.bit` on the SD and
rebooting. The stock driver's device check has then already passed for
this boot.

### 0.1 web888d on a stock unit

First in the emulator (`emu/`: stock kernel and driver against the
`web888-pl` model; done 2026-10-28). web888d opened `/dev/zynqsdr`, read
the signature (12 RX, 2 WF at 122.88 MHz) and streamed RX at 48 kS/s with
waterfalls. It exited on SIGTERM, the driver released the device, and
stock sdrd started again. It also found a bug: musl's
`sched_setscheduler()` is an ENOSYS stub (the skimmers now use the raw
syscall). The emulator's CPU numbers are meaningless (slow syscalls).

On the unit, everything goes to `/tmp/w888` (tmpfs): web888d (CI artifact
`web888d-armv7-musl`), `ui/`, `wdt`, a config and a start/stop script:
* the watchdog first (`wdt keep 30 0`, nice -5), then `rc-service sdrd
  stop`, then web888d;
* `bitstream = "none"`: the stock bitstream that sdrd loaded stays, and
  nothing is reprogrammed;
* web on `127.0.0.1:18073` only (ssh tunnel; the public front end
  forwards to 8073), HPSDR off, no `[report]` (nothing uploaded);
* stop: SIGTERM to web888d, `rc-service sdrd start`, `touch
  /tmp/wdt.stop` (disarms within a kick interval).

Run on the production unit (2026-10-28, ~10 min, stock bitstream
`0xAA55020C`):
* web888d opened the stock driver: 12 RX, 2 WF, 122.88 MHz. RX at 48.0 k
  frames/s with `hw_rate_ok`, no driver messages beyond open and
  release, RSS 18 MB.
* Receiver page (relayed with `socat` + `ssh ... nc`, since the unit's
  sshd allows no port forwarding): audio with 0 underruns and 0 drops, the
  0-61 MHz waterfall, a zoomed waterfall, click-tune, FT8 labels.
* FT8 on 40/30/20 m: ~90 decodes per slot (261/144/333 in 7 slots).
  The decoders (now `SCHED_IDLE`, policy 5) use ~4.5 s of CPU per band
  and slot, as the bench said. DSP threads ~8 %, RX reader ~9 % of a core.
* No PPS correction (`clock_ppm 0`): the unit's GPS has no antenna, so
  there is no fix and no PPS. gpsd connected without a fix.
* Back to stock: web888d stopped on SIGTERM, sdrd started and reopened the
  device, the watchdog disarmed, no reset.
* `bitstream = "auto"` (web888d loads the stock `.bit` itself through
  devcfg; 2026-10-28, with go-ahead): works, 48.1 k frames/s.

**Open bitstream v0.1.0 (`0x0E5D020C`), loaded at run time on the
production unit (2026-10-28): hard hang, reset by the watchdog both times.**
Done step by step (`private/m4-test-kit/load-bit.sh steps`, output
streamed):
1. `cat websdr_hf.bit > /dev/xdevcfg`: exit 0, the load works.
2. SLCR afterwards (`tools/slcr-peek`, PS registers only):
   `FPGA_RST_CTRL = 0` (PL resets released), `LVL_SHFTR_EN = 0xf`,
   `FPGA0_CLK_CTRL = 0x00400500`.
3. The first PL register access (`tools/zynqsdr-probe`: open, then
   `GET_SIGNATURE`) never completed: the board hung, and the watchdog reset
   it about 30 s later. It came back on stock by itself.

So the bitstream configures, but nothing answers on M_AXI_GP0.
`axi_regs.v` answers every address and handles bursts, so the likely
reason is that its clock isn't running (the ADC-clock PLL in `clk_gen.v`
drives `M_AXI_GP0_ACLK`, and the bus reset is synchronised on it), or its
reset stays asserted. The vendor design clocks GP0 from the same kind of
PLL, but takes no reset from the PS (`proc_sys_reset` with a constant
`ext_reset_in`). Next, without any AXI access: put `pll_locked`, a
divided-down heartbeat of the PLL clock and the bus-reset state on EMIO
GPIO inputs, and read them from the PS GPIO controller (`0xE000A068`,
DATA_RO bank 2) through /dev/mem. That read is PS-side and safe even when
the PL's AXI is dead. Longer term: clock GP0 from a PS clock (FCLK) with a
CDC into the ADC domain, so a missing ADC clock can never hang the bus.

**Diagnosis (hw 9ddaf65, liveness bits on EMIO; `load-bit.sh diag`,
2026-10-28): the bus reset never releases, because fclk0 is off.** After
the load, with no PL access at all:

| bit        | read | meaning                                        |
|------------|------|------------------------------------------------|
| pll_locked | 1    | the ADC-clock PLL locks                        |
| clk_hb     | toggles | the PLL clock (GP0 clock) runs              |
| adc_hb     | toggles | the raw ADC clock runs                      |
| fclk_hb    | 0    | FCLK_CLK0 does not run                         |
| ps_resetn  | 0    | FCLK_RESET0_N stays asserted                   |
| bus_rst    | 1    | so the register file and AXI slave stay in reset |

`FPGA_RST_CTRL` reads 0 all the same: the PS holds FCLK_RESET0_N while
fclk0 is gated. The stock kernel leaves fclk0 disabled (devcfg sysfs:
`fclk_export` then `fclk/fclk0/enable` reads 0, rate 50 MHz); the vendor
bitstream doesn't use it. Writing 1 to `enable` started `fclk_hb`, took
`ps_resetn` to 1 and `bus_rst` to 0 at once. Put back afterwards (0,
`fclk_unexport`, sdrd restarted).

So an AXI slave held in reset never raises READY, and the first register
read waits for ever. Fix: the bitstream must not depend on fclk0 or
FCLK_RESET0_N. Take the bus reset from a power-on counter in the PL
(clocked by the PLL clock, like the vendor's constant `ext_reset_in`),
and drop the FCLK idea above: a PS clock is only there if the loader
enables it.

**Fixed (hw aba7f73): the open bitstream runs on the production unit
(2026-10-28).** The bus reset now comes from a PL power-on counter.
`load-bit.sh steps` with the watchdog kicker running:
1. devcfg load: exit 0. SLCR as before.
2. The first PL reads answer: signature `0x0E5D020C`, DNA read.
3. web888d (`bitstream = "none"`, stock zynqsdr driver): RX at 48.1 k
   frames/s, `hw_rate_ok`, no ADC overloads. FT8 on 40/30/20 m decodes
   every slot, about 45/25/30 a slot (about 90 in all on the stock
   bitstream earlier the same day).
4. Kept running (2026-10-28, about an hour from 17:07 UTC, web888d on
   port 8073 behind the public HTTPS front end): FT8 on eight bands, then FT8 ×5, FT4 ×2
   and WSPR ×3, web users on the waterfall and audio. No hang, no rate
   warnings. Released as v0.2.0.

## 1. Prepare a stock SD card

The unit ships without one. Follow the vendor guide
(https://www.rx-888.com/web/guide/requirements.html):
- SD/SDHC 200 MB–32 GB (no SDXC), FAT32.
- Unzip the release from the downloads page straight into the card root
  (no subfolder). Use the 20260919 release (zip sha256 `32da2adb…6668d74`),
  or record the new one and hash its `.bit` files.
- Boot once, then `dd` the card as the stock baseline and back up `config/`.
- **Turn off automatic updates** in the admin UI. The updater also replaces
  the `.bit` files and would quietly put stock back during a long run.
- Swapping bitstreams means replacing `websdr_{hf,vhf}.bit` in the card root.
  Keep the originals as `.orig`.

## 2. Baseline with the stock bitstream

Record the following, once in 64 MHz mode (`websdr_hf.bit`) and once in 32 MHz
mode (`websdr_vhf.bit`, 13 RX):
- `dmesg`: FPGA signature, "Genuine Web-888 Detected".
- eth0 MAC, and `GET_DNA` (`tools/zynqsdr-probe`; stop `sdrd` first).
- Server levels for a known signal (S-meter, waterfall), USB/LSB behaviour.
- WF mode polarity: with `sdrd` stopped, `WF_START` and count the samples
  `WF_READ` returns (8192 then stop = one-shot = mode bit 1). The stock
  driver always sets the bit, so continuous (bit 0) can only be checked
  with the open driver (section 4, `zsdr-test`).

## 3. Open bitstream

**Status (2026-10-28), from the run-time loads on the production unit
(§0.1):** item 1: signature read, and the DNA check holds (the data
didn't stop after ten minutes; the unit's stock boot had passed the
check). Item 2: yes. Item 3: sideband right (FT8 decodes); levels against
stock not compared. Item 4: zoom levels checked by a user; time-sharing
with more than two views not tested. Item 7: about an hour, with
skimmers and web users; the extension status registers not watched yet.
Not done, and no longer planned: the SD-and-reboot path below and item 6
with `websdr_vhf.bit`. Item 5 and VHF were tested later on the
channelizer (§6; `channelizer.md` §3.10).

Copy `fpga/build/hf/websdr_hf.bit` and **reboot**. The stock driver's device
check is sticky per boot, so a service restart after stock passed would not
re-check the DNA. Then check, in this order:

1. `dmesg`: signature `0x0E5D020C` (our VHF: `0x0E5D020D`) and **"Genuine
   Web-888 Detected"**. If the second is missing, the DNA bit order differs
   from the stock bitstream's: compare `GET_DNA` under stock and ours, then fix
   `fpga/rtl/dna_reader.v`. Do this before debugging the signal path: on a
   mismatch the stock driver hands the server zeros once NTP has set the
   clock (`docs/stock-driver.md`), which looks like a dead ADC.
2. The server starts, with audio and waterfall present (ADC format, PLL lock, DMA).
3. Tuning accuracy and sideband (`Q_NEG`), levels vs. stock (scale).
4. Waterfall zoom levels, time-shared mode with > 2 users.
5. PPS / GPS clock correction, antenna GPIO, attenuator, dither/PGA, LED.
6. VHF/airband modes with `websdr_vhf.bit`.
7. Long run (> 10 min, then hours). Watch the extension status registers
   (`fpga/doc/register-map.md`): flags 0x20 (overflow, sequence and AXI errors,
   PLL unlock count), and check that RX frames 0x30 keep advancing while
   drops 0x34 stay at 0.

## 4. Open driver (web888-ng-os image)

**Passed** (2026-10-29; the driver is in every web888-ng-os since). The
steps, for another board or a new driver:

Only after section 3 passed. Boot the web888-ng-os image (6.18 kernel,
open driver `web888-sdr`, no bitstream loaded at boot), console attached:

1. Before any bitstream load, `cat /sys/class/fpga_manager/fpga0/state`
   and `busybox devmem 0xF8000900; busybox devmem 0xF8000240` (level
   shifters, fabric resets) if available. Then `exec 3</dev/zynqsdr` must
   fail with "No such device" and `dmesg` must show "PL not ready". **The
   board must not hang**: this is the check the emulator can't do. If it
   hangs, the driver's SLCR test is not enough. (The stock-firmware runs found
   one such hang already: a PL reset taken from FCLK_RESET0_N, which the
   PS holds while fclk0 is gated. The bitstream no longer depends on fclk0
   or that reset; the open driver must not assume either is running.)
2. `web888d serve --bitstream websdr_hf.bit`: "fpga_manager" in its
   log, then the signature in `dmesg`, then streaming as in section 3.
3. `driver/test/zsdr-test` (stop web888d first). The emulator-specific
   checks (carrier in channel 0, attenuator level, overrun skip) need an
   antenna signal or a signal generator at 15 MHz; the rest must pass.
4. Reload the bitstream while nothing has the device open (`web888d`
   stopped, load again through `fpga_manager`), then open again.

## 5. Revert

Copy the `.orig` files back, or restore the baseline image.

## 6. GPS (a unit with an antenna)

**Results** (two units with an antenna, 2026-12-03 and since 2026-12-04):

| step | result |
|---|---|
| 1-4 | pass: 3D fix, `label_shift_s` 0, report 0.2-0.3 s after its second at 38400 baud; chrony `#* GPS`, stratum 1, RMS 1 µs |
| 5 | pass: no period rejected; crystals +0.007 and -0.34 ppm |
| 6 | done over a day (2026-12-24/25): the stations' delays are in web888d v0.25.0 and later; WWVH not calibrated (out of reach) |
| 7, 8 | pass; step 8 made web888d take a silent GPS out of chrony's choice |
| 9, 10 | not done (no way to block NTP in the image; no reference) |
| 11 | pass: timebase `gps`, ±5 µs; system clock and GPS stamps agree within 55 µs |
| 12 | not done with a pulse. DCF77's phase code arrives 0.15-0.25 ms after the computed time, which includes the transmitter's own delay |

How it works is in `server/doc/api.md` §8.6:
web888d reads the receiver's NMEA (`/dev/ttyPS1`, 8N1; it sets the
receiver from its default 9600 to `[gps] baud`, 38400, at each start:
9600 can't carry its output) and the
kernel's PPS edges (`/dev/pps0`), and sends chrony the clock's error at
each edge (`refclock SOCK /run/chrony.gps.sock refid GPS`). The ADC clock
loop takes the FPGA's PPS periods. Without an antenna the
receiver says `ANTENNA OPEN` and sees a couple of GLONASS satellites
through the open connector, with no fix and no pulses.

Needs: web888-ng-os v0.18.0 or later (web888d v0.20.0, chrony.conf with
the GPS refclock). Antenna with a view of the sky; the receiver's own antenna feed
powers an active antenna.

Don't read `/dev/ttyPS1` by hand while web888d runs: two readers split
the bytes between them. Look through the Clock tab, or with
`wget -qO- --header "Authorization: Bearer $TOKEN" http://127.0.0.1:8073/api/admin/clock`
(`.gps`, `.pps`), and in the `gps_*` and `pps_*` metrics.

1. **The receiver.** `gps.antenna` "OK" (it says "OPEN" without one and
   "SHORT" on a short circuit), the tracked satellites climb, and a 3D fix
   follows (`gps.fix`; a cold start can take minutes). Note what
   `gps.texts` says (firmware, model). `gps.baud` 38400 (`baud_set`
   true after a power cycle: the log says "set to 38400"). If `gps.bad`
   climbs and `sentences` doesn't, the speed is wrong (`[gps] baud`).
2. **The pulse in the kernel.** `cat /sys/class/pps/pps0/assert` twice,
   a second apart: the sequence number after `#` grows by one. Most
   receivers pulse only with a fix. Without pulses but with a fix, check
   the bitstream: PPS goes to EMIO GPIO 54 (`fpga/doc/register-map.md`);
   the channelizer build routes it as the others do.
3. **Pairing.** `gps.pps.steady` counts seconds; `gps.pps.unpaired` and
   `breaks` stay put. With NTP synchronised, `gps.pps.offset_s` must be
   within a millisecond or so of 0. A steady **±1 s** means the receiver
   names the next pulse in its report, not the last: set
   `[gps] label_shift_s` to the opposite sign (`-1` for +1 s) and write
   down which receiver does it. `gps.fix.report_offset_s` is how long
   after the edge the report starts (about -0.05 to -0.5 s).
4. **chrony.** `chronyc -n sources`: `#* GPS` within a minute or two,
   NTP servers `-` or `+` beside it, offsets of a few ms at most between
   them. `chronyc tracking`: reference GPS, stratum 1, RMS offset in
   µs. `gps.pps.send_errors` climbing means chrony has no such socket:
   the refclock line is missing.
5. **The ADC clock.** `pps_periods_total` climbs once a second;
   `pps_last_period_clocks` is 122 880 000 ± ppm × 122.88; `clock_ppm`
   (and the log's "clock: ADC ... channels retuned") settles. Compare it
   with the time-code stations' `adc_ppm` (the carriers). Each board's
   crystal differs.
   `pps_rejected_total` should stay near 0 once locked.
6. **The time-code stations against GPS.** With chrony on GPS, each
   station's `offset_ms` is its calibration error alone: check RBU,
   MSF, DCF77 and DCF39 (calibrated against NTP on the remote unit) and
   calibrate WWVH. Record the site's locator, since the path delay depends on it.
7. **Locator.** `[gps] locator = true`: the Skimmers tab's locator and
   the uploads take the fix's 6 characters (held for 5 reports).
8. **Losing it.** Unplug the antenna: `antenna` "OPEN", the fix and the
   pulses stop, `steady` 0, no more samples, the timebase goes to `ntp`.
   chrony by itself would keep `#* GPS` (reach 0): ~10 s after the last
   sample web888d logs "GPS taken out of its choice",
   `pps.chrony_noselect` is true and `chronyc -n sources` shows `GPS`
   without `*` and an NTP server `*` (stratum 2). Plug it back in: the
   fix, pulses and timebase return by themselves, and 30 steady seconds
   later the log says "chrony may select GPS" and `#* GPS` follows.
9. **Without the network.** Boot with the Ethernet unplugged (or NTP
   blocked): the clock starts at the image's build time and chrony steps
   it once GPS pairs (`makestep 1 3`: the first updates may step). Check
   that the GPS sample is the first update; if a minute of LF came
   first, a step may come only from the LF samples.
10. **`pps_delay_ms`.** The receiver's pulse is good to tens of ns. The
    cable adds ~5 ns/m and pps-gpio's interrupt adds some µs: leave it
    at 0 unless a reference (another GPS-timed machine on the LAN, PTP)
    shows a steady offset.

11. **Sample times (the PPS stamp).** Needs a bitstream with the stamp
    (`fpga/doc/register-map.md`, "PPS stamp"), the driver with
    `ZSDR_PPS_STAMP`, and a server with the stamp in the hw loop
    (`server/doc/api.md` §8.6). First `zsdr-test` with web888d stopped:
    `PPS_STAMP seq` non-zero and climbing between runs, the tuner's
    phase under 10240 (8192 VHF), the bins' under 2048. Then with
    web888d: `pps.stamps` climbs once a second and `pps.stamps_skipped`
    stays put once `gps.pps.steady` is 3 or more; the timebase message
    (the page's Receiver clock line, `.timebase` in the Clock tab) says
    `gps`, ±5 µs, and an `adc_ppm` near `clock_ppm` after a minute. A
    climbing `stamps_skipped` with a steady pair: the log and the
    hw loop's checks (the frames read against the stamp's counter).
12. **The chain's delay.** The stamp's RX time takes off the
    receivers' chain: the CIC group delay for the DDCs; for the bins
    tuner (server 49a3877) the bins' lateness plus its decimator's
    59.5 frames and pass, 1223 µs at HF (the CIC figure, 206 µs, before:
    ~1 ms late, found with DCF77's phase code, 2026-12-04); the bins
    take off the polyphase filter's and an estimate of the FFT's
    (±17 µs). Measure
    both with a pulse-synchronous signal at the antenna input (the
    receiver's PPS through an attenuator, a fast edge every second, is
    enough): the edge in the samples should fall at its UTC second.
    Record the residual for each stream; it replaces the allowances.
