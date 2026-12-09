// tb_top: the raster (rtl/m2_vtiming.sv) and the VDU (rtl/m2_vdu.sv) together, for sim/vdu/tb_vdu.cpp: the VDU's registers and its
// memory port come out, the bench is the memory. field is the raster's (the console build; 0 without M2_CONSOLE).
`default_nettype none
module tb_top (
	input  logic        clk,
	input  logic        rst,
	input  logic [5:2]  a,
	input  logic        we,
	input  logic [31:0] wd,
	output logic        on,
	output logic        frame,
	output logic        f1,
	output logic        field,
	output logic        vsync,
	output logic [8:0]  vpos,
	output logic        m_rd,
	output logic        m_four,
	output logic [31:3] m_a,
	input  logic        m_busy,
	input  logic        m_ready,
	input  logic [63:0] m_dout
);
	logic       ce_pix, hblank, vblank, hsync;
	logic [9:0] hpos;
	// verilator lint_off UNUSEDSIGNAL
	logic [23:0] rgb;
	logic        flip;
	// verilator lint_on UNUSEDSIGNAL
`ifdef M2_CONSOLE
	m2_vtiming vt (.clk, .rst, .arc(1'b0), .ce_pix, .hpos, .vpos, .hblank, .vblank, .hsync, .vsync, .field);
	m2_vdu vdu (.clk, .rst, .arc(1'b0), .a, .we, .wd, .hpos, .vpos, .rgb, .on, .frame, .flip, .f1, .field,
		.m_rd, .m_four, .m_a, .m_busy, .m_ready, .m_dout);
`else
	assign field = 1'b0;
	m2_vtiming vt (.clk, .rst, .arc(1'b0), .ce_pix, .hpos, .vpos, .hblank, .vblank, .hsync, .vsync);
	m2_vdu vdu (.clk, .rst, .arc(1'b0), .a, .we, .wd, .hpos, .vpos, .rgb, .on, .frame, .flip, .f1,
		.m_rd, .m_four, .m_a, .m_busy, .m_ready, .m_dout);
`endif
endmodule
