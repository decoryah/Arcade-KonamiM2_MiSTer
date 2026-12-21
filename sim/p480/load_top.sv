// load_top: the display under load, for sim/p480/tb_load.cpp: the bus (rtl/m2_bus.sv) with the raster and the VDU (rtl/m2_vtiming.sv,
// rtl/m2_vdu.sv, 480p or not), the Triangle Engine (rtl/m2_te.sv, its Z buffer in the SDRAM: rtl/m2_zmem.sv) and the bench's own
// stand-ins for the others on their ports: the two CPUs' caches, the DMA port (the console's host link and the sound DMA share it),
// the DSP's reads and the MPEG unit's port (MPEG_CTL, MPEG_HPS: the console's). DDR3 is the bench's.
`default_nettype none
module load_top (
	input  logic        clk,
	input  logic        clk_mem,
	input  logic        rst,

	input  logic [1:0]  c_rd,
	input  logic [1:0]  c_we,
	input  logic [31:3] c_a [0:1],
	input  logic [7:0]  c_burst [0:1],
	input  logic [63:0] c_wd [0:1],
	input  logic [7:0]  c_be [0:1],
	output logic [1:0]  c_busy,
	output logic [1:0]  c_ready,

	input  logic        dma_rd,
	input  logic        dma_we,
	input  logic [31:3] dma_a,
	input  logic [63:0] dma_wd,
	input  logic [7:0]  dma_be,
	output logic        dma_busy,
	output logic        dma_ready,

	input  logic        dsp_rd,
	input  logic [31:3] dsp_a,
	output logic        dsp_busy,
	output logic        dsp_ready,

	input  logic        mpg_rd,
	input  logic [31:3] mpg_a,
	input  logic        mpg_we,
	input  logic [63:0] mpg_wd,
	input  logic [7:0]  mpg_be,
	output logic        mpg_busy,
	output logic        mpg_ready,

	// the VDU's registers, 480p, and the raster's line
	input  logic [5:2]  v_a,
	input  logic        v_we,
	input  logic [31:0] v_wd,
	// verilator lint_off UNUSEDSIGNAL
	input  logic        p480,
	// verilator lint_on UNUSEDSIGNAL
	output logic [8:0]  vpos,

	// the Triangle Engine's registers
	input  logic [15:2] t_a,
	input  logic        t_we,
	input  logic [31:0] t_wd,
	output logic [31:0] t_rd,
	output logic        te_busy,
	input  logic        sd_late,
	output logic        sd_ready,
	output logic        z_idle,
	output logic [12:0] sd_a,
	output logic [1:0]  sd_ba,
	output logic [1:0]  sd_dqm,
	output logic        sd_nras,
	output logic        sd_ncas,
	output logic        sd_nwe,
	output logic [15:0] sd_dq_o,
	output logic        sd_dq_oe,
	input  logic [15:0] sd_dq_i,

	input  logic        ddr_busy,
	input  logic        ddr_dout_ready,
	input  logic [63:0] ddr_dout,
	output logic        g_rd,
	output logic        g_we,
	output logic [31:3] g_a,
	output logic [7:0]  g_burst,
	output logic [63:0] g_wd,
	output logic [7:0]  g_be,
	output logic [3:0]  q_n
);
	logic        vdu_rd, vdu_four, vdu_busy, vdu_ready, te_rd, te_we, te_mbusy, te_ready;
	logic [31:3] vdu_a, te_a;
	logic [63:0] te_wd;
	logic [7:0]  te_be;
	// verilator lint_off UNUSEDSIGNAL
	logic [1:0]  sn_v;
	logic        sn_t;
	logic [31:5] sn_a;
	logic [2:0]  q_own [0:11];
	logic        ata_busy, ata_ready, ymz_busy, ymz_ready;
	logic [23:0] rgb;
	logic        on, frame, flip, f1, ce_pix, hblank, vblank, hsync, vsync, field;
	logic [4:0]  intr;
	// verilator lint_on UNUSEDSIGNAL
	logic [9:0]  hpos;

	m2_bus bus
	(
		.clk, .rst, .hold(1'b0),
		.c_rd, .c_we, .c_a, .c_burst, .c_wd, .c_be, .c_busy, .c_ready,
		.dma_rd, .dma_we, .dma_a, .dma_wd, .dma_be, .dma_busy, .dma_ready,
		.ata_rd(1'b0), .ata_a(29'h0), .ata_busy, .ata_ready,
		.dsp_rd, .dsp_a, .dsp_busy, .dsp_ready,
		.ymz_rd(1'b0), .ymz_a(29'h0), .ymz_busy, .ymz_ready,
		.mpg_rd, .mpg_a, .mpg_busy, .mpg_ready, .mpg_we, .mpg_wd, .mpg_be,
		.vdu_rd, .vdu_four, .vdu_a, .vdu_busy, .vdu_ready,
		.te_rd, .te_we, .te_a, .te_wd, .te_be, .te_busy(te_mbusy), .te_ready,
		.ddr_busy, .ddr_dout_ready,
		.g_rd, .g_we, .g_a, .g_burst, .g_wd, .g_be,
		.sn_v, .sn_t, .sn_a, .q_own, .q_n
	);

`ifdef VDU_P480
	logic       p_ce, p_hblank, p_vblank, p_hsync, p_vsync, p_half;
	logic [9:0] p_hpos;
	m2_vtiming vt (.clk, .rst, .arc(1'b0), .ce_pix, .hpos, .vpos, .hblank, .vblank, .hsync, .vsync, .field,
		.p_ce, .p_hpos, .p_half, .p_hblank, .p_vblank, .p_hsync, .p_vsync);
	m2_vdu vdu (.clk, .rst, .arc(1'b0), .a(v_a), .we(v_we), .wd(v_wd), .hpos, .vpos, .rgb, .on, .frame, .flip, .f1, .field,
		.p480, .p_hpos, .p_half, .m_rd(vdu_rd), .m_four(vdu_four), .m_a(vdu_a), .m_busy(vdu_busy), .m_ready(vdu_ready), .m_dout(ddr_dout));
`else
	m2_vtiming vt (.clk, .rst, .arc(1'b0), .ce_pix, .hpos, .vpos, .hblank, .vblank, .hsync, .vsync, .field);
	m2_vdu vdu (.clk, .rst, .arc(1'b0), .a(v_a), .we(v_we), .wd(v_wd), .hpos, .vpos, .rgb, .on, .frame, .flip, .f1, .field,
		.m_rd(vdu_rd), .m_four(vdu_four), .m_a(vdu_a), .m_busy(vdu_busy), .m_ready(vdu_ready), .m_dout(ddr_dout));
`endif

	m2_te te
	(
		.clk, .rst, .a(t_a), .we(t_we), .wd(t_wd), .rd(t_rd), .intr,
		.m_rd(te_rd), .m_we(te_we), .m_a(te_a), .m_wd(te_wd), .m_be(te_be), .m_busy(te_mbusy), .m_ready(te_ready), .m_dout(ddr_dout),
		.clk_mem, .sd_late, .sd_ready, .z_idle, .sd_a, .sd_ba, .sd_dqm, .sd_nras, .sd_ncas, .sd_nwe, .sd_dq_o, .sd_dq_oe, .sd_dq_i,
		.busy(te_busy)
	);
endmodule
