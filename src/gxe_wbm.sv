// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Framebuffer master: Wishbone B4 classic with CTI incrementing bursts
// (after RD5480's rd5480_wbm)
// (doc/interface.md).
//
// The engine asks for one run of consecutive words at a time: cmd_word is a
// word index in the VRAM, cmd_len the number of words.  Word indexes wrap
// modulo the VRAM size (a BLIT's source read may run one word past the end);
// a run that crosses the end is split into two bursts, because a Wishbone
// burst only counts up.  Read data comes out on rd_valid/rd_data in order.  Write data is
// fetched by beat number: the engine answers wr_idx with wr_data/wr_sel in the
// same cycle (its write buffer is read combinationally).
//
// rd_done_o / wr_done_o come with a read / write run's last beat, and a new
// command is taken in that same clock, so runs follow each other without an
// idle bus clock in between.  One run at a time: the oldest run whose data is
// owed is always the one on the bus (the LiteDRAM port will overlap them).
//
// ERR ends a beat like ACK: an errored read returns whatever was on the bus,
// and the run carries on, so the engine never hangs (doc/interface.md).

module gxe_wbm #(
    parameter int MEM_DW    = 64,
    parameter int VRAM_LOG2 = 20,
    parameter int LEN_W     = 6      // runs of up to 2^LEN_W - 1 words
) (
    input  logic                          clk_i,
    input  logic                          rst_i,
    input  logic [31:0]                   fb_base_i,

    input  logic                          cmd_valid_i,
    output logic                          cmd_ready_o,
    input  logic                          cmd_we_i,
    input  logic [VRAM_LOG2-$clog2(MEM_DW/8)-1:0] cmd_word_i,
    input  logic [LEN_W-1:0]              cmd_len_i,
    output logic                          rd_done_o,   // a read run's last beat completes now
    output logic                          wr_done_o,   // a write run's

    output logic                          rd_valid_o,
    output logic [MEM_DW-1:0]             rd_data_o,

    output logic [LEN_W-1:0]              wr_idx_o,
    input  logic [MEM_DW-1:0]             wr_data_i,
    input  logic [MEM_DW/8-1:0]           wr_sel_i,

    output logic                          wbm_cyc_o,
    output logic                          wbm_stb_o,
    output logic                          wbm_we_o,
    output logic [MEM_DW/8-1:0]           wbm_sel_o,
    output logic [31-$clog2(MEM_DW/8):0]  wbm_adr_o,
    output logic [MEM_DW-1:0]             wbm_dat_o,
    output logic [2:0]                    wbm_cti_o,
    output logic [1:0]                    wbm_bte_o,
    input  logic [MEM_DW-1:0]             wbm_dat_i,
    input  logic                          wbm_ack_i,
    input  logic                          wbm_err_i
);

  localparam int LG = $clog2(MEM_DW / 8);
  localparam int WW = VRAM_LOG2 - LG;     // framebuffer word index width
  localparam int AW = 32 - LG;

  localparam logic [2:0] CTI_CLASSIC = 3'b000;
  localparam logic [2:0] CTI_INCR    = 3'b010;
  localparam logic [2:0] CTI_END     = 3'b111;

  logic             active_q;
  logic             we_q;
  logic [WW-1:0]    word_q;        // current beat's word index
  logic [LEN_W-1:0] left_q;        // beats left, including the current one
  logic [LEN_W-1:0] idx_q;         // current beat number

  wire beat_done = active_q && (wbm_ack_i || wbm_err_i);
  wire last_beat = left_q == LEN_W'(1);
  // The next word wraps to 0: the burst has to end at this beat.
  wire wraps     = &word_q;

  wire   done        = beat_done && last_beat;
  assign rd_done_o   = done && !we_q;
  assign wr_done_o   = done && we_q;
  assign cmd_ready_o = !active_q || done;

  always_ff @(posedge clk_i) begin
    if (rst_i) begin
      active_q <= 1'b0;
      we_q <= 1'b0;
      word_q <= '0;
      left_q <= '0;
      idx_q <= '0;
    end else if (cmd_ready_o) begin
      active_q <= cmd_valid_i && cmd_len_i != '0;
      if (cmd_valid_i && cmd_len_i != '0) begin
        we_q <= cmd_we_i;
        word_q <= cmd_word_i;
        left_q <= cmd_len_i;
        idx_q <= '0;
      end
    end else if (beat_done) begin
      word_q <= word_q + WW'(1);
      left_q <= left_q - LEN_W'(1);
      idx_q <= idx_q + LEN_W'(1);
    end
  end

  // ---- bus -------------------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  logic [LG-1:0] base_unused;
  assign base_unused = fb_base_i[LG-1:0];   // the framebuffer is word aligned
  /* verilator lint_on UNUSEDSIGNAL */

  assign wbm_cyc_o = active_q;
  assign wbm_stb_o = active_q;
  assign wbm_we_o  = we_q;
  assign wbm_adr_o = fb_base_i[31:LG] + AW'(word_q);
  assign wbm_dat_o = wr_data_i;
  assign wbm_sel_o = we_q ? wr_sel_i : '1;
  assign wbm_bte_o = 2'b00;
  // A one-beat run is a classic cycle; a burst ends at its last beat and where
  // the framebuffer wraps.
  assign wbm_cti_o = (last_beat && idx_q == '0) ? CTI_CLASSIC :
                     (last_beat || wraps)       ? CTI_END : CTI_INCR;

  assign wr_idx_o   = idx_q;
  assign rd_valid_o = beat_done && !we_q;
  assign rd_data_o  = wbm_dat_i;

endmodule
