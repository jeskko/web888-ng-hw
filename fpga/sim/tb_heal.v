// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1 ns / 1 ps
`default_nettype none

// The channelizer's chain after a bad clock: two chains on the same samples,
// registers of the second upset once (as a clock too short for its paths can
// leave them: before the PLL's lock, or when it is lost). From 26 half-blocks
// later, when the history has been filled anew, both must agree again.

module tb_heal;
  localparam integer D = 2048;
  localparam integer UP = 25 * D + 777, SETTLE = 26 * D, LEN = 3 * D;

  reg clk = 0;
  always #4 clk = ~clk;
  reg signed [15:0] adc = 0;
  integer seed = 1, t = 0, bad = 0, seen = 0, early = 0;

  wire signed [24:0] ar, ai, br, bi;
  wire [10:0] ak, bk;
  wire av, bv;
  pfb_chain #(.COEF_PREFIX("../rtl/gen/pfb_cpk_"), .TW_PREFIX("../rtl/gen/pfb_tw_"),
              .SPLIT_FILE("../rtl/gen/pfb_split_tw.mem")) a (
    .clk(clk), .ce(1'b1), .adc(adc), .out_re(ar), .out_im(ai), .out_k(ak), .out_valid(av),
    .out_frame(), .tw2_addr(10'd0), .tw2_q());
  pfb_chain #(.COEF_PREFIX("../rtl/gen/pfb_cpk_"), .TW_PREFIX("../rtl/gen/pfb_tw_"),
              .SPLIT_FILE("../rtl/gen/pfb_split_tw.mem")) b (
    .clk(clk), .ce(1'b1), .adc(adc), .out_re(br), .out_im(bi), .out_k(bk), .out_valid(bv),
    .out_frame(), .tw2_addr(10'd0), .tw2_q());

  wire differ = ar !== br || ai !== bi || ak !== bk || av !== bv;
  always @(negedge clk) begin
    t = t + 1;
    adc = $random(seed) >>> 17;
    if (t == UP) begin
      b.fir.jb = 2'd3;
      b.fir.jp = ~b.fir.jp;
      b.fir.k[4] = 11'd99;
      b.q0 = 2'b00;
      b.q1 = 2'b01;
      b.fft.g_pair[0].bf1.g_long.dl.g_ram.ptr = 10'd1023;
      b.fft.g_pair[1].bf2.g_long.dl.g_ram.ptr = 7'd5;
      b.split.wsel = ~b.split.wsel;
    end
    if (t > UP && t < UP + SETTLE && av && differ) early = early + 1;
    if (t >= UP + SETTLE && av) begin
      seen = seen + 1;
      if (differ) bad = bad + 1;
    end
    if (t == UP + SETTLE + LEN) begin
      if (bad == 0 && seen > 2 * D && early > D)
        $display("tb_heal: PASSED (%0d bins wrong after the upset, then %0d right)", early, seen);
      else
        $display("tb_heal: FAILED (%0d of %0d wrong, %0d before)", bad, seen, early);
      $finish;
    end
  end
endmodule

`default_nettype wire
