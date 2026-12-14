// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// VRAM port: a LiteDRAM native user port (doc/interface.md), in place of
// gxe_wbm (LITEDRAM = 1), after RD5480Blitter's rd5480_litedram.  The engine
// side is gxe_wbm's: runs of consecutive
// words, read data in order on rd_valid/rd_data, write data fetched by beat
// number on wr_idx, rd_done_o / wr_done_o with the last beat of the oldest
// read / write run.
//
// A LiteDRAM port takes one command per word (cmd: we, addr in port words),
// then moves the data on its own schedule:
//   - read data comes back in command order on rdata.valid, which the port
//     cannot hold off (the crossbar ignores rdata.ready), so rdata.ready is
//     always 1 and the engine takes every read beat as it comes;
//   - write data is pulled in command order on wdata.ready, which the
//     controller raises without looking at wdata.valid, so the word the next
//     write needs is always presented (wdata.valid says one is owed).
// LiteDRAM keeps a port's commands to one bank at a time (the crossbar's
// bank lock), so its data stays in command order, and a read issued after a
// write to the same word returns the written data.  That is the order the
// engine's chunk sequence relies on.
//
// Runs may overlap: one run issues its commands at a time, back to back,
// and the next run is taken in the clock its last command goes, while the
// data of earlier runs is still in flight.  The runs whose data is owed wait
// in two queues, reads and writes, up to two each: read beats belong to the
// oldest read run, write beats to the oldest write run.  (gxe_engine waits
// for each run's data before the next, so it owes one run at a time.)
//
// The engine computes a chunk's words one a clock from the clock it issues
// the write run, and LiteDRAM pulls word j at the earliest two clocks after
// that (a clock per command, then at least a clock of latency), so the
// data is always there when pulled.
//
// Word indexes wrap modulo the VRAM size.  addr = fb_base_i (a byte offset in
// the port's address space) / bus width + word index.  rst_i must reset
// LiteDRAM too: data owed for commands it accepted is not tracked across it.

module gxe_litedram #(
    parameter int MEM_DW    = 64,
    parameter int VRAM_LOG2 = 20,
    parameter int LEN_W     = 6      // runs of up to 2^LEN_W - 1 words
) (
    input  logic                          clk_i,
    input  logic                          rst_i,
    input  logic [31:0]                   fb_base_i,

    // ---- engine side (gxe_wbm's) ---------------------------------------------
    input  logic                          cmd_valid_i,
    output logic                          cmd_ready_o,
    input  logic                          cmd_we_i,
    input  logic [VRAM_LOG2-$clog2(MEM_DW/8)-1:0] cmd_word_i,
    input  logic [LEN_W-1:0]              cmd_len_i,
    output logic                          rd_done_o,
    output logic                          wr_done_o,

    output logic                          rd_valid_o,
    output logic [MEM_DW-1:0]             rd_data_o,

    output logic [LEN_W-1:0]              wr_idx_o,
    input  logic [MEM_DW-1:0]             wr_data_i,
    input  logic [MEM_DW/8-1:0]           wr_sel_i,

    // ---- LiteDRAM native port ------------------------------------------------
    output logic                          ldr_cmd_valid_o,
    input  logic                          ldr_cmd_ready_i,
    output logic                          ldr_cmd_we_o,
    output logic                          ldr_cmd_last_o,
    output logic [31-$clog2(MEM_DW/8):0]  ldr_cmd_addr_o,
    output logic                          ldr_wdata_valid_o,
    input  logic                          ldr_wdata_ready_i,
    output logic [MEM_DW-1:0]             ldr_wdata_data_o,
    output logic [MEM_DW/8-1:0]           ldr_wdata_we_o,
    input  logic                          ldr_rdata_valid_i,
    output logic                          ldr_rdata_ready_o,
    input  logic [MEM_DW-1:0]             ldr_rdata_data_i
);

  localparam int LG = $clog2(MEM_DW / 8);
  localparam int WW = VRAM_LOG2 - LG;        // VRAM word index width
  localparam int AW = 32 - LG;
  localparam int OW = LEN_W + 1;             // two runs' worth of beats owed

  // ---- commands: the run being issued ------------------------------------------
  logic             issuing_q;
  logic             we_q;
  logic [WW-1:0]    word_q;        // next command's word index
  logic [LEN_W-1:0] cleft_q;       // commands left to issue

  // ---- data: runs owed, oldest first, per direction ------------------------------
  logic [LEN_W-1:0] rq_len_q [2], wq_len_q [2];
  logic             rq_head_q, wq_head_q;
  logic [1:0]       rq_cnt_q, wq_cnt_q;
  logic [LEN_W-1:0] rd_idx_q, wr_idx_q;   // beat number in the head run
  // Commands accepted whose data has not moved yet.
  logic [OW-1:0]    rd_owed_q, wr_owed_q;

  wire cmd_fire = ldr_cmd_valid_o && ldr_cmd_ready_i;
  wire rd_beat  = ldr_rdata_valid_i && rd_owed_q != '0;
  wire wr_beat  = ldr_wdata_ready_i && wr_owed_q != '0;
  wire rd_live  = rd_beat && rq_cnt_q != 2'd0;
  wire wr_live  = wr_beat && wq_cnt_q != 2'd0;

  assign rd_done_o = rd_live && rd_idx_q == rq_len_q[rq_head_q] - LEN_W'(1);
  assign wr_done_o = wr_live && wr_idx_q == wq_len_q[wq_head_q] - LEN_W'(1);
  // A new run once the last one's commands are all out (or going now), with
  // room in both queues.  gxe_engine owes one run at a time, so the queue
  // bound is a guard no test can reach.
  assign cmd_ready_o = (!issuing_q || (cmd_fire && cleft_q == LEN_W'(1))) &&
                       rq_cnt_q != 2'd2 && wq_cnt_q != 2'd2;

  wire take = cmd_valid_i && cmd_ready_o && cmd_len_i != '0;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      issuing_q <= 1'b0;
      we_q <= 1'b0;
      word_q <= '0;
      cleft_q <= '0;
      rq_head_q <= 1'b0;
      wq_head_q <= 1'b0;
      rq_cnt_q <= 2'd0;
      wq_cnt_q <= 2'd0;
      rd_idx_q <= '0;
      wr_idx_q <= '0;
      rd_owed_q <= '0;
      wr_owed_q <= '0;
    end else begin
      rd_owed_q <= rd_owed_q + OW'(cmd_fire && !we_q) - OW'(rd_beat);
      wr_owed_q <= wr_owed_q + OW'(cmd_fire && we_q) - OW'(wr_beat);
      begin
        // Commands.
        if (cmd_fire) begin
          word_q <= word_q + WW'(1);
          cleft_q <= cleft_q - LEN_W'(1);
          if (cleft_q == LEN_W'(1)) issuing_q <= 1'b0;
        end
        if (take) begin
          issuing_q <= 1'b1;
          we_q <= cmd_we_i;
          word_q <= cmd_word_i;
          cleft_q <= cmd_len_i;
        end
        // Data, and the queues: a run joins its queue when taken and leaves
        // with its last beat.
        if (rd_live) rd_idx_q <= rd_done_o ? '0 : rd_idx_q + LEN_W'(1);
        if (wr_live) wr_idx_q <= wr_done_o ? '0 : wr_idx_q + LEN_W'(1);
        if (rd_done_o) rq_head_q <= !rq_head_q;
        if (wr_done_o) wq_head_q <= !wq_head_q;
        if (take && !cmd_we_i) rq_len_q[rq_head_q ^ rq_cnt_q[0]] <= cmd_len_i;
        if (take && cmd_we_i)  wq_len_q[wq_head_q ^ wq_cnt_q[0]] <= cmd_len_i;
        rq_cnt_q <= rq_cnt_q + 2'(take && !cmd_we_i) - 2'(rd_done_o);
        wq_cnt_q <= wq_cnt_q + 2'(take && cmd_we_i) - 2'(wr_done_o);
      end
    end
  end

  // ---- port --------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  logic [LG-1:0] base_unused;
  assign base_unused = fb_base_i[LG-1:0];   // the VRAM is word aligned
  /* verilator lint_on UNUSEDSIGNAL */

  assign ldr_cmd_valid_o   = issuing_q && cleft_q != '0;
  assign ldr_cmd_we_o      = we_q;
  assign ldr_cmd_last_o    = cleft_q == LEN_W'(1);
  assign ldr_cmd_addr_o    = fb_base_i[31:LG] + AW'(word_q);

  assign ldr_wdata_valid_o = wr_owed_q != '0;
  assign ldr_wdata_data_o  = wr_data_i;
  assign ldr_wdata_we_o    = (wq_cnt_q != 2'd0) ? wr_sel_i : '0;

  assign ldr_rdata_ready_o = 1'b1;

  assign wr_idx_o   = wr_idx_q;
  assign rd_valid_o = rd_live;
  assign rd_data_o  = ldr_rdata_data_i;

endmodule
