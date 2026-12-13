// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// One edge of a quad, walked one scan line per step (gx-spec 3.4, 3.5).  The
// engine runs four, and a row's span is the union of what the active edges
// give: with at most two active edges (the classifier sees to that), that is
// the span between them.
//
// With the edge's ends ordered so that ya <= yb, dx = xb - xa, k = y - ya:
//
//   OVERLAP, |dx| <= dy (one pixel a row): the balanced line,
//     x = xa + floor((2k dx + dy) / 2dy)              (ties round right)
//   OVERLAP, |dx| > dy (a run of pixels a row): the columns u = 0..|dx|
//     from xa whose row rounds to k,
//     ceil((2k-1)|dx| / 2dy) <= u <= ceil((2k+1)|dx| / 2dy) - 1
//                                                       (ties round down)
//   OVERLAP, dy = 0: the whole edge, on its row.
//   NONOVERLAP, rows ya <= y < yb: lo = xa + ceil(k dx / dy), hi = lo - 1:
//     the span runs from the left edge's lo up to the right edge's lo - 1.
//
// Each is floor((A + k B) / D) with A, B >= 0 (mirrored for dx < 0), kept as
// a quotient and a remainder: one division at the start (16 clocks), then
// per row two adds side by side (r + B mod D, r + B mod D - D) and a select.
// The row's extent comes out two clocks after a step.  Set-up takes 20
// clocks: order the ends, measure the edge, divide, set up the stepper.
//
//   x-major:   D = 2dy, B = 2|dx|, n = ceil((2k+1)|dx| / 2dy), from |dx| / 2dy
//   y-major:   D = 2dy, B = 2|dx|, A = dy (dx >= 0) or dy - 1 (dx < 0)
//   NONOVERLAP: D = dy, B = |dx|,  A = dy - 1 (dx >= 0) or 0 (dx < 0)
//
// Coordinates are within [-2^14, 2^14 - 1] (the classifier refuses others).

module gxe_edge (
    input  logic               clk_i,
    input  logic               rst_i,

    input  logic               start_i,
    input  logic signed [15:0] xa_i, ya_i, xb_i, yb_i,
    input  logic               overlap_i,
    input  logic signed [15:0] y0_i,      // the first row the engine walks
    input  logic               step_i,    // next row

    output logic               ready_o,   // outputs are for the current row
    output logic               act_o,
    output logic signed [15:0] lo_o,
    output logic signed [15:0] hi_o
);

  logic signed [15:0] xa_q, ya_q, yb_q, xb_q, yc_q;
  logic        neg_q, ov_q, horiz_q, xmaj_q;
  logic [15:0] adx_q, dy_q;
  logic [16:0] d_q;                // D
  logic [16:0] n_q, bprev_q;       // quotient (x-major: b(k) and b(k-1))
  logic [16:0] r_q;                // remainder, < D
  logic [16:0] bq_q, br_q;         // B / D, B mod D
  logic [16:0] bq1_q;              // B / D + 1
  logic signed [17:0] brd_q;       // B mod D - D (< 0)

  // the division |dx| / dv, restoring, one bit a clock
  logic [16:0] dv_q, rem_q;
  logic [15:0] quo_q;
  logic [4:0]  cnt_q;
  logic        go_q, div_q, done_q, rdy_q;

  wire [17:0] rem_sh = {rem_q, quo_q[15]};
  wire [17:0] rem_sub = rem_sh - {1'b0, dv_q};

  always_ff @(posedge clk_i) begin
    logic signed [16:0] dx;
    logic [15:0] adx, dy;
    logic [16:0] r1, q1;
    logic signed [17:0] rd;
    go_q <= 1'b0;
    if (start_i) begin
      // the ends in row order; the rest the next clock (for timing)
      if (ya_i > yb_i) begin
        xa_q <= xb_i; ya_q <= yb_i; xb_q <= xa_i; yb_q <= ya_i;
      end else begin
        xa_q <= xa_i; ya_q <= ya_i; xb_q <= xb_i; yb_q <= yb_i;
      end
      ov_q   <= overlap_i;
      yc_q   <= y0_i;
      go_q   <= 1'b1;
      div_q  <= 1'b0;
      done_q <= 1'b0;
      cnt_q  <= '0;
    end else if (go_q) begin
      dx  = 17'(xb_q) - 17'(xa_q);
      adx = dx[16] ? 16'(-dx) : dx[15:0];
      dy  = 16'(yb_q - ya_q);
      neg_q   <= dx[16];
      adx_q   <= adx;
      dy_q    <= dy;
      horiz_q <= dy == 16'd0;
      xmaj_q  <= adx > dy;
      d_q     <= ov_q ? {dy, 1'b0} : {1'b0, dy};
      dv_q    <= ov_q ? {dy, 1'b0} : {1'b0, dy};
      rem_q   <= '0;
      quo_q   <= adx;
      cnt_q   <= '0;
      div_q   <= dy != 16'd0;
      done_q  <= dy == 16'd0;
      n_q     <= '0;
      r_q     <= '0;
      bprev_q <= '0;
      bq_q    <= '0;
      br_q    <= '0;
      bq1_q   <= '0;
      brd_q   <= '0;
    end else if (div_q) begin
      if (!rem_sub[17]) begin
        rem_q <= rem_sub[16:0];
        quo_q <= {quo_q[14:0], 1'b1};
      end else begin
        rem_q <= rem_sh[16:0];
        quo_q <= {quo_q[14:0], 1'b0};
      end
      cnt_q <= cnt_q + 5'd1;
      if (cnt_q == 5'd15) div_q <= 1'b0;
      if (cnt_q == 5'd15) done_q <= 1'b1;
      // the last bit lands in rem_q/quo_q this clock: set up the stepper next
    end else if (done_q && !horiz_q && cnt_q == 5'd16) begin
      q1 = {1'b0, quo_q};
      r1 = rem_q;
      cnt_q <= 5'd17;
      if (ov_q) begin
        // per row: 2|dx| / 2dy
        if (r1 >= {1'b0, dy_q}) begin
          bq_q <= {q1[15:0], 1'b1};
          br_q <= {r1[15:0], 1'b0} - {dy_q, 1'b0};
        end else begin
          bq_q <= {q1[15:0], 1'b0};
          br_q <= {r1[15:0], 1'b0};
        end
        if (xmaj_q) begin
          // b(0) = floor((|dx| + 2dy - 1) / 2dy)
          n_q <= q1 + ((r1 != 0) ? 17'd1 : 17'd0);
          r_q <= (r1 != 0) ? r1 - 17'd1 : {dy_q, 1'b0} - 17'd1;
        end else begin
          n_q <= '0;
          r_q <= neg_q ? {1'b0, dy_q} - 17'd1 : {1'b0, dy_q};
        end
      end else begin
        bq_q <= q1;
        br_q <= r1;
        n_q  <= '0;
        r_q  <= neg_q ? 17'd0 : {1'b0, dy_q} - 17'd1;
      end
    end else if (cnt_q == 5'd17) begin
      // the step's other operands
      bq1_q <= bq_q + 17'd1;
      brd_q <= $signed({1'b0, br_q}) - $signed({1'b0, d_q});
      cnt_q <= 5'd18;
    end else if (step_i) begin
      yc_q <= yc_q + 16'sd1;
      if (yc_q >= ya_q && yc_q < yb_q && !horiz_q) begin   // k -> k + 1, within the edge
        bprev_q <= n_q;
        rd = $signed({1'b0, r_q}) + brd_q;     // r + (B mod D) - D
        if (!rd[17]) begin
          r_q <= rd[16:0];
          n_q <= n_q + bq1_q;
        end else begin
          r_q <= r_q + br_q;
          n_q <= n_q + bq_q;
        end
      end
    end
    if (rst_i) begin
      go_q   <= 1'b0;
      div_q  <= 1'b0;
      done_q <= 1'b0;
      cnt_q  <= '0;
    end
  end

  // ---- this row's extent: offsets, then coordinates ------------------------------
  wire stepper_ok = horiz_q || cnt_q == 5'd18;

  logic [16:0] u0_q, u1_q;
  logic        act_q, rdy1_q;

  always_ff @(posedge clk_i) begin
    logic [16:0] nm1;
    nm1 = n_q - 17'd1;
    if (xmaj_q && ov_q) begin
      u0_q <= bprev_q;
      u1_q <= nm1 > {1'b0, adx_q} ? {1'b0, adx_q} : nm1;
    end else if (!ov_q) begin
      // NONOVERLAP: lo = xa +- n, hi = lo - 1
      u0_q <= neg_q ? n_q + 17'd1 : n_q;
      u1_q <= neg_q ? n_q : nm1;
    end else begin
      u0_q <= n_q;
      u1_q <= n_q;
    end
    if (horiz_q) act_q <= ov_q && yc_q == ya_q;
    else         act_q <= yc_q >= ya_q && (ov_q ? yc_q <= yb_q : yc_q < yb_q);
    rdy1_q <= done_q && stepper_ok && !start_i;
    if (rst_i || start_i) rdy1_q <= 1'b0;
  end

  always_ff @(posedge clk_i) begin
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [17:0] lo, hi;     // in range: only 15:0 matter
    /* verilator lint_on UNUSEDSIGNAL */
    if (neg_q) begin
      lo = 18'(xa_q) - 18'(u1_q);
      hi = 18'(xa_q) - 18'(u0_q);
    end else begin
      lo = 18'(xa_q) + 18'(u0_q);
      hi = 18'(xa_q) + 18'(u1_q);
    end
    if (horiz_q) begin
      lo = 18'(xa_q < xb_q ? xa_q : xb_q);
      hi = 18'(xa_q < xb_q ? xb_q : xa_q);
    end
    lo_o  <= 16'(lo);
    hi_o  <= 16'(hi);
    act_o <= act_q;
    rdy_q <= rdy1_q && !start_i;
    if (rst_i || start_i) rdy_q <= 1'b0;
  end

  assign ready_o = rdy_q;

endmodule
