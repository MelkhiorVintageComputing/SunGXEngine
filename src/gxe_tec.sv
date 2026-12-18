// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// The TEC transform pipeline (HAS_TEC_XFORM; TEC manual ch. 3-5,
// doc/interface.md 6): its registers, the 64 data registers, and a
// sequencer that runs points and COMMANDs through gxe_tec_fpu, one operation
// at a time.
//
// The FBC hands over each TEC access (h_go_i) and holds every FBC and TEC
// access while busy_o is high, so the TEC sees accesses in order and a read
// after a point sees its result.  A data read converts the register to the
// host's type (h_rvalid_o some clocks later); the other reads answer the
// next clock.
//
// A point (an X write to an indexed port):
//   MV      DATA04+c = in . column c of the MV matrix, c < j + 1; in is
//           (x, y, z or 0, w or 1); with 3 rows the z row is left out; a
//           relative point adds DATA04+c in place of the last row
//   clip    per axis x, y, z (z if j >= 2) against w (DATA07 if j = 3, else
//           W or 1), its sign from W (3.3)
//   divide  x/w, y/w and, for a 3D VDC, z/w (the manual's 3.4 is lost)
//   VDC     DATA08+a = v_a * VDC[2a] + VDC[2a + 1] (with VDC_EN or DIVIDE)
//   autoload Z, Y, X converted to integers into the FBC's absolute indexed
//           port of the same object, with their clip codes
// COMMAND: C[j] = sum_i (+-A[i]) B[i, j]; A and C at the command's stride,
// B by columns.  Products and sums are rounded one at a time, in order.

module gxe_tec (
    input  logic        clk_i,
    input  logic        rst_i,

    input  logic        h_go_i,       // one clock: an access, while !busy_o
    input  logic        h_we_i,
    input  logic [11:0] h_off_i,      // in the TEC page
    input  logic [31:0] h_dat_i,
    output logic        h_rvalid_o,   // one clock: the read's value
    output logic [31:0] h_rdat_o,
    output logic        busy_o,

    // autoload into the FBC's indexed ports (one clock each)
    output logic        al_valid_o,
    output logic [11:0] al_off_o,
    output logic [31:0] al_dat_o,
    output logic [1:0]  al_code_o,    // FBC CLIPCHECK code: 0 in, 1 LT, 2 GT, 3 both

    output logic        exc_o         // CLIPCHECK.EXCEPTION
);

  localparam logic [35:0] ONE = {1'b0, 8'd127, 27'd0};
  localparam logic [2:0] OP_MUL = 3'd0, OP_ADD = 3'd1, OP_DIV = 3'd2, OP_CIN = 3'd3, OP_COUT = 3'd4;

  typedef enum logic [4:0] {
    T_IDLE, T_FWAIT, T_DW, T_RD, T_PW,
    T_P_ELEM, T_P_MULD, T_P_ADDD, T_P_NEXT, T_P_W, T_P_CLIP, T_P_CLIP2, T_P_DIV0, T_P_DIV, T_P_DIVD,
    T_P_VMUL, T_P_VMULD, T_P_VADDD, T_P_AL0, T_P_AL, T_P_ALD, T_P_END,
    T_C_ELEM, T_C_MULD, T_C_ADDD, T_C_NEXT
  } tst_t;
  tst_t st_q, ret_q;

  logic [15:0] mv_q, vdc_q;
  logic [31:0] clip_q, cmd_q;
  logic [35:0] rf [64];

  // ---- fields -------------------------------------------------------------------
  wire       rows4  = mv_q[10];
  wire [1:0] lastc  = mv_q[9:8];             // columns - 1
  wire [5:0] mvb    = mv_q[5:0];
  wire       div_en = mv_q[15];
  wire       al_en  = mv_q[14];
  wire       zf     = mv_q[12];
  wire       hf     = mv_q[13];
  wire       k3     = vdc_q[8];
  wire       vdc_en = vdc_q[12] || div_en;
  wire [5:0] vdcb   = vdc_q[5:0];
  wire [2:0] htype  = vdc_q[15:13];
  wire [1:0] lastr  = rows4 ? 2'd3 : 2'd2;   // rows - 1
  wire [1:0] lastv  = k3 ? 2'd2 : 2'd1;      // VDC (and divide) axes - 1

  // ---- host access decode -------------------------------------------------------
  /* verilator lint_off UNUSEDSIGNAL */
  wire [11:0] po     = h_off_i - 12'h800;   // bits 11, 1:0 not used
  /* verilator lint_on UNUSEDSIGNAL */
  wire        h_port = h_off_i >= 12'h800 && h_off_i < 12'he00 && po[8:6] <= 3'd4 && !po[5];
  wire        h_data = h_off_i[11:8] == 4'h1;
  wire        h_cmd  = h_off_i[11:4] == 8'h01;

  // ---- sequencer state ----------------------------------------------------------
  logic [5:0]  idx_q;          // data register written
  logic [1:0]  coord_q;        // port coordinate written
  logic [2:0]  obj_q;
  logic        rel_q;
  logic [1:0]  c_q, r_q, ax_q; // MV column and row; axis
  logic [35:0] acc_q, res_q, w_q;
  logic [35:0] cv_q;     // the clip check's coordinate (from DATA04+axis)
  logic [31:0] resw_q;
  logic        wneg_q;
  logic [35:0] q_q [3];        // x/w, y/w, z/w
  logic [1:0]  code_q [3];
  // COMMAND
  logic [2:0]  stride_q;
  logic [1:0]  i_q, j_q;

  wire [1:0] cm_m = cmd_q[31:30], cm_n = cmd_q[29:28];   // m - 1, n - 1
  wire [5:0] cm_a = cmd_q[21:16], cm_b = cmd_q[13:8], cm_c = cmd_q[5:0];

  // ---- the arithmetic unit ------------------------------------------------------
  logic        f_start, f_done, f_exc;
  logic [2:0]  f_op;
  logic [1:0]  f_type;
  logic [35:0] f_a, f_b, f_r;
  logic [31:0] f_w, f_wo;

  gxe_tec_fpu u_fpu (
    .clk_i, .rst_i,
    .start_i(f_start), .op_i(f_op), .type_i(f_type), .a_i(f_a), .b_i(f_b), .w_i(f_w),
    .done_o(f_done), .r_o(f_r), .w_o(f_wo), .exc_o(f_exc)
  );

  function automatic logic [35:0] neg36(input logic [35:0] a);
    neg36 = a[34:27] == 8'd0 ? 36'd0 : {~a[35], a[34:0]};
  endfunction

  // a < b, as numbers: by sign, then one magnitude compare
  function automatic logic lt36(input logic [35:0] a, input logic [35:0] b);
    logic        na, nb;
    logic [34:0] ma, mb;
    na = a[35] && a[34:27] != 8'd0;
    nb = b[35] && b[34:27] != 8'd0;
    ma = a[34:27] == 8'd0 ? 35'd0 : a[34:0];
    mb = b[34:27] == 8'd0 ? 35'd0 : b[34:0];
    if (na != nb) lt36 = na;
    else          lt36 = na ? mb < ma : ma < mb;
  endfunction

  // ---- register file reads and writes -------------------------------------------
  logic [5:0]  ra, rb, wa;
  logic        we;
  logic [35:0] wd;
  wire  [35:0] rfa = rf[ra], rfb = rf[rb];

  // the MV input of row r: x, y, (z,) w
  wire  [1:0]  ri = rows4 ? r_q : (r_q == 2'd2 ? 2'd3 : r_q);
  logic [35:0] in_v;
  always_comb begin
    case (ri)
      2'd0, 2'd1: in_v = rfa;
      2'd2:       in_v = zf ? rfa : 36'd0;
      default:    in_v = hf ? rfa : ONE;
    endcase
  end

  wire [5:0] a_idx = cm_a + 6'(stride_q * {1'b0, i_q});
  wire [5:0] b_idx = cm_b + 6'({1'b0, cm_m} + 3'd1) * 6'(j_q) + 6'(i_q);
  wire [5:0] c_idx = cm_c + 6'(stride_q * {1'b0, j_q});
  wire [5:0] src   = vdc_en ? 6'd8 : 6'd4;

  // read addresses (their own block: the operands below depend on the reads)
  always_comb begin
    ra = '0; rb = '0;
    case (st_q)
      T_IDLE:    ra = h_off_i[7:2];
      T_P_ELEM: begin
        ra = {4'd0, ri};
        if (r_q == lastr && rel_q) rb = 6'd4 + 6'(c_q);
        else                       rb = mvb + 6'({1'b0, lastr} + 3'd1) * 6'(c_q) + 6'(r_q);
      end
      T_P_W:     begin ra = 6'd7; rb = 6'd3; end
      T_P_CLIP:  ra = 6'd4 + 6'(ax_q);
      T_P_DIV:   ra = 6'd4 + 6'(ax_q);
      T_P_VMUL:  begin ra = 6'd4 + 6'(ax_q); rb = vdcb + {3'd0, ax_q, 1'b0}; end
      T_P_VMULD: rb = vdcb + {3'd0, ax_q, 1'b1};
      T_P_AL:    ra = src + 6'(ax_q);
      T_C_ELEM:  begin ra = a_idx; rb = b_idx; end
      default: ;
    endcase
  end

  always_comb begin
    we = 1'b0; wa = '0; wd = '0;
    f_start = 1'b0; f_op = OP_MUL; f_type = '0;
    f_a = '0; f_b = '0; f_w = h_dat_i;
    case (st_q)
      T_IDLE: begin
        f_a = rfa;
        if (h_go_i && h_data && htype[2:1] != 2'b11 && htype != 3'd3) begin
          if (htype[2]) begin
            // INTERNAL0 / 1: the low 32 bits, or the top 4
            if (h_we_i) begin
              we = 1'b1;
              wa = h_off_i[7:2];
              wd = htype[0] ? {h_dat_i[3:0], rfa[31:0]} : {rfa[35:32], h_dat_i};
            end
          end else begin
            f_start = 1'b1;
            f_op    = h_we_i ? OP_CIN : OP_COUT;
            f_type  = htype[1:0];
          end
        end else if (h_go_i && h_we_i && h_port) begin
          f_start = 1'b1;
          f_op    = OP_CIN;
          f_type  = po[10:9];
        end
      end
      T_DW: begin
        we = 1'b1; wa = idx_q; wd = res_q;
      end
      T_PW: begin
        we = 1'b1; wa = {4'd0, coord_q}; wd = res_q;
      end
      T_P_ELEM: begin
        f_start = 1'b1;
        if (r_q == lastr && rel_q) begin
          f_op = OP_ADD; f_a = acc_q; f_b = rfb;
        end else begin
          f_op = OP_MUL; f_a = in_v; f_b = rfb;
        end
      end
      T_P_MULD: begin
        if (r_q != 2'd0) begin
          f_start = 1'b1; f_op = OP_ADD; f_a = acc_q; f_b = res_q;
        end
      end
      T_P_NEXT: begin
        if (r_q == lastr) begin
          we = 1'b1; wa = 6'd4 + 6'(c_q); wd = acc_q;
        end
      end
      T_P_DIV: begin
        f_start = 1'b1; f_op = OP_DIV; f_a = rfa; f_b = w_q;
      end
      T_P_VMUL: begin
        f_start = 1'b1; f_op = OP_MUL; f_a = div_en ? q_q[ax_q] : rfa; f_b = rfb;
      end
      T_P_VMULD: begin
        f_start = 1'b1; f_op = OP_ADD; f_a = res_q; f_b = rfb;
      end
      T_P_VADDD: begin
        we = 1'b1; wa = 6'd8 + 6'(ax_q); wd = res_q;
      end
      T_P_AL: begin
        // a quad's corners from all 28 bits, the other objects' as INT reads
        // (errata #26)
        f_start = 1'b1; f_op = OP_COUT; f_type = obj_q == 3'd3 ? 2'd3 : 2'd0; f_a = rfa;
      end
      T_C_ELEM: begin
        f_start = 1'b1; f_op = OP_MUL;
        f_a = cmd_q[27 - int'(i_q)] ? neg36(rfa) : rfa;
        f_b = rfb;
      end
      T_C_MULD: begin
        if (i_q != 2'd0) begin
          f_start = 1'b1; f_op = OP_ADD; f_a = acc_q; f_b = res_q;
        end
      end
      T_C_NEXT: begin
        if (i_q == cm_m) begin
          we = 1'b1; wa = c_idx; wd = acc_q;
        end
      end
      default: ;
    endcase
  end

  always_ff @(posedge clk_i) begin
    if (we) rf[wa] <= wd;
  end

  // ---- the clip check of one axis (3.3) -----------------------------------------
  logic        c_lt, c_gt;
  always_comb begin
    logic [35:0] lo;
    logic le, he;
    lo = ax_q == 2'd2 ? 36'd0 : neg36(w_q);
    le = clip_q[8 * int'(ax_q) + 1];
    he = clip_q[8 * int'(ax_q)];
    c_lt = wneg_q ? (!lt36(lo, cv_q) || !le) : (lt36(cv_q, lo) && le);
    c_gt = wneg_q ? (!lt36(cv_q, w_q) || !he) : (lt36(w_q, cv_q) && he);
  end

  // HIDDEN, INTERSECT, VISIBLE from the accumulated bits
  logic [2:0] summary;
  always_comb begin
    logic hidden, outside;
    hidden = 1'b0;
    outside = 1'b0;
    for (int a = 0; a < 3; a++) begin
      // backside 7, LT 6, inside 5, GT 4 of each byte
      if (clip_q[8*a+4 +: 4] != 4'd0 && !clip_q[8*a+5] && (!clip_q[8*a+4] || !clip_q[8*a+6]))
        hidden = 1'b1;
      if (clip_q[8*a+7] || clip_q[8*a+6] || clip_q[8*a+4]) outside = 1'b1;
    end
    summary = hidden ? 3'b100 : (outside ? 3'b010 : 3'b001);
  end

  assign busy_o = st_q != T_IDLE;
  assign exc_o  = clip_q[31];

  // ---- the sequencer ------------------------------------------------------------
  always_ff @(posedge clk_i) begin
    h_rvalid_o <= 1'b0;
    al_valid_o <= 1'b0;
    if (f_exc) clip_q[31] <= 1'b1;
    case (st_q)
      T_IDLE: begin
        if (h_go_i) begin
          if (h_we_i) begin
            if (h_off_i == 12'h000) mv_q <= h_dat_i[15:0] & 16'hf73f;
            else if (h_off_i == 12'h004) clip_q <= h_dat_i & 32'h81ff_ffff;
            else if (h_off_i == 12'h008) vdc_q <= h_dat_i[15:0] & 16'hf13f;
            else if (h_cmd) begin
              cmd_q    <= h_dat_i;
              stride_q <= 3'(h_off_i[3:2]) + 3'd1;
              i_q <= '0;
              j_q <= '0;
              st_q <= T_C_ELEM;
            end else if (h_data) begin
              if (!htype[2] && htype != 3'd3) begin
                idx_q <= h_off_i[7:2];
                ret_q <= T_DW;
                st_q  <= T_FWAIT;
              end
            end else if (h_port) begin
              coord_q <= po[3:2];
              obj_q   <= po[8:6];
              rel_q   <= po[4];
              ret_q   <= T_PW;
              st_q    <= T_FWAIT;
            end
          end else begin
            h_rdat_o <= '0;
            if (h_data && !htype[2] && htype != 3'd3) begin
              ret_q <= T_RD;
              st_q  <= T_FWAIT;
            end else begin
              h_rvalid_o <= 1'b1;
              if (h_off_i == 12'h000) h_rdat_o <= {16'd0, mv_q};
              else if (h_off_i == 12'h004) h_rdat_o <= {clip_q[31], summary, clip_q[27:0]};
              else if (h_off_i == 12'h008) h_rdat_o <= {16'd0, vdc_q};
              else if (h_cmd) h_rdat_o <= cmd_q;
              else if (h_data && htype == 3'd4) h_rdat_o <= rfa[31:0];
              else if (h_data && htype == 3'd5) h_rdat_o <= {28'd0, rfa[35:32]};
            end
          end
        end
      end

      T_FWAIT: begin
        if (f_done) begin
          res_q  <= f_r;
          resw_q <= f_wo;
          st_q   <= ret_q;
        end
      end

      T_DW: st_q <= T_IDLE;

      T_RD: begin
        h_rvalid_o <= 1'b1;
        h_rdat_o   <= resw_q;
        st_q       <= T_IDLE;
      end

      T_PW: begin
        if (coord_q == 2'd2) mv_q[12] <= 1'b1;
        if (coord_q == 2'd3) mv_q[13] <= 1'b1;
        c_q <= '0;
        r_q <= '0;
        for (int a = 0; a < 3; a++) code_q[a] <= '0;
        st_q <= coord_q == 2'd0 ? T_P_ELEM : T_IDLE;
      end

      // ---- MV
      T_P_ELEM: begin
        ret_q <= r_q == lastr && rel_q ? T_P_ADDD : T_P_MULD;
        st_q  <= T_FWAIT;
      end
      T_P_MULD: begin
        if (r_q == 2'd0) begin
          acc_q <= res_q;
          st_q  <= T_P_NEXT;
        end else begin
          ret_q <= T_P_ADDD;
          st_q  <= T_FWAIT;
        end
      end
      T_P_ADDD: begin
        acc_q <= res_q;
        st_q  <= T_P_NEXT;
      end
      T_P_NEXT: begin
        if (r_q == lastr) begin
          r_q <= '0;
          if (c_q == lastc) begin
            st_q <= T_P_W;
          end else begin
            c_q  <= c_q + 2'd1;
            st_q <= T_P_ELEM;
          end
        end else begin
          r_q  <= r_q + 2'd1;
          st_q <= T_P_ELEM;
        end
      end

      // ---- the clip check
      T_P_W: begin
        w_q    <= lastc == 2'd3 ? rfa : (hf ? rfb : ONE);
        wneg_q <= hf && rfb[35] && rfb[34:27] != 8'd0;
        ax_q   <= '0;
        st_q   <= clip_q[24] ? T_P_CLIP : T_P_DIV0;
      end
      T_P_CLIP: begin
        cv_q <= rfa;
        st_q <= T_P_CLIP2;
      end
      T_P_CLIP2: begin
        st_q <= T_P_CLIP;
        clip_q[8 * int'(ax_q) + 2 +: 2] <= 2'b00;
        if (ax_q <= lastc) begin
          clip_q[8 * int'(ax_q) + 2 +: 2] <= {c_lt, c_gt};
          // the accumulated bits: backside, LT, inside, GT
          if (c_lt && c_gt)      clip_q[8 * int'(ax_q) + 7] <= 1'b1;
          else if (c_lt)         clip_q[8 * int'(ax_q) + 6] <= 1'b1;
          else if (c_gt)         clip_q[8 * int'(ax_q) + 4] <= 1'b1;
          else                   clip_q[8 * int'(ax_q) + 5] <= 1'b1;
          code_q[ax_q] <= {c_gt, c_lt};
        end
        ax_q <= ax_q + 2'd1;
        if (ax_q == 2'd2) st_q <= T_P_DIV0;
      end

      // ---- divide and VDC
      T_P_DIV0: begin
        ax_q <= '0;
        st_q <= div_en ? T_P_DIV : (vdc_en ? T_P_VMUL : T_P_AL0);
      end
      T_P_DIV: begin
        ret_q <= T_P_DIVD;
        st_q  <= T_FWAIT;
      end
      T_P_DIVD: begin
        q_q[ax_q] <= res_q;
        if (ax_q == lastv) begin
          ax_q <= '0;
          st_q <= T_P_VMUL;
        end else begin
          ax_q <= ax_q + 2'd1;
          st_q <= T_P_DIV;
        end
      end
      T_P_VMUL: begin
        ret_q <= T_P_VMULD;
        st_q  <= T_FWAIT;
      end
      T_P_VMULD: begin
        ret_q <= T_P_VADDD;
        st_q  <= T_FWAIT;
      end
      T_P_VADDD: begin
        if (ax_q == lastv) begin
          st_q <= T_P_AL0;
        end else begin
          ax_q <= ax_q + 2'd1;
          st_q <= T_P_VMUL;
        end
      end

      // ---- autoload: Z, Y, X
      T_P_AL0: begin
        ax_q <= vdc_en ? lastv : (lastc == 2'd3 ? 2'd2 : lastc);
        st_q <= al_en ? T_P_AL : T_P_END;
      end
      T_P_AL: begin
        ret_q <= T_P_ALD;
        st_q  <= T_FWAIT;
      end
      T_P_ALD: begin
        al_valid_o <= 1'b1;
        al_off_o   <= 12'h800 + {3'd0, obj_q, 6'd0} + {8'd0, ax_q, 2'd0};
        al_dat_o   <= resw_q;
        al_code_o  <= code_q[ax_q];
        if (ax_q == 2'd0) begin
          st_q <= T_P_END;
        end else begin
          ax_q <= ax_q - 2'd1;
          st_q <= T_P_AL;
        end
      end
      T_P_END: begin
        mv_q[13:12] <= 2'b00;
        st_q <= T_IDLE;
      end

      // ---- COMMAND
      T_C_ELEM: begin
        ret_q <= T_C_MULD;
        st_q  <= T_FWAIT;
      end
      T_C_MULD: begin
        if (i_q == 2'd0) begin
          acc_q <= res_q;
          st_q  <= T_C_NEXT;
        end else begin
          ret_q <= T_C_ADDD;
          st_q  <= T_FWAIT;
        end
      end
      T_C_ADDD: begin
        acc_q <= res_q;
        st_q  <= T_C_NEXT;
      end
      default: begin   // T_C_NEXT
        if (i_q == cm_m) begin
          i_q <= '0;
          if (j_q == cm_n) begin
            st_q <= T_IDLE;
          end else begin
            j_q  <= j_q + 2'd1;
            st_q <= T_C_ELEM;
          end
        end else begin
          i_q  <= i_q + 2'd1;
          st_q <= T_C_ELEM;
        end
      end
    endcase

    if (rst_i) begin
      st_q <= T_IDLE;
      mv_q <= '0;
      vdc_q <= '0;
      clip_q <= '0;
      cmd_q <= '0;
      h_rvalid_o <= 1'b0;
      al_valid_o <= 1'b0;
    end
  end

endmodule
