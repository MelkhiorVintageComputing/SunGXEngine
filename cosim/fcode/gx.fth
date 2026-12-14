\ SPDX-License-Identifier: GPL-2.0-only
\
\ FCode PROM for an SBus GX (cgsix) in QEMU's SPARCstation 5, at any of
\ cosim/fcode/mode.py's display modes and 1, 2, 4 or 8 MiB of VRAM: the card
\ the SunGXEngine can be as a single-chip GX (FBC_REV 11).  Sun's TurboGX
\ PROMs know their own boards' modes only.
\
\ After SBusFPGA's cg6.fth and fbc_init.fth (Romain Dolbeau, GPL-2.0),
\ themselves after OpenBIOS's cgthree driver.  The register set-up follows
\ what the TurboGX+ PROM (501-2253) does, as `make traces` records it; the
\ properties are those it creates (SunOS's cgsix driver reads width,
\ height, linebytes, vmsize, dblbuf and the timing).  Built by
\ cosim/fcode/Makefile, with params.fth from mode.py.
\
\ Numbers are hexadecimal throughout.

fcode-version2
hex
fload params.fth

my-address constant my-sbus-address
my-space   constant my-sbus-space

\ The GX's SBus map (SunOS's cg6reg.h)
200000 constant gx-off-dac
300000 constant gx-off-fhc            \ FHC; the THC at + 1000
700000 constant gx-off-fbc            \ FBC; the TEC at + 1000
800000 constant gx-off-fb
gx-width gx-height * constant /gx-fb  \ what the console maps: one screen

: gx-map ( off size -- virt )
  >r my-sbus-address + my-sbus-space r> " map-in" $call-parent
;
: gx-unmap ( virt size -- )
  " map-out" $call-parent
;

-1 value dac-virt
-1 value fhc-virt
-1 value fbc-virt
-1 value fb-virt

: dac! ( val off -- )  dac-virt + l! ;
: fhc! ( val off -- )  fhc-virt + l! ;
: fhc@ ( off -- val )  fhc-virt + l@ ;
: thc! ( val off -- )  1000 + fhc! ;
: fbc! ( val off -- )  fbc-virt + l! ;
: fbc@ ( off -- val )  fbc-virt + l@ ;

: map-regs ( -- )
  gx-off-dac 2000 gx-map to dac-virt
  gx-off-fhc 2000 gx-map to fhc-virt
  gx-off-fbc 2000 gx-map to fbc-virt
;
: unmap-regs ( -- )
  dac-virt 2000 gx-unmap  -1 to dac-virt
  fhc-virt 2000 gx-unmap  -1 to fhc-virt
  fbc-virt 2000 gx-unmap  -1 to fbc-virt
;

\
\ DAC (Bt458): address 0, colour map 4, control 8, overlay c; data in the
\ top byte
\

: dac-addr! ( index -- )  18 << 0 dac! ;
: dac-ctl! ( val index -- )  dac-addr! 18 << 8 dac! ;
: overlay! ( r g b index -- )
  dac-addr!  rot 18 << c dac!  swap 18 << c dac!  18 << c dac!
;

external

: color! ( r g b index -- )
  dac-addr!  rot 18 << 4 dac!  swap 18 << 4 dac!  18 << 4 dac!
;

headerless

\
\ Set-up, at probe time whether or not the GX becomes the console, as
\ Sun's PROMs do
\

: gx-init-video ( -- )
  000d327e 94 thc!                     \ STRAP: 8 pixels a load clock
  00017300 90 thc!                     \ the delay value
  1310 818 thc!  0390 818 thc!         \ HCMISC: reset; sync on, video off
  8000 0 fhc!  1ff 0 fhc!              \ FHC.CONFIG: reset
  0 fhc@ fff00000 and 101ff or gx-wcode a << or 0 fhc!
  ffe0ffe0 8fc thc!                    \ the cursor off screen
  gx-qvss c0 thc!  gx-qvse c4 thc!  gx-qvds c8 thc!  gx-qvde cc thc!
  gx-qhss a0 thc!  gx-qhse a4 thc!  gx-qhds a8 thc!  gx-qhde b0 thc!
  gx-qhsedvs ac thc!
  gx-dblbuf if 020d327e 94 thc! then   \ STRAP.TWO_BUFFERS
  0393 818 thc!
;

: gx-init-dac ( -- )
  ff 4 dac-ctl!  0 5 dac-ctl!  43 6 dac-ctl!  0 7 dac-ctl!
  ff ff ff 0 color!                    \ background white
  0 0 0 ff color!                      \ foreground black
  64 41 b4 1 color!                    \ Sun blue
  ff ff ff 1 overlay!  0 0 0 2 overlay!  0 0 0 3 overlay!
;

: gx-init-fbc ( -- )
  ffffffff 10 fbc!                     \ STATUS
  0 1004 fbc!                          \ TEC CLIPCHECK
  0 8 fbc!                             \ CLIPCHECK
  0 c0 fbc!  0 c4 fbc!                 \ OFFX, OFFY
  0 d0 fbc!  0 d4 fbc!                 \ AUTOINCX, AUTOINCY
  0 e0 fbc!  0 e4 fbc!                 \ CLIPMINX, CLIPMINY
  ff 100 fbc!  0 104 fbc!              \ FCOLOR, BCOLOR
  a9806c60 108 fbc!                    \ RASTEROP
  ff 10c fbc!  ffffffff 110 fbc!       \ PLANEMASK, PIXELMASK
  0 11c fbc!                           \ PATTALIGN
  140 120 do ffffffff i fbc! 4 +loop   \ PATTERN0-7
  00229540 4 fbc!                      \ MISC
  gx-width 1- f0 fbc!  gx-height 1- f4 fbc!
;

: gx-init ( -- )
  map-regs
  gx-init-video gx-init-dac gx-init-fbc
  0793 818 thc!                        \ HCMISC: video on
  unmap-regs
;

\
\ The console: fb8 draws the characters into VRAM; the FBC clears and
\ scrolls (SBusFPGA's fbc_init.fth)
\

ff constant fground-color
00 constant bground-color

: fbc-busy-wait ( -- )  begin 10 fbc@ 10000000 and 0= until ;  \ STATUS.BUSY
: fbc-draw-wait ( -- )  begin 14 fbc@ 20000000 and 0= until ;  \ DRAWSTATUS.FULL
: fbc-blit-wait ( -- )  begin 18 fbc@ 20000000 and 0= until ;  \ BLITSTATUS.FULL

: >pixel ( cx cy -- px py )
  swap char-width * window-left +  swap char-height * window-top +
;

: fbc-rect-fill ( x0 y0 x1 y1 color -- )
  fbc-busy-wait
  100 fbc!                             \ FCOLOR
  a980ff00 108 fbc!  00220000 4 fbc!
  2swap 904 fbc! 900 fbc!  904 fbc! 900 fbc!   \ IRECTABSY/X twice
  fbc-draw-wait fbc-busy-wait
  fground-color 100 fbc!
;

: fbc-blit ( cx0 cy0 cx1 cy1 cx2 cy2 cx3 cy3 -- )
  fbc-busy-wait
  a980cccc 108 fbc!  00220000 4 fbc!
  >pixel 1- b4 fbc! 1- b0 fbc!         \ Y3, X3
  >pixel a4 fbc! a0 fbc!               \ Y2, X2
  >pixel 1- 94 fbc! 1- 90 fbc!         \ Y1, X1
  >pixel 84 fbc! 80 fbc!               \ Y0, X0
  fbc-blit-wait fbc-busy-wait
;

: fbc-char-fill ( cx0 cy0 cx1 cy1 -- )
  2swap >pixel 2swap >pixel bground-color fbc-rect-fill
;

: fbc-erase-screen ( -- )
  0 0 gx-width 1- gx-height 1- bground-color fbc-rect-fill
;

: fbc-delete-lines ( n -- )
  dup #lines < if
    >r
    0 line# r@ + #columns #lines
    0 line# #columns #lines r@ - line#
    r@ + #lines < if fbc-blit else 2drop 2drop 2drop 2drop then
    0 #lines r> - #columns #lines fbc-char-fill
  else
    0 swap #lines swap - #columns #lines fbc-char-fill
  then
;

: fbc-insert-lines ( n -- )
  dup #lines < if
    >r
    0 line# #columns #lines r@ -
    0 line# r@ + #columns #lines
    fbc-blit
    0 line# #columns line# r> + fbc-char-fill
  else
    0 swap line# swap #columns swap line# swap + fbc-char-fill
  then
;

\ fb8 writes VRAM itself: let the FBC finish first
: gx-blink-screen ( -- ) ;
: gx-reset-screen ( -- ) ;
: gx-draw-char ( -- )  fbc-busy-wait fb8-draw-character ;
: gx-toggle-cursor ( -- )  fbc-busy-wait fb8-toggle-cursor ;
: gx-invert-screen ( -- )  fbc-busy-wait fb8-invert-screen ;
: gx-insert-characters ( -- )  fbc-busy-wait fb8-insert-characters ;
: gx-delete-characters ( -- )  fbc-busy-wait fb8-delete-characters ;

: gx-install ( -- )
  dac-virt -1 = if
    map-regs
    gx-off-fb /gx-fb gx-map to fb-virt
    fb-virt to frame-buffer-adr
    default-font set-font
    frame-buffer-adr encode-int " address" property
    gx-width gx-height over char-width / over char-height / fb8-install
    ['] gx-blink-screen      is blink-screen
    ['] gx-reset-screen      is reset-screen
    ['] gx-draw-char         is draw-character
    ['] gx-toggle-cursor     is toggle-cursor
    ['] gx-invert-screen     is invert-screen
    ['] gx-insert-characters is insert-characters
    ['] gx-delete-characters is delete-characters
    ['] fbc-erase-screen     is erase-screen
    ['] fbc-delete-lines     is delete-lines
    ['] fbc-insert-lines     is insert-lines
  then
;

: gx-remove ( -- )
  dac-virt -1 <> if
    unmap-regs
    fb-virt /gx-fb gx-unmap  -1 to fb-virt
    -1 to frame-buffer-adr
    " address" delete-attribute
  then
;

\
\ The node
\

: gx-properties ( -- )
  my-sbus-address my-sbus-space encode-phys 1000000 encode-int encode+ " reg" property
  39 encode-int 0 encode-int encode+ " intr" property
  gx-width encode-int " width" property
  gx-height encode-int " height" property
  gx-width encode-int " awidth" property
  gx-width encode-int " linebytes" property
  8 encode-int " depth" property
  gx-vmsize encode-int " vmsize" property
  gx-dblbuf encode-int " dblbuf" property
  b encode-int " chiprev" property
  0 encode-int " boardrev" property
  0 encode-int " montype" property
  gx-pixfreq encode-int " pixfreq" property
  gx-hfreq encode-int " hfreq" property
  gx-vfreq encode-int " vfreq" property
  gx-hfporch encode-int " hfporch" property
  gx-hsync encode-int " hsync" property
  gx-hbporch encode-int " hbporch" property
  gx-vfporch encode-int " vfporch" property
  gx-vsync encode-int " vsync" property
  gx-vbporch encode-int " vbporch" property
  /gx-fb encode-int " fbmapped" property
  " cgsix" encode-string " emulation" property
  " ISO8859-1" encode-string " character-set" property
;

: gx-probe ( -- )
  gx-properties
  gx-init
  ['] gx-install is-install
  ['] gx-remove is-remove
;

" cgsix" device-name
" display" device-type
" SunGXEngine,gx" model
gx-probe

end0
