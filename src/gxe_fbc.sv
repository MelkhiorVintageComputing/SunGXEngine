// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// FBC/TEC front end: the 8 KiB FBC + TEC register page (gx-spec 2, 3, 5),
// its Wishbone B4 classic slave, the object classifier and the command issue.
//
// What the CPU sees lives here: every register reads back at once, and the
// status ports are computed from these registers.  The engine works from
// snapshots: an accepted DRAW or BLIT, or a FONT access, pushes a command
// (cmd_t: kind, vertices, FONT data) into the command queue, and the first
// command after an attribute register changed pushes a new attribute set
// (attr_t) as well.  So writes never wait for drawing (doc/PLAN.md 4.4).
//
// The slave waits (holds ACK) only:
//   - on STATUS, DRAWSTATUS and BLITSTATUS, until the classifier has seen the
//     last write (SETTLE clocks);
//   - on a FONT write when the queues are full;
//   - on a FONT read (COLOR8), until the engine has read the pixels;
//   - with HAS_TEC_XFORM, on any access while the TEC computes (a point
//     or a COMMAND: a few microseconds), and on a TEC data read until its
//     value is converted to the host's type.
// A DRAWSTATUS or BLITSTATUS read that finds the queues full reports FULL,
// which software retries (gx-spec 10.1).
//
// The last two can last as long as the commands queued ahead: milliseconds
// behind a full-screen fill.  With RTY_CLKS > 0, an access that has waited
// that long ends with RTY instead, without any effect, for a bridge to turn
// into a retry (SBus rerun, 68020 retry).
//
// A bridge may also give up on its own and retry (SBusFPGA's does, after
// ~50 SBus clocks), and it may do so in the very clock the ACK appears.  So
// a FONT access takes effect in its ACK cycle, and only if the master is
// still there to see the ACK: a FONT write is pushed then, a FONT read's
// pixels are consumed (and X0/X1/Y0 step on) then.  Pixels asked for and not
// yet consumed are kept for the next FONT read, so a retried or abandoned
// read neither asks twice nor loses its result.
//
// Registers are 32-bit (FBC manual ch.2): a write with SEL other than 1111 is
// acknowledged and ignored.

module gxe_fbc #(
    parameter int CQ_DEPTH = 16,     // command queue
    parameter int AQ_DEPTH = 16,     // attribute-set queue
    parameter bit HAS_TEC  = 1'b1,   // TEC registers stored (context switches)
    parameter bit HAS_TEC_XFORM = 1'b0,   // the TEC transforms (gxe_tec); else storage only
    parameter bit HAS_POLY = 1'b1,   // the engine draws any quad; else only
                                     // axis-aligned ones, the rest DRAW_SOFTWARE
    parameter bit DBUF     = 1'b0,   // two buffers (BWRITE1, BREAD, BDISP)
    parameter bit SC       = 1'b0,   // single-chip GX (FHC REV >= 5): dbuf.c's MISC
                                     // buffer fields and flip, CONFIG 12:10 and 9
    parameter int RTY_CLKS = 0       // answer RTY after this many clocks of
                                     // waiting; 0: wait as long as it takes
) (
    input  logic                       clk_i,
    input  logic                       rst_i,

    // FBC (word 0x000-0x3FF) and TEC (0x400-0x7FF), word addressed
    input  logic                       wbs_cyc_i,
    input  logic                       wbs_stb_i,
    input  logic                       wbs_we_i,
    input  logic [3:0]                 wbs_sel_i,
    input  logic [10:0]                wbs_adr_i,
    input  logic [31:0]                wbs_dat_i,
    output logic [31:0]                wbs_dat_o,
    output logic                       wbs_ack_o,
    output logic                       wbs_err_o,
    output logic                       wbs_rty_o,

    input  logic [31:0]                config_i,    // FHC.CONFIG (FBC+0 alias, RES)
    input  logic                       vblank_i,    // one clock at each vertical blank
    input  logic [10:0]                line_i,      // SC: the current line (TEC LINECOUNT)
    input  logic [31:0]                vds_i,       // SC: THC Q_VDS (TEC VDS)

    // to the engine
    output logic                       cmd_valid_o,
    output gxe_pkg::cmd_t              cmd_o,
    input  logic                       cmd_pop_i,
    output gxe_pkg::attr_t             attr_o,
    input  logic                       attr_pop_i,
    input  logic                       eng_busy_i,
    input  logic                       eng_pick_i,  // a DRAW or BLIT hit, in PICK mode
    input  logic                       fontr_valid_i,
    input  logic [31:0]                fontr_data_i,

    output logic                       busy_o,
    output logic                       bdisp_o,     // buffer 1 is displayed
    output logic                       flip_o       // SC: toggle CONFIG's displayed buffer
);

  localparam int SETTLE = 3;

  // ---- architectural registers ------------------------------------------------
  logic [1:0]  m_blit_q, m_data_q, m_draw_q, m_bw0_q, m_bw1_q, m_bread_q, m_bdisp_q;
  logic        m_vblank_q;
  logic        flip_pend_q, flip_q;   // SC: MISC 24, and the flip itself
  logic [1:0]  dbwin_q;               // SC: MISC 23:22
  logic [1:0]  index_q;
  logic [23:0] clipcheck_q;
  logic        acc_ovf_q, acc_pick_q;
  logic [31:0] x_q [4];
  logic [31:0] y_q [4];
  logic [31:0] rastoffx_q, rastoffy_q, autoincx_q, autoincy_q;
  logic [31:0] clipminx_q, clipminy_q, clipmaxx_q, clipmaxy_q;
  // Whole words, as written (errata #11); the engine takes the defined bits.
  logic [31:0] fcolor_q, bcolor_q, planemask_q, pattalign_q;
  logic [31:0] rasterop_q, pixelmask_q;
  logic [255:0] pattern_q;
  logic [31:0] tec_mv_q, tec_clip_q, tec_vdc_q;
  logic [31:0] tec_cmd_q [4];

  logic        dirty_q;          // an attribute changed since the last snapshot
  logic [2:0]  res_q;            // the pitch as last seen (attr_t.res)

  // ---- queues -------------------------------------------------------------------
  localparam int CQ_CW = $clog2(CQ_DEPTH) + 1;
  localparam int AQ_CW = $clog2(AQ_DEPTH) + 1;

  logic                 cq_push, aq_push;
  gxe_pkg::cmd_t        cq_in;
  logic                 cq_empty;
  /* verilator lint_off UNUSEDSIGNAL */
  logic                 aq_empty;     // the engine pops only with new_attr
  /* verilator lint_on UNUSEDSIGNAL */
  logic [CQ_CW-1:0]     cq_count;
  logic [AQ_CW-1:0]     aq_count;
  gxe_pkg::attr_t       attr_now;
  logic [gxe_pkg::CMD_W-1:0]  cq_out;
  logic [gxe_pkg::ATTR_W-1:0] aq_out;

  gxe_fifo #(.W(gxe_pkg::CMD_W), .DEPTH(CQ_DEPTH)) u_cq (
      .clk_i(clk_i), .rst_i(rst_i),
      .wr_i(cq_push), .wr_data_i(cq_in),
      .rd_i(cmd_pop_i), .rd_data_o(cq_out),
      .empty_o(cq_empty), .count_o(cq_count));

  gxe_fifo #(.W(gxe_pkg::ATTR_W), .DEPTH(AQ_DEPTH)) u_aq (
      .clk_i(clk_i), .rst_i(rst_i),
      .wr_i(aq_push), .wr_data_i(attr_now),
      .rd_i(attr_pop_i), .rd_data_o(aq_out),
      .empty_o(aq_empty), .count_o(aq_count));

  assign cmd_valid_o = !cq_empty;
  assign cmd_o  = gxe_pkg::cmd_t'(cq_out);
  assign attr_o = gxe_pkg::attr_t'(aq_out);

  // A push is registered: count the one in flight.
  wire [CQ_CW:0] cq_used = {1'b0, cq_count} + {{CQ_CW{1'b0}}, cq_push};
  wire [AQ_CW:0] aq_used = {1'b0, aq_count} + {{AQ_CW{1'b0}}, aq_push};
  wire can_push = (cq_used < (CQ_CW+1)'(CQ_DEPTH)) &&
                  (!dirty_q || aq_used < (AQ_CW+1)'(AQ_DEPTH));

  // ---- helpers ----------------------------------------------------------------
  // Saturate a 32-bit coordinate to 16 bits: a far-away value stays far away.
  function automatic logic [15:0] sat16(input logic [31:0] v);
    if (!v[31] && v[30:15] != '0)      sat16 = 16'h7fff;
    else if (v[31] && v[30:15] != '1)  sat16 = 16'h8000;
    else                               sat16 = v[15:0];
  endfunction

  // In the hardware range [-2^14, 2^14 - 1] (gx-spec 3.1).
  function automatic logic in_range(input logic [31:0] v);
    in_range = $signed(v) >= -32'sd16384 && $signed(v) <= 32'sd16383;
  endfunction

  // A 2-bit "command" field: 0 leaves the current value (gx-spec 3.2, 13.4).
  function automatic logic [1:0] merge2(input logic [1:0] cur, input logic [1:0] nv);
    merge2 = (nv != 2'd0) ? nv : cur;
  endfunction

  // At most two active edges on every scan line: the y sequence around the
  // quad changes direction at most twice (zero steps ignored).  Equivalent to
  // counting the edges that cross just below each vertex (gx-spec 3.4 cond. 2).
  function automatic logic two_edges(input logic [3:0] up, input logic [3:0] dn);
    logic have, first, last, s;
    logic [2:0] changes;
    have = 1'b0; first = 1'b0; last = 1'b0; changes = '0;
    for (int j = 0; j < 4; j++) begin
      if (up[j] || dn[j]) begin
        s = up[j];
        if (have && s != last) changes = changes + 3'd1;
        if (!have) first = s;
        have = 1'b1;
        last = s;
      end
    end
    if (have && last != first) changes = changes + 3'd1;
    two_edges = changes <= 3'd2;
  endfunction

  // ---- classifier: two register stages behind the registers ------------------
  // Stage 1
  logic signed [31:0] c1_xmin, c1_xmax, c1_ymin, c1_ymax;
  logic        c1_coords_ok, c1_simple, c1_size_eq, c1_aligned;
  logic [7:0]  c1_src_cmp, c1_dst_cmp;   // {hid: x1<minx x0>maxx y1<miny y0>maxy, vis: ...}

  function automatic logic [7:0] rect_cmp(input logic signed [31:0] x0, input logic signed [31:0] y0,
                                          input logic signed [31:0] x1, input logic signed [31:0] y1,
                                          input logic signed [31:0] cx0, input logic signed [31:0] cy0,
                                          input logic signed [31:0] cx1, input logic signed [31:0] cy1);
    rect_cmp = {x1 < cx0, x0 > cx1, y1 < cy0, y0 > cy1,
                x0 >= cx0, x1 <= cx1, y0 >= cy0, y1 <= cy1};
  endfunction

  // Relation as STATUS encodes it: {HIDDEN, INTERSECT, VISIBLE}.
  function automatic logic [2:0] relation(input logic [7:0] c);
    if (|c[7:4])      relation = 3'b100;
    else if (&c[3:0]) relation = 3'b001;
    else              relation = 3'b010;
  endfunction

  always_ff @(posedge clk_i) begin
    logic signed [31:0] a, b, c, d;
    logic [3:0] up, dn, eh, ev;
    a = ($signed(x_q[0]) < $signed(x_q[1])) ? $signed(x_q[0]) : $signed(x_q[1]);
    b = ($signed(x_q[2]) < $signed(x_q[3])) ? $signed(x_q[2]) : $signed(x_q[3]);
    c1_xmin <= (a < b) ? a : b;
    a = ($signed(x_q[0]) > $signed(x_q[1])) ? $signed(x_q[0]) : $signed(x_q[1]);
    b = ($signed(x_q[2]) > $signed(x_q[3])) ? $signed(x_q[2]) : $signed(x_q[3]);
    c1_xmax <= (a > b) ? a : b;
    c = ($signed(y_q[0]) < $signed(y_q[1])) ? $signed(y_q[0]) : $signed(y_q[1]);
    d = ($signed(y_q[2]) < $signed(y_q[3])) ? $signed(y_q[2]) : $signed(y_q[3]);
    c1_ymin <= (c < d) ? c : d;
    c = ($signed(y_q[0]) > $signed(y_q[1])) ? $signed(y_q[0]) : $signed(y_q[1]);
    d = ($signed(y_q[2]) > $signed(y_q[3])) ? $signed(y_q[2]) : $signed(y_q[3]);
    c1_ymax <= (c > d) ? c : d;

    c1_coords_ok <= in_range(x_q[0]) && in_range(x_q[1]) && in_range(x_q[2]) && in_range(x_q[3]) &&
                    in_range(y_q[0]) && in_range(y_q[1]) && in_range(y_q[2]) && in_range(y_q[3]);
    for (int j = 0; j < 4; j++) begin
      up[j] = $signed(y_q[(j+1)%4]) > $signed(y_q[j]);
      dn[j] = $signed(y_q[(j+1)%4]) < $signed(y_q[j]);
    end
    c1_simple  <= two_edges(up, dn);
    // a rectangle (as gxe_engine): edges alternately horizontal and vertical,
    // or all four vertices on one horizontal or vertical line
    for (int j = 0; j < 4; j++) begin
      eh[j] = y_q[j] == y_q[(j+1)%4];
      ev[j] = x_q[j] == x_q[(j+1)%4];
    end
    c1_aligned <= (eh[0] && ev[1] && eh[2] && ev[3]) || (ev[0] && eh[1] && ev[2] && eh[3]) ||
                  (eh[0] && eh[1] && eh[2]) || (ev[0] && ev[1] && ev[2]);
    c1_size_eq <= (x_q[1] - x_q[0] == x_q[3] - x_q[2]) && (y_q[1] - y_q[0] == y_q[3] - y_q[2]);
    c1_src_cmp <= rect_cmp($signed(x_q[0]), $signed(y_q[0]), $signed(x_q[1]), $signed(y_q[1]),
                           $signed(clipminx_q), $signed(clipminy_q), $signed(clipmaxx_q), $signed(clipmaxy_q));
    c1_dst_cmp <= rect_cmp($signed(x_q[2]), $signed(y_q[2]), $signed(x_q[3]), $signed(y_q[3]),
                           $signed(clipminx_q), $signed(clipminy_q), $signed(clipmaxx_q), $signed(clipmaxy_q));
  end

  // Stage 2: the classification bits of STATUS (gx-spec 3.4, 3.6).
  logic [15:0] class_q;          // bits 15:8 blit, 4:0 draw
  logic        draw_hid_q, blit_skip_q;

  wire mode_unimpl = (m_data_q == gxe_pkg::DATA_HRMONO) || rasterop_q[gxe_pkg::ROP_RAST];
  wire blit_include = m_blit_q == gxe_pkg::BLIT_INCLUDE;

  always_ff @(posedge clk_i) begin
    logic [2:0] drel, srel, trel;
    logic dhw, bhw;
    drel = relation(rect_cmp(c1_xmin, c1_ymin, c1_xmax, c1_ymax,
                             $signed(clipminx_q), $signed(clipminy_q),
                             $signed(clipmaxx_q), $signed(clipmaxy_q)));
    srel = relation(c1_src_cmp);
    trel = relation(c1_dst_cmp);
    dhw = drel[2] || (c1_coords_ok && c1_simple && !mode_unimpl && (HAS_POLY || c1_aligned));
    bhw = trel[2] || (blit_include && srel[2]) ||
          (c1_coords_ok && !mode_unimpl && !(blit_include && srel[1]) && c1_size_eq);
    class_q <= {bhw, !bhw, srel[2], srel[1], srel[0], trel[2], trel[1], trel[0],
                3'b000, dhw, !dhw, drel[2], drel[1], drel[0]};
    draw_hid_q  <= drel[2];
    blit_skip_q <= trel[2] || (blit_include && srel[2]);
  end

  // ---- status -----------------------------------------------------------------
  logic fontr_wait_q;
  // A command pushed this clock is not in the queue yet (a FONT write's push
  // follows its ACK): it counts as busy.
  wire  busy = !cq_empty || cq_push || eng_busy_i || fontr_wait_q;
  assign busy_o = busy;
  assign bdisp_o = DBUF && (SC ? config_i[gxe_pkg::CFG_SC_DISP] : m_bdisp_q == gxe_pkg::BUF_1);
  assign flip_o  = flip_q;

  // The pitch: CONFIG.RES, or on a single-chip GX the width field 12:10, where
  // bit 10 set means 1920 (001) or 2048 (101); 011 and 111 are not known, and
  // are taken as 1920 and 2048.
  wire [2:0] res_now = SC && config_i[gxe_pkg::CFG_SC_WIDTH]
                     ? (config_i[gxe_pkg::CFG_SC_WIDTH + 2] ? 3'd5 : 3'd4)
                     : {1'b0, config_i[gxe_pkg::CFG_RES +: 2]};

  logic [31:0] status_now;
  always_comb begin
    status_now = '0;
    status_now[gxe_pkg::ST_FULL]         = !can_push;
    status_now[gxe_pkg::ST_BUSY]         = busy;
    status_now[gxe_pkg::ST_UNSUPP_ATTR]  = rasterop_q[gxe_pkg::ROP_ATTR +: 2] == gxe_pkg::ATTR_UNSUPP;
    status_now[gxe_pkg::ST_HRMONO]       = m_data_q == gxe_pkg::DATA_HRMONO;
    status_now[gxe_pkg::ST_ACC_OVERFLOW] = acc_ovf_q;
    // the engine's hit counts from the clock it is found (it is idle then)
    status_now[gxe_pkg::ST_ACC_PICK]     = acc_pick_q || eng_pick_i;
    // The TEC's summary: FBC CLIPCHECK holds the vertices' clip codes, all
    // zero (inside) unless the TEC or a Z write put something there.
    status_now[gxe_pkg::ST_TEC_INTERSECT] = clipcheck_q != '0;
    status_now[gxe_pkg::ST_TEC_EXCEPTION] = tec_exc;
    status_now[gxe_pkg::ST_TEC_VISIBLE]   = clipcheck_q == '0;
    status_now[15:0] = class_q;
  end

  wire draw_exc = status_now[gxe_pkg::ST_DRAW_SW] || status_now[gxe_pkg::ST_FULL] ||
                  status_now[gxe_pkg::ST_TEC_EXCEPTION] || status_now[gxe_pkg::ST_UNSUPP_ATTR] ||
                  status_now[gxe_pkg::ST_ACC_OVERFLOW] || status_now[gxe_pkg::ST_TEC_INTERSECT];
  wire blit_exc = status_now[gxe_pkg::ST_BLIT_SW] || status_now[gxe_pkg::ST_FULL] ||
                  status_now[gxe_pkg::ST_UNSUPP_ATTR] || status_now[gxe_pkg::ST_ACC_OVERFLOW] ||
                  status_now[gxe_pkg::ST_HRMONO];

  // ---- the attribute snapshot -------------------------------------------------
  always_comb begin
    attr_now.data_mode = m_data_q;
    attr_now.bwrite    = {DBUF && m_bw1_q == gxe_pkg::BWRITE_EN, m_bw0_q != gxe_pkg::BWRITE_DIS};
    attr_now.bread     = DBUF && m_bread_q == gxe_pkg::BUF_1;
    attr_now.pick      = m_draw_q == gxe_pkg::DRAW_PICK;
    attr_now.rasterop  = rasterop_q;
    attr_now.fcolor    = fcolor_q[7:0];
    attr_now.bcolor    = bcolor_q[7:0];
    attr_now.planemask = planemask_q[7:0];
    attr_now.pixelmask = pixelmask_q;
    // pixrect writes 16 into these 4-bit fields (gx-spec 3.9)
    attr_now.alignx    = pattalign_q[gxe_pkg::PATT_ALIGNX +: 4];
    attr_now.aligny    = pattalign_q[gxe_pkg::PATT_ALIGNY +: 4];
    attr_now.pattern   = pattern_q;
    attr_now.clipminx  = sat16(clipminx_q);
    attr_now.clipminy  = sat16(clipminy_q);
    attr_now.clipmaxx  = sat16(clipmaxx_q);
    attr_now.clipmaxy  = sat16(clipmaxy_q);
    attr_now.res       = res_now;
  end

  // ---- TEC data registers -----------------------------------------------------
  // DATA00-63 are two 32-bit words each: VDC.TYPE = INTERNAL1 reaches the
  // second, every other view the first.  That is enough for a context switch
  // to save and restore them (gx-spec 11); the formats are M11.
  logic        ack_q, rty_q;   // the slave's handshake (below)
  logic [31:0] tec_data [128];
  logic [6:0]  tec_idx;
  logic        tec_we;
  assign tec_we  = wbs_cyc_i && wbs_stb_i && !ack_q && !rty_q && wbs_we_i &&
                   wbs_sel_i == 4'hf && wbs_adr_i[10] && wbs_adr_i[9:6] == 4'h1;
  assign tec_idx = {tec_vdc_q[gxe_pkg::VDC_TYPE +: 3] == gxe_pkg::VDC_TYPE_INTERNAL1, wbs_adr_i[5:0]};

  always_ff @(posedge clk_i) begin
    if (HAS_TEC && !HAS_TEC_XFORM && tec_we) tec_data[tec_idx] <= wbs_dat_i;
  end

  // ---- the slave --------------------------------------------------------------
  logic [31:0] dat_q;
  logic [1:0]  settle_q;
  // FONT read: pixels asked for (fontr_wait_q), then held until a FONT read
  // takes them (fontr_have_q).
  logic        fontr_have_q;
  logic [31:0] fontr_dat_q;
  // A FONT access acknowledged this cycle, to take effect if the master is
  // still there (see the header).
  logic        fw_commit_q, fr_commit_q;
  // The same access still on the bus (FONT, same direction)
  wire         font_adr = wbs_adr_i == {1'b0, gxe_pkg::FBC_FONT[11:2]};
  wire         present  = wbs_cyc_i && wbs_stb_i && font_adr && (wbs_we_i == fw_commit_q);
  // Clocks the current access has waited; with RTY_CLKS, when it gives up.
  localparam int WAIT_W = RTY_CLKS > 1 ? $clog2(RTY_CLKS) : 1;
  logic [WAIT_W-1:0] wait_q;
  wire        give_up = RTY_CLKS != 0 && int'(wait_q) >= RTY_CLKS - 1;

  wire        req   = wbs_cyc_i && wbs_stb_i && !ack_q && !rty_q;
  wire        tec   = wbs_adr_i[10];
  wire [11:0] off   = {wbs_adr_i[9:0], 2'b00};
  wire        full_word = wbs_sel_i == 4'hf;
  wire        settled = settle_q == '0;
  // SC: THC state the TEC page shows for reading (errata #27)
  wire        tec_thc = SC && tec && (off == gxe_pkg::TEC_LINECOUNT || off == gxe_pkg::TEC_VDS);

  // ---- the TEC transform pipeline (HAS_TEC_XFORM) ------------------------------
  logic        tec_busy, tec_rvalid, tec_exc, al_valid;
  logic [31:0] tec_rdat, al_dat;
  logic [11:0] al_off;
  logic [1:0]  al_code;
  logic        tec_rpend_q;   // a TEC read handed over, its value not back yet
  // Every access waits while the TEC computes, but for the read that waits
  // for its own value.
  wire tec_hold = HAS_TEC_XFORM && tec_busy && !tec_rpend_q;
  wire tec_go   = HAS_TEC_XFORM && req && tec && !tec_thc && !tec_hold &&
                  (wbs_we_i ? full_word : !tec_rpend_q);
  generate
    if (HAS_TEC_XFORM) begin : g_tec
      gxe_tec u_tec (
        .clk_i, .rst_i,
        .h_go_i(tec_go), .h_we_i(wbs_we_i), .h_off_i(off), .h_dat_i(wbs_dat_i),
        .h_rvalid_o(tec_rvalid), .h_rdat_o(tec_rdat), .busy_o(tec_busy),
        .al_valid_o(al_valid), .al_off_o(al_off), .al_dat_o(al_dat), .al_code_o(al_code),
        .exc_o(tec_exc)
      );
    end else begin : g_notec
      assign tec_busy = 1'b0;
      assign tec_rvalid = 1'b0;
      assign tec_exc = 1'b0;
      assign al_valid = 1'b0;
      assign tec_rdat = '0;
      assign al_dat = '0;
      assign al_off = '0;
      assign al_code = '0;
    end
  endgenerate

  // Indexed vertex port decode (gx-spec 3.2, Table 3-1)
  wire [3:0]  ix_obj   = off[9:6];
  wire [1:0]  ix_coord = off[3:2];
  wire        ix_port  = off[11:10] == 2'b10 && ix_obj <= 4'd4 && !off[5] && ix_coord != 2'd3;
  // An indexed write takes effect from the host or, while the host waits,
  // from a TEC autoload.
  wire        host_ix  = req && wbs_we_i && full_word && !tec && !tec_hold && ix_port;
  /* verilator lint_off UNUSEDSIGNAL */
  wire [11:0] ixw_off  = al_valid ? al_off : off;   // the port's bits 9:6, 4:2
  /* verilator lint_on UNUSEDSIGNAL */
  wire [31:0] ixw_v    = al_valid ? al_dat : wbs_dat_i;
  wire [3:0]  ixw_obj  = ixw_off[9:6];
  wire        ixw_rel  = ixw_off[4];
  wire [1:0]  ixw_coord = ixw_off[3:2];
  logic [2:0] ix_loads;
  always_comb begin
    case (ixw_obj)
      4'd0: ix_loads = 3'd4;   // POINT
      4'd1: ix_loads = 3'd3;   // LINE
      4'd2: ix_loads = 3'd2;   // TRI
      4'd3: ix_loads = 3'd1;   // QUAD
      default: ix_loads = 3'd2;   // RECT
    endcase
  end

  // FONT
  wire font_color8 = m_data_q == gxe_pkg::DATA_COLOR8;
  wire font_pick   = m_draw_q == gxe_pkg::DRAW_PICK;
  // The span X0..X1 at Y0 touches the clip window (pick mode).
  wire font_in_clip = !($signed(x_q[1]) < $signed(clipminx_q) || $signed(x_q[0]) > $signed(clipmaxx_q) ||
                        $signed(y_q[0]) < $signed(clipminy_q) || $signed(y_q[0]) > $signed(clipmaxy_q) ||
                        $signed(x_q[0]) > $signed(x_q[1]));

  // Register read mux (no side effects)
  logic [31:0] rd_val;
  always_comb begin
    rd_val = '0;
    if (tec) begin
      if (tec_thc) begin
        rd_val = off == gxe_pkg::TEC_LINECOUNT ? {21'd0, line_i} : vds_i;
      end else if (HAS_TEC) begin
        if (off == gxe_pkg::TEC_MV_MATRIX)       rd_val = tec_mv_q;
        else if (off == gxe_pkg::TEC_CLIPCHECK)  rd_val = tec_clip_q;
        else if (off == gxe_pkg::TEC_VDC_MATRIX) rd_val = tec_vdc_q;
        else if (off[11:4] == 8'h01)             rd_val = tec_cmd_q[off[3:2]];
        else if (off[11:8] == 4'h1)              rd_val = tec_data[tec_idx];
      end
    end else begin
      case (off)
        gxe_pkg::FBC_CONFIG:    rd_val = config_i;
        gxe_pkg::FBC_MISC: begin
          rd_val[gxe_pkg::MISC_BLIT_SRC_CHK +: 2] = m_blit_q;
          rd_val[gxe_pkg::MISC_VBLANK]           = m_vblank_q;
          rd_val[gxe_pkg::MISC_DATA +: 2]        = m_data_q;
          rd_val[gxe_pkg::MISC_DRAW +: 2]        = m_draw_q;
          if (SC) begin
            rd_val[gxe_pkg::MISC_SC_PENDING]       = flip_pend_q;
            rd_val[gxe_pkg::MISC_SC_DBWIN +: 2]    = dbwin_q;
            rd_val[gxe_pkg::MISC_SC_BREAD +: 2]    = m_bread_q;
            rd_val[gxe_pkg::MISC_SC_BWRITE0 +: 2]  = m_bw0_q;
            rd_val[gxe_pkg::MISC_SC_BWRITE1 +: 2]  = m_bw1_q;
          end else begin
            rd_val[gxe_pkg::MISC_BWRITE0 +: 2]     = m_bw0_q;
            rd_val[gxe_pkg::MISC_BWRITE1 +: 2]     = m_bw1_q;
            rd_val[gxe_pkg::MISC_BREAD +: 2]       = m_bread_q;
            rd_val[gxe_pkg::MISC_BDISP +: 2]       = m_bdisp_q;
          end
          rd_val[gxe_pkg::MISC_INDEX +: 2]       = index_q;
        end
        gxe_pkg::FBC_CLIPCHECK:  rd_val = {8'h00, clipcheck_q};
        gxe_pkg::FBC_STATUS:     rd_val = status_now;
        gxe_pkg::FBC_RASTEROFFX: rd_val = rastoffx_q;
        gxe_pkg::FBC_RASTEROFFY: rd_val = rastoffy_q;
        gxe_pkg::FBC_AUTOINCX:   rd_val = autoincx_q;
        gxe_pkg::FBC_AUTOINCY:   rd_val = autoincy_q;
        gxe_pkg::FBC_CLIPMINX:   rd_val = clipminx_q;
        gxe_pkg::FBC_CLIPMINY:   rd_val = clipminy_q;
        gxe_pkg::FBC_CLIPMAXX:   rd_val = clipmaxx_q;
        gxe_pkg::FBC_CLIPMAXY:   rd_val = clipmaxy_q;
        gxe_pkg::FBC_FCOLOR:     rd_val = fcolor_q;
        gxe_pkg::FBC_BCOLOR:     rd_val = bcolor_q;
        gxe_pkg::FBC_RASTEROP:   rd_val = rasterop_q;
        gxe_pkg::FBC_PLANEMASK:  rd_val = planemask_q;
        gxe_pkg::FBC_PIXELMASK:  rd_val = pixelmask_q;
        gxe_pkg::FBC_PATTALIGN:  rd_val = pattalign_q;
        default: begin
          if (off[11:6] == 6'b0000_10 && !off[3])             // X0..X3, Y0..Y3
            rd_val = off[2] ? y_q[off[5:4]] : x_q[off[5:4]];
          else if (off[11:5] == 7'b0001_001)                 // PATTERN0..7
            rd_val = pattern_q[32*off[4:2] +: 32];
        end
      endcase
    end
  end

  // The command an issue would push
  gxe_pkg::cmd_t issue_cmd;
  always_comb begin
    issue_cmd.kind     = gxe_pkg::CMD_DRAW;
    issue_cmd.new_attr = dirty_q;
    issue_cmd.x        = {sat16(x_q[3]), sat16(x_q[2]), sat16(x_q[1]), sat16(x_q[0])};
    issue_cmd.y        = {sat16(y_q[3]), sat16(y_q[2]), sat16(y_q[1]), sat16(y_q[0])};
    issue_cmd.data     = wbs_dat_i;
  end

  always_ff @(posedge clk_i) begin
    logic [31:0] v, nv;
    logic [1:0] i;
    ack_q    <= 1'b0;
    rty_q    <= 1'b0;
    if (!req) wait_q <= '0;
    cq_push  <= 1'b0;
    aq_push  <= 1'b0;
    if (settle_q != '0) settle_q <= settle_q - 2'd1;
    if (vblank_i) m_vblank_q <= 1'b1;
    // SC: a pending flip happens at the vertical blank (a request written in
    // the same clock waits for the next one)
    flip_q <= SC && vblank_i && flip_pend_q;
    if (vblank_i) flip_pend_q <= 1'b0;
    // A push took the snapshot with it.  Later changes mark it dirty again.
    if (cq_push && dirty_q) dirty_q <= 1'b0;
    if (res_now != res_q) begin
      res_q   <= res_now;
      dirty_q <= 1'b1;
    end

    if (fontr_wait_q && fontr_valid_i) begin
      fontr_wait_q <= 1'b0;
      fontr_have_q <= 1'b1;
      fontr_dat_q  <= fontr_data_i;
    end

    // ---- FONT accesses take effect in their ACK cycle ------------------------
    fw_commit_q <= 1'b0;
    fr_commit_q <= 1'b0;
    if (fw_commit_q && present) begin
      if (font_pick) begin
        if (font_in_clip) acc_pick_q <= 1'b1;
      end else if (!mode_unimpl) begin
        cq_push <= 1'b1;
        aq_push <= dirty_q;
        cq_in.kind     <= gxe_pkg::CMD_FONTW;
        cq_in.new_attr <= dirty_q;
        cq_in.x        <= {32'h0, sat16(x_q[1]), sat16(x_q[0])};
        cq_in.y        <= {48'h0, sat16(y_q[0])};
        cq_in.data     <= wbs_dat_i;
      end
    end
    if ((fw_commit_q || fr_commit_q) && present) begin
      if (fr_commit_q) fontr_have_q <= 1'b0;
      x_q[0] <= x_q[0] + autoincx_q;
      x_q[1] <= x_q[1] + autoincx_q;
      y_q[0] <= y_q[0] + autoincy_q;
      settle_q <= 2'(SETTLE);
    end

    if (!req) tec_rpend_q <= 1'b0;
    if (req && tec_hold) begin
      // ------------------------------------------------- the TEC computes
      if (give_up) begin
        rty_q  <= 1'b1;
        wait_q <= '0;
      end else begin
        wait_q <= wait_q + 1'b1;
      end
    end else if (req && wbs_we_i) begin
      // ---------------------------------------------------------------- write
      v = wbs_dat_i;
      if (!full_word) begin
        ack_q <= 1'b1;                 // ignored
      end else if (tec) begin
        ack_q <= 1'b1;                 // with HAS_TEC_XFORM, handed over (tec_go)
        if (!HAS_TEC_XFORM) begin
          if (off == gxe_pkg::TEC_MV_MATRIX)       tec_mv_q <= v;
          else if (off == gxe_pkg::TEC_CLIPCHECK)  tec_clip_q <= v;
          else if (off == gxe_pkg::TEC_VDC_MATRIX) tec_vdc_q <= v;
          else if (off[11:4] == 8'h01)             tec_cmd_q[off[3:2]] <= v;
        end
      end else if (off == gxe_pkg::FBC_FONT) begin
        if (!(font_pick || mode_unimpl) && !can_push) begin
          // wait for room
          if (give_up) begin
            rty_q  <= 1'b1;
            wait_q <= '0;
          end else begin
            wait_q <= wait_q + 1'b1;
          end
        end else begin
          ack_q <= 1'b1;
          fw_commit_q <= 1'b1;
          wait_q <= '0;
        end
      end else begin
        ack_q <= 1'b1;
        settle_q <= 2'(SETTLE);
        if (ix_port) begin
          // indexed vertex entry: below (host_ix)
        end else begin
          case (off)
            gxe_pkg::FBC_MISC: begin
              m_blit_q  <= merge2(m_blit_q,  v[gxe_pkg::MISC_BLIT_SRC_CHK +: 2]);
              m_data_q  <= merge2(m_data_q,  v[gxe_pkg::MISC_DATA +: 2]);
              m_draw_q  <= merge2(m_draw_q,  v[gxe_pkg::MISC_DRAW +: 2]);
              if (SC) begin
                m_bw0_q   <= merge2(m_bw0_q,   v[gxe_pkg::MISC_SC_BWRITE0 +: 2]);
                m_bw1_q   <= merge2(m_bw1_q,   v[gxe_pkg::MISC_SC_BWRITE1 +: 2]);
                m_bread_q <= merge2(m_bread_q, v[gxe_pkg::MISC_SC_BREAD +: 2]);
                dbwin_q   <= v[gxe_pkg::MISC_SC_DBWIN +: 2];
                if (v[gxe_pkg::MISC_SC_FLIP]) flip_pend_q <= 1'b1;
              end else begin
                m_bw0_q   <= merge2(m_bw0_q,   v[gxe_pkg::MISC_BWRITE0 +: 2]);
                m_bw1_q   <= merge2(m_bw1_q,   v[gxe_pkg::MISC_BWRITE1 +: 2]);
                m_bread_q <= merge2(m_bread_q, v[gxe_pkg::MISC_BREAD +: 2]);
                m_bdisp_q <= merge2(m_bdisp_q, v[gxe_pkg::MISC_BDISP +: 2]);
              end
              if (v[gxe_pkg::MISC_VBLANK] && !vblank_i) m_vblank_q <= 1'b0;
              if (v[gxe_pkg::MISC_INDEX_MOD]) index_q <= v[gxe_pkg::MISC_INDEX +: 2];
              dirty_q <= 1'b1;
            end
            gxe_pkg::FBC_CLIPCHECK: clipcheck_q <= v[23:0];
            gxe_pkg::FBC_STATUS: begin
              // gx-spec 3.11: ACC_CLEAR clears the flags set in the value,
              // otherwise the value is loaded (context restore).
              if (v[gxe_pkg::ST_EXCEPTION]) begin
                if (v[gxe_pkg::ST_ACC_OVERFLOW]) acc_ovf_q <= 1'b0;
                if (v[gxe_pkg::ST_ACC_PICK])     acc_pick_q <= 1'b0;
              end else begin
                acc_ovf_q  <= v[gxe_pkg::ST_ACC_OVERFLOW];
                acc_pick_q <= v[gxe_pkg::ST_ACC_PICK];
              end
            end
            gxe_pkg::FBC_RASTEROFFX: rastoffx_q <= v;
            gxe_pkg::FBC_RASTEROFFY: rastoffy_q <= v;
            gxe_pkg::FBC_AUTOINCX:   autoincx_q <= v;
            gxe_pkg::FBC_AUTOINCY:   autoincy_q <= v;
            gxe_pkg::FBC_CLIPMINX:   begin clipminx_q <= v; dirty_q <= 1'b1; end
            gxe_pkg::FBC_CLIPMINY:   begin clipminy_q <= v; dirty_q <= 1'b1; end
            gxe_pkg::FBC_CLIPMAXX:   begin clipmaxx_q <= v; dirty_q <= 1'b1; end
            gxe_pkg::FBC_CLIPMAXY:   begin clipmaxy_q <= v; dirty_q <= 1'b1; end
            gxe_pkg::FBC_FCOLOR:     begin fcolor_q <= v; dirty_q <= 1'b1; end
            gxe_pkg::FBC_BCOLOR:     begin bcolor_q <= v; dirty_q <= 1'b1; end
            gxe_pkg::FBC_RASTEROP: begin
              rasterop_q[31:30] <= merge2(rasterop_q[31:30], v[31:30]);
              rasterop_q[29:28] <= merge2(rasterop_q[29:28], v[29:28]);
              rasterop_q[27:26] <= merge2(rasterop_q[27:26], v[27:26]);
              rasterop_q[25:24] <= merge2(rasterop_q[25:24], v[25:24]);
              rasterop_q[23:22] <= merge2(rasterop_q[23:22], v[23:22]);
              rasterop_q[21:18] <= 4'h0;
              rasterop_q[17:0]  <= v[17:0];
              dirty_q <= 1'b1;
            end
            gxe_pkg::FBC_PLANEMASK:  begin planemask_q <= v; dirty_q <= 1'b1; end
            gxe_pkg::FBC_PIXELMASK:  begin pixelmask_q <= v; dirty_q <= 1'b1; end
            gxe_pkg::FBC_PATTALIGN:  begin pattalign_q <= v; dirty_q <= 1'b1; end
            default: begin
              if (off[11:6] == 6'b0000_10 && !off[3]) begin
                if (off[2]) y_q[off[5:4]] <= v;
                else        x_q[off[5:4]] <= v;
              end else if (off[11:5] == 7'b0001_001) begin
                pattern_q[32*off[4:2] +: 32] <= v;
                dirty_q <= 1'b1;
              end
            end
          endcase
        end
      end
    end else if (req) begin
      // ----------------------------------------------------------------- read
      if (!tec && (off == gxe_pkg::FBC_STATUS || off == gxe_pkg::FBC_DRAWSTATUS ||
                   off == gxe_pkg::FBC_BLITSTATUS)) begin
        if (settled) begin
          ack_q <= 1'b1;
          if (off == gxe_pkg::FBC_STATUS) begin
            dat_q <= status_now;
          end else if (off == gxe_pkg::FBC_DRAWSTATUS) begin
            dat_q <= {draw_exc, status_now[30:0]};
            // In PICK mode the engine walks the object and reports a hit.
            if (!draw_exc && !draw_hid_q) begin
              cq_push <= 1'b1;
              aq_push <= dirty_q;
              cq_in <= issue_cmd;
            end
          end else begin
            dat_q <= {blit_exc, status_now[30:0]};
            if (!blit_exc && !blit_skip_q) begin
              cq_push <= 1'b1;
              aq_push <= dirty_q;
              cq_in <= issue_cmd;
              cq_in.kind <= gxe_pkg::CMD_BLIT;
            end
          end
        end
      end else if (!tec && off == gxe_pkg::FBC_FONT) begin
        if (!font_color8) begin
          ack_q <= 1'b1;
          dat_q <= '0;
        end else if (fontr_have_q) begin
          // the pixels are here: deliver (consumed in the ACK cycle)
          ack_q <= 1'b1;
          dat_q <= fontr_dat_q;
          fr_commit_q <= 1'b1;
          wait_q <= '0;
        end else begin
          if (!fontr_wait_q && can_push) begin
            fontr_wait_q <= 1'b1;
            cq_push <= 1'b1;
            aq_push <= dirty_q;
            cq_in.kind     <= gxe_pkg::CMD_FONTR;
            cq_in.new_attr <= dirty_q;
            cq_in.x        <= {32'h0, sat16(x_q[1]), sat16(x_q[0])};
            cq_in.y        <= {48'h0, sat16(y_q[0])};
            cq_in.data     <= '0;
          end
          if (give_up) begin
            rty_q  <= 1'b1;
            wait_q <= '0;
          end else begin
            wait_q <= wait_q + 1'b1;
          end
        end
      end else if (HAS_TEC_XFORM && tec && !tec_thc) begin
        // the TEC converts the value (or answers the next clock)
        if (tec_rpend_q && tec_rvalid) begin
          ack_q <= 1'b1;
          dat_q <= tec_rdat;
          tec_rpend_q <= 1'b0;
        end else if (tec_go) begin
          tec_rpend_q <= 1'b1;
        end
      end else begin
        ack_q <= 1'b1;
        dat_q <= rd_val;
      end
    end

    // ---- indexed vertex entry (gx-spec 3.2), from the host or an autoload ----
    if (host_ix || al_valid) begin
      i = index_q;
      if (al_valid) settle_q <= 2'(SETTLE);
      // clip codes: a Z write sets its vertices' (the host's: inside), an
      // autoloaded X or Y its axis' (TEC manual 3.3)
      if (ixw_coord == 2'd2 || al_valid)
        for (int n = 0; n < 4; n++)
          if (n < int'(ix_loads))
            clipcheck_q[8*int'(ixw_coord) + 2*((int'(i) + n) % 4) +: 2] <= al_valid ? al_code : 2'b00;
      if (ixw_coord == 2'd0) begin
        nv = ixw_v + (ixw_rel ? x_q[i - 2'd1] : rastoffx_q);
        for (int n = 0; n < 4; n++)
          if (n < int'(ix_loads)) x_q[(int'(i) + n) % 4] <= nv;
        index_q <= i + 2'd1;
      end else if (ixw_coord == 2'd1) begin
        nv = ixw_v + (ixw_rel ? y_q[i - 2'd1] : rastoffy_q);
        for (int n = 0; n < 4; n++)
          if (n < int'(ix_loads)) y_q[(int'(i) + n) % 4] <= nv;
        if (ixw_obj == 4'd4) index_q <= i + 2'd1;
      end
    end

    if (eng_pick_i) acc_pick_q <= 1'b1;

    if (rst_i) begin
      ack_q <= 1'b0;
      rty_q <= 1'b0;
      wait_q <= '0;
      fontr_have_q <= 1'b0;
      fontr_dat_q <= '0;
      fw_commit_q <= 1'b0;
      fr_commit_q <= 1'b0;
      dat_q <= '0;
      settle_q <= '0;
      cq_push <= 1'b0;
      aq_push <= 1'b0;
      fontr_wait_q <= 1'b0;
      tec_rpend_q <= 1'b0;
      // The manuals give no reset values.  Start where the "unchanged"
      // encoding of the 2-bit fields means something (as QEMU's cg6 does).
      m_blit_q <= gxe_pkg::BLIT_EXCLUDE; m_data_q <= gxe_pkg::DATA_COLOR8;
      m_draw_q <= gxe_pkg::DRAW_RENDER; m_bw0_q <= gxe_pkg::BWRITE_EN;
      m_bw1_q <= '0; m_bread_q <= '0; m_bdisp_q <= '0; m_vblank_q <= 1'b0;
      index_q <= '0;
      clipcheck_q <= '0;
      acc_ovf_q <= 1'b0;
      acc_pick_q <= 1'b0;
      for (int n = 0; n < 4; n++) begin
        x_q[n] <= '0;
        y_q[n] <= '0;
        tec_cmd_q[n] <= '0;
      end
      rastoffx_q <= '0; rastoffy_q <= '0; autoincx_q <= '0; autoincy_q <= '0;
      clipminx_q <= '0; clipminy_q <= '0; clipmaxx_q <= '0; clipmaxy_q <= '0;
      fcolor_q <= '0; bcolor_q <= '0; planemask_q <= '0;
      rasterop_q <= {gxe_pkg::SEL_ONES, gxe_pkg::SEL_ONES, gxe_pkg::SEL_ONES,
                     gxe_pkg::POLYG_OVERLAP, 24'h0};
      pixelmask_q <= '0;
      pattalign_q <= '0;
      pattern_q <= '0;
      tec_mv_q <= '0; tec_clip_q <= '0; tec_vdc_q <= '0;
      dirty_q <= 1'b1;
      res_q <= res_now;
      flip_pend_q <= 1'b0;
      flip_q <= 1'b0;
      dbwin_q <= '0;
    end
  end

  assign wbs_dat_o = dat_q;
  assign wbs_ack_o = ack_q;
  assign wbs_err_o = 1'b0;
  assign wbs_rty_o = rty_q;

endmodule
