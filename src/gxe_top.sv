// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// SunGXEngine top level (doc/interface.md).
//
//   wbs_fbc_*  32-bit Wishbone B4 classic slave: FBC (+0x0000) and TEC
//              (+0x1000), card offset 0x700000; word addressed, 8 KiB.
//   wbs_sys_*  32-bit Wishbone B4 classic slave: DAC, FHC, THC, card offsets
//              0x200000-0x3FFFFF; word addressed, 2 MiB.  With
//              HAS_SYS_REGS = 0 the integrator owns those blocks, and supplies
//              FHC.CONFIG on ext_config_i and the vertical blank on
//              ext_vblank_i; the slave then answers 0 to everything.
//   wbm_*      the VRAM: Wishbone B4 classic master, MEM_DW bits, with
//              incrementing bursts (LITEDRAM = 0).  VRAM offset 0 is fb_base_i.
//   ldr_*      the VRAM: LiteDRAM native user port, MEM_DW bits
//              (LITEDRAM = 1).  The other port's outputs are held at 0.
//
// FBC_REV >= 5 makes a single-chip GX (LSC 5-8, TGX 11; gx-spec 12.1).
// Without the system blocks its flip (MISC 25) arrives on flip_o, for the
// integrator's FHC to toggle CONFIG bit 9.

module gxe_top #(
    parameter int         MEM_DW       = 64,       // 64 or 128
    parameter bit         LITEDRAM     = 1'b0,     // VRAM port: Wishbone (0) or LiteDRAM (1)
    parameter int         VRAM_LOG2    = 20,       // 20-23: 1, 2, 4, 8 MiB
    parameter int         CHUNK        = 32,
    parameter int         CQ_DEPTH     = 16,
    parameter int         AQ_DEPTH     = 16,
    parameter bit         HAS_SYS_REGS = 1'b1,
    parameter bit         HAS_TEC      = 1'b1,
    parameter bit         HAS_POLY     = 1'b1,
    parameter bit         DBUF         = 1'b0,     // two buffers, each half the VRAM
    parameter bit         HAS_TEC_XFORM = 1'b0,    // the TEC transform pipeline (M11)
    parameter int         RTY_CLKS     = 0,        // 0: wait; else RTY after that many clocks
    parameter logic [7:0] FBID         = 8'h60,
    parameter logic [3:0] FBC_REV      = 4'd1,
    parameter logic [3:0] THC_REV      = 4'd1,
    parameter bit         BT467        = 1'b0,
    parameter int         UNIT_CLKS    = 17
) (
    input  logic                          clk_i,
    input  logic                          rst_i,

    input  logic                          wbs_fbc_cyc_i,
    input  logic                          wbs_fbc_stb_i,
    input  logic                          wbs_fbc_we_i,
    input  logic [3:0]                    wbs_fbc_sel_i,
    input  logic [10:0]                   wbs_fbc_adr_i,
    input  logic [31:0]                   wbs_fbc_dat_i,
    output logic [31:0]                   wbs_fbc_dat_o,
    output logic                          wbs_fbc_ack_o,
    output logic                          wbs_fbc_err_o,
    output logic                          wbs_fbc_rty_o,

    input  logic                          wbs_sys_cyc_i,
    input  logic                          wbs_sys_stb_i,
    input  logic                          wbs_sys_we_i,
    input  logic [3:0]                    wbs_sys_sel_i,
    input  logic [18:0]                   wbs_sys_adr_i,
    input  logic [31:0]                   wbs_sys_dat_i,
    output logic [31:0]                   wbs_sys_dat_o,
    output logic                          wbs_sys_ack_o,
    output logic                          wbs_sys_err_o,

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
    input  logic                          wbm_err_i,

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
    input  logic [MEM_DW-1:0]             ldr_rdata_data_i,

    input  logic [31:0]                   fb_base_i,
    input  logic [31:0]                   ext_config_i,
    input  logic                          ext_vblank_i,
    input  logic [10:0]                   ext_line_i,  // single-chip: the current line
    input  logic [31:0]                   ext_vds_i,   // single-chip: THC Q_VDS

    output logic                          irq_o,
    output logic                          busy_o,
    output logic                          bdisp_o,     // display buffer 1 (DBUF)
    output logic                          flip_o,      // single-chip: toggle CONFIG bit 9
    output logic                          vblank_o,
    output logic                          vsync_o,

    output logic                          vid_we_o,
    output logic [1:0]                    vid_sel_o,
    output logic [7:0]                    vid_idx_o,
    output logic [31:0]                   vid_data_o,
    output logic [31:0]                   dac_ctrl_o,
    output logic [31:0]                   cursor_xy_o,
    output logic [31:0]                   hcmisc_o,
    output logic [191:0]                  timing_o,
    output logic [319:0]                  qtiming_o    // single-chip: STRAP, Q_VDE .. Q_HSS
);

  localparam int LG    = $clog2(MEM_DW / 8);
  localparam int WW    = VRAM_LOG2 - LG;
  localparam int LEN_W = $clog2(CHUNK + 2);

  localparam bit SC = FBC_REV >= 4'd5;

  logic [31:0] config_w;
  logic        vblank_w;
  logic        flip_w;
  logic [10:0] line_w;
  logic [31:0] vds_w;

  // ---- system blocks --------------------------------------------------------------
  if (HAS_SYS_REGS) begin : g_sys
    gxe_sys #(
        .FBID(FBID), .FBC_REV(FBC_REV), .THC_REV(THC_REV), .BT467(BT467),
        .UNIT_CLKS(UNIT_CLKS)
    ) u_sys (
        .clk_i(clk_i), .rst_i(rst_i),
        .wbs_cyc_i(wbs_sys_cyc_i), .wbs_stb_i(wbs_sys_stb_i), .wbs_we_i(wbs_sys_we_i),
        .wbs_sel_i(wbs_sys_sel_i), .wbs_adr_i(wbs_sys_adr_i), .wbs_dat_i(wbs_sys_dat_i),
        .wbs_dat_o(wbs_sys_dat_o), .wbs_ack_o(wbs_sys_ack_o), .wbs_err_o(wbs_sys_err_o),
        .config_o(config_w), .flip_i(flip_w), .vblank_o(vblank_w), .vsync_o(vsync_o), .irq_o(irq_o),
        .line_o(line_w), .vds_o(vds_w),
        .vid_we_o(vid_we_o), .vid_sel_o(vid_sel_o), .vid_idx_o(vid_idx_o),
        .vid_data_o(vid_data_o), .dac_ctrl_o(dac_ctrl_o), .cursor_xy_o(cursor_xy_o),
        .hcmisc_o(hcmisc_o), .timing_o(timing_o), .qtiming_o(qtiming_o));
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_ext = ^{ext_config_i, ext_vblank_i, ext_line_i, ext_vds_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_nosys
    logic ack_q;
    always_ff @(posedge clk_i) ack_q <= !rst_i && wbs_sys_cyc_i && wbs_sys_stb_i && !ack_q;
    assign wbs_sys_ack_o = ack_q;
    assign wbs_sys_dat_o = '0;
    assign wbs_sys_err_o = 1'b0;
    assign config_w    = ext_config_i;
    assign vblank_w    = ext_vblank_i;
    assign line_w      = ext_line_i;
    assign vds_w       = ext_vds_i;
    assign vsync_o     = 1'b0;
    assign irq_o       = 1'b0;
    assign vid_we_o    = 1'b0;
    assign vid_sel_o   = '0;
    assign vid_idx_o   = '0;
    assign vid_data_o  = '0;
    assign dac_ctrl_o  = '0;
    assign cursor_xy_o = '0;
    assign hcmisc_o    = '0;
    assign timing_o    = '0;
    assign qtiming_o   = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    wire unused_sys = ^{wbs_sys_we_i, wbs_sys_sel_i, wbs_sys_adr_i, wbs_sys_dat_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end
  assign vblank_o = vblank_w;

  // ---- FBC front end and engine -------------------------------------------------------
  logic           cmd_valid, cmd_pop, attr_pop, eng_busy, eng_pick, fontr_valid;
  gxe_pkg::cmd_t  cmd;
  gxe_pkg::attr_t attr;
  logic [31:0]    fontr_data;

  gxe_fbc #(
      .CQ_DEPTH(CQ_DEPTH), .AQ_DEPTH(AQ_DEPTH), .HAS_TEC(HAS_TEC), .HAS_TEC_XFORM(HAS_TEC_XFORM),
      .HAS_POLY(HAS_POLY),
      .DBUF(DBUF), .SC(SC), .RTY_CLKS(RTY_CLKS)
  ) u_fbc (
      .clk_i(clk_i), .rst_i(rst_i),
      .wbs_cyc_i(wbs_fbc_cyc_i), .wbs_stb_i(wbs_fbc_stb_i), .wbs_we_i(wbs_fbc_we_i),
      .wbs_sel_i(wbs_fbc_sel_i), .wbs_adr_i(wbs_fbc_adr_i), .wbs_dat_i(wbs_fbc_dat_i),
      .wbs_dat_o(wbs_fbc_dat_o), .wbs_ack_o(wbs_fbc_ack_o), .wbs_err_o(wbs_fbc_err_o),
      .wbs_rty_o(wbs_fbc_rty_o),
      .config_i(config_w), .vblank_i(vblank_w), .line_i(line_w), .vds_i(vds_w),
      .cmd_valid_o(cmd_valid), .cmd_o(cmd), .cmd_pop_i(cmd_pop),
      .attr_o(attr), .attr_pop_i(attr_pop),
      .eng_busy_i(eng_busy), .eng_pick_i(eng_pick),
      .fontr_valid_i(fontr_valid), .fontr_data_i(fontr_data),
      .busy_o(busy_o), .bdisp_o(bdisp_o), .flip_o(flip_w));
  assign flip_o = flip_w;

  logic              m_cmd_valid, m_cmd_ready, m_cmd_we, m_rd_valid, m_rd_done, m_wr_done;
  logic [WW-1:0]     m_cmd_word;
  logic [LEN_W-1:0]  m_cmd_len, m_wr_idx;
  logic [MEM_DW-1:0] m_rd_data, m_wr_data;
  logic [MEM_DW/8-1:0] m_wr_sel;

  gxe_engine #(
      .MEM_DW(MEM_DW), .VRAM_LOG2(VRAM_LOG2), .CHUNK(CHUNK), .LEN_W(LEN_W), .HAS_POLY(HAS_POLY),
      .DBUF(DBUF)
  ) u_engine (
      .clk_i(clk_i), .rst_i(rst_i),
      .cmd_valid_i(cmd_valid), .cmd_i(cmd), .cmd_pop_o(cmd_pop),
      .attr_i(attr), .attr_pop_o(attr_pop),
      .busy_o(eng_busy), .pick_o(eng_pick), .fontr_valid_o(fontr_valid), .fontr_data_o(fontr_data),
      .mem_cmd_valid_o(m_cmd_valid), .mem_cmd_ready_i(m_cmd_ready), .mem_cmd_we_o(m_cmd_we),
      .mem_cmd_word_o(m_cmd_word), .mem_cmd_len_o(m_cmd_len),
      .mem_rd_valid_i(m_rd_valid), .mem_rd_data_i(m_rd_data), .mem_rd_done_i(m_rd_done),
      .mem_wr_done_i(m_wr_done), .mem_wr_idx_i(m_wr_idx),
      .mem_wr_data_o(m_wr_data), .mem_wr_sel_o(m_wr_sel));

  if (!LITEDRAM) begin : g_wbm
    gxe_wbm #(.MEM_DW(MEM_DW), .VRAM_LOG2(VRAM_LOG2), .LEN_W(LEN_W)) u_wbm (
        .clk_i(clk_i), .rst_i(rst_i), .fb_base_i(fb_base_i),
        .cmd_valid_i(m_cmd_valid), .cmd_ready_o(m_cmd_ready), .cmd_we_i(m_cmd_we),
        .cmd_word_i(m_cmd_word), .cmd_len_i(m_cmd_len),
        .rd_done_o(m_rd_done), .wr_done_o(m_wr_done),
        .rd_valid_o(m_rd_valid), .rd_data_o(m_rd_data),
        .wr_idx_o(m_wr_idx), .wr_data_i(m_wr_data), .wr_sel_i(m_wr_sel),
        .wbm_cyc_o(wbm_cyc_o), .wbm_stb_o(wbm_stb_o), .wbm_we_o(wbm_we_o),
        .wbm_sel_o(wbm_sel_o), .wbm_adr_o(wbm_adr_o), .wbm_dat_o(wbm_dat_o),
        .wbm_cti_o(wbm_cti_o), .wbm_bte_o(wbm_bte_o), .wbm_dat_i(wbm_dat_i),
        .wbm_ack_i(wbm_ack_i), .wbm_err_i(wbm_err_i));
    assign ldr_cmd_valid_o   = 1'b0;
    assign ldr_cmd_we_o      = 1'b0;
    assign ldr_cmd_last_o    = 1'b0;
    assign ldr_cmd_addr_o    = '0;
    assign ldr_wdata_valid_o = 1'b0;
    assign ldr_wdata_data_o  = '0;
    assign ldr_wdata_we_o    = '0;
    assign ldr_rdata_ready_o = 1'b0;
    /* verilator lint_off UNUSEDSIGNAL */
    wire ldr_unused = &{1'b0, ldr_cmd_ready_i, ldr_wdata_ready_i,
                        ldr_rdata_valid_i, ldr_rdata_data_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end else begin : g_litedram
    gxe_litedram #(.MEM_DW(MEM_DW), .VRAM_LOG2(VRAM_LOG2), .LEN_W(LEN_W)) u_ldr (
        .clk_i(clk_i), .rst_i(rst_i), .fb_base_i(fb_base_i),
        .cmd_valid_i(m_cmd_valid), .cmd_ready_o(m_cmd_ready), .cmd_we_i(m_cmd_we),
        .cmd_word_i(m_cmd_word), .cmd_len_i(m_cmd_len),
        .rd_done_o(m_rd_done), .wr_done_o(m_wr_done),
        .rd_valid_o(m_rd_valid), .rd_data_o(m_rd_data),
        .wr_idx_o(m_wr_idx), .wr_data_i(m_wr_data), .wr_sel_i(m_wr_sel),
        .ldr_cmd_valid_o(ldr_cmd_valid_o), .ldr_cmd_ready_i(ldr_cmd_ready_i),
        .ldr_cmd_we_o(ldr_cmd_we_o), .ldr_cmd_last_o(ldr_cmd_last_o),
        .ldr_cmd_addr_o(ldr_cmd_addr_o),
        .ldr_wdata_valid_o(ldr_wdata_valid_o), .ldr_wdata_ready_i(ldr_wdata_ready_i),
        .ldr_wdata_data_o(ldr_wdata_data_o), .ldr_wdata_we_o(ldr_wdata_we_o),
        .ldr_rdata_valid_i(ldr_rdata_valid_i), .ldr_rdata_ready_o(ldr_rdata_ready_o),
        .ldr_rdata_data_i(ldr_rdata_data_i));
    assign wbm_cyc_o = 1'b0;
    assign wbm_stb_o = 1'b0;
    assign wbm_we_o  = 1'b0;
    assign wbm_sel_o = '0;
    assign wbm_adr_o = '0;
    assign wbm_dat_o = '0;
    assign wbm_cti_o = '0;
    assign wbm_bte_o = '0;
    /* verilator lint_off UNUSEDSIGNAL */
    wire wbm_unused = &{1'b0, wbm_dat_i, wbm_ack_i, wbm_err_i};
    /* verilator lint_on UNUSEDSIGNAL */
  end

endmodule
