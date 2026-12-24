// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1 ns / 1 ps

// pfb_tune alone: 64 users on a stream of pseudo-random bins (one a clock,
// k = 0..2047), the users' bins and the outputs dumped for
// scripts/tune_model.py (bit-exact). Users cover bin 0 and 2047, the
// rounding edges at +-15 kHz, a bin centre, users sharing a bin, a
// disabled one, 32 bins next to each other, a bin driven to saturation. `run` rises after the first
// pass: that pass must not come out. A `run` dropout in the middle of a
// pass (a ring restart) must cut no frame: output comes in whole frames.

// DEC = 4 (iverilog -P tb_tune.DEC=4 -P tb_tune.COEF=...d4.mem): the VHF
// build's tuner, 48 kS/s frames at 98.304 MHz, its own FIR;
// out/tune_*_d4.txt.

module tb_tune;

  parameter integer DEC = 5;
  parameter         COEF = "../rtl/gen/tune_fir.mem";
  localparam integer NU = 64;
  localparam integer FRAMES = 300;
  // the words as at 122.88 MHz for both: the tuner sees only words, so
  // the same bins and offsets from the bin centre (in bin units) are
  // covered
  localparam real    FS = 122.88e6;
  // a ring restart while a pass is emitting: the pass after frame
  // RS - 1 (n % DEC == DEC - 1)
  localparam integer RS = DEC == 4 ? 156 : 155;

  reg clk = 0;
  always #4 clk = ~clk;

  reg signed [24:0] re = 0, im = 0;
  reg [10:0]        k = 0;
  reg               valid = 0;
  reg               cfg_we = 0;
  reg [6:0]         cfg_idx = 0;
  reg [31:0]        cfg_data = 0;
  reg               run = 0;
  wire [63:0]       m_data;
  wire              m_valid;
  wire [31:0]       m_frame;

  pfb_tune #(.NU(NU), .DEC(DEC),
             .COEF_FILE(COEF),
             .ROM_FILE("../rtl/gen/sincos_qw.mem")) dut (
    .clk(clk), .in_re(re), .in_im(im), .in_k(k), .in_valid(valid),
    .cfg_we(cfg_we), .cfg_idx(cfg_idx), .cfg_data(cfg_data),
    .run(run), .m_data(m_data), .m_valid(m_valid), .m_frame(m_frame));

  // user frequencies (Hz); 0 = disabled
  real f [0:NU-1];
  reg [47:0] inc [0:NU-1];
  integer u, n, fin, fout, words, j, seed;
  reg hit;
  initial begin
    f[0] = 7.074e6;   f[1] = 7.0765e6;  f[2] = 1.0e3;     f[3] = 61.43e6;
    f[4] = 7.08e6;    f[5] = 7.0949e6;  f[6] = 7.065e6;   f[7] = 0.0;
    f[8] = 14.074e6;  f[9] = 7.0951e6;  f[10] = 3.5e6;    f[11] = 10.136e6;
    for (u = 12; u < NU; u = u + 1) f[u] = 1.0e6 + u * 1.7317e6;
    // bins next to each other, the queue's fullest: 32 users, one a bin
    for (u = 32; u < NU; u = u + 1) f[u] = 30.0e6 + (u - 32) * 30.0e3 + 731.0;
    for (u = 0; u < NU; u = u + 1) inc[u] = f[u] / FS * 281474976710656.0;
  end

  task cfg(input [6:0] idx, input [31:0] d);
    begin
      @(posedge clk) begin cfg_we <= 1; cfg_idx <= idx; cfg_data <= d; end
      @(posedge clk) cfg_we <= 0;
    end
  endtask

  // a bin's sample: noise of 2^20, the 14.074 MHz bin (469) to saturation
  function signed [24:0] val(input integer kk, input integer frame, input integer part);
    integer s, a;
    begin
      s = kk * 7919 + frame * 104729 + part * 15485863;
      a = $random(s);
      if (kk == 469) val = a >>> 7;
      else           val = a >>> 11;
    end
  endfunction

  initial begin
    if (DEC == 4) begin
      fin  = $fopen("out/tune_in_d4.txt", "w");
      fout = $fopen("out/tune_out_d4.txt", "w");
    end else begin
      fin  = $fopen("out/tune_in.txt", "w");
      fout = $fopen("out/tune_out.txt", "w");
    end
    repeat (4) @(posedge clk);
    for (u = 0; u < NU; u = u + 1) begin
      cfg(2 * u, inc[u][31:0]);
      cfg(2 * u + 1, {f[u] != 0.0, 15'd0, inc[u][47:32]});
      $fwrite(fin, "U %0d %h %0d\n", u, inc[u], f[u] != 0.0);
    end
    repeat (8) @(posedge clk);
    for (n = 0; n < FRAMES; n = n + 1) begin
      $fwrite(fin, "F %0d\n", n);
      if (n == 6) run <= 1;
      for (j = 0; j < 2048; j = j + 1) begin
        @(posedge clk) begin
          // a restart: the pass of frame RS - 1 is emitting from its
          // frame end + ~40 clocks for 7680 clocks
          if (n == RS && j == 1000) run <= 0;
          if (n == RS && j == 1003) run <= 1;
          valid <= 1;
          k     <= j;
          re    <= val(j, n, 0);
          im    <= val(j, n, 1);
        end
        hit = 0;
        for (u = 0; u < NU; u = u + 1) if (dut.bin_r[u] == j) hit = 1;
        if (hit) $fwrite(fin, "B %0d %0d %0d\n", j, val(j, n, 0), val(j, n, 1));
      end
    end
    @(posedge clk) valid <= 0;
    repeat (20000) @(posedge clk);
    $fclose(fin);
    $fclose(fout);
    if (cut != 1 || words < NU * 50) begin
      $display("tb_tune: FAILED, %0d words out, %0d frames cut (1 due)", words, cut);
      $finish;
    end
    if (words % NU != 0) begin
      $display("tb_tune: FAILED, %0d words out", words);
      $finish;
    end
    $display("tb_tune: %0d output frames", words / NU);
    $display("tb_tune: PASSED (compare with scripts/tune_model.py)");
    $finish;
  end

  // whole frames of one ring session: a restart (`run` low) ends the
  // session, and what it had of a frame went to the old ring
  reg [63:0] fbuf [0:NU-1];
  integer fw = 0, cut = 0;
  initial words = 0;
  always @(posedge clk) begin
    if (!run && fw != 0) begin
      cut = cut + 1;
      fw = 0;
    end
    if (m_valid) begin
      if (!run) begin
        $display("tb_tune: FAILED, a word out while the ring is stopped");
        $finish;
      end
      fbuf[fw] = m_data;
      fw = fw + 1;
      if (fw == NU) begin
        $fwrite(fout, "O %0d\n", m_frame);
        for (j2 = 0; j2 < NU; j2 = j2 + 1)
          $fwrite(fout, "%0d %0d\n", $signed(fbuf[j2][31:0]), $signed(fbuf[j2][63:32]));
        words = words + NU;
        fw = 0;
      end
    end
  end
  integer j2;

endmodule
