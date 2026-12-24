// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1 ns / 1 ps
`default_nettype none

// axi_ring_writer with frames marked by s_first (VARLEN), stopped and
// started again at every place in a frame: a ring always begins with a
// header, no address goes out before its data are there, the frames in it
// are whole and in order, and leaving out the rest of a frame is no
// overflow.

module tb_ring;
  localparam integer FRAME = 65, PERIOD = 130, CYCLE = 1777, STARTS = 400;

  reg clk = 0;
  always #4 clk = ~clk;
  reg         rst = 1, en = 0, v = 0, f = 0, bv = 0, ready = 1;
  reg  [63:0] d = 0;
  reg  [31:0] lfsr = 32'h1234567;
  wire        run, awv, wv, wl, ovf;
  wire [63:0] wd;
  axi_ring_writer #(.FIFO_AW(9), .FRAME(FRAME), .VARLEN(1), .FIFO_STYLE("block")) dut (
    .clk(clk), .rst(rst), .enable(en), .base_addr(32'h1000_0000), .len_m1(16'd255),
    .oneshot(16'd0), .running(run), .ptr(), .burst_done(), .overflow(ovf), .frames(), .drops(),
    .bursts(), .bresp_err(), .s_data(d), .s_valid(v), .s_first(f),
    .m_axi_awid(), .m_axi_awaddr(), .m_axi_awlen(), .m_axi_awsize(), .m_axi_awburst(),
    .m_axi_awlock(), .m_axi_awcache(), .m_axi_awprot(), .m_axi_awqos(), .m_axi_awvalid(awv),
    .m_axi_awready(ready), .m_axi_wid(), .m_axi_wdata(wd), .m_axi_wstrb(), .m_axi_wlast(wl),
    .m_axi_wvalid(wv), .m_axi_wready(ready), .m_axi_bid(6'd0), .m_axi_bresp(2'd0),
    .m_axi_bvalid(bv), .m_axi_bready(), .m_axi_arid(), .m_axi_araddr(), .m_axi_arlen(),
    .m_axi_arsize(), .m_axi_arburst(), .m_axi_arlock(), .m_axi_arcache(), .m_axi_arprot(),
    .m_axi_arqos(), .m_axi_arvalid(), .m_axi_arready(1'b1), .m_axi_rid(6'd0),
    .m_axi_rdata(64'd0), .m_axi_rresp(2'd0), .m_axi_rlast(1'b0), .m_axi_rvalid(1'b0),
    .m_axi_rready());

  // word i of frame n: {tag, n, i}
  integer t = 0, i = 0, n = 0;
  integer starts = 0, headless = 0, early = 0, broken = 0, ovfs = 0, words = 0;
  integer at = 0, fn = 0;
  reg     run_d = 0, fresh = 0, aw1 = 0;
  always @(posedge clk) begin
    t    <= t + 1;
    rst  <= t < 10;
    lfsr <= {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
    ready <= lfsr[0] || lfsr[7];
    bv   <= wv && wl && ready;
    i    <= (i == PERIOD - 1) ? 0 : i + 1;
    if (i == PERIOD - 1) n <= n + 1;
    v    <= i < FRAME;
    f    <= i == 0;
    d    <= {i == 0 ? 16'h5042 : 16'h0000, n[31:0], i[15:0]};
    en   <= t > 20 && (t % CYCLE) > 60;

    run_d <= run;
    if (run && !run_d) begin
      starts = starts + 1;
      fresh <= 1;
      aw1   <= 1;
      at = 0;
    end
    if (ovf) ovfs = ovfs + 1;
    if (awv && aw1) begin
      aw1 <= 0;
      if (dut.fifo_count < 16) early = early + 1;
    end
    if (wv && ready && run) begin
      words = words + 1;
      if (fresh) begin
        fresh <= 0;
        if (wd[63:48] != 16'h5042) headless = headless + 1;
        fn = wd[47:16];
      end
      if (wd[47:16] != fn || wd[15:0] != at) broken = broken + 1;
      at = at + 1;
      if (at == FRAME) begin at = 0; fn = fn + 1; end
    end
    if (starts == STARTS) begin
      if (headless + early + broken + ovfs == 0 && words > 100000)
        $display("tb_ring: PASSED (%0d starts, %0d words)", starts, words);
      else
        $display("tb_ring: FAILED (%0d starts: %0d without a header first, %0d addresses before their data, %0d of %0d words out of place, overflow in %0d clocks)",
                 starts, headless, early, broken, words, ovfs);
      $finish;
    end
  end
endmodule

`default_nettype wire
