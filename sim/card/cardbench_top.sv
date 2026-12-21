// cardbench_top: the real CDE (rtl/m2_cde.sv, the 3DOM2 console build on the CD console) with the card in the core
// (rtl/m2_card.sv) on its MicroSlot, wired as rtl/m2_boot.sv wires them; the CPU's register port, the card's hps_io slot and
// (the DDR3 image) its DMA port are the bench's. Everything else of the CDE is tied off (no DMA, no CD port traffic).
`default_nettype none
module cardbench_top #(
	parameter int FIRST_CLKS = 0,
	parameter int NEXT_CLKS = 0
) (
	input  logic        clk,
	input  logic        rst,
	input  logic [15:2] a,
	input  logic        we,
	input  logic        re,
	input  logic [31:0] wd,
	output logic [31:0] rd,
	input  logic        opt_in,
	input  logic        mounted,
	input  logic        readonly,
	input  logic [63:0] size,
	output logic [31:0] sd_lba,
	output logic        sd_rd,
	output logic        sd_wr,
	input  logic        sd_ack,
	input  logic [13:0] sd_buff_addr,
	input  logic [7:0]  sd_buff_dout,
	output logic [7:0]  sd_buff_din,
	input  logic        sd_buff_wr,
	input  logic        osd,
	output logic        busy
`ifndef M2_CARD_M10K
	,
	output logic        m_rd,
	output logic        m_we,
	output logic [31:3] m_a,
	output logic [63:0] m_wd,
	output logic [7:0]  m_be,
	input  logic        m_taken,
	input  logic        m_ready,
	input  logic [63:0] m_dout
`endif
);
	logic        ms_w, ms_prst, ms_pop, ms_v, ms_cardless, ms_attn, ms_outfull;
	logic [1:0]  ms_wreg;
	logic [7:0]  ms_wdat, ms_q;
	// verilator lint_off PINCONNECTEMPTY
	m2_cde cde
	(
		.clk, .rst, .a, .we, .wd, .rd, .soft_rst(), .intr(),
		.dma_rd(), .dma_we(), .dma_a(), .dma_wd(), .dma_be(), .dma_busy(1'b0), .dma_ready(1'b0), .dma_dout(64'd0),
		.ata_rd(), .ata_valid(1'b0), .ata_d(16'd0),
		// (the console build's other machine, the FZ-35S, off: the CD console, whose card this is)
		.gpio1(1'b0), .slave(1'b0), .ata_wr(), .ata_wd(), .fz35(1'b0),
		.re, .disc(1'b0), .nsect(24'd0), .sec_req(), .sec_lba(), .sec_v(1'b0), .sec_d(8'd0), .sec_rdy(),
		.ev_v(), .ev_kind(), .ev_d(), .ev_taken(1'b0), .cd_v(1'b0), .cd_w(62'd0), .cd_busy(),
		.sl_rd(), .sl_a(), .sl_busy(1'b0), .sl_ready(1'b0), .hl_disc(1'b0), .hl_synced(1'b0), .hl_idle(1'b1),
		.ms_w, .ms_wreg, .ms_wdat, .ms_prst, .ms_pop, .ms_v, .ms_q, .ms_cardless, .ms_attn, .ms_outfull, .tstation(1'b0)
	);
	// verilator lint_on PINCONNECTEMPTY
	m2_card #(.FIRST_CLKS(FIRST_CLKS), .NEXT_CLKS(NEXT_CLKS)) card
	(
		.clk, .m2_rst(rst),
		.w(ms_w), .wreg(ms_wreg), .wd(ms_wdat), .prst(ms_prst), .pop(ms_pop),
		.v(ms_v), .q(ms_q), .cardless(ms_cardless), .attn(ms_attn), .outfull(ms_outfull),
		.opt_in, .mounted, .readonly, .size, .sd_lba, .sd_rd, .sd_wr, .sd_ack,
		.sd_buff_addr, .sd_buff_dout, .sd_buff_din, .sd_buff_wr, .osd, .busy
`ifndef M2_CARD_M10K
		, .m_rd, .m_we, .m_a, .m_wd, .m_be, .m_taken, .m_ready, .m_dout
		, .sram(1'b0), .sram_w(1'b0), .mounted_s(1'b0)      // (the CD console: the card's own slot and place)
`endif
	);
endmodule
