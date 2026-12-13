// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Synchronous FIFO, first-word fall-through: rd_data_o is the head while
// empty_o is low.  Storage is one write port and one asynchronous read port,
// which both Vivado (distributed RAM) and Quartus (MLAB) infer.
//
// count_o is the number of entries held; free space is DEPTH - count_o.

module gxe_fifo #(
    parameter int W     = 32,
    parameter int DEPTH = 16     // a power of two
) (
    input  logic                       clk_i,
    input  logic                       rst_i,
    input  logic                       wr_i,
    input  logic [W-1:0]               wr_data_i,
    input  logic                       rd_i,
    output logic [W-1:0]               rd_data_o,
    output logic                       empty_o,
    output logic [$clog2(DEPTH):0]     count_o
);

  localparam int AW = $clog2(DEPTH);

  logic [W-1:0]  mem [DEPTH];
  logic [AW-1:0] wp_q, rp_q;
  logic [AW:0]   cnt_q;

  wire do_wr = wr_i && (cnt_q != (AW+1)'(DEPTH));
  wire do_rd = rd_i && (cnt_q != '0);

  always_ff @(posedge clk_i) begin
    if (do_wr) mem[wp_q] <= wr_data_i;
  end

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      wp_q <= '0;
      rp_q <= '0;
      cnt_q <= '0;
    end else begin
      if (do_wr) wp_q <= wp_q + AW'(1);
      if (do_rd) rp_q <= rp_q + AW'(1);
      cnt_q <= cnt_q + (AW+1)'(do_wr) - (AW+1)'(do_rd);
    end
  end

  assign rd_data_o = mem[rp_q];
  assign empty_o   = cnt_q == '0;
  assign count_o   = cnt_q;

endmodule
