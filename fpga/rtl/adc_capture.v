// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1 ns / 1 ps
`default_nettype none

// The raw ADC samples around an event (docs/channelizer.md §3.11): while
// `enable` is set, every sample goes into a DDR ring (four to a 64-bit
// word, the first lowest: 246 MB/s at 122.88 MHz), over and over. A trigger
// (the ADC's overflow, |sample| >= `level`, or `now` from software) lets it
// run `post` whole bursts further and then stops the feed at a burst's end:
// the ring holds what came before and after, ending just before `at`.
//
// `state`: 0 off, 1 armed (writing, no trigger yet), 2 triggered, 3 done
// (all in DDR). A new capture: `enable` low and high again. `broken`: words
// lost (the memory too slow) or the ADC clock's PLL unlocked in it: the
// samples then don't run on, and it stops where it was (state 3).
// `end_sample` is the last sample's number (the core's sample counter),
// `after` the samples from the trigger to it.

module adc_capture #(
  parameter integer ID_W = 6
) (
  input  wire               clk,
  input  wire               rst,
  input  wire               dp_rst,        // the PLL unlocked
  input  wire signed [15:0] adc,
  input  wire               adc_ovf,
  input  wire [63:0]        sample_count,  // adc's number

  input  wire               enable,
  input  wire               on_ovf,        // the overflow triggers
  input  wire [15:0]        level,         // so does |adc| >= level (0: not)
  input  wire               now,           // so does this
  input  wire [15:0]        post,          // bursts after the trigger's
  input  wire [31:0]        base_addr,
  input  wire [15:0]        len_m1,        // the ring, bursts - 1

  output wire [1:0]         state,
  output reg                full,          // the ring has been round
  output reg                broken,
  output wire               bresp_err,
  output reg  [15:0]        at,            // the ring's next burst
  output reg  [63:0]        end_sample,
  output reg  [31:0]        after,

  output wire [ID_W-1:0] m_axi_awid,
  output wire [31:0]     m_axi_awaddr,
  output wire [3:0]      m_axi_awlen,
  output wire [2:0]      m_axi_awsize,
  output wire [1:0]      m_axi_awburst,
  output wire [1:0]      m_axi_awlock,
  output wire [3:0]      m_axi_awcache,
  output wire [2:0]      m_axi_awprot,
  output wire [3:0]      m_axi_awqos,
  output wire            m_axi_awvalid,
  input  wire            m_axi_awready,
  output wire [ID_W-1:0] m_axi_wid,
  output wire [63:0]     m_axi_wdata,
  output wire [7:0]      m_axi_wstrb,
  output wire            m_axi_wlast,
  output wire            m_axi_wvalid,
  input  wire            m_axi_wready,
  input  wire [ID_W-1:0] m_axi_bid,
  input  wire [1:0]      m_axi_bresp,
  input  wire            m_axi_bvalid,
  output wire            m_axi_bready,
  output wire [ID_W-1:0] m_axi_arid,
  output wire [31:0]     m_axi_araddr,
  output wire [3:0]      m_axi_arlen,
  output wire [2:0]      m_axi_arsize,
  output wire [1:0]      m_axi_arburst,
  output wire [1:0]      m_axi_arlock,
  output wire [3:0]      m_axi_arcache,
  output wire [2:0]      m_axi_arprot,
  output wire [3:0]      m_axi_arqos,
  output wire            m_axi_arvalid,
  input  wire            m_axi_arready,
  input  wire [ID_W-1:0] m_axi_rid,
  input  wire [63:0]     m_axi_rdata,
  input  wire [1:0]      m_axi_rresp,
  input  wire            m_axi_rlast,
  input  wire            m_axi_rvalid,
  output wire            m_axi_rready
);

  wire        run, w_ovf;
  wire [15:0] ptr;

  // ---- the trigger, two clocks behind the sample
  reg [15:0] mag;
  reg        ovf_d, lvl_on, hit;
  always @(posedge clk) begin
    mag    <= adc[15] ? ~adc : adc;
    ovf_d  <= adc_ovf && on_ovf;
    lvl_on <= level != 16'd0;
    hit    <= ovf_d || (lvl_on && mag >= level) || now;
  end

  // ---- samples to words, words to bursts
  reg        run_d, feed, fed, trig, wv;
  reg [1:0]  ph;
  reg [3:0]  wi;
  reg [15:0] left;
  reg [47:0] sh;
  reg [63:0] wd;
  wire       last = ph == 2'd3 && wi == 4'd15;     // a burst's last sample
  wire       stop = last && trig && left == 16'd0;
  always @(posedge clk) begin
    wv <= 1'b0;
    sh <= {adc, sh[47:16]};
    if (rst || !run) begin
      run_d  <= 1'b0;
      feed   <= 1'b0;
      fed    <= 1'b0;
      trig   <= 1'b0;
      full   <= 1'b0;
      broken <= 1'b0;
      at     <= 16'd0;
    end else begin
      run_d <= 1'b1;
      // the clock after `running` rises flushes the writer's FIFO; the
      // first word comes well after it
      if (!run_d) begin
        feed <= !dp_rst;
        broken <= dp_rst;
        fed  <= dp_rst;
        ph   <= 2'd0;
        wi   <= 4'd0;
      end else if (feed) begin
        ph <= ph + 1'b1;
        if (ph == 2'd3) begin
          wd <= {adc, sh};
          wv <= 1'b1;
          wi <= wi + 1'b1;
        end
        if (last) begin
          at <= (at == len_m1) ? 16'd0 : at + 1'b1;
          if (at == len_m1) full <= 1'b1;
          if (trig) left <= left - 1'b1;
        end
        after <= after + 1'b1;
        if (hit && !trig) begin
          trig  <= 1'b1;
          left  <= post;
          after <= 32'd3;          // the next clock's sample is 3 past it
        end
        end_sample <= sample_count;
        if (stop || w_ovf || dp_rst) begin
          feed   <= 1'b0;
          fed    <= 1'b1;
          after  <= after;
          broken <= w_ovf || dp_rst;
        end
      end
      // (a word lost at the very end)
      if (w_ovf) broken <= 1'b1;
    end
  end

  assign state = !run ? 2'd0
               : (fed && !wv && (ptr == at || broken)) ? 2'd3
               : trig || fed ? 2'd2 : 2'd1;

  // the port has its own FIFO (128 words) after this one's 64 (LUT RAM)
  axi_ring_writer #(.FIFO_AW(6), .FRAME(1), .ID_W(ID_W), .FIFO_STYLE("distributed")) dma (
    .clk(clk), .rst(rst), .enable(enable), .base_addr(base_addr), .len_m1(len_m1),
    .oneshot(16'd0), .running(run), .ptr(ptr), .burst_done(), .overflow(w_ovf),
    .frames(), .drops(), .bursts(), .bresp_err(bresp_err),
    .s_data(wd), .s_valid(wv), .s_first(1'b0),
    .m_axi_awid(m_axi_awid), .m_axi_awaddr(m_axi_awaddr), .m_axi_awlen(m_axi_awlen),
    .m_axi_awsize(m_axi_awsize), .m_axi_awburst(m_axi_awburst), .m_axi_awlock(m_axi_awlock),
    .m_axi_awcache(m_axi_awcache), .m_axi_awprot(m_axi_awprot), .m_axi_awqos(m_axi_awqos),
    .m_axi_awvalid(m_axi_awvalid), .m_axi_awready(m_axi_awready),
    .m_axi_wid(m_axi_wid), .m_axi_wdata(m_axi_wdata), .m_axi_wstrb(m_axi_wstrb),
    .m_axi_wlast(m_axi_wlast), .m_axi_wvalid(m_axi_wvalid), .m_axi_wready(m_axi_wready),
    .m_axi_bid(m_axi_bid), .m_axi_bresp(m_axi_bresp), .m_axi_bvalid(m_axi_bvalid),
    .m_axi_bready(m_axi_bready),
    .m_axi_arid(m_axi_arid), .m_axi_araddr(m_axi_araddr), .m_axi_arlen(m_axi_arlen),
    .m_axi_arsize(m_axi_arsize), .m_axi_arburst(m_axi_arburst), .m_axi_arlock(m_axi_arlock),
    .m_axi_arcache(m_axi_arcache), .m_axi_arprot(m_axi_arprot), .m_axi_arqos(m_axi_arqos),
    .m_axi_arvalid(m_axi_arvalid), .m_axi_arready(m_axi_arready),
    .m_axi_rid(m_axi_rid), .m_axi_rdata(m_axi_rdata), .m_axi_rresp(m_axi_rresp),
    .m_axi_rlast(m_axi_rlast), .m_axi_rvalid(m_axi_rvalid), .m_axi_rready(m_axi_rready));

endmodule

`default_nettype wire
