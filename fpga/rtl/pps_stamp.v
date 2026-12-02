// SPDX-License-Identifier: GPL-3.0-or-later
`timescale 1 ns / 1 ps
`default_nettype none

// What the streams were doing at the last GPS PPS edge, for sample
// timestamps (fpga/doc/register-map.md, "PPS stamp"). At each edge (the
// synchronised `edge_pulse` of pps_counter, a fixed 2 clocks after the
// pin) it latches:
//
//   seq        edges since the counter was enabled (the reader's check
//              that the words it read belong to one edge: read seq, the
//              rest, seq again)
//   sample     the free-running ADC sample counter (STS 0x28)
//   frames[s]  stream s's frame counter (RX: its ring writer's `frames`;
//              bins: pfb_select's header number)
//   phase[s]   ADC clocks since that counter last moved
//
// so the edge sits phase[s] clocks after stream s's counter last moved
// (register-map.md says where that is in each stream's frames), and at
// sample `sample`: with the second the GPS names, every
// frame gets a UTC time to a clock (8 ns at 122.88 MHz) plus the stream's
// fixed pipeline delay. Everything is in the ADC clock domain.

module pps_stamp #(
  parameter integer NS = 2              // streams
) (
  input  wire              clk,
  input  wire              rst,
  input  wire              en,          // CFG control bit 7 (PPS_START)
  input  wire              edge_pulse,
  input  wire [63:0]       sample,
  input  wire [NS*32-1:0]  frames,

  output reg  [31:0]       seq,
  output reg  [63:0]       sample_at,
  output reg  [NS*32-1:0]  frames_at,
  output reg  [NS*32-1:0]  phase_at
);

  reg [NS*32-1:0] prev;
  reg [NS*32-1:0] phase;

  integer s;
  always @(posedge clk) begin
    for (s = 0; s < NS; s = s + 1) begin
      prev[s*32 +: 32] <= frames[s*32 +: 32];
      if (rst || frames[s*32 +: 32] != prev[s*32 +: 32])
        phase[s*32 +: 32] <= 32'd0;
      else if (phase[s*32 +: 32] != 32'hffff_ffff)
        phase[s*32 +: 32] <= phase[s*32 +: 32] + 1'b1;
    end
    if (rst || !en) begin
      seq       <= 32'd0;
      sample_at <= 64'd0;
      frames_at <= {NS*32{1'b0}};
      phase_at  <= {NS*32{1'b0}};
    end else if (edge_pulse) begin
      seq       <= seq + 1'b1;
      sample_at <= sample;
      for (s = 0; s < NS; s = s + 1) begin
        frames_at[s*32 +: 32] <= frames[s*32 +: 32];
        // the clock the counter moves on has phase 0 next: count it
        // here as 0 too
        phase_at[s*32 +: 32]  <= (frames[s*32 +: 32] != prev[s*32 +: 32])
                                 ? 32'd0 : phase[s*32 +: 32] + 1'b1;
      end
    end
  end

endmodule

`default_nettype wire
