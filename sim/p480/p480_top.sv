// p480_top: the raster (rtl/m2_vtiming.sv) and the VDU (rtl/m2_vdu.sv) for sim/p480/tb_p480.cpp, the console build's, with or without
// VDU_P480: the VDU's registers and memory port come out (the bench is the memory), and the picture as KonamiM2.sv gives it to the
// output: 480p's timing when p480 is on, else the raster's. Without VDU_P480, p480 does nothing (the base build's VDU).
`default_nettype none
module p480_top (
	input  logic        clk,
	input  logic        rst,
	input  logic [5:2]  a,
	input  logic        we,
	input  logic [31:0] wd,
	// verilator lint_off UNUSEDSIGNAL
	input  logic        p480,
	// verilator lint_on UNUSEDSIGNAL
	output logic [23:0] rgb,
	output logic        o_ce,
	output logic        o_hs,
	output logic        o_vs,
	output logic        o_hb,
	output logic        o_vb,
	output logic        o_f1,
	output logic        on,
	output logic        frame,
	output logic        flip,
	output logic        f1,
	output logic [8:0]  vpos,
	output logic        m_rd,
	output logic        m_four,
	output logic [31:3] m_a,
	input  logic        m_busy,
	input  logic        m_ready,
	input  logic [63:0] m_dout
`ifdef TB_CRT
	,
	// (TB_CRT: rtl/m2_crt.sv (CRT Adjust) between the picture and the outputs, as in KonamiM2.sv: on while the OSD's CRT Adjust is,
	// and with VDU_P480 only while 480p is off; its settings from the bench)
	input  logic        crt_osd,
	input  logic [4:0]  crt_size,
	input  logic [6:0]  crt_pos,
	input  logic [4:0]  crt_vshift
`endif
`ifdef TB_SYS
	,
	// (TB_SYS: the picture on through the MiSTer framework's sys/arcade_video.v as KonamiM2.sv has it: its sync and blank fixes,
	// video_mixer, gamma_corr; the OSD's gamma from the bench, masked in 480p as KonamiM2.sv masks it)
	input  logic        g_en,
	input  logic        g_wr,
	input  logic [9:0]  g_addr,
	input  logic [7:0]  g_val,
	output logic        v_ce,
	output logic [7:0]  v_r,
	output logic [7:0]  v_g,
	output logic [7:0]  v_b,
	output logic        v_hs,
	output logic        v_vs,
	output logic        v_de
`endif
);
	logic       ce_pix, hblank, vblank, hsync, vsync, field;
	logic [9:0] hpos;
	logic       x_ce, x_hs, x_vs, x_hb, x_vb;
	logic [23:0] x_rgb;
`ifdef VDU_P480
	logic       p_ce, p_hblank, p_vblank, p_hsync, p_vsync, p_half;
	logic [9:0] p_hpos;
	m2_vtiming vt (.clk, .rst, .arc(1'b0), .ce_pix, .hpos, .vpos, .hblank, .vblank, .hsync, .vsync, .field,
		.p_ce, .p_hpos, .p_half, .p_hblank, .p_vblank, .p_hsync, .p_vsync);
	m2_vdu vdu (.clk, .rst, .arc(1'b0), .a, .we, .wd, .hpos, .vpos, .rgb(x_rgb), .on, .frame, .flip, .f1, .field,
		.p480, .p_hpos, .p_half, .m_rd, .m_four, .m_a, .m_busy, .m_ready, .m_dout);
	assign x_ce = p480 ? p_ce : ce_pix;
	assign x_hs = p480 ? p_hsync : hsync;
	assign x_vs = p480 ? p_vsync : vsync;
	assign x_hb = p480 ? p_hblank : hblank;
	assign x_vb = p480 ? p_vblank : vblank;
	assign o_f1 = field & ~p480;
`else
	m2_vtiming vt (.clk, .rst, .arc(1'b0), .ce_pix, .hpos, .vpos, .hblank, .vblank, .hsync, .vsync, .field);
	m2_vdu vdu (.clk, .rst, .arc(1'b0), .a, .we, .wd, .hpos, .vpos, .rgb(x_rgb), .on, .frame, .flip, .f1, .field,
		.m_rd, .m_four, .m_a, .m_busy, .m_ready, .m_dout);
	assign x_ce = ce_pix;
	assign x_hs = hsync;
	assign x_vs = vsync;
	assign x_hb = hblank;
	assign x_vb = vblank;
	assign o_f1 = field;
`endif
`ifdef TB_CRT
`ifdef VDU_P480
	wire         crt_on = crt_osd & ~p480;
`else
	wire         crt_on = crt_osd;
`endif
	m2_crt #(.VTOTAL(262)) crt
	(
		.clk, .arc(1'b0), .on(crt_on), .osd_size(crt_size), .osd_pos(crt_pos), .osd_vshift(crt_vshift),
		.ce_in(x_ce), .rgb_in(on ? x_rgb : 24'h0), .hs_in(x_hs), .vs_in(x_vs), .hb_in(x_hb), .vb_in(x_vb),
		.ce_out(o_ce), .rgb_out(rgb), .hs_out(o_hs), .vs_out(o_vs), .hb_out(o_hb), .vb_out(o_vb)
	);
`else
	assign o_ce = x_ce;
	assign o_hs = x_hs;
	assign o_vs = x_vs;
	assign o_hb = x_hb;
	assign o_vb = x_vb;
	assign rgb = x_rgb;
`endif
`ifdef TB_SYS
	wire  [21:0] gamma_bus, gamma_bus_v;
	assign gamma_bus[20:0] = {clk, g_en, g_wr, g_addr, g_val};
`ifdef TB_NOMASK
	assign gamma_bus_v[20:0] = gamma_bus[20:0];     // (TB_NOMASK: without KonamiM2.sv's mask, to show what it's for)
`elsif VDU_P480
	assign gamma_bus_v[20:0] = {gamma_bus[20], gamma_bus[19] & ~p480, gamma_bus[18:0]};
`else
	assign gamma_bus_v[20:0] = gamma_bus[20:0];
`endif
	assign gamma_bus[21] = gamma_bus_v[21];
	// verilator lint_off PINCONNECTEMPTY
	arcade_video #(.WIDTH(640), .DW(24)) av
	(
		.clk_video(clk), .ce_pix(o_ce), .RGB_in(on ? rgb : 24'h0), .HBlank(o_hb), .VBlank(o_vb), .HSync(o_hs), .VSync(o_vs),
		.CLK_VIDEO(), .CE_PIXEL(v_ce), .VGA_R(v_r), .VGA_G(v_g), .VGA_B(v_b), .VGA_HS(v_hs), .VGA_VS(v_vs), .VGA_DE(v_de), .VGA_SL(),
		.fx(3'd0), .forced_scandoubler(1'b0), .gamma_bus(gamma_bus_v)
	);
	// verilator lint_on PINCONNECTEMPTY
`endif
endmodule
