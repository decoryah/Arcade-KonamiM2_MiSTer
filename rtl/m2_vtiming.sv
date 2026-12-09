// m2_vtiming: the raster: 857 x 262 at 59.39 Hz, 640 x 240 shown from (172, 20) (the console: 15), the pixel clock (13.333 MHz) the 66.67 MHz
// machine clock divided by 5. Near MAME's konamim2 set_ntsc() (768 x 262 at 59.36 Hz, a pixel clock of 11.944 MHz), but an even
// divide: the first build's fractional clock enable (pixels 5 or 6 clocks apart) made the letters' edges jitter on the board.
// The line's the length of a TV's, with a TV's blanking: 3.5 us of front porch, 4.7 us of sync, 8 us of back porch, in which a CRT
// finds black (dividing by 6 left 6.7 us for all three, and a picture with a bright left edge went dark on a CRT)
//
// With arc (the board byte's bit 4: Hell Night's), the arcade monitor's raster, MAME's set_arcres() (684 x 416, 512 x 384 shown from
// (104, 26), a pixel clock of 16.93 MHz, 24.76 kHz, 59.52 Hz): here 673 x 416, 512 x 384 shown from (104, 26), the machine clock
// divided by 4 (16.67 MHz): 24.77 kHz and 59.53 Hz, MAME's line and frame rates within 0.1 % (684 pixels, MAME's at its own clock,
// made 58.6 Hz here: the game 1.6 % slow). 3.4 us of sync from the line's start, as above; 57 pixels (3.4 us) after the picture.
//
// The console build (M2_CONSOLE) is interlaced as a TV's picture, 262.5 lines a field: field 0 has 263 lines and its vertical sync
// starts with a line; field 1 has 262 and its sync starts half a line early, in the middle of the line before. So field 1's picture
// comes half a line later after its sync than field 0's: it is the lower rows. The picture is at the same lines in both.
module m2_vtiming (
	input  logic       clk,
	input  logic       rst,
	input  logic       arc,       // the arcade monitor's raster, not the TV's
	output logic       ce_pix,
	output logic [9:0] hpos,      // 0 .. 639 while shown (0 .. 511 with arc)
	output logic [8:0] vpos,      // 0 .. 239 while shown (0 .. 383 with arc)
	output logic       hblank,
	output logic       vblank,
	output logic       hsync,
	output logic       vsync
`ifdef M2_CONSOLE
	,
	output logic       field      // the field the raster is in (in step with vpos): 0 the upper rows', 1 the lower rows'
`endif
`ifdef VDU_P480
	,
	// (480p output, VDU_P480: each raster line as two output lines of 2142 and 2143 clocks, a pixel every 2 clocks
	// (33.33 MHz), 1071 pixels a line, 640 shown from pixel 160; the output lines 2v and 2v + 1 for the raster's line v, so a
	// field is a progressive frame, 480 lines shown (raster lines 15-254). The vertical sync is 6 output lines from the output
	// line 4 in field 0 and from 3 in field 1 (half a raster line early, as the interlaced sync): so every frame is 525 output
	// lines from sync to sync (262.5 raster lines, 1,124,812 or 1,124,813 clocks), though field 0 has 263 raster lines and field 1
	// 262, and the scaler and the MiSTer's frame-rate measure see one frame period. The picture is a line further from the sync
	// in field 1's frames: a scaler places it by its first shown line (DE); an analog monitor would see it move a line)
	output logic       p_ce,
	output logic [9:0] p_hpos,
	output logic       p_half,
	output logic       p_hblank,
	output logic       p_vblank,
	output logic       p_hsync,
	output logic       p_vsync
`endif
);
	localparam int HTOT = 857, HVIS0 = 172, HVIS1 = 172 + 640, HS0 = 2, HS1 = 65;
	// 240p's lines as CEA-861 has them (format 8): 4 after the picture, 3 of sync, 15 before the next. The sync used to start a line after the
	// picture, and the board's HDMI (the RetroTINK 4K's DV1 too) lost the picture's last lines
`ifdef M2_CONSOLE
	// (the console: from line 15, the M2 OS's picture's first row: its list has 15 lines before it, devices/bdavideo/bdavideo.c
	// VBLANKLINES_NTSC, and the list's line n is the raster's line n, rtl/m2_vdu.sv; rtl/m2_vdu.sv V_SHOWN and rtl/m2_bda.sv
	// vstart must stay the same 15. The sync stays at lines 2-4: the picture 10 lines after it, not 15)
	localparam int VTOT = 262, VVIS0 = 15, VVIS1 = 15 + 240, VS0 = 2, VS1 = 5;
`else
	localparam int VTOT = 262, VVIS0 = 20, VVIS1 = 20 + 240, VS0 = 2, VS1 = 5;
`endif
	// the arcade monitor's (arc)
	localparam int A_HTOT = 673, A_HVIS0 = 104, A_HVIS1 = 104 + 512, A_HS1 = 58;
	localparam int A_VTOT = 416, A_VVIS0 = 26, A_VVIS1 = 26 + 384;

	wire   [2:0] div_n  = arc ? 3'd3 : 3'd4;
	wire   [9:0] htot1  = arc ? 10'(A_HTOT - 1) : 10'(HTOT - 1);
	wire   [9:0] hvis0  = arc ? 10'(A_HVIS0) : 10'(HVIS0);
	wire   [9:0] hvis1  = arc ? 10'(A_HVIS1) : 10'(HVIS1);
	wire   [9:0] hs1    = arc ? 10'(A_HS1) : 10'(HS1);
`ifdef M2_CONSOLE
	localparam int HHALF = 428;
	logic        fld;
	wire   [8:0] vtot1  = arc ? 9'(A_VTOT - 1) : fld ? 9'(VTOT - 1) : 9'(VTOT);
	wire         vs_nx  = arc || !fld ? (v >= 9'(VS0)) && (v < 9'(VS1))
	                    : (v == 9'(VS0 - 1) && h >= 10'(HHALF)) || (v >= 9'(VS0) && v < 9'(VS1 - 1)) || (v == 9'(VS1 - 1) && h < 10'(HHALF));
`else
	wire   [8:0] vtot1  = arc ? 9'(A_VTOT - 1) : 9'(VTOT - 1);
`endif
	wire   [8:0] vvis0  = arc ? 9'(A_VVIS0) : 9'(VVIS0);
	wire   [8:0] vvis1  = arc ? 9'(A_VVIS1) : 9'(VVIS1);

	logic  [2:0] div;
	logic  [9:0] h;
	logic  [8:0] v;
	logic        tick;

	always_ff @(posedge clk)
	begin
		div <= (div >= div_n) ? 3'd0 : div + 3'd1;
		tick <= (div >= div_n);
		ce_pix <= tick;
		if (rst)
		begin
			div <= 3'd0;
			h <= 10'd0;
			v <= 9'd0;
`ifdef M2_CONSOLE
			fld <= 1'b0;
`endif
		end
		else if (tick)
		begin
			// (>=: the raster can change under the counters, when the board byte does)
			if (h >= htot1)
			begin
				h <= 10'd0;
				v <= (v >= vtot1) ? 9'd0 : v + 9'd1;
`ifdef M2_CONSOLE
				if (v >= vtot1) fld <= !arc && !fld;
`endif
			end
			else
				h <= h + 10'd1;
			hblank <= (h < hvis0) || (h >= hvis1);
			vblank <= (v < vvis0) || (v >= vvis1);
			hsync <= (h >= 10'(HS0)) && (h < hs1);
`ifdef M2_CONSOLE
			vsync <= vs_nx;
`else
			vsync <= (v >= 9'(VS0)) && (v < 9'(VS1));
`endif
`ifdef M2_CONSOLE
			field <= fld;
`endif
			hpos <= h - hvis0;
			vpos <= v - vvis0;
		end
	end
`ifdef VDU_P480
	localparam int PH_LEN0 = 2142, PHVIS0 = 160, PHS0 = 16, PHS1 = 80;
	logic [11:0] pc;
	logic        ph;
	wire  [10:0] ppx = pc[11:1];
	always_ff @(posedge clk)
	begin
		p_ce <= 1'b0;
		if (rst) begin pc <= 12'd0; ph <= 1'b0; end
		else if (tick && h >= htot1) begin pc <= 12'd0; ph <= 1'b0; end      // (the raster line starts: h is 0 from the next clock)
		else if (!ph && pc == 12'(PH_LEN0 - 1)) begin pc <= 12'd0; ph <= 1'b1; end
		else pc <= pc + 12'd1;
		if (pc[0])
		begin
			p_ce <= 1'b1;
			p_half <= ph;
			p_hpos <= 10'(ppx - 11'(PHVIS0));
			p_hblank <= ppx < 11'(PHVIS0) || ppx >= 11'(PHVIS0 + 640);
			p_hsync <= ppx >= 11'(PHS0) && ppx < 11'(PHS1);
			p_vblank <= (v < vvis0) || (v >= vvis1);
			p_vsync <= fld ? {v, ph} >= 10'(2 * VS0 - 1) && {v, ph} < 10'(2 * VS1 - 1)
			               : {v, ph} >= 10'(2 * VS0) && {v, ph} < 10'(2 * VS1);
		end
	end
`endif
endmodule
