// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// The drawing engine: executes the front end's commands against the
// framebuffer, through a run-of-words memory port (gxe_wbm, later LiteDRAM).
//
// Each command becomes spans (one row, x_left..x_right, already clipped),
// and each span is done in chunks of up to CHUNK bus words:
//   1. BLIT: read the source words (one more than the chunk, for alignment);
//   2. if the raster op or the plane mask needs it: read the destination;
//   3. compute the chunk into WBUF, one word a clock, and
//   4. write it as one run, with byte enables for the covered pixels.  The
//      write is issued with word 0's computation: the memory master reads
//      WBUF by beat number, needs a clock per beat and starts the clock after
//      it takes the run, so the computation always stays a word ahead.
// DRAW of a rectangle gives its spans directly.  Any other quad (HAS_POLY)
// is walked a row at a time by four edge walkers (gxe_edge): the row's span
// is the union of what the active edges give, then clipped.
// A chunk's write may still be in flight when the next chunk, or the next
// command, starts (WBUF has two slots).  Both ports keep their data in
// command order (gxe_wbm runs one run at a time; LiteDRAM orders a port's
// commands), so a read issued after a write sees what it wrote.
//
// The pixel arithmetic (gx-spec 3.9): for plane p the ROP nibble is chosen by
// (FCOLOR[p], BCOLOR[p]), and a plane the plane mask protects uses 1010 (the
// destination).  That folds into four minterm masks, A_sd = the result for
// source s and destination d, so a pixel is
//   (s & d & A11) | (s & ~d & A10) | (~s & d & A01) | (~s & ~d & A00)
// with s the source byte, or a 1-bit source expanded to 8 planes.
//
// Framebuffer layout (doc/interface.md): pixel (x, y) is byte
// y * pitch + x of the VRAM, byte lane i of a bus word is address + i.
// Pitches are multiples of 16, so every row starts on a bus word.
//
// Double buffering (DBUF, gx-spec 3.12): the VRAM's upper half is buffer 1.
// Every read (BLIT source, destination, FONT read) is from BREAD's buffer.
// A chunk is computed and written once for each buffer BWRITE0/1 enable;
// the plane mask is the VRAM's write mask on the GX, so a buffer other than
// BREAD's keeps its own protected planes: with a partial plane mask its words
// are read first (OBUF) and merged in.
//
// PICK (gx-spec 3.11): DRAW and BLIT are walked as usual, without memory
// accesses, and the first row with pixels inside the clip window is a hit
// (pick_o, one clock).

module gxe_engine #(
    parameter int MEM_DW     = 64,
    parameter int VRAM_LOG2  = 20,     // 1, 2, 4 or 8 MiB
    parameter int CHUNK      = 32,     // bus words per chunk
    parameter int LEN_W      = $clog2(CHUNK + 2),
    parameter bit HAS_POLY   = 1'b1,   // general quads; else rectangles only
    parameter bit DBUF       = 1'b0    // two buffers, each half the VRAM
) (
    input  logic                       clk_i,
    input  logic                       rst_i,

    input  logic                       cmd_valid_i,
    input  gxe_pkg::cmd_t              cmd_i,
    output logic                       cmd_pop_o,
    input  gxe_pkg::attr_t             attr_i,
    output logic                       attr_pop_o,
    output logic                       busy_o,
    output logic                       pick_o,          // PICK: a hit
    output logic                       fontr_valid_o,
    output logic [31:0]                fontr_data_o,

    // memory port: runs of consecutive words, word index in the VRAM
    output logic                       mem_cmd_valid_o,
    input  logic                       mem_cmd_ready_i,
    output logic                       mem_cmd_we_o,
    output logic [VRAM_LOG2-$clog2(MEM_DW/8)-1:0] mem_cmd_word_o,
    output logic [LEN_W-1:0]           mem_cmd_len_o,
    input  logic                       mem_rd_valid_i,
    input  logic [MEM_DW-1:0]          mem_rd_data_i,
    input  logic                       mem_rd_done_i,
    input  logic                       mem_wr_done_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [LEN_W-1:0]           mem_wr_idx_i,    // < CHUNK
    /* verilator lint_on UNUSEDSIGNAL */
    output logic [MEM_DW-1:0]          mem_wr_data_o,
    output logic [MEM_DW/8-1:0]        mem_wr_sel_o
);

  localparam int B   = MEM_DW / 8;          // pixels per bus word
  localparam int LG  = $clog2(B);
  localparam int WW  = VRAM_LOG2 - LG;      // word index width
  localparam int VA  = VRAM_LOG2;           // byte address width
  localparam int CW  = $clog2(CHUNK + 1);   // chunk index width
  localparam int SBD = CHUNK + 1;           // SBUF depth

  // Lines of a buffer at each pitch: the screen the engine may draw in.
  localparam int HV     = VRAM_LOG2 - (DBUF ? 1 : 0);   // a buffer's size, log2
  localparam int LINES0 = (1 << HV) / 1024;
  localparam int LINES1 = (1 << HV) / 1152;
  localparam int LINES2 = (1 << HV) / 1280;
  localparam int LINES3 = (1 << HV) / 1600;
  localparam int LINES4 = (1 << HV) / 1920;   // single-chip GX only
  localparam int LINES5 = (1 << HV) / 2048;

  typedef enum logic [4:0] {
    S_IDLE, S_ATTR, S_SET1, S_SET2, S_SET3,
    S_ROW, S_ROW2, S_CHUNK,
    S_SRC_ISS, S_SRC_WAIT, S_DST_ISS, S_DST_WAIT,
    S_OWN_ISS, S_OWN_WAIT,
    S_COMP, S_NEXT,
    S_FR_ASM, S_FR_OUT,
    S_PDIV, S_PSTEP, S_PWAIT, S_PWAIT2, S_PROW, S_PROW2
  } state_e;

  state_e st_q;

  // ---- attributes, as loaded, and what follows from them ----------------------
  gxe_pkg::attr_t a_q;
  // Icarus cannot take a variable part-select of a struct member
  wire [31:0]  a_rop  = a_q.rasterop;
  wire [7:0]   a_fc   = a_q.fcolor;
  wire [7:0]   a_bc   = a_q.bcolor;
  wire [255:0] a_patt = a_q.pattern;
  logic [7:0]   a00_q, a01_q, a10_q, a11_q;   // minterm masks
  logic [31:0]  pixmask_q;
  logic [7:0]   pm_q;                         // planes written
  logic [1:0]   patt_q;
  logic         nonoverlap_q, mode8_q;
  logic signed [15:0] width_q, lines_q;   // from a_q.res, combinational
  logic signed [15:0] cx0_q, cy0_q, cx1_q, cy1_q;   // clip window inside the screen

  always_comb begin
    case (a_q.res)
      3'd0:    begin width_q = 16'sd1024; lines_q = 16'(LINES0); end
      3'd1:    begin width_q = 16'sd1152; lines_q = 16'(LINES1); end
      3'd2:    begin width_q = 16'sd1280; lines_q = 16'(LINES2); end
      3'd3:    begin width_q = 16'sd1600; lines_q = 16'(LINES3); end
      3'd4:    begin width_q = 16'sd1920; lines_q = 16'(LINES4); end
      default: begin width_q = 16'sd2048; lines_q = 16'(LINES5); end
    endcase
  end

  always_ff @(posedge clk_i) begin
    logic [7:0] pm;
    logic [3:0] r;
    case (a_q.rasterop[gxe_pkg::ROP_PLANE +: 2])
      gxe_pkg::SEL_ZEROES: pm = 8'h00;
      gxe_pkg::SEL_MASK:   pm = a_q.planemask;
      default:             pm = 8'hff;
    endcase
    pm_q <= pm;
    for (int p = 0; p < 8; p++) begin
      r = pm[p] ? a_rop[4*{a_fc[p], a_bc[p]} +: 4] : 4'b1010;
      a00_q[p] <= r[0];
      a01_q[p] <= r[1];
      a10_q[p] <= r[2];
      a11_q[p] <= r[3];
    end
    case (a_q.rasterop[gxe_pkg::ROP_PIXEL +: 2])
      gxe_pkg::SEL_ZEROES: pixmask_q <= '0;
      gxe_pkg::SEL_MASK:   pixmask_q <= a_q.pixelmask;
      default:             pixmask_q <= '1;
    endcase
    patt_q       <= a_q.rasterop[gxe_pkg::ROP_PATT +: 2];
    nonoverlap_q <= a_q.rasterop[gxe_pkg::ROP_POLYG +: 2] == gxe_pkg::POLYG_NONOVERLAP;
    mode8_q      <= a_q.data_mode == gxe_pkg::DATA_COLOR8;
    cx0_q <= $signed(a_q.clipminx) < 0 ? 16'sd0 : $signed(a_q.clipminx);
    cy0_q <= $signed(a_q.clipminy) < 0 ? 16'sd0 : $signed(a_q.clipminy);
    cx1_q <= $signed(a_q.clipmaxx) > width_q - 16'sd1 ? width_q - 16'sd1 : $signed(a_q.clipmaxx);
    cy1_q <= $signed(a_q.clipmaxy) > lines_q - 16'sd1 ? lines_q - 16'sd1 : $signed(a_q.clipmaxy);
  end

  // ---- the command ------------------------------------------------------------
  logic [1:0]  kind_q;
  logic signed [15:0] vx_q [4];
  // (same for the command)
  wire [63:0] cmd_x = cmd_i.x;
  wire [63:0] cmd_y = cmd_i.y;
  logic signed [15:0] vy_q [4];
  logic [31:0] data_q;

  // Does the result depend on the destination, for the sources this command has?
  wire dep_s0 = (a01_q ^ a00_q) != 8'h00;
  wire dep_s1 = (a11_q ^ a10_q) != 8'h00;
  logic need_d;
  always_comb begin
    if (kind_q == gxe_pkg::CMD_DRAW && patt_q == gxe_pkg::SEL_ZEROES)      need_d = dep_s0;
    else if (kind_q == gxe_pkg::CMD_DRAW && patt_q != gxe_pkg::SEL_MASK)   need_d = dep_s1;
    else                                                                   need_d = dep_s0 || dep_s1;
  end
  // A chunk's first state: read the source, the destination, or neither.
  state_e chunk_st;
  always_comb begin
    if (kind_q == gxe_pkg::CMD_BLIT)       chunk_st = S_SRC_ISS;
    else if (kind_q == gxe_pkg::CMD_FONTR) chunk_st = S_DST_ISS;
    else if (need_d)                       chunk_st = S_DST_ISS;
    else                                   chunk_st = S_COMP;
  end
  // Buffers: the first one written, whether there is a second, the one read.
  wire       rd_buf  = DBUF && a_q.bread;
  wire       first_t = !a_q.bwrite[0];
  wire       both_t  = DBUF && a_q.bwrite == 2'b11;
  // A buffer other than the read one, under a partial plane mask, keeps its
  // own protected planes: read them first.
  function automatic logic own_rd(input logic t);
    own_rd = DBUF && t != rd_buf && pm_q != 8'hff;
  endfunction
  // Nothing can change: no buffer, no plane or no pixel writable, or the
  // result is the destination and only the read buffer is written.
  wire ident = a00_q == 8'h00 && a01_q == 8'hff && a10_q == 8'h00 && a11_q == 8'hff;
  wire noop  = a_q.bwrite == 2'b00 || pixmask_q == '0 || pm_q == 8'h00 ||
               (ident && !both_t && first_t == rd_buf);

  // Extremes of four, from the six comparisons side by side (one compare and
  // a select deep, for timing).
  function automatic logic signed [15:0] max4(input logic signed [15:0] a, input logic signed [15:0] b,
                                               input logic signed [15:0] c, input logic signed [15:0] d);
    logic ab, ac, ad, bc, bd, cd;
    ab = a >= b; ac = a >= c; ad = a >= d; bc = b >= c; bd = b >= d; cd = c >= d;
    if (ab && ac && ad)        max4 = a;
    else if (!ab && bc && bd)  max4 = b;
    else if (!ac && !bc && cd) max4 = c;
    else                       max4 = d;
  endfunction
  function automatic logic signed [15:0] min4(input logic signed [15:0] a, input logic signed [15:0] b,
                                               input logic signed [15:0] c, input logic signed [15:0] d);
    logic ab, ac, ad, bc, bd, cd;
    ab = a <= b; ac = a <= c; ad = a <= d; bc = b <= c; bd = b <= d; cd = c <= d;
    if (ab && ac && ad)        min4 = a;
    else if (!ab && bc && bd)  min4 = b;
    else if (!ac && !bc && cd) min4 = c;
    else                       min4 = d;
  endfunction
  function automatic logic signed [15:0] smax(input logic signed [15:0] a, input logic signed [15:0] b);
    smax = a > b ? a : b;
  endfunction
  function automatic logic signed [15:0] smin(input logic signed [15:0] a, input logic signed [15:0] b);
    smin = a < b ? a : b;
  endfunction

  // ---- DRAW: rectangle, or a quad for the edge walkers ---------------------------
  // A rectangle: edges alternately horizontal and vertical, or all four
  // vertices on one horizontal or vertical line.  (Axis-aligned edges alone are
  // not enough: a walk that doubles back is an L, not its bounding box.)
  logic q_rect;
  logic signed [15:0] q_ymin;
  // Registered in S_ATTR from the vertices, for S_SET1: the bounding box
  // (NONOVERLAP's right column and bottom row already left out), the
  // rectangle test, and BLIT's offset and the limits it puts on the
  // destination.  S_SET1 then only clips.
  logic signed [15:0] bx0_q, bx1_q, by0_q, by1_q;
  logic               rect_q;
  logic signed [15:0] ddx_q, ddy_q, ndx_q, ndy_q, bxr_q, byr_q;
  always_comb begin
    logic [3:0] h, v;
    for (int j = 0; j < 4; j++) begin
      h[j] = vy_q[j] == vy_q[(j+1)%4];
      v[j] = vx_q[j] == vx_q[(j+1)%4];
    end
    q_rect = (h[0] && v[1] && h[2] && v[3]) || (v[0] && h[1] && v[2] && h[3]) ||
             (h[0] && h[1] && h[2]) || (v[0] && v[1] && v[2]);
    q_ymin = min4(vy_q[0], vy_q[1], vy_q[2], vy_q[3]);
  end

  logic        poly_q;
  logic        e_start, e_step;
  logic [3:0]  e_ready, e_act;
  logic signed [15:0] e_lo [4];
  logic signed [15:0] e_hi [4];
  logic signed [15:0] pl_q, pr_q;     // the row's span, before clipping
  logic        pany_q;

  // ---- spans -------------------------------------------------------------------
  logic signed [15:0] sxl_q, sxr_q;            // span, clipped
  logic signed [15:0] y_q, yend_q;             // current row, last row
  logic        back_q;                         // BLIT: bottom-up, right to left
  logic [VA-1:0] delta_q;                      // BLIT: source - destination, bytes
  logic [VA-1:0] row_base_q;
  logic [WW-1:0] wf_q, wl_q;                   // the span's first and last words
  logic [WW-1:0] cur_q;                        // next chunk's first (or last) word
  logic [WW-1:0] cs_q;                         // this chunk's first word
  logic [CW-1:0] nc_q;                         // this chunk's words
  logic          more_q;                       // the span goes on after this chunk

  // The chunk that starts (or, backwards, ends) at cur: its first word, its
  // length, and whether the span goes on after it.  S_CHUNK takes it straight;
  // the following chunks take it registered (nx_*), a clock after cur moves:
  // a chunk lasts at least two clocks (S_COMP, S_NEXT), so it is ready in
  // S_NEXT.
  logic [WW-1:0] ch_cs, nx_cs_q;
  logic [CW-1:0] ch_nc, nx_nc_q;
  logic          ch_more, nx_more_q;
  always_comb begin
    if (back_q) begin
      ch_more = cur_q - wf_q >= WW'(CHUNK);
      ch_cs   = ch_more ? cur_q - WW'(CHUNK - 1) : wf_q;
      ch_nc   = ch_more ? CW'(CHUNK) : CW'(cur_q - wf_q) + CW'(1);
    end else begin
      ch_more = wl_q - cur_q >= WW'(CHUNK);
      ch_cs   = cur_q;
      ch_nc   = ch_more ? CW'(CHUNK) : CW'(wl_q - cur_q) + CW'(1);
    end
  end
  always_ff @(posedge clk_i) begin
    nx_cs_q   <= ch_cs;
    nx_nc_q   <= ch_nc;
    nx_more_q <= ch_more;
  end
  logic          srow0_q;                      // BLIT: the source row is row 0
  logic [15:0]   prow_q;                       // pattern row

  // BLIT reads the source from the word before the chunk's (for the shift).
  // On source row 0 that word can be before VRAM offset 0, where it wraps to
  // the last word: it only feeds pixels outside the span, so it is not read
  // (the run would otherwise go on into the wrong buffer, DBUF).
  wire [WW-1:0] src_w   = WW'(((VA'(cs_q) << LG) + delta_q) >> LG);
  wire          src_neg = srow0_q && &src_w;

  logic          dbuf_zero_q;                  // FONT read off screen: answer 0


  // y * pitch, for the six pitches (shift-add, VRAM-wrapped)
  function automatic logic [VA-1:0] times_pitch(input logic [VA-1:0] v, input logic [2:0] res);
    logic [VA-1:0] t;
    t = v << 10;
    case (res)
      3'd1:    t = t + (v << 7);
      3'd2:    t = t + (v << 8);
      3'd3:    t = t + (v << 9) + (v << 6);
      3'd4:    t = t + (v << 9) + (v << 8) + (v << 7);
      3'd5:    t = v << 11;
      default: t = t;
    endcase
    times_pitch = t;
  endfunction

  // ---- buffers -------------------------------------------------------------------
  logic [MEM_DW-1:0]   sbuf [SBD];
  logic [MEM_DW-1:0]   dbuf [CHUNK];
  // WBUF has two slots of a chunk each: a chunk is computed into one while
  // the other's write run is still being pulled by the memory port, so a
  // port with latency (LiteDRAM) need not drain between chunks.  At most two
  // write runs are owed (wout_q); a chunk's write waits for its slot.
  logic [MEM_DW-1:0]   wbuf [2*CHUNK];
  logic [B-1:0]        wsel [2*CHUNK];
  logic                wslot_q;      // the slot the chunk being computed fills
  logic                pslot_q;      // the slot the port pulls from
  logic [1:0]          wout_q;       // write runs issued, data not all pulled
  logic [CW-1:0]       rbeat_q;
  logic [1:0]          rd_sel_q;     // where read data goes: RD_D, RD_S, RD_O
  logic [CW-1:0]       k_q;
  logic                tgt_q;        // the buffer this pass writes
  logic                pass2_q;      // buffer 1's pass follows this one
  logic                own_q;        // this pass merges OBUF's protected planes
  localparam logic [1:0] RD_D = 2'd0, RD_S = 2'd1, RD_O = 2'd2;

  always_ff @(posedge clk_i) begin
    if (mem_rd_valid_i && rd_sel_q == RD_S) sbuf[rbeat_q] <= mem_rd_data_i;
  end
  // A FONT read takes its two words from fr_w_q, not dbuf: one read port
  // only, so dbuf maps to LUT RAM.
  logic [MEM_DW-1:0]   fr_w_q [2];
  always_ff @(posedge clk_i) begin
    if (mem_rd_valid_i && rd_sel_q == RD_D) dbuf[rbeat_q[$clog2(CHUNK)-1:0]] <= mem_rd_data_i;
  end
  always_ff @(posedge clk_i) begin
    if (mem_rd_valid_i && rd_sel_q == RD_D && rbeat_q[CW-1:1] == '0) fr_w_q[rbeat_q[0]] <= mem_rd_data_i;
  end

  assign mem_wr_data_o = wbuf[{pslot_q, mem_wr_idx_i[$clog2(CHUNK)-1:0]}];
  assign mem_wr_sel_o  = wsel[{pslot_q, mem_wr_idx_i[$clog2(CHUNK)-1:0]}];

  wire wr_issue = mem_cmd_valid_o && mem_cmd_ready_i && mem_cmd_we_o;
  always_ff @(posedge clk_i) begin
    wout_q <= wout_q + 2'(wr_issue) - 2'(mem_wr_done_i);
    if (mem_wr_done_i) pslot_q <= !pslot_q;
    if (rst_i) begin
      wout_q  <= '0;
      pslot_q <= 1'b0;
    end
  end

  // ---- one word of the chunk: word k_q -------------------------------------------
  logic [MEM_DW-1:0] c_res;
  logic [B-1:0]      c_sel;
  always_comb begin
    logic [WW-1:0]  w;
    logic [4:0]     wx;        // the word's x, mod 32: all the lanes need
    logic [B-1:0]   covered, pmv;
    logic [31:0]    pm_rot, f_rot;
    logic [15:0]    p_rot;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [2*MEM_DW-1:0] win;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [MEM_DW-1:0]   srcw, d;
    logic [7:0]     s, dd;
    logic [LG-1:0]  sh;
    w  = cs_q + WW'(k_q);
    wx = 5'((w - row_base_q[VA-1:LG]) << LG);
    // pixels of the span
    for (int j = 0; j < B; j++) begin
      covered[j] = 1'b1;
      if (w == wf_q && LG'(j) < sxl_q[LG-1:0]) covered[j] = 1'b0;
      if (w == wl_q && LG'(j) > sxr_q[LG-1:0]) covered[j] = 1'b0;
    end
    // pixel mask: bit 31 is x mod 32 = 0
    pm_rot = (pixmask_q << wx[4:0]) | (pixmask_q >> (6'd32 - {1'b0, wx[4:0]}));
    for (int j = 0; j < B; j++) pmv[j] = pm_rot[31 - (j % 32)];
    // sources
    p_rot = (prow_q << (wx[3:0] + a_q.alignx)) | (prow_q >> (5'd16 - {1'b0, wx[3:0] + a_q.alignx}));
    if (mode8_q)
      f_rot = (data_q << {wx[1:0] - vx_q[0][1:0], 3'b000}) |
              (data_q >> (6'd32 - {1'b0, wx[1:0] - vx_q[0][1:0], 3'b000}));
    else
      f_rot = (data_q << (wx[4:0] - vx_q[0][4:0])) |
              (data_q >> (6'd32 - {1'b0, wx[4:0] - vx_q[0][4:0]}));
    sh   = delta_q[LG-1:0];
    win  = {sbuf[CW'(k_q) + CW'(1)], sbuf[k_q]} >> {sh, 3'b000};
    srcw = win[MEM_DW-1:0];
    d    = need_d ? dbuf[k_q[$clog2(CHUNK)-1:0]] : '0;
    for (int j = 0; j < B; j++) begin
      case (kind_q)
        gxe_pkg::CMD_DRAW: begin
          case (patt_q)
            gxe_pkg::SEL_ZEROES: s = 8'h00;
            gxe_pkg::SEL_MASK:   s = {8{p_rot[15 - (j % 16)]}};
            default:             s = 8'hff;
          endcase
        end
        gxe_pkg::CMD_BLIT: s = srcw[8*j +: 8];
        default: begin   // FONT
          if (mode8_q) s = f_rot[31 - 8*(j % 4) -: 8];
          else         s = {8{f_rot[31 - (j % 32)]}};
        end
      endcase
      dd = d[8*j +: 8];
      c_res[8*j +: 8] = (s & dd & a11_q) | (s & ~dd & a10_q) | (~s & dd & a01_q) | (~s & ~dd & a00_q);
    end
    c_sel = covered & pmv;
  end

  // Another buffer than the read one keeps its own protected planes: OBUF
  // holds its words (DBUF).
  logic [MEM_DW-1:0] c_out;
  if (DBUF) begin : g_own
    logic [MEM_DW-1:0] obuf [CHUNK];
    always_ff @(posedge clk_i) begin
      if (mem_rd_valid_i && rd_sel_q == RD_O) obuf[rbeat_q[$clog2(CHUNK)-1:0]] <= mem_rd_data_i;
    end
    wire [MEM_DW-1:0] pmrep = {B{pm_q}};
    assign c_out = own_q ? (c_res & pmrep) | (obuf[k_q[$clog2(CHUNK)-1:0]] & ~pmrep) : c_res;
  end else begin : g_noown
    assign c_out = c_res;
  end

  always_ff @(posedge clk_i) begin
    if (st_q == S_COMP && (k_q != '0 || wr_issue)) begin
      wbuf[{wslot_q, k_q[$clog2(CHUNK)-1:0]}] <= c_out;
      wsel[{wslot_q, k_q[$clog2(CHUNK)-1:0]}] <= c_sel;
    end
  end

  // ---- FONT read: four pixels from X0 on row Y0 -----------------------------------
  logic [31:0] fr_data;
  // Rows start on a bus word (every pitch is a multiple of 16 bytes), so
  // pixel i is in the second word read when X0's offset in its word plus i
  // carries out of it.  With X0 < 0 the read starts at x = 0, and the pixels
  // on screen (x <= 2) are all in the first word.
  always_comb begin
    logic signed [15:0] x;
    logic [LG:0] o;
    logic [MEM_DW-1:0] word;
    fr_data = '0;
    for (int i = 0; i < 4; i++) begin
      x = vx_q[0] + 16'(i);
      o = {1'b0, vx_q[0][LG-1:0]} + (LG+1)'(i);
      word = (!vx_q[0][15] && o[LG]) ? fr_w_q[1] : fr_w_q[0];
      if (x >= 0 && x < width_q && vy_q[0] >= 0 && vy_q[0] < lines_q)
        fr_data[31 - 8*i -: 8] = word[8*x[LG-1:0] +: 8];
    end
  end

  // ---- the edge walkers ---------------------------------------------------------
  if (HAS_POLY) begin : g_poly
    for (genvar i = 0; i < 4; i++) begin : g_edge
      gxe_edge u_edge (
        .clk_i(clk_i), .rst_i(rst_i),
        .start_i(e_start),
        .xa_i(vx_q[i]), .ya_i(vy_q[i]), .xb_i(vx_q[(i+1)%4]), .yb_i(vy_q[(i+1)%4]),
        .overlap_i(!nonoverlap_q), .y0_i(by0_q), .step_i(e_step),
        .ready_o(e_ready[i]), .act_o(e_act[i]), .lo_o(e_lo[i]), .hi_o(e_hi[i])
      );
    end
  end else begin : g_nopoly
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused = e_start ^ e_step ^ (^by0_q) ^ nonoverlap_q;
    /* verilator lint_on UNUSEDSIGNAL */
    assign e_ready = '1;
    assign e_act   = '0;
    for (genvar i = 0; i < 4; i++) begin : g_tie
      assign e_lo[i] = '0;
      assign e_hi[i] = '0;
    end
  end

  assign e_start = HAS_POLY && st_q == S_SET1 && kind_q == gxe_pkg::CMD_DRAW && !rect_q;
  // Rows above the clip window are stepped through a clock each.
  assign e_step  = st_q == S_PSTEP && y_q != yend_q;

  // ---- control ----------------------------------------------------------------
  always_ff @(posedge clk_i) begin
    logic nov;
    logic [VA-1:0] a;
    logic [3:0] prow4;
    cmd_pop_o       <= 1'b0;
    attr_pop_o      <= 1'b0;
    fontr_valid_o   <= 1'b0;
    pick_o          <= 1'b0;

    if (mem_rd_valid_i) rbeat_q <= rbeat_q + CW'(1);

    case (st_q)
      S_IDLE: begin
        if (cmd_valid_i && !cmd_pop_o) begin
          cmd_pop_o <= 1'b1;
          kind_q    <= cmd_i.kind;
          for (int n = 0; n < 4; n++) begin
            vx_q[n] <= $signed(cmd_x[16*n +: 16]);
            vy_q[n] <= $signed(cmd_y[16*n +: 16]);
          end
          data_q    <= cmd_i.data;
          if (cmd_i.new_attr) begin
            a_q        <= attr_i;
            attr_pop_o <= 1'b1;
          end
          st_q <= S_ATTR;
        end
      end

      S_ATTR: begin
        // Derived attributes settle; the vertices' part of the set-up.
        nov = a_q.rasterop[gxe_pkg::ROP_POLYG +: 2] == gxe_pkg::POLYG_NONOVERLAP;
        bx0_q  <= min4(vx_q[0], vx_q[1], vx_q[2], vx_q[3]);
        bx1_q  <= max4(vx_q[0], vx_q[1], vx_q[2], vx_q[3]) - (nov ? 16'sd1 : 16'sd0);
        by0_q  <= q_ymin;
        by1_q  <= max4(vy_q[0], vy_q[1], vy_q[2], vy_q[3]) - (nov ? 16'sd1 : 16'sd0);
        rect_q <= q_rect;
        // BLIT: source = destination + (ddx, ddy)
        ddx_q  <= vx_q[0] - vx_q[2];
        ddy_q  <= vy_q[0] - vy_q[2];
        ndx_q  <= vx_q[2] - vx_q[0];
        ndy_q  <= vy_q[2] - vy_q[0];
        bxr_q  <= width_q - 16'sd1 - vx_q[0] + vx_q[2];
        byr_q  <= lines_q - 16'sd1 - vy_q[0] + vy_q[2];
        st_q   <= S_SET1;
      end

      S_SET1: begin
        back_q  <= 1'b0;
        delta_q <= '0;
        poly_q  <= 1'b0;
        case (kind_q)
          gxe_pkg::CMD_DRAW: begin
            // An axis-aligned rectangle (or line, or point): OVERLAP covers it
            // inclusively, NONOVERLAP leaves out the right column and bottom row
            // (gx-spec 3.5).
            if (HAS_POLY && !rect_q) begin
              // the walk starts at the top vertex, whatever the clip says
              poly_q <= 1'b1;
              y_q    <= by0_q;
              yend_q <= smin(by1_q, cy1_q);
              st_q   <= S_PDIV;
            end else begin
              sxl_q  <= smax(bx0_q, cx0_q);
              sxr_q  <= smin(bx1_q, cx1_q);
              y_q    <= smax(by0_q, cy0_q);
              yend_q <= smin(by1_q, cy1_q);
              st_q   <= S_SET3;
            end
          end
          gxe_pkg::CMD_BLIT: begin
            // Destination clipped to the clip window and to where the source is
            // on screen; source = destination + (ddx, ddy).
            sxl_q  <= smax(smax(cx0_q, vx_q[2]), ndx_q);
            sxr_q  <= smin(smin(cx1_q, vx_q[3]), bxr_q);
            y_q    <= smax(smax(cy0_q, vy_q[2]), ndy_q);
            yend_q <= smin(smin(cy1_q, vy_q[3]), byr_q);
            back_q <= ddy_q < 0 || (ddy_q == 0 && ddx_q < 0);
            st_q   <= S_SET2;
          end
          gxe_pkg::CMD_FONTW: begin
            sxl_q  <= smax(vx_q[0], cx0_q);
            sxr_q  <= smin(vx_q[1], cx1_q);
            y_q    <= vy_q[0];
            yend_q <= (vy_q[0] < cy0_q || vy_q[0] > cy1_q) ? vy_q[0] - 16'sd1 : vy_q[0];
            st_q   <= S_SET3;
          end
          default: begin   // FONTR
            sxl_q  <= smax(vx_q[0], 16'sd0);
            sxr_q  <= smin(vx_q[0] + 16'sd3, width_q - 16'sd1);
            y_q    <= vy_q[0];
            yend_q <= (vy_q[0] < 0 || vy_q[0] >= lines_q) ? vy_q[0] - 16'sd1 : vy_q[0];
            st_q   <= S_SET3;
          end
        endcase
      end

      S_SET2: begin
        a = times_pitch(VA'(ddy_q), a_q.res) + VA'(ddx_q);
        delta_q <= a;
        // BLIT going backwards starts at the bottom row
        if (back_q) begin
          y_q    <= yend_q;
          yend_q <= y_q;
        end
        st_q <= S_SET3;
      end

      S_SET3: begin
        // Anything to do?
        if (sxl_q > sxr_q || (back_q ? y_q < yend_q : y_q > yend_q) ||
            (kind_q != gxe_pkg::CMD_FONTR && noop && !a_q.pick)) begin
          if (kind_q == gxe_pkg::CMD_FONTR) begin
            st_q <= S_FR_OUT;
            dbuf_zero_q <= 1'b1;
          end else begin
            st_q <= S_IDLE;
          end
        end else if (a_q.pick && kind_q != gxe_pkg::CMD_FONTR) begin
          // a rectangle or a BLIT with pixels in the clip window: a hit
          pick_o <= 1'b1;
          st_q   <= S_IDLE;
        end else begin
          dbuf_zero_q <= 1'b0;
          st_q <= S_ROW;
        end
      end

      S_ROW: begin
        // Pattern row (y + ALIGNY) mod 16: the hardware adds (gx-spec 3.9,
        // conflict #3).  PATTERNn holds row 2n in 31:16, row 2n+1 in 15:0.
        prow4 = y_q[3:0] + a_q.aligny;
        row_base_q <= times_pitch(VA'(y_q), a_q.res);
        srow0_q    <= y_q + ddy_q == 16'sd0;
        prow_q <= a_patt[32*prow4[3:1] + (prow4[0] ? 0 : 16) +: 16];
        st_q <= S_ROW2;
      end

      S_ROW2: begin
        wf_q  <= WW'((row_base_q + VA'(sxl_q)) >> LG);
        wl_q  <= WW'((row_base_q + VA'(sxr_q)) >> LG);
        cur_q <= back_q ? WW'((row_base_q + VA'(sxr_q)) >> LG) : WW'((row_base_q + VA'(sxl_q)) >> LG);
        st_q  <= S_CHUNK;
      end

      S_CHUNK: begin
        // the span's first chunk, [cs, cs + nc), ending (backwards) or
        // starting (forwards) at cur
        cs_q   <= ch_cs;
        nc_q   <= ch_nc;
        more_q <= ch_more;
        cur_q  <= back_q ? ch_cs - WW'(1) : ch_cs + WW'(CHUNK);
        k_q    <= '0;
        tgt_q   <= first_t;
        pass2_q <= both_t;
        own_q   <= own_rd(first_t);
        st_q   <= chunk_st;
      end

      S_SRC_ISS: begin
        rbeat_q  <= src_neg ? CW'(1) : '0;
        rd_sel_q <= RD_S;
        if (mem_cmd_ready_i) st_q <= S_SRC_WAIT;
      end
      // (a partial plane mask always reads the destination, so OBUF's read
      // follows S_DST_WAIT)
      S_SRC_WAIT: if (mem_rd_done_i) st_q <= need_d ? S_DST_ISS : S_COMP;

      S_DST_ISS: begin
        rbeat_q  <= '0;
        rd_sel_q <= RD_D;
        if (mem_cmd_ready_i) st_q <= S_DST_WAIT;
      end
      S_DST_WAIT: if (mem_rd_done_i)
        st_q <= kind_q == gxe_pkg::CMD_FONTR ? S_FR_ASM : own_q ? S_OWN_ISS : S_COMP;

      S_OWN_ISS: begin
        rbeat_q  <= '0;
        rd_sel_q <= RD_O;
        if (mem_cmd_ready_i) st_q <= S_OWN_WAIT;
      end
      S_OWN_WAIT: if (mem_rd_done_i) st_q <= S_COMP;

      S_COMP: begin
        // word 0 waits for the write run to be taken (see the header)
        if (k_q != '0 || wr_issue) begin
          k_q <= k_q + CW'(1);
          if (k_q == nc_q - CW'(1)) begin
            wslot_q <= !wslot_q;
            if (pass2_q) begin
              // the same chunk again, for buffer 1
              pass2_q <= 1'b0;
              tgt_q   <= 1'b1;
              own_q   <= own_rd(1'b1);
              k_q     <= '0;
              st_q    <= own_rd(1'b1) ? S_OWN_ISS : S_COMP;
            end else begin
              st_q    <= S_NEXT;
            end
          end
        end
      end

      S_NEXT: begin
        // The next chunk of the span, or the next row, without waiting for
        // this chunk's write: its data is pulled from WBUF meanwhile.  A read
        // issued after it sees it (the ports keep a run's data in order).
        if (more_q) begin
          cs_q   <= nx_cs_q;
          nc_q   <= nx_nc_q;
          more_q <= nx_more_q;
          cur_q  <= back_q ? nx_cs_q - WW'(1) : nx_cs_q + WW'(CHUNK);
          k_q    <= '0;
          tgt_q   <= first_t;
          pass2_q <= both_t;
          own_q   <= own_rd(first_t);
          st_q   <= chunk_st;
        end else if (poly_q) begin
          st_q <= S_PSTEP;
        end else if (y_q != yend_q) begin
          y_q  <= back_q ? y_q - 16'sd1 : y_q + 16'sd1;
          st_q <= S_ROW;
        end else begin
          st_q <= S_IDLE;
        end
      end

      // ---- quads: a row at a time --------------------------------------------
      S_PDIV: begin
        if ((noop && !a_q.pick) || y_q > yend_q) st_q <= S_IDLE;
        else if (&e_ready)        st_q <= S_PROW;
      end

      S_PROW: begin
        // union of the active edges' extents, as a tree
        logic signed [15:0] l [4];
        logic signed [15:0] r [4];
        for (int i = 0; i < 4; i++) begin
          l[i] = e_act[i] ? e_lo[i] : 16'sh7fff;
          r[i] = e_act[i] ? e_hi[i] : -16'sh8000;
        end
        pl_q   <= smin(smin(l[0], l[1]), smin(l[2], l[3]));
        pr_q   <= smax(smax(r[0], r[1]), smax(r[2], r[3]));
        pany_q <= |e_act;
        st_q   <= S_PROW2;
      end

      S_PROW2: begin
        // The span clipped; it is not empty if each lower bound is at most
        // each upper bound (compared side by side, for timing).
        sxl_q <= smax(pl_q, cx0_q);
        sxr_q <= smin(pr_q, cx1_q);
        if (pany_q && y_q >= cy0_q && pl_q <= pr_q && pl_q <= cx1_q &&
            cx0_q <= pr_q && cx0_q <= cx1_q) begin
          if (a_q.pick) begin
            pick_o <= 1'b1;
            st_q   <= S_IDLE;
          end else begin
            st_q   <= S_ROW;
          end
        end else begin
          st_q <= S_PSTEP;
        end
      end

      S_PSTEP: begin
        if (y_q == yend_q) begin
          st_q <= S_IDLE;
        end else begin
          y_q <= y_q + 16'sd1;
          // above the clip window: keep stepping
          if (y_q + 16'sd1 >= cy0_q) st_q <= S_PWAIT;
        end
      end

      S_PWAIT:  st_q <= S_PWAIT2;   // the edges' outputs follow the step
      S_PWAIT2: st_q <= S_PROW;

      S_FR_ASM: st_q <= S_FR_OUT;

      S_FR_OUT: begin
        fontr_valid_o <= 1'b1;
        fontr_data_o  <= dbuf_zero_q ? 32'h0 : fr_data;
        st_q <= S_IDLE;
      end

      default: st_q <= S_IDLE;
    endcase

    if (rst_i) begin
      st_q <= S_IDLE;
      cmd_pop_o <= 1'b0;
      attr_pop_o <= 1'b0;
      fontr_valid_o <= 1'b0;
      fontr_data_o <= '0;
      rbeat_q <= '0;
      rd_sel_q <= RD_D;
      pick_o <= 1'b0;
      tgt_q <= 1'b0;
      pass2_q <= 1'b0;
      own_q <= 1'b0;
      a_q <= '0;
      dbuf_zero_q <= 1'b0;
      poly_q <= 1'b0;
      wslot_q <= 1'b0;
    end
  end

  // ---- memory port requests ------------------------------------------------------
  // A word in buffer b: buffer 1 is the upper half (DBUF).  The engine's
  // addresses are inside a buffer: rows are clipped to its lines.
  function automatic logic [WW-1:0] in_buf(input logic [WW-1:0] w, input logic b);
    in_buf = w;
    if (DBUF) in_buf[WW-1] = b;
  endfunction

  always_comb begin
    mem_cmd_valid_o = 1'b0;
    mem_cmd_we_o    = 1'b0;
    mem_cmd_word_o  = in_buf(cs_q, rd_buf);
    mem_cmd_len_o   = LEN_W'(nc_q);
    case (st_q)
      S_SRC_ISS: begin
        mem_cmd_valid_o = 1'b1;
        mem_cmd_word_o  = in_buf(src_neg ? '0 : src_w, rd_buf);
        mem_cmd_len_o   = src_neg ? LEN_W'(nc_q) : LEN_W'(nc_q) + LEN_W'(1);
      end
      S_DST_ISS: mem_cmd_valid_o = 1'b1;
      S_OWN_ISS: begin
        mem_cmd_valid_o = 1'b1;
        mem_cmd_word_o  = in_buf(cs_q, tgt_q);
      end
      S_COMP: begin
        // the write run goes with word 0, once its WBUF slot is free
        mem_cmd_valid_o = k_q == '0 && wout_q != 2'd2;
        mem_cmd_we_o    = 1'b1;
        mem_cmd_word_o  = in_buf(cs_q, tgt_q);
      end
      default: ;
    endcase
  end

  // busy until the last write's data has left
  assign busy_o = st_q != S_IDLE || cmd_pop_o || wout_q != '0;

  // ---- unused ------------------------------------------------------------------------

endmodule
