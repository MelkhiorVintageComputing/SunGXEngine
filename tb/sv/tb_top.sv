// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Simulation top level for the regression (after RD5480's tb_top).
//
// Wiring only, no behaviour.  Port names are what the C++ testbench uses.
//
// The VRAM ports (Wishbone, or LiteDRAM with LITEDRAM = 1) are brought out
// at 256 bits whatever MEM_DW the DUT is built with, so the C++ models see
// one port shape for every build.
//
// layout_vals exports the RTL package's constants, 32 bits each, in the order
// of kRtlLayout in tb/cpp/tests/test_layout.cpp, so that the layout_ tests can
// check them against the register database without trusting them.

module tb_top #(
    parameter int MEM_DW       = 64,
    parameter bit LITEDRAM     = 1'b0,
    parameter int VRAM_LOG2    = 20,
    parameter int CHUNK        = 32,
    parameter bit HAS_SYS_REGS = 1'b1,
    parameter bit HAS_POLY     = 1'b1,
    parameter bit DBUF         = 1'b0,
    parameter bit HAS_TEC_XFORM = 1'b0,
    parameter logic [3:0] FBC_REV = 4'd1,   // >= 5: a single-chip GX (LSC, TGX)
    parameter int RTY_CLKS     = 0,
    parameter int UNIT_CLKS    = 1
) (
    input  logic         clk,
    input  logic         rst,

    input  logic         dut_fbc_cyc_i,
    input  logic         dut_fbc_stb_i,
    input  logic         dut_fbc_we_i,
    input  logic [3:0]   dut_fbc_sel_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0]  dut_fbc_adr_i,    // only [10:0] reach the DUT
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0]  dut_fbc_dat_i,
    output logic [31:0]  dut_fbc_dat_o,
    output logic         dut_fbc_ack_o,
    output logic         dut_fbc_err_o,
    output logic         dut_fbc_rty_o,

    input  logic         dut_sys_cyc_i,
    input  logic         dut_sys_stb_i,
    input  logic         dut_sys_we_i,
    input  logic [3:0]   dut_sys_sel_i,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [31:0]  dut_sys_adr_i,    // only [18:0] reach the DUT
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [31:0]  dut_sys_dat_i,
    output logic [31:0]  dut_sys_dat_o,
    output logic         dut_sys_ack_o,
    output logic         dut_sys_err_o,

    output logic         dut_wbm_cyc_o,
    output logic         dut_wbm_stb_o,
    output logic         dut_wbm_we_o,
    output logic [31:0]  dut_wbm_sel_o,
    output logic [31:0]  dut_wbm_adr_o,
    output logic [255:0] dut_wbm_dat_o,
    output logic [2:0]   dut_wbm_cti_o,
    output logic [1:0]   dut_wbm_bte_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [255:0] dut_wbm_dat_i,    // only [MEM_DW-1:0] reach the DUT
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic         dut_wbm_ack_i,
    input  logic         dut_wbm_err_i,

    output logic         dut_ldr_cmd_valid_o,
    input  logic         dut_ldr_cmd_ready_i,
    output logic         dut_ldr_cmd_we_o,
    output logic         dut_ldr_cmd_last_o,
    output logic [31:0]  dut_ldr_cmd_addr_o,
    output logic         dut_ldr_wdata_valid_o,
    input  logic         dut_ldr_wdata_ready_i,
    output logic [255:0] dut_ldr_wdata_data_o,
    output logic [31:0]  dut_ldr_wdata_we_o,
    input  logic         dut_ldr_rdata_valid_i,
    output logic         dut_ldr_rdata_ready_o,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [255:0] dut_ldr_rdata_data_i,   // only [MEM_DW-1:0] reach the DUT
    /* verilator lint_on UNUSEDSIGNAL */

    input  logic [31:0]  dut_fb_base_i,
    input  logic [31:0]  dut_ext_config_i,
    input  logic         dut_ext_vblank_i,
    input  logic [10:0]  dut_ext_line_i,
    input  logic [31:0]  dut_ext_vds_i,
    output logic         dut_irq_o,
    output logic         dut_busy_o,
    output logic         dut_bdisp_o,
    output logic         dut_flip_o,
    output logic         dut_vblank_o,
    output logic         dut_vsync_o,
    output logic         dut_vid_we_o,
    output logic [1:0]   dut_vid_sel_o,
    output logic [7:0]   dut_vid_idx_o,
    output logic [31:0]  dut_vid_data_o,
    output logic [31:0]  dut_dac_ctrl_o,
    output logic [31:0]  dut_cursor_xy_o,
    output logic [31:0]  dut_hcmisc_o,
    output logic [191:0] dut_timing_o,
    output logic [319:0] dut_qtiming_o,

    output logic [174*32-1:0] layout_vals
);

  localparam int LG = $clog2(MEM_DW / 8);

  logic [MEM_DW/8-1:0] wbm_sel;
  logic [31-LG:0]      wbm_adr;
  logic [MEM_DW-1:0]   wbm_dat;
  logic [31-LG:0]      ldr_addr;
  logic [MEM_DW-1:0]   ldr_wdata;
  logic [MEM_DW/8-1:0] ldr_we;

  gxe_top #(
      .MEM_DW(MEM_DW), .LITEDRAM(LITEDRAM), .VRAM_LOG2(VRAM_LOG2), .CHUNK(CHUNK),
      .HAS_SYS_REGS(HAS_SYS_REGS), .HAS_POLY(HAS_POLY), .DBUF(DBUF), .HAS_TEC_XFORM(HAS_TEC_XFORM),
      .RTY_CLKS(RTY_CLKS), .FBC_REV(FBC_REV),
      .UNIT_CLKS(UNIT_CLKS)
  ) dut (
      .clk_i(clk), .rst_i(rst),
      .wbs_fbc_cyc_i(dut_fbc_cyc_i), .wbs_fbc_stb_i(dut_fbc_stb_i), .wbs_fbc_we_i(dut_fbc_we_i),
      .wbs_fbc_sel_i(dut_fbc_sel_i), .wbs_fbc_adr_i(dut_fbc_adr_i[10:0]),
      .wbs_fbc_dat_i(dut_fbc_dat_i), .wbs_fbc_dat_o(dut_fbc_dat_o),
      .wbs_fbc_ack_o(dut_fbc_ack_o), .wbs_fbc_err_o(dut_fbc_err_o), .wbs_fbc_rty_o(dut_fbc_rty_o),
      .wbs_sys_cyc_i(dut_sys_cyc_i), .wbs_sys_stb_i(dut_sys_stb_i), .wbs_sys_we_i(dut_sys_we_i),
      .wbs_sys_sel_i(dut_sys_sel_i), .wbs_sys_adr_i(dut_sys_adr_i[18:0]),
      .wbs_sys_dat_i(dut_sys_dat_i), .wbs_sys_dat_o(dut_sys_dat_o),
      .wbs_sys_ack_o(dut_sys_ack_o), .wbs_sys_err_o(dut_sys_err_o),
      .wbm_cyc_o(dut_wbm_cyc_o), .wbm_stb_o(dut_wbm_stb_o), .wbm_we_o(dut_wbm_we_o),
      .wbm_sel_o(wbm_sel), .wbm_adr_o(wbm_adr), .wbm_dat_o(wbm_dat),
      .wbm_cti_o(dut_wbm_cti_o), .wbm_bte_o(dut_wbm_bte_o),
      .wbm_dat_i(dut_wbm_dat_i[MEM_DW-1:0]), .wbm_ack_i(dut_wbm_ack_i), .wbm_err_i(dut_wbm_err_i),
      .ldr_cmd_valid_o(dut_ldr_cmd_valid_o), .ldr_cmd_ready_i(dut_ldr_cmd_ready_i),
      .ldr_cmd_we_o(dut_ldr_cmd_we_o), .ldr_cmd_last_o(dut_ldr_cmd_last_o),
      .ldr_cmd_addr_o(ldr_addr),
      .ldr_wdata_valid_o(dut_ldr_wdata_valid_o), .ldr_wdata_ready_i(dut_ldr_wdata_ready_i),
      .ldr_wdata_data_o(ldr_wdata), .ldr_wdata_we_o(ldr_we),
      .ldr_rdata_valid_i(dut_ldr_rdata_valid_i), .ldr_rdata_ready_o(dut_ldr_rdata_ready_o),
      .ldr_rdata_data_i(dut_ldr_rdata_data_i[MEM_DW-1:0]),
      .fb_base_i(dut_fb_base_i), .ext_config_i(dut_ext_config_i), .ext_vblank_i(dut_ext_vblank_i),
      .ext_line_i(dut_ext_line_i), .ext_vds_i(dut_ext_vds_i),
      .irq_o(dut_irq_o), .busy_o(dut_busy_o), .bdisp_o(dut_bdisp_o), .flip_o(dut_flip_o),
      .vblank_o(dut_vblank_o), .vsync_o(dut_vsync_o),
      .vid_we_o(dut_vid_we_o), .vid_sel_o(dut_vid_sel_o), .vid_idx_o(dut_vid_idx_o),
      .vid_data_o(dut_vid_data_o), .dac_ctrl_o(dut_dac_ctrl_o), .cursor_xy_o(dut_cursor_xy_o),
      .hcmisc_o(dut_hcmisc_o), .timing_o(dut_timing_o), .qtiming_o(dut_qtiming_o));

  assign dut_wbm_sel_o = 32'(wbm_sel);
  assign dut_wbm_adr_o = 32'(wbm_adr);
  assign dut_wbm_dat_o = 256'(wbm_dat);
  assign dut_ldr_cmd_addr_o   = 32'(ldr_addr);
  assign dut_ldr_wdata_data_o = 256'(ldr_wdata);
  assign dut_ldr_wdata_we_o   = 32'(ldr_we);

  assign layout_vals[31:0] = 32'(gxe_pkg::FBC_CONFIG);
  assign layout_vals[63:32] = 32'(gxe_pkg::FBC_MISC);
  assign layout_vals[95:64] = 32'(gxe_pkg::FBC_CLIPCHECK);
  assign layout_vals[127:96] = 32'(gxe_pkg::FBC_STATUS);
  assign layout_vals[159:128] = 32'(gxe_pkg::FBC_DRAWSTATUS);
  assign layout_vals[191:160] = 32'(gxe_pkg::FBC_BLITSTATUS);
  assign layout_vals[223:192] = 32'(gxe_pkg::FBC_FONT);
  assign layout_vals[255:224] = 32'(gxe_pkg::FBC_X0);
  assign layout_vals[287:256] = 32'(gxe_pkg::FBC_Y0);
  assign layout_vals[319:288] = 32'(gxe_pkg::FBC_Z0);
  assign layout_vals[351:320] = 32'(gxe_pkg::FBC_COLOR0);
  assign layout_vals[383:352] = 32'(gxe_pkg::FBC_RASTEROFFX);
  assign layout_vals[415:384] = 32'(gxe_pkg::FBC_RASTEROFFY);
  assign layout_vals[447:416] = 32'(gxe_pkg::FBC_AUTOINCX);
  assign layout_vals[479:448] = 32'(gxe_pkg::FBC_AUTOINCY);
  assign layout_vals[511:480] = 32'(gxe_pkg::FBC_CLIPMINX);
  assign layout_vals[543:512] = 32'(gxe_pkg::FBC_CLIPMINY);
  assign layout_vals[575:544] = 32'(gxe_pkg::FBC_CLIPMAXX);
  assign layout_vals[607:576] = 32'(gxe_pkg::FBC_CLIPMAXY);
  assign layout_vals[639:608] = 32'(gxe_pkg::FBC_FCOLOR);
  assign layout_vals[671:640] = 32'(gxe_pkg::FBC_BCOLOR);
  assign layout_vals[703:672] = 32'(gxe_pkg::FBC_RASTEROP);
  assign layout_vals[735:704] = 32'(gxe_pkg::FBC_PLANEMASK);
  assign layout_vals[767:736] = 32'(gxe_pkg::FBC_PIXELMASK);
  assign layout_vals[799:768] = 32'(gxe_pkg::FBC_PATTALIGN);
  assign layout_vals[831:800] = 32'(gxe_pkg::FBC_PATTERN0);
  assign layout_vals[863:832] = 32'(gxe_pkg::FBC_IPOINT);
  assign layout_vals[895:864] = 32'(gxe_pkg::FBC_ILINE);
  assign layout_vals[927:896] = 32'(gxe_pkg::FBC_ITRI);
  assign layout_vals[959:928] = 32'(gxe_pkg::FBC_IQUAD);
  assign layout_vals[991:960] = 32'(gxe_pkg::FBC_IRECT);
  assign layout_vals[1023:992] = 32'(gxe_pkg::FBC_IPOINT + gxe_pkg::FBC_IREL);
  assign layout_vals[1055:1024] = 32'(gxe_pkg::MISC_BLIT_SRC_CHK);
  assign layout_vals[1087:1056] = 32'(gxe_pkg::MISC_VBLANK);
  assign layout_vals[1119:1088] = 32'(gxe_pkg::MISC_DATA);
  assign layout_vals[1151:1120] = 32'(gxe_pkg::MISC_DRAW);
  assign layout_vals[1183:1152] = 32'(gxe_pkg::MISC_BWRITE0);
  assign layout_vals[1215:1184] = 32'(gxe_pkg::MISC_BWRITE1);
  assign layout_vals[1247:1216] = 32'(gxe_pkg::MISC_BREAD);
  assign layout_vals[1279:1248] = 32'(gxe_pkg::MISC_BDISP);
  assign layout_vals[1311:1280] = 32'(gxe_pkg::MISC_INDEX_MOD);
  assign layout_vals[1343:1312] = 32'(gxe_pkg::MISC_INDEX);
  assign layout_vals[1375:1344] = 32'(gxe_pkg::BLIT_EXCLUDE);
  assign layout_vals[1407:1376] = 32'(gxe_pkg::BLIT_INCLUDE);
  assign layout_vals[1439:1408] = 32'(gxe_pkg::DATA_COLOR8);
  assign layout_vals[1471:1440] = 32'(gxe_pkg::DATA_COLOR1);
  assign layout_vals[1503:1472] = 32'(gxe_pkg::DATA_HRMONO);
  assign layout_vals[1535:1504] = 32'(gxe_pkg::DRAW_RENDER);
  assign layout_vals[1567:1536] = 32'(gxe_pkg::DRAW_PICK);
  assign layout_vals[1599:1568] = 32'(gxe_pkg::BWRITE_EN);
  assign layout_vals[1631:1600] = 32'(gxe_pkg::BWRITE_DIS);
  assign layout_vals[1663:1632] = 32'(gxe_pkg::ST_EXCEPTION);
  assign layout_vals[1695:1664] = 32'(gxe_pkg::ST_TEC_EXCEPTION);
  assign layout_vals[1727:1696] = 32'(gxe_pkg::ST_FULL);
  assign layout_vals[1759:1728] = 32'(gxe_pkg::ST_BUSY);
  assign layout_vals[1791:1760] = 32'(gxe_pkg::ST_UNSUPP_ATTR);
  assign layout_vals[1823:1792] = 32'(gxe_pkg::ST_HRMONO);
  assign layout_vals[1855:1824] = 32'(gxe_pkg::ST_ACC_OVERFLOW);
  assign layout_vals[1887:1856] = 32'(gxe_pkg::ST_ACC_PICK);
  assign layout_vals[1919:1888] = 32'(gxe_pkg::ST_TEC_HIDDEN);
  assign layout_vals[1951:1920] = 32'(gxe_pkg::ST_TEC_INTERSECT);
  assign layout_vals[1983:1952] = 32'(gxe_pkg::ST_TEC_VISIBLE);
  assign layout_vals[2015:1984] = 32'(gxe_pkg::ST_BLIT_HW);
  assign layout_vals[2047:2016] = 32'(gxe_pkg::ST_BLIT_SW);
  assign layout_vals[2079:2048] = 32'(gxe_pkg::ST_BLIT_SRC_HID);
  assign layout_vals[2111:2080] = 32'(gxe_pkg::ST_BLIT_SRC_INT);
  assign layout_vals[2143:2112] = 32'(gxe_pkg::ST_BLIT_SRC_VIS);
  assign layout_vals[2175:2144] = 32'(gxe_pkg::ST_BLIT_DST_HID);
  assign layout_vals[2207:2176] = 32'(gxe_pkg::ST_BLIT_DST_INT);
  assign layout_vals[2239:2208] = 32'(gxe_pkg::ST_BLIT_DST_VIS);
  assign layout_vals[2271:2240] = 32'(gxe_pkg::ST_DRAW_HW);
  assign layout_vals[2303:2272] = 32'(gxe_pkg::ST_DRAW_SW);
  assign layout_vals[2335:2304] = 32'(gxe_pkg::ST_DRAW_HID);
  assign layout_vals[2367:2336] = 32'(gxe_pkg::ST_DRAW_INT);
  assign layout_vals[2399:2368] = 32'(gxe_pkg::ST_DRAW_VIS);
  assign layout_vals[2431:2400] = 32'(gxe_pkg::ST_EXCEPTION);
  assign layout_vals[2463:2432] = 32'(gxe_pkg::ST_EXCEPTION);
  assign layout_vals[2495:2464] = 32'(gxe_pkg::ROP_PLANE);
  assign layout_vals[2527:2496] = 32'(gxe_pkg::ROP_PIXEL);
  assign layout_vals[2559:2528] = 32'(gxe_pkg::ROP_PATT);
  assign layout_vals[2591:2560] = 32'(gxe_pkg::ROP_POLYG);
  assign layout_vals[2623:2592] = 32'(gxe_pkg::ROP_ATTR);
  assign layout_vals[2655:2624] = 32'(gxe_pkg::ROP_RAST);
  assign layout_vals[2687:2656] = 32'(gxe_pkg::ROP_PLOT);
  assign layout_vals[2719:2688] = 32'(gxe_pkg::ROP_ROP11);
  assign layout_vals[2751:2720] = 32'(gxe_pkg::ROP_ROP10);
  assign layout_vals[2783:2752] = 32'(gxe_pkg::ROP_ROP01);
  assign layout_vals[2815:2784] = 32'(gxe_pkg::ROP_ROP00);
  assign layout_vals[2847:2816] = 32'(gxe_pkg::SEL_ZEROES);
  assign layout_vals[2879:2848] = 32'(gxe_pkg::SEL_ONES);
  assign layout_vals[2911:2880] = 32'(gxe_pkg::SEL_MASK);
  assign layout_vals[2943:2912] = 32'(gxe_pkg::SEL_MASK);
  assign layout_vals[2975:2944] = 32'(gxe_pkg::SEL_MASK);
  assign layout_vals[3007:2976] = 32'(gxe_pkg::POLYG_OVERLAP);
  assign layout_vals[3039:3008] = 32'(gxe_pkg::POLYG_NONOVERLAP);
  assign layout_vals[3071:3040] = 32'(gxe_pkg::ATTR_UNSUPP);
  assign layout_vals[3103:3072] = 32'(gxe_pkg::ATTR_SUPP);
  assign layout_vals[3135:3104] = 32'(gxe_pkg::PATT_ALIGNX);
  assign layout_vals[3167:3136] = 32'(gxe_pkg::PATT_ALIGNY);
  assign layout_vals[3199:3168] = 32'(gxe_pkg::TEC_MV_MATRIX);
  assign layout_vals[3231:3200] = 32'(gxe_pkg::TEC_CLIPCHECK);
  assign layout_vals[3263:3232] = 32'(gxe_pkg::TEC_VDC_MATRIX);
  assign layout_vals[3295:3264] = 32'(gxe_pkg::TEC_COMMAND0);
  assign layout_vals[3327:3296] = 32'(gxe_pkg::TEC_DATA0);
  assign layout_vals[3359:3328] = 32'(gxe_pkg::VDC_TYPE);
  assign layout_vals[3391:3360] = 32'(gxe_pkg::VDC_TYPE_INTERNAL1);
  assign layout_vals[3423:3392] = 32'(gxe_pkg::FHC_CONFIG);
  assign layout_vals[3455:3424] = 32'(gxe_pkg::CFG_FBID);
  assign layout_vals[3487:3456] = 32'(gxe_pkg::CFG_REV);
  assign layout_vals[3519:3488] = 32'(gxe_pkg::CFG_FROP_DISABLE);
  assign layout_vals[3551:3520] = 32'(gxe_pkg::CFG_ROW_DISABLE);
  assign layout_vals[3583:3552] = 32'(gxe_pkg::CFG_SRC_DISABLE);
  assign layout_vals[3615:3584] = 32'(gxe_pkg::CFG_DST_DISABLE);
  assign layout_vals[3647:3616] = 32'(gxe_pkg::CFG_RESET);
  assign layout_vals[3679:3648] = 32'(gxe_pkg::CFG_LITTLE_ENDIAN);
  assign layout_vals[3711:3680] = 32'(gxe_pkg::CFG_RES);
  assign layout_vals[3743:3712] = 32'(gxe_pkg::CFG_CPU);
  assign layout_vals[3775:3744] = 32'(gxe_pkg::CFG_TEST);
  assign layout_vals[3807:3776] = 32'(gxe_pkg::CFG_TEST_HI);
  assign layout_vals[3839:3808] = 32'(gxe_pkg::CFG_TEST_LO);
  assign layout_vals[3871:3840] = 32'(gxe_pkg::THC_HCHS);
  assign layout_vals[3903:3872] = 32'(gxe_pkg::THC_HCHSDVS);
  assign layout_vals[3935:3904] = 32'(gxe_pkg::THC_HCHD);
  assign layout_vals[3967:3936] = 32'(gxe_pkg::THC_HCVS);
  assign layout_vals[3999:3968] = 32'(gxe_pkg::THC_HCVD);
  assign layout_vals[4031:4000] = 32'(gxe_pkg::THC_HCREFRESH);
  assign layout_vals[4063:4032] = 32'(gxe_pkg::THC_HCMISC);
  assign layout_vals[4095:4064] = 32'(gxe_pkg::THC_CURSOR_XY);
  assign layout_vals[4127:4096] = 32'(gxe_pkg::THC_CURSORA0);
  assign layout_vals[4159:4128] = 32'(gxe_pkg::THC_CURSORB0);
  assign layout_vals[4191:4160] = 32'(gxe_pkg::HCMISC_REV);
  assign layout_vals[4223:4192] = 32'(gxe_pkg::HCMISC_RESET);
  assign layout_vals[4255:4224] = 32'(gxe_pkg::HCMISC_VIDEO);
  assign layout_vals[4287:4256] = 32'(gxe_pkg::HCMISC_SYNC_);
  assign layout_vals[4319:4288] = 32'(gxe_pkg::HCMISC_VSYNC_);
  assign layout_vals[4351:4320] = 32'(gxe_pkg::HCMISC_SYNCEN);
  assign layout_vals[4383:4352] = 32'(gxe_pkg::HCMISC_CURSOR_RES);
  assign layout_vals[4415:4384] = 32'(gxe_pkg::HCMISC_INTEN);
  assign layout_vals[4447:4416] = 32'(gxe_pkg::HCMISC_INT);
  assign layout_vals[4479:4448] = 32'(gxe_pkg::HCMISC_CYCLES);
  assign layout_vals[4511:4480] = 32'(gxe_pkg::THC_HI);
  assign layout_vals[4543:4512] = 32'(gxe_pkg::THC_HI);
  assign layout_vals[4575:4544] = 32'(gxe_pkg::THC_HI);
  assign layout_vals[4607:4576] = 32'(gxe_pkg::THC_HI);
  assign layout_vals[4639:4608] = 32'(gxe_pkg::THC_HI);
  assign layout_vals[4671:4640] = 32'(gxe_pkg::THC_LO);
  assign layout_vals[4703:4672] = 32'(gxe_pkg::THC_LO);
  assign layout_vals[4735:4704] = 32'(gxe_pkg::THC_LO);
  assign layout_vals[4767:4736] = 32'(gxe_pkg::THC_LO);
  assign layout_vals[4799:4768] = 32'(gxe_pkg::THC_LO);
  assign layout_vals[4831:4800] = 32'(gxe_pkg::DAC_ADDR);
  assign layout_vals[4863:4832] = 32'(gxe_pkg::DAC_PALETTE);
  assign layout_vals[4895:4864] = 32'(gxe_pkg::DAC_CONTROL);
  assign layout_vals[4927:4896] = 32'(gxe_pkg::DAC_OVERLAY);
  assign layout_vals[4959:4928] = 32'(gxe_pkg::DAC_DATA);
  assign layout_vals[4991:4960] = 32'(gxe_pkg::CARD_DAC);
  assign layout_vals[5023:4992] = 32'(gxe_pkg::CARD_FHC);
  assign layout_vals[5055:5024] = 32'(gxe_pkg::CARD_THC);
  assign layout_vals[5087:5056] = 32'(gxe_pkg::CARD_FBC);
  assign layout_vals[5119:5088] = 32'(gxe_pkg::CARD_TEC);
  assign layout_vals[5151:5120] = 32'(gxe_pkg::CARD_VRAM);
  assign layout_vals[5183:5152] = 32'(gxe_pkg::THC_SENSE_BUS);
  assign layout_vals[5215:5184] = 32'(gxe_pkg::THC_Q_DELAY);
  assign layout_vals[5247:5216] = 32'(gxe_pkg::THC_STRAP);
  assign layout_vals[5279:5248] = 32'(gxe_pkg::STRAP_DAC_MUX);
  assign layout_vals[5311:5280] = 32'(gxe_pkg::THC_Q_HSS);
  assign layout_vals[5343:5312] = 32'(gxe_pkg::THC_Q_HSE);
  assign layout_vals[5375:5344] = 32'(gxe_pkg::THC_Q_HDS);
  assign layout_vals[5407:5376] = 32'(gxe_pkg::THC_Q_HSEDVS);
  assign layout_vals[5439:5408] = 32'(gxe_pkg::THC_Q_HDE);
  assign layout_vals[5471:5440] = 32'(gxe_pkg::THC_Q_VSS);
  assign layout_vals[5503:5472] = 32'(gxe_pkg::THC_Q_VSE);
  assign layout_vals[5535:5504] = 32'(gxe_pkg::THC_Q_VDS);
  assign layout_vals[5567:5536] = 32'(gxe_pkg::THC_Q_VDE);

endmodule
