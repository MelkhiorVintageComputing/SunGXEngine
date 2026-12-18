// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// The TEC's arithmetic (HAS_TEC_XFORM): one operation at a time on 36-bit
// numbers, a few clocks each (doc/interface.md 6.2).
//
// A number is a sign (35), an exponent (34:27, bias 127, 0 = zero) and a
// fraction (26:0) after a hidden 1.  Every result is the exact one rounded
// to a 28-bit significand, to nearest with ties away from zero: rounding up
// when the first bit dropped is 1.  Beyond the largest magnitude it
// saturates and reports an exception; below the smallest it is zero.
//
// Results go through one normalise-and-round path: a 58-bit magnitude M and
// an exponent E stand for M * 2^(E - 184), so M's bit 57 at E is 1.0 * 2^(E - 127).
//   MUL  M = Ma * Mb << 2,             E = Ea + Eb - 126
//   ADD  M = Ma << 29 +- (Mb << 29 >> d, with a sticky bit),  E = Ea + 1
//        (Ma the larger; 29 bits below the significand keep the first bit
//        dropped exact, as guard, round and sticky bits would)
//   DIV  M = floor(Ma * 2^30 / Mb) << 27 (restoring, 31 clocks),  E = Ea - Eb + 127
//   CIN  int / 16.16: M = |w| << 26, E = 158 / 142; float: repacked
// COUT converts to the host's float, the significand rounded to 24 bits, or
// to int or 16.16: that float truncated toward zero; or (type 3, a quad's
// autoloaded corners) the 28-bit value truncated toward zero (errata #26).

module gxe_tec_fpu (
    input  logic        clk_i,
    input  logic        rst_i,
    input  logic        start_i,
    input  logic [2:0]  op_i,      // OP_*
    input  logic [1:0]  type_i,    // CIN / COUT: 0 int, 1 16.16, 2 float; COUT: 3 int from 28 bits
    input  logic [35:0] a_i,
    input  logic [35:0] b_i,
    input  logic [31:0] w_i,       // CIN: the host's word
    output logic        done_o,    // one clock; r_o / w_o / exc_o valid
    output logic [35:0] r_o,
    output logic [31:0] w_o,
    output logic        exc_o
);

  localparam logic [2:0] OP_MUL = 3'd0, OP_ADD = 3'd1, OP_DIV = 3'd2, OP_CIN = 3'd3;   // else COUT (4)

  typedef enum logic [3:0] {
    F_IDLE, F_PRE, F_MUL1, F_MUL2, F_MUL3, F_ADD1, F_ADD2, F_DIV, F_DIV2,
    F_N1, F_N2, F_N3, F_CO1, F_CO2
  } fst_t;
  fst_t st_q;

  logic [2:0]  op_q;
  logic [1:0]  type_q;
  logic [35:0] a_q, b_q;
  logic [31:0] w_q;

  // operands
  wire [7:0]  ea = a_q[34:27], eb = b_q[34:27];
  wire        za = ea == 8'd0, zb = eb == 8'd0;
  wire        sa = a_q[35] && !za, sb = b_q[35] && !zb;
  wire [27:0] ma = za ? 28'd0 : {1'b1, a_q[26:0]};
  wire [27:0] mb = zb ? 28'd0 : {1'b1, b_q[26:0]};
  wire [35:0] mag_a = {1'b0, za ? 35'd0 : a_q[34:0]}, mag_b = {1'b0, zb ? 35'd0 : b_q[34:0]};

  localparam logic [35:0] MAXMAG = {1'b0, 8'd254, {27{1'b1}}};

  // the normalise-and-round path
  logic               nr_s;
  logic signed [10:0] nr_e;
  logic [57:0]        nr_m;
  logic [5:0]         l_q;
  logic [57:0]        m1_q;
  logic [28:0]        m2_q;   // the significand and the first bit dropped
  logic signed [10:0] e1_q, e2_q;
  logic               s1_q, s2_q, z2_q;

  function automatic logic [5:0] lzc58(input logic [57:0] m);
    lzc58 = 6'd0;
    for (int i = 0; i < 58; i++)
      if (m[i]) lzc58 = 6'(57 - i);
  endfunction

  // MUL
  logic [27:0] mula_q, mulb_q;
  logic [55:0] p_q, p2_q;
  // ADD
  logic [27:0] mx_q, my_q;
  logic [7:0]  d_q, ex_q;
  logic        sx_q, sub_q;
  logic [57:0] ma_q, mb_q;
  // DIV
  logic [28:0] rem_q;
  logic [30:0] q_q;
  logic [4:0]  cnt_q;
  // COUT
  logic signed [9:0] sh_q;
  logic [31:0] mag_q;
  logic        ovf_q;

  // ADD: Mb << 29 >> d, and whether anything was shifted out
  logic [57:0] mb_al;
  logic        sticky;
  always_comb begin
    logic [57:0] wide;
    logic [27:0] mask;
    wide  = {1'b0, my_q, 29'd0};
    mb_al = d_q >= 8'd58 ? 58'd0 : wide >> d_q;
    mask  = '0;
    for (int i = 0; i < 28; i++)
      if (32'(d_q) > 29 + i) mask[i] = 1'b1;
    sticky = |(my_q & mask);
  end

  // COUT, float: the significand rounded to 24 bits
  wire [24:0] f_sig = {1'b0, ma[27:4]} + 25'(ma[3]);   // bit 23: the hidden 1
  /* verilator lint_off UNUSEDSIGNAL */
  wire        f_hidden = f_sig[23];
  /* verilator lint_on UNUSEDSIGNAL */
  wire [8:0]  f_e   = {1'b0, ea} + 9'(f_sig[24]);

  // COUT, int and 16.16: the significand rounded to 24 bits as for float (type
  // 3: kept), then |a| << sh truncated toward zero, sh = Ea - 154 (+16)
  // (errata #26)
  wire [28:0]  co_m = type_q == 2'd3 ? {1'b0, ma} : {f_sig, 4'd0};
  logic [31:0] co_mag;
  logic        co_ovf;
  always_comb begin
    logic [5:0]  r;
    logic [35:0] wide;
    co_mag = '0;
    co_ovf = 1'b0;
    r = 6'(-sh_q);
    wide = '0;
    if (sh_q > 10'sd4) begin
      co_ovf = 1'b1;
    end else if (sh_q >= 10'sd0) begin
      wide   = 36'(co_m) << sh_q[2:0];
      co_mag = wide[31:0];
      co_ovf = wide[35:32] != '0 || (wide[31] && !(sa && wide[30:0] == '0));
    end else if (sh_q > -10'sd29) begin
      co_mag = 32'(co_m >> r);
    end
  end

  always_ff @(posedge clk_i) begin
    done_o <= 1'b0;
    exc_o  <= 1'b0;
    case (st_q)
      F_IDLE: begin
        if (start_i) begin
          op_q   <= op_i;
          type_q <= type_i;
          a_q    <= a_i;
          b_q    <= b_i;
          w_q    <= w_i;
          st_q   <= F_PRE;
        end
      end

      F_PRE: begin
        case (op_q)
          OP_MUL: begin
            if (za || zb) begin
              r_o <= '0;
              done_o <= 1'b1;
              st_q <= F_IDLE;
            end else begin
              mula_q <= ma;
              mulb_q <= mb;
              nr_s   <= sa ^ sb;
              nr_e   <= 11'(ea) + 11'(eb) - 11'sd126;
              st_q   <= F_MUL1;
            end
          end
          OP_ADD: begin
            // the larger magnitude first
            if (mag_a >= mag_b) begin
              mx_q <= ma; my_q <= mb; ex_q <= ea; sx_q <= sa;
              d_q  <= ea - eb;
            end else begin
              mx_q <= mb; my_q <= ma; ex_q <= eb; sx_q <= sb;
              d_q  <= eb - ea;
            end
            sub_q <= sa != sb;
            st_q  <= F_ADD1;
          end
          OP_DIV: begin
            if (zb) begin
              r_o <= za ? 36'd0 : MAXMAG | {sa ^ sb, 35'd0};
              exc_o <= 1'b1;
              done_o <= 1'b1;
              st_q <= F_IDLE;
            end else if (za) begin
              r_o <= '0;
              done_o <= 1'b1;
              st_q <= F_IDLE;
            end else begin
              rem_q <= {1'b0, ma};
              q_q   <= '0;
              cnt_q <= 5'd30;
              nr_s  <= sa ^ sb;
              nr_e  <= 11'(ea) - 11'(eb) + 11'sd127;
              st_q  <= F_DIV;
            end
          end
          OP_CIN: begin
            if (type_q == 2'd2) begin
              // float: zero and denormals to zero; infinities and NaNs saturate
              if (w_q[30:23] == 8'd0) begin
                r_o <= '0;
              end else if (w_q[30:23] == 8'hff) begin
                r_o <= MAXMAG | {w_q[31], 35'd0};
                exc_o <= 1'b1;
              end else begin
                r_o <= {w_q[31], w_q[30:23], w_q[22:0], 4'd0};
              end
              done_o <= 1'b1;
              st_q <= F_IDLE;
            end else begin
              nr_s <= w_q[31];
              nr_m <= {26'd0, w_q[31] ? -w_q : w_q} << 26;
              nr_e <= type_q == 2'd1 ? 11'sd142 : 11'sd158;
              st_q <= F_N1;
            end
          end
          default: begin   // OP_COUT
            if (za) begin
              w_o <= '0;
              done_o <= 1'b1;
              st_q <= F_IDLE;
            end else if (type_q == 2'd2) begin
              if (f_e > 9'd254) begin
                w_o <= {sa, 31'h7f7f_ffff};
                exc_o <= 1'b1;
              end else begin
                w_o <= {sa, f_e[7:0], f_sig[22:0]};
              end
              done_o <= 1'b1;
              st_q <= F_IDLE;
            end else begin
              sh_q <= 10'(ea) - 10'sd154 + (type_q == 2'd1 ? 10'sd16 : 10'sd0);
              st_q <= F_CO1;
            end
          end
        endcase
      end

      // ---- MUL: the product, two clocks for the multiplier's pipeline
      F_MUL1: begin
        p_q  <= mula_q * mulb_q;
        st_q <= F_MUL2;
      end
      F_MUL2: begin
        p2_q <= p_q;
        st_q <= F_MUL3;
      end
      F_MUL3: begin
        nr_m <= {p2_q, 2'b00};
        st_q <= F_N1;
      end

      // ---- ADD
      F_ADD1: begin
        ma_q <= {1'b0, mx_q, 29'd0};
        mb_q <= mb_al | 58'(sticky);
        st_q <= F_ADD2;
      end
      F_ADD2: begin
        nr_m <= sub_q ? ma_q - mb_q : ma_q + mb_q;
        nr_e <= 11'(ex_q) + 11'sd1;
        nr_s <= sx_q;
        st_q <= F_N1;
      end

      // ---- DIV: one quotient bit a clock
      F_DIV: begin
        logic ge;
        ge = rem_q >= {1'b0, mb};   // b_q is held through the division
        q_q   <= {q_q[29:0], ge};
        rem_q <= (ge ? rem_q - {1'b0, mb} : rem_q) << 1;
        cnt_q <= cnt_q - 5'd1;
        if (cnt_q == '0) st_q <= F_DIV2;
      end
      F_DIV2: begin
        nr_m <= {q_q, 27'd0};
        st_q <= F_N1;
      end

      // ---- normalise and round
      F_N1: begin
        l_q  <= lzc58(nr_m);
        m1_q <= nr_m;
        e1_q <= nr_e;
        s1_q <= nr_s;
        st_q <= F_N2;
      end
      F_N2: begin
        m2_q <= 29'((m1_q << l_q) >> 29);
        e2_q <= e1_q - 11'(l_q);
        s2_q <= s1_q;
        z2_q <= m1_q == '0;
        st_q <= F_N3;
      end
      F_N3: begin
        logic [28:0] sig;
        logic signed [10:0] e;
        sig = {1'b0, m2_q[28:1]} + 29'(m2_q[0]);
        e = e2_q;
        if (sig[28]) begin
          sig = sig >> 1;
          e = e + 11'sd1;
        end
        if (z2_q || e < 11'sd1) begin
          r_o <= '0;
        end else if (e > 11'sd254) begin
          r_o <= MAXMAG | {s2_q, 35'd0};
          exc_o <= 1'b1;
        end else begin
          r_o <= {s2_q, e[7:0], sig[26:0]};
        end
        done_o <= 1'b1;
        st_q <= F_IDLE;
      end

      // ---- COUT, int and 16.16
      F_CO1: begin
        mag_q <= co_mag;
        ovf_q <= co_ovf;
        st_q  <= F_CO2;
      end
      default: begin   // F_CO2
        if (ovf_q) begin
          w_o <= sa ? 32'h8000_0000 : 32'h7fff_ffff;
          exc_o <= 1'b1;
        end else begin
          w_o <= sa ? -mag_q : mag_q;
        end
        done_o <= 1'b1;
        st_q <= F_IDLE;
      end
    endcase
    if (rst_i) begin
      st_q   <= F_IDLE;
      done_o <= 1'b0;
      exc_o  <= 1'b0;
    end
  end

endmodule
