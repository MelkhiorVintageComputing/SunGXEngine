// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// SunGXEngine constants and types.
//
// Register offsets and bit positions are written by hand from
// Inputs/doc/SunGX_Analysis/spec/gx-registers.yaml; the layout_ tests check
// them against generated/gx-registers.json through tb_top's layout_vals
// output.  Offsets are byte offsets inside their block (gx-spec 8.1).
//
// Bit numbering is the spec's: bit 31 is the MSB (gx-spec 1.1).

package gxe_pkg;

  /* verilator lint_off UNUSEDPARAM */

  // ---- FBC (FBC/TEC slave, +0x0000) ------------------------------------------
  localparam logic [11:0] FBC_CONFIG     = 12'h000;
  localparam logic [11:0] FBC_MISC       = 12'h004;
  localparam logic [11:0] FBC_CLIPCHECK  = 12'h008;
  localparam logic [11:0] FBC_STATUS     = 12'h010;
  localparam logic [11:0] FBC_DRAWSTATUS = 12'h014;
  localparam logic [11:0] FBC_BLITSTATUS = 12'h018;
  localparam logic [11:0] FBC_FONT       = 12'h01c;
  localparam logic [11:0] FBC_X0         = 12'h080;   // X(n) = X0 + 0x10 n
  localparam logic [11:0] FBC_Y0         = 12'h084;
  localparam logic [11:0] FBC_Z0         = 12'h088;
  localparam logic [11:0] FBC_COLOR0     = 12'h08c;
  localparam logic [11:0] FBC_RASTEROFFX = 12'h0c0;
  localparam logic [11:0] FBC_RASTEROFFY = 12'h0c4;
  localparam logic [11:0] FBC_AUTOINCX   = 12'h0d0;
  localparam logic [11:0] FBC_AUTOINCY   = 12'h0d4;
  localparam logic [11:0] FBC_CLIPMINX   = 12'h0e0;
  localparam logic [11:0] FBC_CLIPMINY   = 12'h0e4;
  localparam logic [11:0] FBC_CLIPMAXX   = 12'h0f0;
  localparam logic [11:0] FBC_CLIPMAXY   = 12'h0f4;
  localparam logic [11:0] FBC_FCOLOR     = 12'h100;
  localparam logic [11:0] FBC_BCOLOR     = 12'h104;
  localparam logic [11:0] FBC_RASTEROP   = 12'h108;
  localparam logic [11:0] FBC_PLANEMASK  = 12'h10c;
  localparam logic [11:0] FBC_PIXELMASK  = 12'h110;
  localparam logic [11:0] FBC_PATTALIGN  = 12'h11c;
  localparam logic [11:0] FBC_PATTERN0   = 12'h120;   // PATTERN(n) = + 4 n
  // Indexed vertex ports (gx-spec 3.2): 0x800 + 0x40 object + 0x10 REL + coord.
  localparam logic [11:0] FBC_IPOINT     = 12'h800;
  localparam logic [11:0] FBC_ILINE      = 12'h840;
  localparam logic [11:0] FBC_ITRI       = 12'h880;
  localparam logic [11:0] FBC_IQUAD      = 12'h8c0;
  localparam logic [11:0] FBC_IRECT      = 12'h900;
  localparam logic [11:0] FBC_IREL       = 12'h010;

  // MISC (gx-spec 3.12, 3.2; 2-bit fields: 0 = unchanged)
  localparam int MISC_BLIT_SRC_CHK = 20;
  localparam int MISC_VBLANK       = 19;
  localparam int MISC_DATA         = 17;
  localparam int MISC_DRAW         = 15;
  localparam int MISC_BWRITE0      = 13;
  localparam int MISC_BWRITE1      = 11;
  localparam int MISC_BREAD        = 9;
  localparam int MISC_BDISP        = 7;
  localparam int MISC_INDEX_MOD    = 6;
  localparam int MISC_INDEX        = 4;

  localparam logic [1:0] BLIT_EXCLUDE = 2'd1;
  localparam logic [1:0] BLIT_INCLUDE = 2'd2;
  localparam logic [1:0] DATA_COLOR8  = 2'd1;
  localparam logic [1:0] DATA_COLOR1  = 2'd2;
  localparam logic [1:0] DATA_HRMONO  = 2'd3;
  localparam logic [1:0] DRAW_RENDER  = 2'd1;
  localparam logic [1:0] DRAW_PICK    = 2'd2;
  localparam logic [1:0] BWRITE_EN    = 2'd1;
  localparam logic [1:0] BWRITE_DIS   = 2'd2;
  localparam logic [1:0] BUF_1        = 2'd2;   // BREAD, BDISP: buffer 1

  // STATUS / DRAWSTATUS / BLITSTATUS (gx-spec 3.3)
  localparam int ST_EXCEPTION     = 31;   // ACC_CLEAR on writes
  localparam int ST_TEC_EXCEPTION = 30;
  localparam int ST_FULL          = 29;
  localparam int ST_BUSY          = 28;
  localparam int ST_UNSUPP_ATTR   = 25;
  localparam int ST_HRMONO        = 24;
  localparam int ST_ACC_OVERFLOW  = 21;
  localparam int ST_ACC_PICK      = 20;
  localparam int ST_TEC_HIDDEN    = 18;
  localparam int ST_TEC_INTERSECT = 17;
  localparam int ST_TEC_VISIBLE   = 16;
  localparam int ST_BLIT_HW       = 15;
  localparam int ST_BLIT_SW       = 14;
  localparam int ST_BLIT_SRC_HID  = 13;
  localparam int ST_BLIT_SRC_INT  = 12;
  localparam int ST_BLIT_SRC_VIS  = 11;
  localparam int ST_BLIT_DST_HID  = 10;
  localparam int ST_BLIT_DST_INT  = 9;
  localparam int ST_BLIT_DST_VIS  = 8;
  localparam int ST_DRAW_HW       = 4;
  localparam int ST_DRAW_SW       = 3;
  localparam int ST_DRAW_HID      = 2;
  localparam int ST_DRAW_INT      = 1;
  localparam int ST_DRAW_VIS      = 0;

  // RASTEROP (gx-spec 3.9)
  localparam int ROP_PLANE = 30;
  localparam int ROP_PIXEL = 28;
  localparam int ROP_PATT  = 26;
  localparam int ROP_POLYG = 24;
  localparam int ROP_ATTR  = 22;
  localparam int ROP_RAST  = 17;
  localparam int ROP_PLOT  = 16;
  localparam int ROP_ROP11 = 12;
  localparam int ROP_ROP10 = 8;
  localparam int ROP_ROP01 = 4;
  localparam int ROP_ROP00 = 0;

  localparam logic [1:0] SEL_ZEROES       = 2'd1;
  localparam logic [1:0] SEL_ONES         = 2'd2;
  localparam logic [1:0] SEL_MASK         = 2'd3;
  localparam logic [1:0] POLYG_OVERLAP    = 2'd1;
  localparam logic [1:0] POLYG_NONOVERLAP = 2'd2;
  localparam logic [1:0] ATTR_UNSUPP      = 2'd1;
  localparam logic [1:0] ATTR_SUPP        = 2'd2;

  // PATTALIGN
  localparam int PATT_ALIGNX = 16;
  localparam int PATT_ALIGNY = 0;

  // ---- TEC (FBC/TEC slave, +0x1000) ------------------------------------------
  localparam logic [11:0] TEC_MV_MATRIX  = 12'h000;
  localparam logic [11:0] TEC_CLIPCHECK  = 12'h004;
  localparam logic [11:0] TEC_VDC_MATRIX = 12'h008;
  // single-chip only, read: THC state in the TEC page, for DGA clients
  // (XGL's GxRegs.h, errata #27)
  localparam logic [11:0] TEC_LINECOUNT  = 12'h09c;   // the current line
  localparam logic [11:0] TEC_VDS        = 12'h0c8;   // THC Q_VDS
  localparam logic [11:0] TEC_COMMAND0   = 12'h010;
  localparam logic [11:0] TEC_DATA0      = 12'h100;
  localparam int VDC_TYPE = 13;                 // 15:13
  localparam logic [2:0] VDC_TYPE_INTERNAL1 = 3'd5;

  // ---- FHC (system slave, +0x100000) ------------------------------------------
  localparam logic [11:0] FHC_CONFIG = 12'h000;
  localparam int CFG_FBID          = 24;   // 31:24
  localparam int CFG_REV           = 20;   // 23:20
  localparam int CFG_FROP_DISABLE  = 19;
  localparam int CFG_ROW_DISABLE   = 18;
  localparam int CFG_SRC_DISABLE   = 17;
  localparam int CFG_DST_DISABLE   = 16;
  localparam int CFG_RESET         = 15;
  localparam int CFG_LITTLE_ENDIAN = 13;
  localparam int CFG_RES           = 11;   // 12:11
  localparam int CFG_CPU           = 9;    // 10:9
  localparam int CFG_TEST          = 8;
  localparam int CFG_TEST_HI       = 4;    // 7:4
  localparam int CFG_TEST_LO       = 0;    // 3:0

  // ---- THC (system slave, +0x101000) ------------------------------------------
  localparam logic [11:0] THC_HCHS      = 12'h800;
  localparam logic [11:0] THC_HCHSDVS   = 12'h804;
  localparam logic [11:0] THC_HCHD      = 12'h808;
  localparam logic [11:0] THC_HCVS      = 12'h80c;
  localparam logic [11:0] THC_HCVD      = 12'h810;
  localparam logic [11:0] THC_HCREFRESH = 12'h814;
  localparam logic [11:0] THC_HCMISC    = 12'h818;
  localparam logic [11:0] THC_CURSOR_XY = 12'h8fc;
  localparam logic [11:0] THC_CURSORA0  = 12'h900;
  localparam logic [11:0] THC_CURSORB0  = 12'h980;

  localparam int HCMISC_REV        = 16;   // 19:16
  localparam int HCMISC_RESET      = 12;
  localparam int HCMISC_VIDEO      = 10;
  localparam int HCMISC_SYNC_      = 9;
  localparam int HCMISC_VSYNC_     = 8;
  localparam int HCMISC_SYNCEN     = 7;
  localparam int HCMISC_CURSOR_RES = 6;
  localparam int HCMISC_INTEN      = 5;
  localparam int HCMISC_INT        = 4;
  localparam int HCMISC_CYCLES     = 0;    // 3:0
  localparam logic [31:0] HCMISC_RW = 32'h0000_04ef;  // VIDEO SYNCEN CURSOR_RES INTEN CYCLES

  // Timing fields (gx-spec 6.1)
  localparam int THC_HI = 16;   // HSS, HSEDVS, HDS, VSS, VDS
  localparam int THC_LO = 0;    // HSE, CVLINE, HDE, VSE, VDE

  // ---- single-chip GX: LSC (FHC REV 5-8), TGX (REV 11); gx-spec 12.1 ---------
  // THC registers below 0x800; the Q_ timing registers count load clocks
  localparam logic [11:0] THC_SENSE_BUS = 12'h080;
  localparam logic [11:0] THC_Q_DELAY   = 12'h090;
  localparam logic [11:0] THC_STRAP     = 12'h094;
  localparam logic [11:0] THC_Q_HSS     = 12'h0a0;
  localparam logic [11:0] THC_Q_HSE     = 12'h0a4;
  localparam logic [11:0] THC_Q_HDS     = 12'h0a8;
  localparam logic [11:0] THC_Q_HSEDVS  = 12'h0ac;
  localparam logic [11:0] THC_Q_HDE     = 12'h0b0;
  localparam logic [11:0] THC_Q_VSS     = 12'h0c0;
  localparam logic [11:0] THC_Q_VSE     = 12'h0c4;
  localparam logic [11:0] THC_Q_VDS     = 12'h0c8;
  localparam logic [11:0] THC_Q_VDE     = 12'h0cc;
  localparam int STRAP_DAC_MUX = 3;              // 1: 8 pixels a load clock, 0: 4
  localparam logic [31:0] STRAP_RESET = 32'h000d_327e;   // as the TurboGX+ PROM writes it
  localparam int HCMISC_SC_DB1 = 20;             // 21:20, "DB1 mode" (dbuf.c)
  localparam int CFG_SC_WIDTH  = 10;             // 12:10: 000 1024 ... 001 1920, 101 2048
  localparam int CFG_SC_DISP   = 9;              // buffer 1 displayed
  // MISC (sundiag dbuf.c; 2-bit fields: 0 = unchanged, as the 1988 ones)
  localparam int MISC_SC_FLIP    = 25;           // 1: flip at the next vertical blank
  localparam int MISC_SC_PENDING = 24;           // reads 1 until it has happened
  localparam int MISC_SC_DBWIN   = 22;           // 23:22, stored as written
  localparam int MISC_SC_BREAD   = 12;           // 13:12
  localparam int MISC_SC_BWRITE0 = 10;           // 11:10
  localparam int MISC_SC_BWRITE1 = 8;            // 9:8

  // ---- DAC (system slave, +0x000000): Bt458 ports (gx-spec 7.1) ----------------
  localparam logic [3:0] DAC_ADDR    = 4'h0;
  localparam logic [3:0] DAC_PALETTE = 4'h4;
  localparam logic [3:0] DAC_CONTROL = 4'h8;
  localparam logic [3:0] DAC_OVERLAY = 4'hc;
  localparam int DAC_DATA = 24;   // data in bits 31:24

  // ---- card map: the system slave's window starts at card offset 0x200000 ----
  localparam logic [23:0] CARD_DAC = 24'h20_0000;
  localparam logic [23:0] CARD_FHC = 24'h30_0000;
  localparam logic [23:0] CARD_THC = 24'h30_1000;
  localparam logic [23:0] CARD_FBC = 24'h70_0000;
  localparam logic [23:0] CARD_TEC = 24'h70_1000;
  localparam logic [23:0] CARD_VRAM = 24'h80_0000;

  // ---- hardware coordinate range (gx-spec 3.1): [-2^14, 2^14 - 1] ------------
  localparam int COORD_BITS = 15;

  // ---- the front end's queues -------------------------------------------------
  // A command, as the front end hands it to the engine.  Coordinates are 16-bit:
  // vertices of an accepted DRAW or BLIT are within the hardware range, and
  // FONT's X0/X1/Y0 are saturated, which cannot move a span into the screen.
  typedef enum logic [1:0] {
    CMD_DRAW  = 2'd0,
    CMD_BLIT  = 2'd1,
    CMD_FONTW = 2'd2,
    CMD_FONTR = 2'd3
  } cmd_kind_e;

  typedef struct packed {
    logic [1:0]   kind;       // cmd_kind_e
    logic         new_attr;   // pop an attribute set first
    logic [63:0]  x;          // X3..X0, 16 bits each
    logic [63:0]  y;          // Y3..Y0
    logic [31:0]  data;       // FONT word
  } cmd_t;

  // Everything the engine reads from the attribute registers.  A new set is
  // pushed with the first command after any of them changed.
  typedef struct packed {
    logic [1:0]   data_mode;  // MISC.DATA
    logic [1:0]   bwrite;     // buffers written: [0] BWRITE0 != DISABLE,
                              // [1] BWRITE1 = ENABLE (DBUF only)
    logic         bread;      // reads from buffer 1 (BREAD = 1, DBUF only)
    logic         pick;       // MISC.DRAW = PICK: find a hit, draw nothing
    logic [31:0]  rasterop;
    logic [7:0]   fcolor;
    logic [7:0]   bcolor;
    logic [7:0]   planemask;
    logic [31:0]  pixelmask;
    logic [3:0]   alignx;
    logic [3:0]   aligny;
    logic [255:0] pattern;    // PATTERN7..PATTERN0
    logic [15:0]  clipminx;
    logic [15:0]  clipminy;
    logic [15:0]  clipmaxx;
    logic [15:0]  clipmaxy;
    logic [2:0]   res;        // the pitch: 0-3 as FHC.CONFIG.RES, 4 1920, 5 2048
  } attr_t;

  // Spelled out: Yosys cannot take $bits() of a type.  Verilator's WIDTH
  // check on the queues in gxe_fbc keeps them in step with the structs.
  localparam int CMD_W  = 2 + 1 + 64 + 64 + 32;                       // 163
  localparam int ATTR_W = 2 + 2 + 1 + 1 + 32 + 3*8 + 32 + 2*4 + 256 + 4*16 + 3; // 425

  /* verilator lint_on UNUSEDPARAM */

endpackage
