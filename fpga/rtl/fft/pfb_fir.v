// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1 ns / 1 ps
`default_nettype none

// The channelizer's polyphase FIR (hw/docs/channelizer.md §3.6): M = 2^LOGM
// branches of T taps, 2x oversampled (a frame every D = M/2 samples). One
// 16-bit ADC sample in per enabled clock; out, one per clock, the FFT's
// packed input z[k] = (u[2k], u[2k+1]), k = 0..D-1, where branch r's sum
// for a frame ending at sample z is
//   u[r] = sum_t h[r + t·M] · x[z - r - t·M],
// exact, then rounded down by BSH bits and saturated to W (the fixed-point
// model's branch sums, web888-dsp `pfbfx`).
//
// History: half-blocks of D samples (a frame's new samples), two per word.
// For a frame, tap t's samples are in half-block J - 2t (k < D/2) and
// J - 2t - 1 (k >= D/2), J the last full one, all at word D/2 - 1 -
// (k mod D/2). A word holds offsets {2w, 2w + 1} (high, low): the odd
// branch's sample, then the even branch's.
//
// Each tap has its own RAM of two half-blocks and hands them on: every word
// is read twice, in the first half of one frame and the second half of the
// next, and at the second time it goes into the next tap's RAM at the same
// address, where the word it replaces was read (and handed on) a clock
// before. So no tap ever chooses between RAMs, except tap 0: its half-blocks
// come in ascending order and are read in descending, so it has three, one
// being written.
//
// The two branch sums are DSP cascades (a tap's product is added to the sum
// from the tap before, in the DSPs), so tap t runs t clocks behind tap 0.
//
// Coefficients: the prototype is symmetric, so taps t and T - 1 - t share
// ROM t, tap T - 1 - t reading it backwards. It is also smooth: a ROM word
// m has four coefficients, h[4m + f] = c + f·d + r_f (scripts/pack_coef.py:
// exactly the ones of rtl/gen/pfb_coef_t.mem, from web888-dsp
// examples/pfbvectors.rs); c + (the rest) is the DSPs' pre-adder.
//
// Nothing here depends on how the counters stand to each other, so whatever
// a bad clock (before the PLL locks, or when it loses its lock) leaves
// behind is gone when the history has been filled anew.
//
// `out_valid` once 2T half-blocks have been filled; `out_odd` is the
// frame's parity (the model's frame count). Latency: T + 6 clocks after the
// frame's last sample to its first output.

module pfb_fir #(
  parameter integer WI   = 16,
  parameter integer CB   = 20,
  parameter integer W    = 25,
  parameter integer T    = 11,
  parameter integer LOGM = 12,
  parameter integer BSH  = 11,
  parameter         COEF_PREFIX = "pfb_cpk_"
) (
  input  wire                   clk,
  input  wire                   ce,
  input  wire signed [WI-1:0]   adc,
  output reg  signed [W-1:0]    out_re = 0,
  output reg  signed [W-1:0]    out_im = 0,
  output reg  [LOGM-2:0]        out_idx = 0,
  output reg                    out_odd = 1'b0,
  output reg                    out_valid = 1'b0
);

  localparam integer M  = 1 << LOGM;
  localparam integer D  = M / 2;          // samples per half-block = frame step
  localparam integer LD = LOGM - 1;
  localparam integer NR = (T + 1) / 2;    // coefficient ROMs
  localparam integer DB = 9;              // d's bits
  localparam integer EB = DB + 3;         // f·d + r_f

  // ---- write side: the sample position in the half-block, tap 0's RAM
  reg [LD-1:0]  s = 0;
  reg [1:0]     jb = 2'd0;                // tap 0's RAM being written, 0..2
  reg           jp = 1'b0;                // the half-block's parity
  reg [7:0]     filled = 0;               // half-blocks completed (saturates)
  reg           jpar = 1'b0;              // parity of the frames read now
  reg [WI-1:0]  held = 0;
  wire          last = (s == D - 1);
  always @(posedge clk)
    if (ce) begin
      s <= s + 1'b1;
      if (!s[0]) held <= adc;
      if (last) begin
        jb <= (jb >= 2'd2) ? 2'd0 : jb + 1'b1;
        jp <= ~jp;
        if (filled != 8'hff) filled <= filled + 1'b1;
        // frames count from the first full history (frame 0 even)
        if (filled >= 2 * T) jpar <= ~jpar;
      end
    end

  // ---- the position, a clock later for each tap: output k and the
  // half-block's parity; [t] is tap t's (stage 0)
  reg [LD-1:0] k  [0:T-1];
  reg          kp [0:T-1];
  integer i;
  initial for (i = 0; i < T; i = i + 1) begin k[i] = 0; kp[i] = 1'b0; end
  always @(posedge clk)
    if (ce) begin
      k[0]  <= s;
      kp[0] <= jp;
      for (i = 1; i < T; i = i + 1) begin
        k[i]  <= k[i-1];
        kp[i] <= kp[i-1];
      end
    end

  // ---- the samples: stage 2, the RAMs' output registers. Tap 0: half-block
  // jb - 1 in a frame's first half, jb - 2 = jb + 1 in its second.
  wire [2*WI-1:0] x2 [0:T-1];
  wire [2*WI-1:0] q0 [0:2];
  reg  [1:0]      b0 = 2'd0, b1 = 2'd0, b2 = 2'd0;
  wire [1:0]      jm = (jb == 2'd0) ? 2'd2 : jb - 1'b1;
  wire [1:0]      jn = (jb >= 2'd2) ? 2'd0 : jb + 1'b1;
  always @(posedge clk)
    if (ce) begin
      b0 <= s[LD-1] ? jn : jm;
      b1 <= b0;
      b2 <= b1;
    end
  genvar b, t;
  generate
    for (b = 0; b < 3; b = b + 1) begin : g_in
      (* ram_style = "block" *) reg [2*WI-1:0] mem [0:D/2-1];
      reg [2*WI-1:0] q = 0, qq = 0;
      always @(posedge clk)
        if (ce && jb == b && s[0]) mem[s[LD-1:1]] <= {held, adc};
      always @(posedge clk)
        if (ce) begin
          q  <= mem[~k[0][LD-2:0]];
          qq <= q;
        end
      assign q0[b] = qq;
    end
    assign x2[0] = b2[1] ? q0[2] : b2[0] ? q0[1] : q0[0];

    // the others: half-block J - 2t of parity ~kp, J - 2t - 1 of parity kp.
    // In a frame's second half the word read makes way for the tap before's
    // (read at the same position, out of its RAM now: stage 1).
    for (t = 1; t < T; t = t + 1) begin : g_tap
      (* ram_style = "block" *) reg [2*WI-1:0] mem [0:D-1];
      reg [2*WI-1:0] q = 0, qq = 0;
      wire           hb = k[t][LD-1];
      wire [LD-1:0]  ra = {hb ? kp[t] : ~kp[t], ~k[t][LD-2:0]};
      reg  [LD-1:0]  wa = 0;
      reg            we = 1'b0;
      always @(posedge clk)
        if (ce) begin
          wa <= ra;
          we <= hb;
        end
      always @(posedge clk)
        if (ce && we) mem[wa] <= x2[t-1];
      always @(posedge clk)
        if (ce) begin
          q  <= mem[ra];
          qq <= q;
        end
      assign x2[t] = qq;
    end
  endgenerate

  // ---- the coefficients: stage 2, the ROM words {r3, r2, r1, d, c} and the
  // position's low bit. A word serves two positions, so the two taps of a
  // ROM (their positions have the same low bit, T being odd) take turns at
  // its one port: tap t at even positions, tap T - 1 - t at odd ones, for
  // its next pair (the tap before it is there already). Written as two
  // reads, synthesis built each ROM twice.
  localparam integer RW = CB + DB + 6;
  wire [RW-1:0] c2 [0:T-1];
  wire          l2 [0:T-1];
  generate
    for (t = 0; t < NR; t = t + 1) begin : g_rom
      localparam [7:0] DIGIT = 8'h30 + t;   // T <= 19: one digit
      localparam integer U = T - 1 - t;     // the partner: position D - 1 - k
      (* rom_style = "block" *) reg [RW-1:0] rom [0:D/2-1];
      initial $readmemh({COEF_PREFIX, DIGIT, ".mem"}, rom);
      reg [RW-1:0] q = 0, qa = 0;
      reg          la = 1'b0, lla = 1'b0;
      wire         lo = k[t][0];
      wire [LD-2:0] ad;
      always @(posedge clk)
        if (ce) begin
          q   <= rom[ad];
          la  <= lo;
          lla <= la;
          if (!la) qa <= q;
        end
      assign c2[t] = qa;
      assign l2[t] = lla;
      if (U != t) begin : g_b
        reg [RW-1:0] qb = 0, qqb = 0;
        assign ad = lo ? ~k[U-1][LD-1:1] : k[t][LD-1:1];
        always @(posedge clk)
          if (ce) begin
            if (la)  qb  <= q;
            if (!la) qqb <= qb;
          end
        assign c2[U] = qqb;
        assign l2[U] = ~lla;
      end else begin : g_a
        assign ad = k[t][LD-1:1];
      end
    end
  endgenerate

  // ---- the taps: 3 the coefficients' rests (f·d + r_f), 4 the pre-adders,
  // 5 the products, 6 the sums so far. The first adds the rounding, half of
  // the 2^BSH the sum is divided by.
  localparam integer PW = WI + CB;
  localparam integer AW = PW + $clog2(T) + 1;
  wire signed [AW-1:0] pe [0:T-1];
  wire signed [AW-1:0] po [0:T-1];
  generate
    for (t = 0; t < T; t = t + 1) begin : g_mac
      wire signed [CB-1:0] c  = c2[t][CB-1:0];
      wire signed [DB-1:0] d  = c2[t][CB +: DB];
      wire signed [1:0]    r1 = c2[t][CB+DB   +: 2];
      wire signed [1:0]    r2 = c2[t][CB+DB+2 +: 2];
      wire signed [1:0]    r3 = c2[t][CB+DB+4 +: 2];
      // f = 0, 2 and f = 1, 3
      wire signed [EB-1:0] d2  = l2[t] ? {{(EB-DB-1){d[DB-1]}}, d, 1'b0} : {EB{1'b0}};
      wire signed [1:0]    rl  = l2[t] ? r2 : 2'sd0;
      wire signed [1:0]    rh  = l2[t] ? r3 : r1;
      reg signed [EB-1:0]  el3 = 0, eh3 = 0;
      reg signed [CB-1:0]  c3  = 0, hl4 = 0, hh4 = 0;
      reg signed [WI-1:0]  xe3 = 0, xo3 = 0, xe4 = 0, xo4 = 0;
      reg signed [PW-1:0]  me5 = 0, mo5 = 0;
      reg signed [AW-1:0]  pe6 = 0, po6 = 0;
      always @(posedge clk)
        if (ce) begin
          el3 <= d2 + rl;
          eh3 <= d2 + d + rh;
          c3  <= c;
          xe3 <= x2[t][WI-1:0];
          xo3 <= x2[t][2*WI-1:WI];
          // the partner tap reads its ROM backwards: its even branch has
          // the pair's second coefficient
          hl4 <= c3 + ((t < NR) ? el3 : eh3);
          hh4 <= c3 + ((t < NR) ? eh3 : el3);
          xe4 <= xe3;
          xo4 <= xo3;
          me5 <= hl4 * xe4;
          mo5 <= hh4 * xo4;
        end
      if (t == 0) begin : g_first
        always @(posedge clk)
          if (ce) begin
            pe6 <= me5 + $signed({1'b0, {{(AW-BSH-1){1'b0}}, 1'b1, {(BSH-1){1'b0}}}});
            po6 <= mo5 + $signed({1'b0, {{(AW-BSH-1){1'b0}}, 1'b1, {(BSH-1){1'b0}}}});
          end
      end else begin : g_next
        always @(posedge clk)
          if (ce) begin
            pe6 <= pe[t-1] + me5;
            po6 <= po[t-1] + mo5;
          end
      end
      assign pe[t] = pe6;
      assign po[t] = po6;
    end
  endgenerate

  // ---- the last tap's position alongside its sum (stage 6), and the
  // frame's flags, taken where tap 0 starts one
  localparam integer DL = 6;
  reg [LD-1:0] kd [0:DL-1];
  initial for (i = 0; i < DL; i = i + 1) kd[i] = 0;
  reg [T+DL-1:0] vd = 0, od = 0;
  always @(posedge clk)
    if (ce) begin
      kd[0] <= k[T-1];
      for (i = 1; i < DL; i = i + 1) kd[i] <= kd[i-1];
      vd <= {vd[T+DL-2:0], filled >= 2 * T};
      od <= {od[T+DL-2:0], jpar};
    end

  // ---- the sum divided by 2^BSH (the rounding is in it), saturated to W
  function signed [W-1:0] fit;
    input signed [AW-1:0] v;
    reg signed [AW-1:0] h;
    begin
      h = v >>> BSH;
      if (h > $signed({{(AW-W+1){1'b0}}, {(W-1){1'b1}}}))
        fit = {1'b0, {(W-1){1'b1}}};
      else if (h < -$signed({{(AW-W){1'b0}}, 1'b1, {(W-1){1'b0}}}))
        fit = {1'b1, {(W-1){1'b0}}};
      else
        fit = h[W-1:0];
    end
  endfunction

  always @(posedge clk)
    if (ce) begin
      out_re    <= fit(pe[T-1]);
      out_im    <= fit(po[T-1]);
      out_idx   <= kd[DL-1];
      out_valid <= vd[T+DL-1];
      out_odd   <= od[T+DL-1];
    end

endmodule

`default_nettype wire
