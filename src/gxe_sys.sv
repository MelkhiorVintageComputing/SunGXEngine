// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// The "system" blocks: DAC (Bt458 register behaviour), FHC and THC, behind
// one Wishbone B4 classic slave, plus the video timing generator
// (gx-spec 4, 6, 7).
//
// The slave covers 2 MiB from card offset 0x200000, word addressed:
//   0x200000 + n * 16    DAC ports, aliased over the first MiB
//   0x300000             FHC CONFIG
//   0x301000             THC (registers at +0x800 .. +0x9FC)
//
// There is no scan-out here (doc/PLAN.md D1): the palette, overlay colours
// and cursor bitmaps are announced on the vid_* event port as they are
// written, and the rest of the state is on static outputs, for the
// integrator's video pipeline.  The timing generator runs from clk_i and the
// THC timing registers, because software polls vertical sync (PROM 3.0.1
// waits for 15 of them with no timeout) and takes the vertical-blank
// interrupt.
//
// FBC_REV >= 5 makes a single-chip GX (gx-spec 12.1): THC 0x080-0x0CC hold
// the Sense Bus Register, the delay value, STRAP and the Q_ timing registers,
// which count load clocks (8 pixels, or 4 with STRAP.DAC_MUX clear) and drive
// the generator; the 1988 registers are still stored.  CONFIG bit 9 is the
// displayed buffer, toggled by flip_i, and HCMISC 21:20 (DB1 mode) is stored.

module gxe_sys #(
    parameter logic [7:0] FBID      = 8'h60,
    parameter logic [3:0] FBC_REV   = 4'd1,
    parameter logic [3:0] THC_REV   = 4'd1,
    parameter bit         BT467     = 1'b0,   // answer the Bt467 ID
    parameter int         UNIT_CLKS = 17      // clk_i cycles per 16 pixels
) (
    input  logic          clk_i,
    input  logic          rst_i,

    input  logic          wbs_cyc_i,
    input  logic          wbs_stb_i,
    input  logic          wbs_we_i,
    input  logic [3:0]    wbs_sel_i,
    input  logic [18:0]   wbs_adr_i,
    input  logic [31:0]   wbs_dat_i,
    output logic [31:0]   wbs_dat_o,
    output logic          wbs_ack_o,
    output logic          wbs_err_o,

    output logic [31:0]   config_o,       // FHC.CONFIG
    input  logic          flip_i,         // single-chip: toggle CONFIG's displayed buffer
    output logic          vblank_o,       // one clock at the start of vertical blank
    output logic          vsync_o,        // vertical sync, active high
    output logic          irq_o,          // vertical-blank interrupt (level)
    output logic [10:0]   line_o,         // the current line (HCHSDVS.CVLINE)
    output logic [31:0]   vds_o,          // single-chip: Q_VDS

    // video state
    output logic          vid_we_o,       // one clock per committed entry or row
    output logic [1:0]    vid_sel_o,      // 0 palette, 1 overlay, 2 cursor A, 3 cursor B
    output logic [7:0]    vid_idx_o,
    output logic [31:0]   vid_data_o,     // {8'h0, R, G, B} or a cursor row
    output logic [31:0]   dac_ctrl_o,     // {test, command, blink mask, read mask}
    output logic [31:0]   cursor_xy_o,
    output logic [31:0]   hcmisc_o,       // HCMISC as stored (VIDEO, SYNCEN, ...)
    output logic [191:0]  timing_o,       // HCREFRESH, HCVD, HCVS, HCHD, HCHSDVS, HCHS
    // single-chip: STRAP, Q_VDE, Q_VDS, Q_VSE, Q_VSS, Q_HDE, Q_HSEDVS, Q_HDS,
    // Q_HSE, Q_HSS (0 on a two-chip GX)
    output logic [319:0]  qtiming_o
);

  localparam bit SC = FBC_REV >= 4'd5;
  localparam logic [31:0] HCMISC_RW = SC ? gxe_pkg::HCMISC_RW | 32'h0030_0000 : gxe_pkg::HCMISC_RW;

  // ---- timing registers, reset to the 1152x900 values (gx-spec 6.1) ----------
  logic [31:0] tim_q [6];
  logic [31:0] hcmisc_q;
  logic        int_q;
  logic [31:0] cursor_xy_q;
  logic [31:0] config_q;

  // ---- single-chip THC registers -------------------------------------------------
  logic [31:0] sense_q, delay_q, strap_q;
  logic [31:0] qh_q [5];         // Q_HSS, Q_HSE, Q_HDS, Q_HSEDVS, Q_HDE
  logic [31:0] qv_q [4];         // Q_VSS, Q_VSE, Q_VDS, Q_VDE

  // ---- timing generator -------------------------------------------------------
  // Values are "the counter state at which the signal changes, minus 1": a line
  // is HDE + 1 units, a frame VDE + 1 lines, and lines VDS + 1 to VDE are
  // displayed.  Vertical sync is on lines VSS + 1 to VSE.  A unit is 16 pixels
  // (the 1988 registers) or a load clock (single-chip: 8 or 4 pixels).
  localparam int UC16 = UNIT_CLKS;
  localparam int UC8  = (UNIT_CLKS + 1) / 2 > 1 ? (UNIT_CLKS + 1) / 2 : 1;
  localparam int UC4  = (UNIT_CLKS + 2) / 4 > 1 ? (UNIT_CLKS + 2) / 4 : 1;
  localparam int UW = $clog2(UNIT_CLKS + 1);
  logic [UW-1:0] uclk_q;
  logic [10:0]   unit_q;
  logic [10:0]   line_q;
  logic          vblank_q;

  logic [10:0] hde, vde, vss, vse;
  logic [UW-1:0] ulast;
  always_comb begin
    if (SC) begin
      hde   = qh_q[4][10:0];
      vde   = qv_q[3][10:0];
      vss   = qv_q[0][10:0];
      vse   = qv_q[1][10:0];
      ulast = strap_q[gxe_pkg::STRAP_DAC_MUX] ? UW'(UC8 - 1) : UW'(UC4 - 1);
    end else begin
      hde   = {4'h0, tim_q[2][6:0]};
      vde   = tim_q[4][10:0];
      vss   = tim_q[3][26:16];
      vse   = tim_q[3][10:0];
      ulast = UW'(UC16 - 1);
    end
  end

  wire unit_end = uclk_q >= ulast;
  wire line_end = unit_end && unit_q >= hde;
  wire frame_end = line_end && line_q >= vde;

  always_ff @(posedge clk_i) begin
    vblank_q <= 1'b0;
    if (rst_i) begin
      uclk_q <= '0;
      unit_q <= '0;
      line_q <= '0;
    end else begin
      uclk_q <= unit_end ? '0 : uclk_q + UW'(1);
      if (unit_end) unit_q <= line_end ? '0 : unit_q + 11'd1;
      if (line_end) line_q <= frame_end ? '0 : line_q + 11'd1;
      vblank_q <= frame_end;
    end
  end

  wire vsync = line_q > vss && line_q <= vse;
  assign vblank_o = vblank_q;
  assign vsync_o  = vsync;
  assign line_o   = line_q;
  assign vds_o    = SC ? qv_q[2] : '0;

  // ---- DAC state --------------------------------------------------------------
  logic [7:0]  dac_addr_q;
  logic [1:0]  dac_phase_q;      // R, G, B
  logic [7:0]  latch_r_q, latch_g_q;
  logic [23:0] palette [256];
  logic [23:0] pal_rd_q;
  logic [23:0] overlay_q [4];
  logic [7:0]  ctrl_q [4];       // read mask, blink mask, command, test
  logic        pal_we;
  logic [23:0] pal_wdata;

  always_ff @(posedge clk_i) begin
    if (pal_we) palette[dac_addr_q] <= pal_wdata;
    pal_rd_q <= palette[dac_addr_q];
  end

  // ---- cursor bitmaps ---------------------------------------------------------
  logic [31:0] cursor [64];      // A rows 0-31, B rows 32-63
  logic        cur_we;

  // ---- the slave --------------------------------------------------------------
  logic        ack_q;
  logic [31:0] dat_q;

  wire        req     = wbs_cyc_i && wbs_stb_i && !ack_q;
  /* verilator lint_off UNUSEDSIGNAL */
  wire [20:0] off     = {wbs_adr_i, 2'b00};     // DAC and THC alias over 19:13
  /* verilator lint_on UNUSEDSIGNAL */
  wire        is_dac  = !off[20];
  wire        is_thc  = off[20] && off[12];
  wire        is_fhc  = off[20] && !off[12] && off[11:0] == 12'h000;
  wire [3:0]  port    = {off[3:2], 2'b00};
  wire [11:0] treg    = off[11:0];
  wire        cur_reg = treg[11:8] == 4'h9;          // 0x900-0x9FC
  wire [5:0]  cur_idx = {treg[7], treg[6:2]};
  wire        lane0   = wbs_sel_i[3];                // the DAC's byte lane
  wire [7:0]  dbyte   = wbs_dat_i[gxe_pkg::DAC_DATA +: 8];

  assign pal_we    = req && wbs_we_i && is_dac && lane0 && port == gxe_pkg::DAC_PALETTE &&
                     dac_phase_q == 2'd2;
  assign pal_wdata = {latch_r_q, latch_g_q, dbyte};
  assign cur_we    = req && wbs_we_i && is_thc && wbs_sel_i == 4'hf && cur_reg;

  always_ff @(posedge clk_i) begin
    if (cur_we) cursor[cur_idx] <= wbs_dat_i;
  end

  function automatic logic [7:0] component(input logic [23:0] c, input logic [1:0] ph);
    case (ph)
      2'd0:    component = c[23:16];
      2'd1:    component = c[15:8];
      default: component = c[7:0];
    endcase
  endfunction

  logic [31:0] hcmisc_rd;
  always_comb begin
    hcmisc_rd = hcmisc_q & HCMISC_RW;
    hcmisc_rd[gxe_pkg::HCMISC_REV +: 4] = THC_REV;
    hcmisc_rd[gxe_pkg::HCMISC_VSYNC_]   = !vsync;
    hcmisc_rd[gxe_pkg::HCMISC_SYNC_]    = !vsync;
    hcmisc_rd[gxe_pkg::HCMISC_INT]      = int_q;
  end

  always_ff @(posedge clk_i) begin
    logic [7:0] b;
    ack_q    <= 1'b0;
    vid_we_o <= 1'b0;
    if (vblank_q) int_q <= 1'b1;
    // a flip (MISC 25, at the vertical blank); a CONFIG write in the same
    // clock overrides it
    if (SC && flip_i) config_q[gxe_pkg::CFG_SC_DISP] <= !config_q[gxe_pkg::CFG_SC_DISP];

    if (req) begin
      ack_q <= 1'b1;
      dat_q <= '0;
      if (is_dac) begin
        // ------------------------------------------------ Bt458 (gx-spec 7.2)
        b = 8'h00;
        case (port)
          gxe_pkg::DAC_ADDR: begin
            b = dac_addr_q;
            if (wbs_we_i && lane0) dac_addr_q <= dbyte;
            if (!wbs_we_i || lane0) dac_phase_q <= 2'd0;
          end
          gxe_pkg::DAC_PALETTE, gxe_pkg::DAC_OVERLAY: begin
            b = port == gxe_pkg::DAC_PALETTE ? component(pal_rd_q, dac_phase_q)
              : dac_addr_q < 8'd4 ? component(overlay_q[dac_addr_q[1:0]], dac_phase_q)
              : 8'h00;
            if (!wbs_we_i || lane0) begin
              if (wbs_we_i && dac_phase_q == 2'd0) latch_r_q <= dbyte;
              if (wbs_we_i && dac_phase_q == 2'd1) latch_g_q <= dbyte;
              if (dac_phase_q == 2'd2) begin
                if (wbs_we_i) begin
                  if (port == gxe_pkg::DAC_OVERLAY && dac_addr_q < 8'd4)
                    overlay_q[dac_addr_q[1:0]] <= {latch_r_q, latch_g_q, dbyte};
                  if (port == gxe_pkg::DAC_PALETTE || dac_addr_q < 8'd4) begin
                    vid_we_o   <= 1'b1;
                    vid_sel_o  <= port == gxe_pkg::DAC_PALETTE ? 2'd0 : 2'd1;
                    vid_idx_o  <= dac_addr_q;
                    vid_data_o <= {8'h00, latch_r_q, latch_g_q, dbyte};
                  end
                end
                dac_phase_q <= 2'd0;
                dac_addr_q  <= dac_addr_q + 8'd1;
              end else begin
                dac_phase_q <= dac_phase_q + 2'd1;
              end
            end
          end
          default: begin   // control registers: not auto-incremented
            if (dac_addr_q >= 8'd4 && dac_addr_q <= 8'd7) begin
              b = ctrl_q[dac_addr_q[1:0]];
              if (wbs_we_i && lane0) ctrl_q[dac_addr_q[1:0]] <= dbyte;
            end else if (BT467 && dac_addr_q == 8'd0) begin
              b = 8'h80;                       // ID (gx-spec 7.6)
            end else if (BT467 && dac_addr_q == 8'd1) begin
              b = 8'hb2;                       // revision B
            end
          end
        endcase
        dat_q <= {b, 24'h000000};
      end else if (is_fhc) begin
        // -------------------------------------------------- FHC (gx-spec 4)
        dat_q <= config_q;
        if (wbs_we_i && wbs_sel_i == 4'hf) begin
          config_q[19:9] <= wbs_dat_i[19:9];
          config_q[14]   <= 1'b0;
          // TEST = 1 loads the test-window codes with this write
          if (wbs_dat_i[gxe_pkg::CFG_TEST]) config_q[8:0] <= wbs_dat_i[8:0];
          else                              config_q[8]   <= 1'b0;
        end
      end else if (is_thc) begin
        // -------------------------------------------------- THC (gx-spec 6)
        if (treg >= gxe_pkg::THC_HCHS && treg <= gxe_pkg::THC_HCREFRESH) begin
          dat_q <= tim_q[treg[4:2]];
          if (treg == gxe_pkg::THC_HCHSDVS) dat_q[10:0] <= line_q;
          if (wbs_we_i && wbs_sel_i == 4'hf) tim_q[treg[4:2]] <= wbs_dat_i;
        end else if (treg == gxe_pkg::THC_HCMISC) begin
          dat_q <= hcmisc_rd;
          if (wbs_we_i && wbs_sel_i == 4'hf) begin
            hcmisc_q <= wbs_dat_i & HCMISC_RW;
            if (wbs_dat_i[gxe_pkg::HCMISC_INT] && !vblank_q) int_q <= 1'b0;
          end
        end else if (SC && treg[11:8] == 4'h0) begin
          // ---------------------------------------- single-chip (gx-spec 12.1)
          case (treg)
            gxe_pkg::THC_SENSE_BUS: begin
              dat_q <= sense_q;
              if (wbs_we_i && wbs_sel_i == 4'hf) sense_q <= wbs_dat_i;
            end
            gxe_pkg::THC_Q_DELAY: begin
              dat_q <= delay_q;
              if (wbs_we_i && wbs_sel_i == 4'hf) delay_q <= wbs_dat_i;
            end
            gxe_pkg::THC_STRAP: begin
              dat_q <= strap_q;
              if (wbs_we_i && wbs_sel_i == 4'hf) strap_q <= wbs_dat_i;
            end
            gxe_pkg::THC_Q_HSS, gxe_pkg::THC_Q_HSE, gxe_pkg::THC_Q_HDS, gxe_pkg::THC_Q_HSEDVS,
            gxe_pkg::THC_Q_HDE: begin
              dat_q <= qh_q[treg[4:2]];
              if (wbs_we_i && wbs_sel_i == 4'hf) qh_q[treg[4:2]] <= wbs_dat_i;
            end
            gxe_pkg::THC_Q_VSS, gxe_pkg::THC_Q_VSE, gxe_pkg::THC_Q_VDS, gxe_pkg::THC_Q_VDE: begin
              dat_q <= qv_q[treg[3:2]];
              if (wbs_we_i && wbs_sel_i == 4'hf) qv_q[treg[3:2]] <= wbs_dat_i;
            end
            default: ;
          endcase
        end else if (treg == gxe_pkg::THC_CURSOR_XY) begin
          dat_q <= cursor_xy_q;
          if (wbs_we_i && wbs_sel_i == 4'hf) cursor_xy_q <= wbs_dat_i;
        end else if (cur_reg) begin
          dat_q <= cursor[cur_idx];
          if (cur_we) begin
            vid_we_o   <= 1'b1;
            vid_sel_o  <= treg[7] ? 2'd3 : 2'd2;
            vid_idx_o  <= {3'b000, treg[6:2]};
            vid_data_o <= wbs_dat_i;
          end
        end
      end
    end

    if (rst_i) begin
      ack_q <= 1'b0;
      dat_q <= '0;
      vid_we_o <= 1'b0;
      vid_sel_o <= '0;
      vid_idx_o <= '0;
      vid_data_o <= '0;
      dac_addr_q <= '0;
      dac_phase_q <= '0;
      latch_r_q <= '0;
      latch_g_q <= '0;
      for (int n = 0; n < 4; n++) begin
        overlay_q[n] <= '0;
        ctrl_q[n] <= '0;
      end
      config_q <= {FBID, FBC_REV, 7'h00, 2'b01, 11'h000};   // RES = 1152
      sense_q  <= '0;
      delay_q  <= '0;
      strap_q  <= gxe_pkg::STRAP_RESET;
      qh_q[0]  <= 32'h04;          // the TurboGX+ PROM's 1152x900, 8 pixels a load clock
      qh_q[1]  <= 32'h14;
      qh_q[2]  <= 32'h2e;
      qh_q[3]  <= 32'hb3;
      qh_q[4]  <= 32'hbe;
      qv_q[0]  <= 32'h001;
      qv_q[1]  <= 32'h005;
      qv_q[2]  <= 32'h024;
      qv_q[3]  <= 32'h3a8;
      tim_q[0] <= 32'h0001_0009;   // HCHS
      tim_q[1] <= 32'h0057_0000;   // HCHSDVS
      tim_q[2] <= 32'h0015_005d;   // HCHD
      tim_q[3] <= 32'h0001_0005;   // HCVS
      tim_q[4] <= 32'h0024_03a8;   // HCVD
      tim_q[5] <= 32'h0000_016b;   // HCREFRESH
      hcmisc_q <= '0;
      int_q <= 1'b0;
      cursor_xy_q <= 32'hffe0_ffe0;   // off screen
    end
  end

  assign wbs_dat_o = dat_q;
  assign wbs_ack_o = ack_q;
  assign wbs_err_o = 1'b0;

  assign config_o    = config_q;
  assign irq_o       = int_q && hcmisc_q[gxe_pkg::HCMISC_INTEN];
  assign dac_ctrl_o  = {ctrl_q[3], ctrl_q[2], ctrl_q[1], ctrl_q[0]};
  assign cursor_xy_o = cursor_xy_q;
  assign hcmisc_o    = hcmisc_q;
  assign timing_o    = {tim_q[5], tim_q[4], tim_q[3], tim_q[2], tim_q[1], tim_q[0]};
  assign qtiming_o   = SC ? {strap_q, qv_q[3], qv_q[2], qv_q[1], qv_q[0],
                             qh_q[4], qh_q[3], qh_q[2], qh_q[1], qh_q[0]} : '0;

endmodule
