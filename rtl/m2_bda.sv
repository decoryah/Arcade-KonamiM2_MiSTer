// m2_bda: the BDA's registers that aren't a unit of their own yet, what MAME 0.289 makes of them (3dom2.cpp): the PowerBus
// controller and its interrupts (0x00010000), the memory controller (0x00020000), and the VDU's line and line interrupts
// (0x00030000). ppc1 takes the PowerBus interrupt; ppc2's comes from the memory controller's GPIO 3 (inverted), which is how ppc1
// starts it (konamim2.cpp).
//
// The line: the raster's, 262 a frame (416 with arc, the arcade monitor's raster: rtl/m2_vtiming.sv). VLOC is the line + 1: the
// VDU starts its list on the line 0 (rtl/m2_vdu.sv) and reads each of its lines during the line before, so VLOC n is the list's
// line n being read. The M2 OS counts so: its display code (Polystars' 0x40116080) takes a picture line p to VLOC p + the list's
// lines before the picture (24 in Polystars, whose picture is the lines 24-247), to know whether a buffer it shows takes this
// frame or the next, and sets its line interrupts with it: VLOC 248 when Polystars' picture has been read, VLOC 1 for the next
// frame (Evil Night, Total Vice and Battle Tryst 20 and 260, Hell Night and Heat of Eleven 26 and 410: their lists' blank lines,
// and blank and shown). MAME 0.289's ((line + 20) % 260) + 1 is 20 lines early (VLOC 1 on the line 240, inside the picture):
// Polystars then clears the buffer it showed before its last rows are read, and a fast clear's first pixel, the last row's left
// end, got there first (a pixel flashing at the lower left). +0x400 clears the bits given, on the VDU's and the PowerBus's
// registers that have it.
`default_nettype none
module m2_bda (
	input  logic        clk,
	input  logic        rst,
	input  logic        arc,            // the arcade monitor's raster, not the TV's
	input  logic [31:0] mcfg0,          // the memory controller's reset: the sizes of the RAM's two banks

	// the registers: a read's value in the clock of its address, a write in that clock
	input  logic [19:2] a,              // of 0x000xxxxx
	input  logic        we,
	input  logic [31:0] wd,
	output logic [31:0] rd,

	input  logic [8:0]  vpos,           // the raster's line, from 0 where it starts being shown (20; the console: 15)
`ifdef M2_CONSOLE
	input  logic        field,          // the raster's field (rtl/m2_vtiming.sv: 0 has 263 lines, 1 has 262): VLOC's bit 14, VDU_VLOC_VIDEOFIELD
`endif
	input  logic [31:0] lines,          // interrupt lines from elsewhere (level): the CDE's on EXTD4 (bit 3), and so on

	output logic        ppc1_int,
	output logic        ppc2_int,

	output logic [8:0]  line            // the video line, 0-261 (0-415 with arc)
);
	localparam int L_VINT1 = 23, L_VINT0 = 24;

	wire [19:0] ba = {a, 2'b00};
	wire        clr = ba[10];
	wire [19:0] wa = {ba[19:11], 1'b0, ba[9:0]};

	logic [31:0] pb_en, pb_st, mcfg, mref, vint;

	// ---- the line ------------------------------------------------------------------------------------------------------
	logic [8:0]  ln;
`ifdef M2_CONSOLE
	wire [8:0]   vstart = arc ? 9'd26 : 9'd15;     // (the console's picture from line 15; rtl/m2_vtiming.sv VVIS0 and rtl/m2_vdu.sv V_SHOWN must stay equal)
`else
	wire [8:0]   vstart = arc ? 9'd26 : 9'd20;
`endif
	wire [8:0]   ln_nx = vpos + vstart;
	wire         ln_end = ln_nx != ln;
	function automatic logic [10:0] vl(input logic [8:0] l);
		return 11'(l) + 11'd1;
	endfunction
	always_ff @(posedge clk)
		ln <= ln_nx;
	assign line = ln;

	// A line is a plain compare with VLOC's count, and the count is 0 at the frame's start: measured on a Panasonic FZ-35S, a
	// line of 0 on a progressive raster (262 lines at 15.7 kHz, 525 at 31.5 kHz) fires once a frame at the wrap, together
	// with line 1 (the 0 lasts well under a microsecond there). On this raster it is line 1's compare. The OS video driver
	// (devices/bdavideo/bdavideo.c) writes VLINE0 = 0 and enables INT_BDA_V0 to start its beam FIRQ, which then schedules
	// each next line itself; without it the TE driver keeps every list waiting. The arcade monitor's 416-line raster is not
	// measured: the same rule, as both measured progressive rasters agree.
	// (The console's interlaced raster, M2_CONSOLE: on the FZ-35S field 0 starts with count 0 for half a line, then 1..262,
	// and field 1 has 1..262 and then 263 for half a line; line 0 fires where the count becomes 0, in field 0 half a line
	// before line 1, in field 1 with it. These whole-line fields count 1..263 and 1..262, and line 0 fires with line 1 in
	// both. VLOC's bit 14 is the field there; 1 on a progressive raster, FZ-35S)
`ifdef M2_CONSOLE
	wire        vfld = arc | field;
`endif
	wire [10:0] vl0 = vint[30:20] == 11'd0 ? 11'd1 : vint[30:20];
	wire [10:0] vl1 = vint[14:4] == 11'd0 ? 11'd1 : vint[14:4];
	wire ln_ok = ln_end;
	wire vhit0 = ln_ok && vl(ln_nx) == vl0;
	wire vhit1 = ln_ok && vl(ln_nx) == vl1;

	always_comb
	begin
		rd = 32'h0;
		case (ba)
			20'h10040: rd = pb_en;
			20'h10050: rd = pb_st | lines | (vint[31] ? 32'h1 << L_VINT0 : 32'h0) | (vint[15] ? 32'h1 << L_VINT1 : 32'h0);
			20'h20000: rd = mcfg;
			20'h20004: rd = mref;
`ifdef M2_CONSOLE
			20'h30000: rd = {17'h0, vfld, vl(ln), 3'b000};
`else
			20'h30000: rd = {17'h0, 1'b1, vl(ln), 3'b000};   // (bit 14, the field: 1 on a progressive raster, FZ-35S)
`endif
			20'h30004: rd = vint;
			default: ;
		endcase
	end

	assign ppc1_int = ((pb_st | lines | (vint[31] ? 32'h1 << L_VINT0 : 32'h0) | (vint[15] ? 32'h1 << L_VINT1 : 32'h0)) & pb_en) != 32'h0;

	always_ff @(posedge clk)
		if (rst)
		begin
			pb_en <= 32'h0; pb_st <= 32'h0;
			mcfg <= mcfg0; mref <= 32'h0;
			vint <= 32'h0;
			ppc2_int <= 1'b0;
		end
		else
		begin
			if (vhit0) vint[31] <= 1'b1;
			if (vhit1) vint[15] <= 1'b1;
			if (we)
				case (wa)
					20'h10040: pb_en <= clr ? pb_en & ~wd : pb_en | wd;
					20'h10060:
						if (clr) pb_st <= pb_st & ~wd;
						else if (wd == 32'h1) pb_st <= pb_st | wd;
					20'h20000: mcfg <= wd;
					20'h20004:
					begin
						mref <= wd;
						if (wd[23:22] != 2'b00) ppc2_int <= !wd[21];
					end
					20'h30004:
					begin
						vint <= clr ? vint & ~wd : wd;
						if (vhit0 && !(clr && wd[31])) vint[31] <= 1'b1;
						if (vhit1 && !(clr && wd[15])) vint[15] <= 1'b1;
					end
					default: ;
				endcase
		end
endmodule
