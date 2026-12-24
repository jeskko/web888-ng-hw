// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1 ns / 1 ps
`default_nettype none

// Web-888 open FPGA core (everything in the PL except the PS7 itself).
// Instantiated in the Vivado block design as a module reference; the AXI
// interfaces are inferred from the port name prefixes:
//   s_axi      <- PS M_AXI_GP0  (registers @ 0x40000000)
//   m_axi_rx   -> PS S_AXI_HP0  (12-channel RX ring)
//   m_axi_wf0  -> PS S_AXI_HP1  (waterfall 0 ring)
//   m_axi_wf1  -> PS S_AXI_HP2  (waterfall 1 ring)
//   m_axi_cap  -> PS S_AXI_HP3  (PFB: the raw ADC capture's ring)
// Everything runs in the ADC clock domain; clk_out also clocks the PS AXI
// ports (same as the vendor design).
//
// Register map: see doc/register-map.md (compatible with the stock zynqsdr
// kernel driver from web-888-20260919).
//
// PFB = 1 builds the channelizer instead of the RX and waterfall chains
// (docs/channelizer.md): its bins ring on m_axi_rx (HP0), its power line
// ring on m_axi_wf0 (HP1); its registers follow the stock ones (CFG
// 0xa0.., STS 0x40..) and the bin mask is written through the EV window
// (base + 0x3000000, words 0..63). With TUNE users, the bins tuner
// (pfb_tune, docs/channelizer.md §3.8) is the RX: 12 kS/s receivers from
// the bins, frequencies through EV words 64 + 2u (low) and 65 + 2u
// ({enable, high 16 bits}; users from 32 on 64 words further up, at
// 128 + 2u), its ring through the stock RX registers and
// status on m_axi_wf1 (HP2), its interrupt in RX's place (irq 2).
//
// The channelizer build can also keep the raw ADC samples around an event
// (adc_capture, docs/channelizer.md §3.11), its ring on m_axi_cap (HP3).
//
// PFB_VHF = 1: the channelizer for the VHF clock, 98.304 MHz (the stock
// airband profile 0; undersampled, 98.304..147.456 MHz in the third
// Nyquist zone): 24 kHz bins at 48 kS/s, the tuner decimating by 4 to
// 12 kS/s (TUNE_COEF_FILE then tune_fir_d4.mem); the signature's [11:8]
// is 1.

module web888_core #(
  parameter integer NRX             = 12,      // hf build 12, vhf build 13 (as stock); max 13 (CFG slots)
  parameter integer CLKIN_PERIOD_PS = 8138,      // PLL input period (ps)
  parameter integer PLL_MULT        = 8,         // HF: 8, VHF: 14 (see clk_gen.v)
  parameter integer BUILD_ID        = 0,         // e.g. 32'h20261016, reported at STS 0x18
  parameter         ROM_FILE        = "sincos_qw.mem",
  parameter integer PFB             = 0,         // 1: the channelizer build
  parameter integer TUNE            = 64,        // PFB: the bins tuner's users (0: none; 32, 64)
  parameter integer PFB_VHF         = 0,         // PFB: 1 for the VHF clock (above)
  // the channelizer's ROM tables (rtl/gen; Vivado finds them by name, a
  // simulation passes paths)
  parameter         TUNE_COEF_FILE  = "tune_fir.mem",
  parameter         PFB_COEF_PREFIX = "pfb_cpk_",
  parameter         PFB_TW_PREFIX   = "pfb_tw_",
  parameter         PFB_SPLIT_FILE  = "pfb_split_tw.mem",
  parameter         ZOOM_WIN_FILE   = "zoom_win.mem"
) (
  // ADC (LTC2208, CMOS, offset binary)
  input  wire        adc_clk_p_i,
  input  wire        adc_clk_n_i,
  input  wire [15:0] adc_dat_a_i,
  input  wire        adc_ofl_i,
  output wire        adc_pga_o,
  output wire        adc_dith_o,

  // misc board I/O
  input  wire        pps_i,
  output wire [5:0]  antenna_o,
  output wire        led_o,

  // PS interface
  input  wire        ps_resetn,
  // PS clock FCLK_CLK0 (liveness bits only)
  input  wire        fclk,
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk_out CLK" *)
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi:m_axi_rx:m_axi_wf0:m_axi_wf1:m_axi_cap, FREQ_HZ 122880000" *)
  output wire        clk_out,
  (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 irq INTERRUPT" *)
  (* X_INTERFACE_PARAMETER = "SENSITIVITY EDGE_RISING, PortWidth 4" *)
  output wire [3:0]  irq,
  // EMIO GPIO 54.. : PPS, then liveness bits (see below)
  output wire [7:0]  emio_gpio,

  // AXI3 slave (GP0)
  input  wire [11:0] s_axi_awid,
  input  wire [31:0] s_axi_awaddr,
  input  wire [3:0]  s_axi_awlen,
  input  wire [2:0]  s_axi_awsize,
  input  wire [1:0]  s_axi_awburst,
  input  wire [1:0]  s_axi_awlock,
  input  wire [3:0]  s_axi_awcache,
  input  wire [2:0]  s_axi_awprot,
  input  wire [3:0]  s_axi_awqos,
  input  wire        s_axi_awvalid,
  output wire        s_axi_awready,
  input  wire [11:0] s_axi_wid,
  input  wire [31:0] s_axi_wdata,
  input  wire [3:0]  s_axi_wstrb,
  input  wire        s_axi_wlast,
  input  wire        s_axi_wvalid,
  output wire        s_axi_wready,
  output wire [11:0] s_axi_bid,
  output wire [1:0]  s_axi_bresp,
  output wire        s_axi_bvalid,
  input  wire        s_axi_bready,
  input  wire [11:0] s_axi_arid,
  input  wire [31:0] s_axi_araddr,
  input  wire [3:0]  s_axi_arlen,
  input  wire [2:0]  s_axi_arsize,
  input  wire [1:0]  s_axi_arburst,
  input  wire [1:0]  s_axi_arlock,
  input  wire [3:0]  s_axi_arcache,
  input  wire [2:0]  s_axi_arprot,
  input  wire [3:0]  s_axi_arqos,
  input  wire        s_axi_arvalid,
  output wire        s_axi_arready,
  output wire [11:0] s_axi_rid,
  output wire [31:0] s_axi_rdata,
  output wire [1:0]  s_axi_rresp,
  output wire        s_axi_rlast,
  output wire        s_axi_rvalid,
  input  wire        s_axi_rready,

  // AXI3 masters (HP0..3)
  output wire [5:0] m_axi_rx_awid,
  output wire [31:0] m_axi_rx_awaddr,
  output wire [3:0] m_axi_rx_awlen,
  output wire [2:0] m_axi_rx_awsize,
  output wire [1:0] m_axi_rx_awburst,
  output wire [1:0] m_axi_rx_awlock,
  output wire [3:0] m_axi_rx_awcache,
  output wire [2:0] m_axi_rx_awprot,
  output wire [3:0] m_axi_rx_awqos,
  output wire m_axi_rx_awvalid,
  output wire [5:0] m_axi_rx_wid,
  output wire [63:0] m_axi_rx_wdata,
  output wire [7:0] m_axi_rx_wstrb,
  output wire m_axi_rx_wlast,
  output wire m_axi_rx_wvalid,
  output wire m_axi_rx_bready,
  output wire [5:0] m_axi_rx_arid,
  output wire [31:0] m_axi_rx_araddr,
  output wire [3:0] m_axi_rx_arlen,
  output wire [2:0] m_axi_rx_arsize,
  output wire [1:0] m_axi_rx_arburst,
  output wire [1:0] m_axi_rx_arlock,
  output wire [3:0] m_axi_rx_arcache,
  output wire [2:0] m_axi_rx_arprot,
  output wire [3:0] m_axi_rx_arqos,
  output wire m_axi_rx_arvalid,
  output wire m_axi_rx_rready,
  input  wire m_axi_rx_awready,
  input  wire m_axi_rx_wready,
  input  wire [5:0] m_axi_rx_bid,
  input  wire [1:0] m_axi_rx_bresp,
  input  wire m_axi_rx_bvalid,
  input  wire m_axi_rx_arready,
  input  wire [5:0] m_axi_rx_rid,
  input  wire [63:0] m_axi_rx_rdata,
  input  wire [1:0] m_axi_rx_rresp,
  input  wire m_axi_rx_rlast,
  input  wire m_axi_rx_rvalid,
  output wire [5:0] m_axi_wf0_awid,
  output wire [31:0] m_axi_wf0_awaddr,
  output wire [3:0] m_axi_wf0_awlen,
  output wire [2:0] m_axi_wf0_awsize,
  output wire [1:0] m_axi_wf0_awburst,
  output wire [1:0] m_axi_wf0_awlock,
  output wire [3:0] m_axi_wf0_awcache,
  output wire [2:0] m_axi_wf0_awprot,
  output wire [3:0] m_axi_wf0_awqos,
  output wire m_axi_wf0_awvalid,
  output wire [5:0] m_axi_wf0_wid,
  output wire [63:0] m_axi_wf0_wdata,
  output wire [7:0] m_axi_wf0_wstrb,
  output wire m_axi_wf0_wlast,
  output wire m_axi_wf0_wvalid,
  output wire m_axi_wf0_bready,
  output wire [5:0] m_axi_wf0_arid,
  output wire [31:0] m_axi_wf0_araddr,
  output wire [3:0] m_axi_wf0_arlen,
  output wire [2:0] m_axi_wf0_arsize,
  output wire [1:0] m_axi_wf0_arburst,
  output wire [1:0] m_axi_wf0_arlock,
  output wire [3:0] m_axi_wf0_arcache,
  output wire [2:0] m_axi_wf0_arprot,
  output wire [3:0] m_axi_wf0_arqos,
  output wire m_axi_wf0_arvalid,
  output wire m_axi_wf0_rready,
  input  wire m_axi_wf0_awready,
  input  wire m_axi_wf0_wready,
  input  wire [5:0] m_axi_wf0_bid,
  input  wire [1:0] m_axi_wf0_bresp,
  input  wire m_axi_wf0_bvalid,
  input  wire m_axi_wf0_arready,
  input  wire [5:0] m_axi_wf0_rid,
  input  wire [63:0] m_axi_wf0_rdata,
  input  wire [1:0] m_axi_wf0_rresp,
  input  wire m_axi_wf0_rlast,
  input  wire m_axi_wf0_rvalid,
  output wire [5:0] m_axi_wf1_awid,
  output wire [31:0] m_axi_wf1_awaddr,
  output wire [3:0] m_axi_wf1_awlen,
  output wire [2:0] m_axi_wf1_awsize,
  output wire [1:0] m_axi_wf1_awburst,
  output wire [1:0] m_axi_wf1_awlock,
  output wire [3:0] m_axi_wf1_awcache,
  output wire [2:0] m_axi_wf1_awprot,
  output wire [3:0] m_axi_wf1_awqos,
  output wire m_axi_wf1_awvalid,
  output wire [5:0] m_axi_wf1_wid,
  output wire [63:0] m_axi_wf1_wdata,
  output wire [7:0] m_axi_wf1_wstrb,
  output wire m_axi_wf1_wlast,
  output wire m_axi_wf1_wvalid,
  output wire m_axi_wf1_bready,
  output wire [5:0] m_axi_wf1_arid,
  output wire [31:0] m_axi_wf1_araddr,
  output wire [3:0] m_axi_wf1_arlen,
  output wire [2:0] m_axi_wf1_arsize,
  output wire [1:0] m_axi_wf1_arburst,
  output wire [1:0] m_axi_wf1_arlock,
  output wire [3:0] m_axi_wf1_arcache,
  output wire [2:0] m_axi_wf1_arprot,
  output wire [3:0] m_axi_wf1_arqos,
  output wire m_axi_wf1_arvalid,
  output wire m_axi_wf1_rready,
  input  wire m_axi_wf1_awready,
  input  wire m_axi_wf1_wready,
  input  wire [5:0] m_axi_wf1_bid,
  input  wire [1:0] m_axi_wf1_bresp,
  input  wire m_axi_wf1_bvalid,
  input  wire m_axi_wf1_arready,
  input  wire [5:0] m_axi_wf1_rid,
  input  wire [63:0] m_axi_wf1_rdata,
  input  wire [1:0] m_axi_wf1_rresp,
  input  wire m_axi_wf1_rlast,
  input  wire m_axi_wf1_rvalid,
  output wire [5:0] m_axi_cap_awid,
  output wire [31:0] m_axi_cap_awaddr,
  output wire [3:0] m_axi_cap_awlen,
  output wire [2:0] m_axi_cap_awsize,
  output wire [1:0] m_axi_cap_awburst,
  output wire [1:0] m_axi_cap_awlock,
  output wire [3:0] m_axi_cap_awcache,
  output wire [2:0] m_axi_cap_awprot,
  output wire [3:0] m_axi_cap_awqos,
  output wire m_axi_cap_awvalid,
  output wire [5:0] m_axi_cap_wid,
  output wire [63:0] m_axi_cap_wdata,
  output wire [7:0] m_axi_cap_wstrb,
  output wire m_axi_cap_wlast,
  output wire m_axi_cap_wvalid,
  output wire m_axi_cap_bready,
  output wire [5:0] m_axi_cap_arid,
  output wire [31:0] m_axi_cap_araddr,
  output wire [3:0] m_axi_cap_arlen,
  output wire [2:0] m_axi_cap_arsize,
  output wire [1:0] m_axi_cap_arburst,
  output wire [1:0] m_axi_cap_arlock,
  output wire [3:0] m_axi_cap_arcache,
  output wire [2:0] m_axi_cap_arprot,
  output wire [3:0] m_axi_cap_arqos,
  output wire m_axi_cap_arvalid,
  output wire m_axi_cap_rready,
  input  wire m_axi_cap_awready,
  input  wire m_axi_cap_wready,
  input  wire [5:0] m_axi_cap_bid,
  input  wire [1:0] m_axi_cap_bresp,
  input  wire m_axi_cap_bvalid,
  input  wire m_axi_cap_arready,
  input  wire [5:0] m_axi_cap_rid,
  input  wire [63:0] m_axi_cap_rdata,
  input  wire [1:0] m_axi_cap_rresp,
  input  wire m_axi_cap_rlast,
  input  wire m_axi_cap_rvalid
);

  // ---------------------------------------------------------------- clock/reset
  wire clk, pll_locked, clk_raw;
  clk_gen #(.CLKIN_PERIOD_PS(CLKIN_PERIOD_PS), .MULT(PLL_MULT)) clkgen (
    .clk_p(adc_clk_p_i), .clk_n(adc_clk_n_i), .clk(clk), .locked(pll_locked),
    .clk_raw(clk_raw));
  assign clk_out = clk;

  // Two resets:
  //  rst    bus-level: power-on only. Register file, AXI slave and DMA
  //         masters. Released 128 clocks after the PLL first locks, and
  //         never asserted again, so a clock glitch can't cut a transaction
  //         and the driver's configuration survives a PLL relock. Not from
  //         FCLK_RESET0_N: the PS holds that while fclk0 is gated, and the
  //         stock kernel leaves fclk0 off, so the bus never left reset and
  //         the first GP0 access hung the board (docs/hardware-test-plan.md).
  //         A PS system reset clears the PL configuration anyway.
  //  rst_dp datapath: rst or PLL unlocked. DDC/CIC state, PPS, monitors; the
  //         RX packer pads the open frame so the ring stays aligned.
  (* ASYNC_REG = "TRUE" *) reg [3:0] lock_sync = 4'hf;
  always @(posedge clk) lock_sync <= {lock_sync[2:0], !pll_locked};
  reg [7:0] por = 8'd0;
  reg       rst = 1'b1;
  always @(posedge clk) begin
    if (!lock_sync[3] && !por[7]) por <= por + 1'b1;
    rst <= !por[7];
  end
  wire rst_dp = rst || lock_sync[3];

  // PLL unlock events since power-on (counted at the start of each unlock;
  // the first lock happens while rst is still held)
  reg        unlocked_d = 1'b1;
  reg [15:0] unlock_count;
  always @(posedge clk) begin
    unlocked_d <= lock_sync[3];
    if (rst)                           unlock_count <= 16'd0;
    else if (lock_sync[3] && !unlocked_d && unlock_count != 16'hffff)
                                       unlock_count <= unlock_count + 1'b1;
  end

  // ---------------------------------------------------------------- ADC capture
  (* IOB = "TRUE" *) reg [15:0] adc_iob;
  (* IOB = "TRUE" *) reg        ofl_iob;
  reg signed [15:0] adc;
  reg               adc_ovf;
  reg        [63:0] sample_count;      // adc's number (the monitors, below)
  always @(posedge clk) begin
    adc_iob <= adc_dat_a_i;
    ofl_iob <= adc_ofl_i;
    adc     <= {~adc_iob[15], adc_iob[14:0]};   // offset binary -> two's complement
    adc_ovf <= ofl_iob;
  end

  // ---------------------------------------------------------------- registers
  localparam integer CFG_WORDS = PFB ? 48 : 40;
  // both builds: the PPS stamp at 0x5c..0x74 (the RX build's 0x40..0x58
  // and the capture's 0x78..0x84 read 0)
  localparam integer STS_WORDS = 34;
  wire [CFG_WORDS*32-1:0] cfg;
  wire [STS_WORDS*32-1:0] sts;


  wire [15:0] ctrl       = cfg[15:0];                  // 0x00
  wire        rx_en      = ctrl[0];
  wire        wf0_en     = ctrl[1];
  wire        wf1_en     = ctrl[2];
  wire        pps_en     = ctrl[7];
  wire [15:0] rx_decim   = cfg[31:16];                 // 0x02
  wire [NRX*48-1:0] rx_inc;                            // 0x04 + 8*ch
  genvar gc;
  generate
    for (gc = 0; gc < NRX; gc = gc + 1) begin : rxinc
      assign rx_inc[gc*48 +: 48] = cfg[(32 + gc*64) +: 48];
    end
  endgenerate
  wire [47:0] wf0_inc    = cfg[27*32 +: 48];           // 0x6c
  wire [15:0] wf0_decim  = cfg[29*32 +: 16];           // 0x74
  wire [47:0] wf1_inc    = cfg[30*32 +: 48];           // 0x78
  wire [15:0] wf1_decim  = cfg[32*32 +: 16];           // 0x80
  wire [31:0] gpio       = cfg[33*32 +: 32];           // 0x84
  wire [31:0] rx_addr    = cfg[35*32 +: 32];           // 0x8c
  wire [15:0] rx_len     = cfg[36*32 +: 16];           // 0x90
  wire [31:0] wf0_addr   = cfg[36*32+16 +: 32];        // 0x92
  wire [15:0] wf0_len    = cfg[37*32+16 +: 16];        // 0x96
  wire [31:0] wf1_addr   = cfg[38*32 +: 32];           // 0x98
  wire [15:0] wf1_len    = cfg[39*32 +: 16];           // 0x9c
  wire [15:0] wf_mode    = cfg[39*32+16 +: 16];        // 0x9e  bit n: 1 = one-shot (stock)

  wire [31:0] pps_fifo_data;
  wire        pps_fifo_valid, pps_fifo_pop;
  wire        ev_valid;
  wire [9:0]  ev_idx;
  wire [31:0] ev_data;

  axi_regs #(.CFG_WORDS(CFG_WORDS), .STS_WORDS(STS_WORDS), .ID_W(12)) regs (
    .clk(clk), .rst(rst), .cfg(cfg), .sts(sts),
    .pps_data(pps_fifo_data), .pps_valid(pps_fifo_valid), .pps_pop(pps_fifo_pop),
    .ev_valid(ev_valid), .ev_idx(ev_idx), .ev_data(ev_data),
    .s_axi_awid(s_axi_awid), .s_axi_awaddr(s_axi_awaddr), .s_axi_awlen(s_axi_awlen),
    .s_axi_awsize(s_axi_awsize), .s_axi_awburst(s_axi_awburst), .s_axi_awlock(s_axi_awlock),
    .s_axi_awcache(s_axi_awcache), .s_axi_awprot(s_axi_awprot), .s_axi_awqos(s_axi_awqos),
    .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
    .s_axi_wid(s_axi_wid), .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb),
    .s_axi_wlast(s_axi_wlast), .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
    .s_axi_bid(s_axi_bid), .s_axi_bresp(s_axi_bresp), .s_axi_bvalid(s_axi_bvalid),
    .s_axi_bready(s_axi_bready),
    .s_axi_arid(s_axi_arid), .s_axi_araddr(s_axi_araddr), .s_axi_arlen(s_axi_arlen),
    .s_axi_arsize(s_axi_arsize), .s_axi_arburst(s_axi_arburst), .s_axi_arlock(s_axi_arlock),
    .s_axi_arcache(s_axi_arcache), .s_axi_arprot(s_axi_arprot), .s_axi_arqos(s_axi_arqos),
    .s_axi_arvalid(s_axi_arvalid), .s_axi_arready(s_axi_arready),
    .s_axi_rid(s_axi_rid), .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp),
    .s_axi_rlast(s_axi_rlast), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready));

  // status of the RX/WF chains (zero in the PFB build) and the channelizer
  // (zero in the others), for STS and the interrupts below
  wire        rx_run, rx_done, rx_ovf, rx_seq_err, rx_bresp_err;
  wire [15:0] rx_ptr;
  wire [31:0] rx_frames, rx_drops, rx_bursts;
  wire        wf0_run, wf0_done, wf0_ovf, wf0_bresp_err;
  wire        wf1_run, wf1_done, wf1_ovf, wf1_bresp_err;
  wire [15:0] wf0_ptr, wf1_ptr;
  wire [31:0] wf0_bursts, wf1_bursts;
  wire [15:0] pfb_bins_ptr, pfb_power_ptr;
  wire        pfb_bins_done, pfb_power_done, pfb_trunc;
  wire        pfb_bins_ovf, pfb_bins_berr, pfb_power_ovf, pfb_power_berr;
  wire [3:0]  pfb_gen;
  wire [31:0] pfb_bins_frames, pfb_bins_drops, pfb_power_lines, pfb_power_drops;
  wire [31:0] pfb_bins_number;
  wire [4:0]  zoom_free;
  wire [15:0] zoom_done;
  wire        zoom_ovf, zoom_bad;
  wire [31:0] cap_status, cap_after;
  wire [63:0] cap_end;

  generate if (PFB == 0) begin : ddc
  assign {pfb_bins_ptr, pfb_power_ptr, pfb_bins_done, pfb_power_done, pfb_trunc,
          pfb_bins_ovf, pfb_bins_berr, pfb_power_ovf, pfb_power_berr, pfb_gen,
          pfb_bins_frames, pfb_bins_drops, pfb_power_lines, pfb_power_drops,
          pfb_bins_number, zoom_free, zoom_done, zoom_ovf, zoom_bad,
          cap_status, cap_after, cap_end} = 0;

  // ---------------------------------------------------------------- RX
  wire        rx_wv;
  wire [63:0] rx_wd;
  wire [15:0] rx_resyncs;

  rx_chain #(.NCH(NRX), .ROM_FILE(ROM_FILE)) rx (
    .clk(clk), .rst(rst), .dp_rst(rst_dp), .en(rx_run), .adc(adc), .inc(rx_inc),
    .decim(rx_decim), .m_valid(rx_wv), .m_data(rx_wd),
    .seq_err(rx_seq_err), .resyncs(rx_resyncs));

  axi_ring_writer #(.FIFO_AW(9), .FRAME(NRX)) rx_dma (
    .clk(clk), .rst(rst), .enable(rx_en), .base_addr(rx_addr), .len_m1(rx_len),
    .oneshot(16'd0), .running(rx_run), .ptr(rx_ptr), .burst_done(rx_done),
    .overflow(rx_ovf), .frames(rx_frames), .drops(rx_drops), .bursts(rx_bursts),
    .bresp_err(rx_bresp_err), .s_data(rx_wd), .s_valid(rx_wv), .s_first(1'b0),
    .m_axi_awid(m_axi_rx_awid),
    .m_axi_awaddr(m_axi_rx_awaddr),
    .m_axi_awlen(m_axi_rx_awlen),
    .m_axi_awsize(m_axi_rx_awsize),
    .m_axi_awburst(m_axi_rx_awburst),
    .m_axi_awlock(m_axi_rx_awlock),
    .m_axi_awcache(m_axi_rx_awcache),
    .m_axi_awprot(m_axi_rx_awprot),
    .m_axi_awqos(m_axi_rx_awqos),
    .m_axi_awvalid(m_axi_rx_awvalid),
    .m_axi_wid(m_axi_rx_wid),
    .m_axi_wdata(m_axi_rx_wdata),
    .m_axi_wstrb(m_axi_rx_wstrb),
    .m_axi_wlast(m_axi_rx_wlast),
    .m_axi_wvalid(m_axi_rx_wvalid),
    .m_axi_bready(m_axi_rx_bready),
    .m_axi_arid(m_axi_rx_arid),
    .m_axi_araddr(m_axi_rx_araddr),
    .m_axi_arlen(m_axi_rx_arlen),
    .m_axi_arsize(m_axi_rx_arsize),
    .m_axi_arburst(m_axi_rx_arburst),
    .m_axi_arlock(m_axi_rx_arlock),
    .m_axi_arcache(m_axi_rx_arcache),
    .m_axi_arprot(m_axi_rx_arprot),
    .m_axi_arqos(m_axi_rx_arqos),
    .m_axi_arvalid(m_axi_rx_arvalid),
    .m_axi_rready(m_axi_rx_rready),
    .m_axi_awready(m_axi_rx_awready),
    .m_axi_wready(m_axi_rx_wready),
    .m_axi_bid(m_axi_rx_bid),
    .m_axi_bresp(m_axi_rx_bresp),
    .m_axi_bvalid(m_axi_rx_bvalid),
    .m_axi_arready(m_axi_rx_arready),
    .m_axi_rid(m_axi_rx_rid),
    .m_axi_rdata(m_axi_rx_rdata),
    .m_axi_rresp(m_axi_rx_rresp),
    .m_axi_rlast(m_axi_rx_rlast),
    .m_axi_rvalid(m_axi_rx_rvalid));

  // ---------------------------------------------------------------- waterfall
  localparam [15:0] WF_ONESHOT_BURSTS = 16'd256;   // 8192 samples * 4 B / 128 B

  wire        wf0_wv;
  wire [63:0] wf0_wd;

  wf_ddc #(.ROM_FILE(ROM_FILE)) wf0 (
    .clk(clk), .rst(rst_dp), .en(wf0_run), .adc(adc), .inc(wf0_inc), .decim(wf0_decim),
    .m_valid(wf0_wv), .m_data(wf0_wd));

  axi_ring_writer #(.FIFO_AW(10)) wf0_dma (
    .clk(clk), .rst(rst), .enable(wf0_en), .base_addr(wf0_addr), .len_m1(wf0_len),
    .oneshot(wf_mode[0] ? WF_ONESHOT_BURSTS : 16'd0), .running(wf0_run), .ptr(wf0_ptr),
    .burst_done(wf0_done), .overflow(wf0_ovf), .frames(), .drops(),
    .bursts(wf0_bursts), .bresp_err(wf0_bresp_err), .s_data(wf0_wd), .s_valid(wf0_wv), .s_first(1'b0),
    .m_axi_awid(m_axi_wf0_awid),
    .m_axi_awaddr(m_axi_wf0_awaddr),
    .m_axi_awlen(m_axi_wf0_awlen),
    .m_axi_awsize(m_axi_wf0_awsize),
    .m_axi_awburst(m_axi_wf0_awburst),
    .m_axi_awlock(m_axi_wf0_awlock),
    .m_axi_awcache(m_axi_wf0_awcache),
    .m_axi_awprot(m_axi_wf0_awprot),
    .m_axi_awqos(m_axi_wf0_awqos),
    .m_axi_awvalid(m_axi_wf0_awvalid),
    .m_axi_wid(m_axi_wf0_wid),
    .m_axi_wdata(m_axi_wf0_wdata),
    .m_axi_wstrb(m_axi_wf0_wstrb),
    .m_axi_wlast(m_axi_wf0_wlast),
    .m_axi_wvalid(m_axi_wf0_wvalid),
    .m_axi_bready(m_axi_wf0_bready),
    .m_axi_arid(m_axi_wf0_arid),
    .m_axi_araddr(m_axi_wf0_araddr),
    .m_axi_arlen(m_axi_wf0_arlen),
    .m_axi_arsize(m_axi_wf0_arsize),
    .m_axi_arburst(m_axi_wf0_arburst),
    .m_axi_arlock(m_axi_wf0_arlock),
    .m_axi_arcache(m_axi_wf0_arcache),
    .m_axi_arprot(m_axi_wf0_arprot),
    .m_axi_arqos(m_axi_wf0_arqos),
    .m_axi_arvalid(m_axi_wf0_arvalid),
    .m_axi_rready(m_axi_wf0_rready),
    .m_axi_awready(m_axi_wf0_awready),
    .m_axi_wready(m_axi_wf0_wready),
    .m_axi_bid(m_axi_wf0_bid),
    .m_axi_bresp(m_axi_wf0_bresp),
    .m_axi_bvalid(m_axi_wf0_bvalid),
    .m_axi_arready(m_axi_wf0_arready),
    .m_axi_rid(m_axi_wf0_rid),
    .m_axi_rdata(m_axi_wf0_rdata),
    .m_axi_rresp(m_axi_wf0_rresp),
    .m_axi_rlast(m_axi_wf0_rlast),
    .m_axi_rvalid(m_axi_wf0_rvalid));

  wire        wf1_wv;
  wire [63:0] wf1_wd;

  wf_ddc #(.ROM_FILE(ROM_FILE)) wf1 (
    .clk(clk), .rst(rst_dp), .en(wf1_run), .adc(adc), .inc(wf1_inc), .decim(wf1_decim),
    .m_valid(wf1_wv), .m_data(wf1_wd));

  axi_ring_writer #(.FIFO_AW(10)) wf1_dma (
    .clk(clk), .rst(rst), .enable(wf1_en), .base_addr(wf1_addr), .len_m1(wf1_len),
    .oneshot(wf_mode[1] ? WF_ONESHOT_BURSTS : 16'd0), .running(wf1_run), .ptr(wf1_ptr),
    .burst_done(wf1_done), .overflow(wf1_ovf), .frames(), .drops(),
    .bursts(wf1_bursts), .bresp_err(wf1_bresp_err), .s_data(wf1_wd), .s_valid(wf1_wv), .s_first(1'b0),
    .m_axi_awid(m_axi_wf1_awid),
    .m_axi_awaddr(m_axi_wf1_awaddr),
    .m_axi_awlen(m_axi_wf1_awlen),
    .m_axi_awsize(m_axi_wf1_awsize),
    .m_axi_awburst(m_axi_wf1_awburst),
    .m_axi_awlock(m_axi_wf1_awlock),
    .m_axi_awcache(m_axi_wf1_awcache),
    .m_axi_awprot(m_axi_wf1_awprot),
    .m_axi_awqos(m_axi_wf1_awqos),
    .m_axi_awvalid(m_axi_wf1_awvalid),
    .m_axi_wid(m_axi_wf1_wid),
    .m_axi_wdata(m_axi_wf1_wdata),
    .m_axi_wstrb(m_axi_wf1_wstrb),
    .m_axi_wlast(m_axi_wf1_wlast),
    .m_axi_wvalid(m_axi_wf1_wvalid),
    .m_axi_bready(m_axi_wf1_bready),
    .m_axi_arid(m_axi_wf1_arid),
    .m_axi_araddr(m_axi_wf1_araddr),
    .m_axi_arlen(m_axi_wf1_arlen),
    .m_axi_arsize(m_axi_wf1_arsize),
    .m_axi_arburst(m_axi_wf1_arburst),
    .m_axi_arlock(m_axi_wf1_arlock),
    .m_axi_arcache(m_axi_wf1_arcache),
    .m_axi_arprot(m_axi_wf1_arprot),
    .m_axi_arqos(m_axi_wf1_arqos),
    .m_axi_arvalid(m_axi_wf1_arvalid),
    .m_axi_rready(m_axi_wf1_rready),
    .m_axi_awready(m_axi_wf1_awready),
    .m_axi_wready(m_axi_wf1_wready),
    .m_axi_bid(m_axi_wf1_bid),
    .m_axi_bresp(m_axi_wf1_bresp),
    .m_axi_bvalid(m_axi_wf1_bvalid),
    .m_axi_arready(m_axi_wf1_arready),
    .m_axi_rid(m_axi_wf1_rid),
    .m_axi_rdata(m_axi_wf1_rdata),
    .m_axi_rresp(m_axi_wf1_rresp),
    .m_axi_rlast(m_axi_wf1_rlast),
    .m_axi_rvalid(m_axi_wf1_rvalid));

  // HP3 idle
  assign {m_axi_cap_awid, m_axi_cap_awaddr, m_axi_cap_awlen, m_axi_cap_awsize,
          m_axi_cap_awburst, m_axi_cap_awlock, m_axi_cap_awcache,
          m_axi_cap_awprot, m_axi_cap_awqos, m_axi_cap_awvalid, m_axi_cap_wid,
          m_axi_cap_wdata, m_axi_cap_wstrb, m_axi_cap_wlast, m_axi_cap_wvalid,
          m_axi_cap_arid, m_axi_cap_araddr, m_axi_cap_arlen, m_axi_cap_arsize,
          m_axi_cap_arburst, m_axi_cap_arlock, m_axi_cap_arcache,
          m_axi_cap_arprot, m_axi_cap_arqos, m_axi_cap_arvalid} = 0;
  assign m_axi_cap_bready = 1'b1;
  assign m_axi_cap_rready = 1'b1;

  end else begin : pfb
  // ---------------------------------------------------------------- channelizer
  assign rx_seq_err = 1'b0;
  if (TUNE == 0) begin : no_tune
  assign {rx_run, rx_done, rx_ovf, rx_bresp_err, rx_ptr, rx_frames,
          rx_drops, rx_bursts} = 0;
  end
  assign {wf0_run, wf0_done, wf0_ovf, wf0_bresp_err, wf0_ptr, wf0_bursts} = 0;
  assign {wf1_run, wf1_done, wf1_ovf, wf1_bresp_err, wf1_ptr, wf1_bursts} = 0;

  wire [15:0] pfb_ctrl     = cfg[40*32 +: 16];         // 0xa0
  wire        bins_en      = pfb_ctrl[0];
  wire        power_en     = pfb_ctrl[1];
  wire        zoom_en      = pfb_ctrl[2];
  wire [3:0]  gen_req      = pfb_ctrl[7:4];
  wire [31:0] bins_addr    = cfg[41*32 +: 32];         // 0xa4
  wire [15:0] bins_len     = cfg[42*32 +: 16];         // 0xa8
  wire [15:0] power_frames = cfg[42*32+16 +: 16];      // 0xaa
  wire [31:0] power_addr   = cfg[43*32 +: 32];         // 0xac
  wire [15:0] power_len    = cfg[44*32 +: 16];         // 0xb0

  // the bin mask through the EV window: word w = bins 32w .. 32w + 31
  wire mask_we = ev_valid && ev_idx < 10'd64;
  // zoom jobs: EV word 128
  wire zoom_we = ev_valid && ev_idx == 10'd128;
  wire signed [24:0] ch_re, ch_im;
  wire [10:0]        ch_k;
  wire               ch_valid;

  pfb_top #(.COEF_PREFIX(PFB_COEF_PREFIX), .TW_PREFIX(PFB_TW_PREFIX),
            .SPLIT_FILE(PFB_SPLIT_FILE), .ZOOM_WIN_FILE(ZOOM_WIN_FILE)) pfb (
    .clk(clk), .rst(rst), .adc(adc),
    .bins_re(ch_re), .bins_im(ch_im), .bins_k(ch_k), .bins_valid(ch_valid),
    .bins_enable(bins_en), .mask_we(mask_we), .mask_addr(ev_idx[5:0]), .mask_data(ev_data),
    .gen_req(gen_req), .gen(pfb_gen), .truncated(pfb_trunc),
    .bins_addr(bins_addr), .bins_len_m1(bins_len), .bins_ptr(pfb_bins_ptr),
    .bins_done(pfb_bins_done), .bins_overflow(pfb_bins_ovf), .bins_frames(pfb_bins_frames),
    .bins_number(pfb_bins_number),
    .bins_drops(pfb_bins_drops), .bins_bresp_err(pfb_bins_berr),
    .power_enable(power_en), .power_frames(power_frames), .power_addr(power_addr),
    .power_len_m1(power_len), .power_ptr(pfb_power_ptr), .power_done(pfb_power_done),
    .power_overflow(pfb_power_ovf), .power_frames_out(pfb_power_lines),
    .power_drops(pfb_power_drops), .power_bresp_err(pfb_power_berr),
    .zoom_enable(zoom_en), .zoom_job_we(zoom_we), .zoom_job(ev_data),
    .zoom_free(zoom_free), .zoom_done(zoom_done), .zoom_ovf(zoom_ovf), .zoom_bad(zoom_bad),
    .m_axi_bn_awid(m_axi_rx_awid),
    .m_axi_bn_awaddr(m_axi_rx_awaddr),
    .m_axi_bn_awlen(m_axi_rx_awlen),
    .m_axi_bn_awsize(m_axi_rx_awsize),
    .m_axi_bn_awburst(m_axi_rx_awburst),
    .m_axi_bn_awlock(m_axi_rx_awlock),
    .m_axi_bn_awcache(m_axi_rx_awcache),
    .m_axi_bn_awprot(m_axi_rx_awprot),
    .m_axi_bn_awqos(m_axi_rx_awqos),
    .m_axi_bn_awvalid(m_axi_rx_awvalid),
    .m_axi_bn_wid(m_axi_rx_wid),
    .m_axi_bn_wdata(m_axi_rx_wdata),
    .m_axi_bn_wstrb(m_axi_rx_wstrb),
    .m_axi_bn_wlast(m_axi_rx_wlast),
    .m_axi_bn_wvalid(m_axi_rx_wvalid),
    .m_axi_bn_bready(m_axi_rx_bready),
    .m_axi_bn_arid(m_axi_rx_arid),
    .m_axi_bn_araddr(m_axi_rx_araddr),
    .m_axi_bn_arlen(m_axi_rx_arlen),
    .m_axi_bn_arsize(m_axi_rx_arsize),
    .m_axi_bn_arburst(m_axi_rx_arburst),
    .m_axi_bn_arlock(m_axi_rx_arlock),
    .m_axi_bn_arcache(m_axi_rx_arcache),
    .m_axi_bn_arprot(m_axi_rx_arprot),
    .m_axi_bn_arqos(m_axi_rx_arqos),
    .m_axi_bn_arvalid(m_axi_rx_arvalid),
    .m_axi_bn_rready(m_axi_rx_rready),
    .m_axi_bn_awready(m_axi_rx_awready),
    .m_axi_bn_wready(m_axi_rx_wready),
    .m_axi_bn_bid(m_axi_rx_bid),
    .m_axi_bn_bresp(m_axi_rx_bresp),
    .m_axi_bn_bvalid(m_axi_rx_bvalid),
    .m_axi_bn_arready(m_axi_rx_arready),
    .m_axi_bn_rid(m_axi_rx_rid),
    .m_axi_bn_rdata(m_axi_rx_rdata),
    .m_axi_bn_rresp(m_axi_rx_rresp),
    .m_axi_bn_rlast(m_axi_rx_rlast),
    .m_axi_bn_rvalid(m_axi_rx_rvalid),
    .m_axi_pw_awid(m_axi_wf0_awid),
    .m_axi_pw_awaddr(m_axi_wf0_awaddr),
    .m_axi_pw_awlen(m_axi_wf0_awlen),
    .m_axi_pw_awsize(m_axi_wf0_awsize),
    .m_axi_pw_awburst(m_axi_wf0_awburst),
    .m_axi_pw_awlock(m_axi_wf0_awlock),
    .m_axi_pw_awcache(m_axi_wf0_awcache),
    .m_axi_pw_awprot(m_axi_wf0_awprot),
    .m_axi_pw_awqos(m_axi_wf0_awqos),
    .m_axi_pw_awvalid(m_axi_wf0_awvalid),
    .m_axi_pw_wid(m_axi_wf0_wid),
    .m_axi_pw_wdata(m_axi_wf0_wdata),
    .m_axi_pw_wstrb(m_axi_wf0_wstrb),
    .m_axi_pw_wlast(m_axi_wf0_wlast),
    .m_axi_pw_wvalid(m_axi_wf0_wvalid),
    .m_axi_pw_bready(m_axi_wf0_bready),
    .m_axi_pw_arid(m_axi_wf0_arid),
    .m_axi_pw_araddr(m_axi_wf0_araddr),
    .m_axi_pw_arlen(m_axi_wf0_arlen),
    .m_axi_pw_arsize(m_axi_wf0_arsize),
    .m_axi_pw_arburst(m_axi_wf0_arburst),
    .m_axi_pw_arlock(m_axi_wf0_arlock),
    .m_axi_pw_arcache(m_axi_wf0_arcache),
    .m_axi_pw_arprot(m_axi_wf0_arprot),
    .m_axi_pw_arqos(m_axi_wf0_arqos),
    .m_axi_pw_arvalid(m_axi_wf0_arvalid),
    .m_axi_pw_rready(m_axi_wf0_rready),
    .m_axi_pw_awready(m_axi_wf0_awready),
    .m_axi_pw_wready(m_axi_wf0_wready),
    .m_axi_pw_bid(m_axi_wf0_bid),
    .m_axi_pw_bresp(m_axi_wf0_bresp),
    .m_axi_pw_bvalid(m_axi_wf0_bvalid),
    .m_axi_pw_arready(m_axi_wf0_arready),
    .m_axi_pw_rid(m_axi_wf0_rid),
    .m_axi_pw_rdata(m_axi_wf0_rdata),
    .m_axi_pw_rresp(m_axi_wf0_rresp),
    .m_axi_pw_rlast(m_axi_wf0_rlast),
    .m_axi_pw_rvalid(m_axi_wf0_rvalid));

  if (TUNE > 0) begin : tune
  // ---- the bins tuner: the RX of this build, on HP2
  // EV words 64..127: users 0..31; 192..255: users 32..63
  localparam integer TIW = $clog2(TUNE) + 1;
  wire        tn_we  = ev_valid && ev_idx[9:8] == 2'd0 && ev_idx[6] &&
                       (TUNE > 32 || !ev_idx[7]);
  wire [6:0]  tn_idx = {ev_idx[7], ev_idx[5:0]};
  wire [63:0] tn_d;
  wire        tn_v;
  pfb_tune #(.NU(TUNE), .DEC(PFB_VHF ? 4 : 5), .COEF_FILE(TUNE_COEF_FILE),
             .ROM_FILE(ROM_FILE)) tuner (
    .clk(clk), .in_re(ch_re), .in_im(ch_im), .in_k(ch_k), .in_valid(ch_valid),
    .cfg_we(tn_we), .cfg_idx(tn_idx[TIW-1:0]), .cfg_data(ev_data),
    .run(rx_run), .m_data(tn_d), .m_valid(tn_v), .m_frame());

  // a small FIFO (two frames), pinned to LUT RAM (12 kS/s frames; left to
  // synthesis, it took a whole block RAM)
  axi_ring_writer #(.FIFO_AW($clog2(TUNE) + 1), .FRAME(TUNE), .FIFO_STYLE("distributed")) tune_dma (
    .clk(clk), .rst(rst), .enable(rx_en), .base_addr(rx_addr), .len_m1(rx_len),
    .oneshot(16'd0), .running(rx_run), .ptr(rx_ptr), .burst_done(rx_done),
    .overflow(rx_ovf), .frames(rx_frames), .drops(rx_drops), .bursts(rx_bursts),
    .bresp_err(rx_bresp_err), .s_data(tn_d), .s_valid(tn_v), .s_first(1'b0),
    .m_axi_awid(m_axi_wf1_awid),
    .m_axi_awaddr(m_axi_wf1_awaddr),
    .m_axi_awlen(m_axi_wf1_awlen),
    .m_axi_awsize(m_axi_wf1_awsize),
    .m_axi_awburst(m_axi_wf1_awburst),
    .m_axi_awlock(m_axi_wf1_awlock),
    .m_axi_awcache(m_axi_wf1_awcache),
    .m_axi_awprot(m_axi_wf1_awprot),
    .m_axi_awqos(m_axi_wf1_awqos),
    .m_axi_awvalid(m_axi_wf1_awvalid),
    .m_axi_wid(m_axi_wf1_wid),
    .m_axi_wdata(m_axi_wf1_wdata),
    .m_axi_wstrb(m_axi_wf1_wstrb),
    .m_axi_wlast(m_axi_wf1_wlast),
    .m_axi_wvalid(m_axi_wf1_wvalid),
    .m_axi_bready(m_axi_wf1_bready),
    .m_axi_arid(m_axi_wf1_arid),
    .m_axi_araddr(m_axi_wf1_araddr),
    .m_axi_arlen(m_axi_wf1_arlen),
    .m_axi_arsize(m_axi_wf1_arsize),
    .m_axi_arburst(m_axi_wf1_arburst),
    .m_axi_arlock(m_axi_wf1_arlock),
    .m_axi_arcache(m_axi_wf1_arcache),
    .m_axi_arprot(m_axi_wf1_arprot),
    .m_axi_arqos(m_axi_wf1_arqos),
    .m_axi_arvalid(m_axi_wf1_arvalid),
    .m_axi_rready(m_axi_wf1_rready),
    .m_axi_awready(m_axi_wf1_awready),
    .m_axi_wready(m_axi_wf1_wready),
    .m_axi_bid(m_axi_wf1_bid),
    .m_axi_bresp(m_axi_wf1_bresp),
    .m_axi_bvalid(m_axi_wf1_bvalid),
    .m_axi_arready(m_axi_wf1_arready),
    .m_axi_rid(m_axi_wf1_rid),
    .m_axi_rdata(m_axi_wf1_rdata),
    .m_axi_rresp(m_axi_wf1_rresp),
    .m_axi_rlast(m_axi_wf1_rlast),
    .m_axi_rvalid(m_axi_wf1_rvalid));
  end else begin : hp2_idle
  // HP2 idle
  assign {m_axi_wf1_awid, m_axi_wf1_awaddr, m_axi_wf1_awlen, m_axi_wf1_awsize,
          m_axi_wf1_awburst, m_axi_wf1_awlock, m_axi_wf1_awcache, m_axi_wf1_awprot,
          m_axi_wf1_awqos, m_axi_wf1_awvalid, m_axi_wf1_wid, m_axi_wf1_wdata,
          m_axi_wf1_wstrb, m_axi_wf1_wlast, m_axi_wf1_wvalid, m_axi_wf1_arid,
          m_axi_wf1_araddr, m_axi_wf1_arlen, m_axi_wf1_arsize, m_axi_wf1_arburst,
          m_axi_wf1_arlock, m_axi_wf1_arcache, m_axi_wf1_arprot, m_axi_wf1_arqos,
          m_axi_wf1_arvalid} = 0;
  assign m_axi_wf1_bready = 1'b1;
  assign m_axi_wf1_rready = 1'b1;
  end

  // ---- the raw ADC capture, on HP3
  wire [1:0]  cap_state;
  wire        cap_full, cap_broken, cap_berr;
  wire [15:0] cap_at;
  adc_capture cap (
    .clk(clk), .rst(rst), .dp_rst(lock_sync[3]), .adc(adc), .adc_ovf(adc_ovf),
    .sample_count(sample_count),
    .enable(pfb_ctrl[3]), .on_ovf(pfb_ctrl[8]), .now(pfb_ctrl[9]),
    .level(cfg[47*32 +: 16]),                           // 0xbc
    .post(cfg[46*32+16 +: 16]),                         // 0xba
    .base_addr(cfg[45*32 +: 32]),                       // 0xb4
    .len_m1(cfg[46*32 +: 16]),                          // 0xb8
    .state(cap_state), .full(cap_full), .broken(cap_broken), .bresp_err(cap_berr),
    .at(cap_at), .end_sample(cap_end), .after(cap_after),
    .m_axi_awid(m_axi_cap_awid),
    .m_axi_awaddr(m_axi_cap_awaddr),
    .m_axi_awlen(m_axi_cap_awlen),
    .m_axi_awsize(m_axi_cap_awsize),
    .m_axi_awburst(m_axi_cap_awburst),
    .m_axi_awlock(m_axi_cap_awlock),
    .m_axi_awcache(m_axi_cap_awcache),
    .m_axi_awprot(m_axi_cap_awprot),
    .m_axi_awqos(m_axi_cap_awqos),
    .m_axi_awvalid(m_axi_cap_awvalid),
    .m_axi_wid(m_axi_cap_wid),
    .m_axi_wdata(m_axi_cap_wdata),
    .m_axi_wstrb(m_axi_cap_wstrb),
    .m_axi_wlast(m_axi_cap_wlast),
    .m_axi_wvalid(m_axi_cap_wvalid),
    .m_axi_bready(m_axi_cap_bready),
    .m_axi_arid(m_axi_cap_arid),
    .m_axi_araddr(m_axi_cap_araddr),
    .m_axi_arlen(m_axi_cap_arlen),
    .m_axi_arsize(m_axi_cap_arsize),
    .m_axi_arburst(m_axi_cap_arburst),
    .m_axi_arlock(m_axi_cap_arlock),
    .m_axi_arcache(m_axi_cap_arcache),
    .m_axi_arprot(m_axi_cap_arprot),
    .m_axi_arqos(m_axi_cap_arqos),
    .m_axi_arvalid(m_axi_cap_arvalid),
    .m_axi_rready(m_axi_cap_rready),
    .m_axi_awready(m_axi_cap_awready),
    .m_axi_wready(m_axi_cap_wready),
    .m_axi_bid(m_axi_cap_bid),
    .m_axi_bresp(m_axi_cap_bresp),
    .m_axi_bvalid(m_axi_cap_bvalid),
    .m_axi_arready(m_axi_cap_arready),
    .m_axi_rid(m_axi_cap_rid),
    .m_axi_rdata(m_axi_cap_rdata),
    .m_axi_rresp(m_axi_cap_rresp),
    .m_axi_rlast(m_axi_cap_rlast),
    .m_axi_rvalid(m_axi_cap_rvalid));
  // [31:28] 1 = present, 20 write error, 19 broken, 18 the ring full,
  // [17:16] state, [15:0] the ring's next burst
  assign cap_status = {4'd1, 7'd0, cap_berr, cap_broken, cap_full, cap_state, cap_at};
  end endgenerate

  // ---------------------------------------------------------------- PPS
  wire [15:0] pps_count;
  wire [31:0] pps_last;
  wire        pps_edge;

  pps_counter pps (
    .clk(clk), .rst(rst_dp), .en(pps_en), .pps_in(pps_i),
    .fifo_data(pps_fifo_data), .fifo_valid(pps_fifo_valid), .fifo_pop(pps_fifo_pop),
    .fifo_count(pps_count), .last(pps_last), .edge_pulse(pps_edge));

  // ---------------------------------------------------------------- liveness
  // On EMIO GPIO next to the PPS (54 -> kernel pps-gpio / chrony). The PS
  // reads them from its GPIO controller (bank 2 DATA_RO, 0xE000A068)
  // without any access to the PL, so a bus whose clock doesn't run (which
  // hangs the CPU on the first GP0 access) can be diagnosed safely. The
  // heartbeats are free-running counters (no reset), toggling about once a
  // second: bus clock, the ADC clock before the PLL, and FCLK_CLK0 (50 MHz
  // on the stock firmware) as a control.
  //   0 PPS   1 PLL locked   2 bus clock heartbeat   3 bus reset (1 = held)
  //   4 PS reset input (FCLK_RESET0_N)   5 ADC clock heartbeat
  //   6 FCLK_CLK0 heartbeat   7 0
  reg [26:0] hb_clk = 27'd0;
  reg [26:0] hb_adc = 27'd0;
  reg [25:0] hb_fclk = 26'd0;
  always @(posedge clk)     hb_clk  <= hb_clk + 1'b1;
  always @(posedge clk_raw) hb_adc  <= hb_adc + 1'b1;
  always @(posedge fclk)    hb_fclk <= hb_fclk + 1'b1;
  assign emio_gpio = {1'b0, hb_fclk[25], hb_adc[26], ps_resetn, rst, hb_clk[26],
                      pll_locked, pps_i};

  // ---------------------------------------------------------------- DNA
  wire [56:0] dna;
  wire        dna_valid;
  dna_reader dnar (.clk(clk), .rst(rst), .dna(dna), .valid(dna_valid));

  // ---------------------------------------------------------------- ADC monitors
  reg [31:0] ovf_count;
  reg [15:0] peak, peak_hold;
  reg [23:0] peak_win;
  wire [15:0] adc_abs = adc[15] ? ~adc : adc;
  always @(posedge clk) begin
    if (rst_dp) begin
      ovf_count    <= 0;
      peak         <= 0;
      peak_hold    <= 0;
      peak_win     <= 0;
      sample_count <= 0;
    end else begin
      sample_count <= sample_count + 1'b1;
      if (adc_ovf) ovf_count <= ovf_count + 1'b1;
      peak_win <= peak_win + 1'b1;
      if (peak_win == 0) begin
        peak_hold <= peak;
        peak      <= adc_abs;
      end else if (adc_abs > peak) begin
        peak <= adc_abs;
      end
    end
  end

  // ---------------------------------------------------------------- PPS stamp
  // the streams' positions at each PPS edge, for sample timestamps (its
  // stream 1 words go unused in the RX build, and synthesis drops them)
  wire [31:0]  stamp_seq;
  wire [63:0]  stamp_sample;
  wire [63:0]  stamp_frames, stamp_phase;
  pps_stamp #(.NS(2)) stamp (
    .clk(clk), .rst(rst_dp), .en(pps_en), .edge_pulse(pps_edge),
    .sample(sample_count), .frames({pfb_bins_number, rx_frames}),
    .seq(stamp_seq), .sample_at(stamp_sample),
    .frames_at(stamp_frames), .phase_at(stamp_phase));

  // ---------------------------------------------------------------- status
  // [3:0] RX channels, [7:4] 1 = channelizer, [11:8] WF channels; the
  // channelizer build's RX channels are the tuner's users, their high bits
  // in [15:12], and its [11:8] (no WF channels) the clock plan: 0 HF
  // (122.88 MHz, the tuner / 5), 1 VHF (98.304 MHz, / 4)
  localparam [7:0] NRX8 = PFB ? TUNE : NRX;
  localparam [3:0] NWF4 = PFB ? (PFB_VHF ? 1 : 0) : 2;
  localparam [3:0] PFB4 = PFB ? 1 : 0;
  wire [31:0] signature = {16'h0E5D, NRX8[7:4], NWF4, PFB4, NRX8[3:0]};
  wire [31:0] flags = {unlock_count, 3'd0, wf1_run, wf0_run, rx_run, dna_valid,
                       pll_locked, 1'b0, wf1_bresp_err, wf0_bresp_err,
                       rx_bresp_err, rx_seq_err, wf1_ovf, wf0_ovf, rx_ovf};

  assign sts[ 0*32 +: 32] = signature;                  // 0x00
  assign sts[ 1*32 +: 32] = {wf0_ptr, rx_ptr};          // 0x04 rx, 0x06 wf0
  assign sts[ 2*32 +: 32] = {pps_count, wf1_ptr};       // 0x08 wf1, 0x0a pps fifo
  assign sts[ 3*32 +: 32] = dna[31:0];                  // 0x0c
  assign sts[ 4*32 +: 32] = {7'd0, dna[56:32]};         // 0x10
  assign sts[ 5*32 +: 32] = pps_last;                   // 0x14
  // ---- extensions (not used by the stock driver)
  assign sts[ 6*32 +: 32] = BUILD_ID;                   // 0x18
  assign sts[ 7*32 +: 32] = ovf_count;                  // 0x1c
  assign sts[ 8*32 +: 32] = flags;                      // 0x20
  assign sts[ 9*32 +: 32] = {16'd0, peak_hold};         // 0x24
  assign sts[10*32 +: 32] = sample_count[31:0];         // 0x28
  assign sts[11*32 +: 32] = sample_count[63:32];        // 0x2c
  assign sts[12*32 +: 32] = rx_frames;                  // 0x30
  assign sts[13*32 +: 32] = rx_drops;                   // 0x34
  assign sts[14*32 +: 32] = rx_bursts;                  // 0x38
  assign sts[15*32 +: 32] = {wf1_bursts[15:0], wf0_bursts[15:0]};  // 0x3c
  generate if (PFB) begin : pfb_sts
  assign sts[16*32 +: 32] = {pfb_power_ptr, pfb_bins_ptr};          // 0x40
  assign sts[17*32 +: 32] = {23'd0, pfb_power_berr, pfb_power_ovf,  // 0x44
                             pfb_bins_berr, pfb_bins_ovf, pfb_trunc, pfb_gen};
  assign sts[18*32 +: 32] = pfb_bins_frames;                        // 0x48
  assign sts[19*32 +: 32] = pfb_bins_drops;                         // 0x4c
  assign sts[20*32 +: 32] = pfb_power_lines;                        // 0x50
  assign sts[21*32 +: 32] = pfb_power_drops;                        // 0x54
  // the zoom engine: [31:28] 1 = present, 25 a bad job, 24 queue overflow,
  // [20:16] queue free, [15:0] jobs done
  assign sts[22*32 +: 32] = {4'd1, 2'd0, zoom_bad, zoom_ovf, 3'd0, zoom_free, zoom_done};  // 0x58
  end else begin : rx_sts
  assign sts[16*32 +: 7*32] = 0;                                    // 0x40..0x58
  end endgenerate
  // the PPS stamp (pps_stamp.v): stream 0 the RX ring (the tuner's in the
  // channelizer build), stream 1 the bins ring (0 in the RX build)
  assign sts[23*32 +: 32] = stamp_seq;                              // 0x5c
  assign sts[24*32 +: 32] = stamp_sample[31:0];                     // 0x60
  assign sts[25*32 +: 32] = stamp_sample[63:32];                    // 0x64
  assign sts[26*32 +: 32] = stamp_frames[31:0];                     // 0x68
  assign sts[27*32 +: 32] = stamp_phase[31:0];                      // 0x6c
  assign sts[28*32 +: 32] = PFB ? stamp_frames[63:32] : 32'd0;      // 0x70
  assign sts[29*32 +: 32] = PFB ? stamp_phase[63:32] : 32'd0;       // 0x74

  // the raw ADC capture (0 in the RX build)
  assign sts[30*32 +: 32] = cap_status;                             // 0x78
  assign sts[31*32 +: 32] = cap_after;                              // 0x7c
  assign sts[32*32 +: 64] = cap_end;                                // 0x80, 0x84

  // ---------------------------------------------------------------- outputs
  reg [8:0] gpio_r;
  always @(posedge clk) gpio_r <= gpio[8:0];
  assign antenna_o  = gpio_r[5:0];
  assign adc_dith_o = gpio_r[6];
  assign adc_pga_o  = gpio_r[7];
  assign led_o      = gpio_r[8];

  assign irq = PFB ? {pps_edge, rx_done, pfb_power_done, pfb_bins_done}
                   : {pps_edge, wf1_done, wf0_done, rx_done};

endmodule

`default_nettype wire
