// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1 ns / 1 ps
`default_nettype none

// adc_capture: each sample is its own number (16 bits of it), so the ring
// itself says whether the samples run on, end at end_sample and have the
// trigger `after` samples before the end. Triggers of every kind at random
// times, before the ring is full and long after; a PLL unlock, and a memory
// too slow, give `broken`.

module tb_capture;
  localparam integer LEN = 64, RUNS = 240;       // bursts; 4096 samples
  reg clk = 0;
  always #4 clk = ~clk;

  reg         rst = 1, dp_rst = 0, en = 0, on_ovf = 0, now = 0, ovf = 0, slow = 0;
  reg  [15:0] level = 0, post = 0;
  reg  [63:0] n = 0;                  // the sample's number
  reg  [15:0] spike = 0;              // xor'ed into one sample
  // below half scale but for the spike
  wire [15:0] adc = {2'b00, n[13:0]} ^ spike;
  always @(posedge clk) n <= n + 1;

  wire [1:0]  state;
  wire        full, broken, berr, awv, awr, wv, wl, wr, bv, br;
  wire [15:0] at;
  wire [63:0] end_sample, wd;
  wire [31:0] after, awa;
  wire [3:0]  awlen;
  wire [2:0]  awsize;
  wire [1:0]  awburst, bresp;
  wire [5:0]  bid;
  adc_capture dut (
    .clk(clk), .rst(rst), .dp_rst(dp_rst), .adc(adc), .adc_ovf(ovf), .sample_count(n),
    .enable(en), .on_ovf(on_ovf), .level(level), .now(now), .post(post),
    .base_addr(32'h0000_8000), .len_m1(LEN[15:0] - 16'd1),
    .state(state), .full(full), .broken(broken), .bresp_err(berr), .at(at),
    .end_sample(end_sample), .after(after),
    .m_axi_awid(), .m_axi_awaddr(awa), .m_axi_awlen(awlen), .m_axi_awsize(awsize),
    .m_axi_awburst(awburst), .m_axi_awlock(), .m_axi_awcache(), .m_axi_awprot(),
    .m_axi_awqos(), .m_axi_awvalid(awv), .m_axi_awready(awr && !slow), .m_axi_wid(),
    .m_axi_wdata(wd), .m_axi_wstrb(), .m_axi_wlast(wl), .m_axi_wvalid(wv),
    .m_axi_wready(wr), .m_axi_bid(bid), .m_axi_bresp(bresp), .m_axi_bvalid(bv),
    .m_axi_bready(br), .m_axi_arid(), .m_axi_araddr(), .m_axi_arlen(), .m_axi_arsize(),
    .m_axi_arburst(), .m_axi_arlock(), .m_axi_arcache(), .m_axi_arprot(), .m_axi_arqos(),
    .m_axi_arvalid(), .m_axi_arready(1'b1), .m_axi_rid(6'd0), .m_axi_rdata(64'd0),
    .m_axi_rresp(2'd0), .m_axi_rlast(1'b0), .m_axi_rvalid(1'b0), .m_axi_rready());
  axi_mem_slave #(.AW_WORDS(13), .NAME("cap")) mem (
    .clk(clk), .awid(6'd0), .awaddr(awa), .awlen(awlen), .awsize(awsize), .awburst(awburst),
    .awvalid(awv && !slow), .awready(awr), .wdata(wd), .wstrb(8'hff), .wlast(wl), .wvalid(wv),
    .wready(wr), .bid(bid), .bresp(bresp), .bvalid(bv), .bready(br));

  integer r, k, kind, wait_n, errors = 0, fulls = 0, have, at_s;
  reg [63:0] trig_n;
  reg [15:0] got, want;
  integer seed = 7;
  // never hang: the longest wait is far shorter
  integer stuck = 0;
  always @(posedge clk) begin
    stuck = (state == 1 || state == 2) ? stuck + 1 : 0;
    if (stuck > 20000) begin
      $display("tb_capture: FAILED (run %0d kind %0d stuck: feed %b fed %b at %0d ptr %0d broken %b fifo %0d)",
               r, kind, dut.feed, dut.fed, at, dut.ptr, broken, dut.dma.fifo_count);
      $finish;
    end
  end

  task check;       // the ring against the numbers
    begin
      have = full ? LEN * 64 : at * 64;
      if (full) fulls = fulls + 1;
      if (end_sample - after != trig_n) begin
        $display("run %0d kind %0d: trigger at %0d, reported %0d", r, kind, trig_n, end_sample - after);
        errors = errors + 1;
      end
      // `post` whole bursts after the trigger's own, which it ends in
      if (after < post * 64 || after >= (post + 1) * 64 + 3) begin
        $display("run %0d: %0d samples after the trigger, post %0d", r, after, post);
        errors = errors + 1;
      end
      for (k = 0; k < have; k = k + 1) begin
        at_s = (at * 64 + LEN * 64 - 1 - k) % (LEN * 64);
        got = mem.mem[4096 + at_s / 4] >> (16 * (at_s % 4));
        want = end_sample - k;
        want = {2'b00, want[13:0]};
        if (k == after && kind == 1) want = want ^ 16'h4000;
        if (k == after && kind == 2) want = want ^ 16'hbfff;
        if (got != want) begin
          if (errors < 10)
            $display("run %0d: sample %0d before the end is %h, not %h", r, k, got, want);
          errors = errors + 1;
        end
      end
    end
  endtask

  initial begin
    repeat (20) @(posedge clk);
    rst <= 0;
    for (r = 0; r < RUNS; r = r + 1) begin
      kind = r % 4;               // 0 overflow, 1 level, 2 level (negative), 3 software
      post   <= $unsigned($random(seed)) % (LEN - 2);
      on_ovf <= kind == 0;
      level  <= (kind == 1 || kind == 2) ? 16'h4000 : 16'd0;
      en     <= 1;
      wait_n = 40 + $unsigned($random(seed)) % (r % 3 == 0 ? 2000 : 12000);
      repeat (wait_n) @(posedge clk);
      if (state != 1) begin
        $display("run %0d: state %0d before the trigger", r, state);
        errors = errors + 1;
      end
      // one odd sample (or clock); software's trigger is for the sample before
      if (kind == 0) ovf <= 1;
      if (kind == 1) spike <= 16'h4000;
      if (kind == 2) spike <= 16'hbfff;
      if (kind == 3) now <= 1;
      @(posedge clk);
      trig_n = n - (kind == 3 ? 1 : 0);
      ovf <= 0; spike <= 0; now <= 0;
      while (state != 3) @(posedge clk);
      if (broken || berr) begin
        $display("run %0d: broken %b, write error %b", r, broken, berr);
        errors = errors + 1;
      end
      check;
      en <= 0;
      repeat (5 + r % 40) @(posedge clk);
      if (state != 0) begin
        $display("run %0d: state %0d when off", r, state);
        errors = errors + 1;
      end
    end
    // the PLL unlocks; the memory stops
    for (r = 0; r < 2; r = r + 1) begin
      en <= 1;
      repeat (3000) @(posedge clk);
      if (r == 0) dp_rst <= 1; else slow <= 1;
      repeat (r == 0 ? 10 : 2000) @(posedge clk);
      dp_rst <= 0; slow <= 0;
      repeat (500) @(posedge clk);
      if (state != 3 || !broken) begin
        $display("fault %0d: state %0d, broken %b", r, state, broken);
        errors = errors + 1;
      end
      en <= 0;
      repeat (300) @(posedge clk);
    end
    if (errors + mem.errors == 0 && fulls > 50 && fulls < RUNS)
      $display("tb_capture: PASSED (%0d captures, %0d of a full ring)", RUNS, fulls);
    else
      $display("tb_capture: FAILED (%0d errors, %0d of the bus, %0d full rings)", errors, mem.errors, fulls);
    $finish;
  end
endmodule

`default_nettype wire
