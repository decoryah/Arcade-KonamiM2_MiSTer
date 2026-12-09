// cdport_top: the CD port's bench top (sim/cdport/tb_cdport.cpp): the CDE with rtl/m2_cdport.sv in it, the host link with
// CD = 1, and between them and the bus's DMA port the same sharing as rtl/m2_boot.sv has (copied from there: the CDE's DMA
// first, the link's read alone on the port). The bench is the CPU (the CDE's registers), the bus (the DMA port, the ATAPI
// drive's port for the block slots) and, through the DDR3 block, the host.
`default_nettype none
module cdport_top
(
	input  logic        clk,
	input  logic        rst,
	// the CDE's registers
	input  logic [15:2] a,
	input  logic        we,
	input  logic        re,
	input  logic [31:0] wd,
	output logic [31:0] rd,
	output logic        intr,
	// the bus's DMA port
	output logic        dma_rd,
	output logic        dma_we,
	output logic [31:3] dma_a,
	output logic [63:0] dma_wd,
	output logic [7:0]  dma_be,
	input  logic        dma_busy,
	input  logic        dma_ready,
	// the ATAPI drive's port (4 words a read)
	output logic        sl_rd,
	output logic [31:3] sl_a,
	input  logic        sl_busy,
	input  logic        sl_ready,
	input  logic [63:0] dout,
	// to watch
	output logic        w_cd_v,
	output logic [61:0] w_cd_w,
	output logic        w_cd_busy,
	output logic        w_i_sts,
	output logic        w_i_dma1,
	output logic        w_ev_taken,
	output logic [1:0]  w_ev_kind,
	output logic [5:0]  w_why          // why the port isn't idle: the link, an event waiting, the port busy, the FIFO not empty, ...
);
	logic        cde_dma_rd, cde_dma_we, cde_dma_busy;
	logic [31:3] cde_dma_a;
	logic [63:0] cde_dma_wd;
	logic [7:0]  cde_dma_be;
	logic        ev_v, ev_taken, cd_v, cd_busy, disc, synced, idle;
	logic [1:0]  ev_kind;
	logic [8:0]  ev_d;
	logic [61:0] cd_w;
	// verilator lint_off PINCONNECTEMPTY
	m2_cde cde
	(
		.clk, .rst,
		.a, .we, .wd, .rd, .soft_rst(), .intr,
		.dma_rd(cde_dma_rd), .dma_we(cde_dma_we), .dma_a(cde_dma_a), .dma_wd(cde_dma_wd), .dma_be(cde_dma_be),
		.dma_busy(cde_dma_busy), .dma_ready, .dma_dout(dout),
		.ata_rd(), .ata_valid(1'b0), .ata_d(16'd0),
		.re, .disc(1'b0), .nsect(24'd0),
		.sec_req(), .sec_lba(), .sec_v(1'b0), .sec_d(8'd0), .sec_rdy(),
		.ev_v, .ev_kind, .ev_d, .ev_taken, .cd_v, .cd_w, .cd_busy,
		.sl_rd, .sl_a, .sl_busy, .sl_ready, .hl_disc(disc), .hl_synced(synced), .hl_idle(idle)
	);
	// verilator lint_on PINCONNECTEMPTY
	// (as rtl/m2_boot.sv)
	logic        hl_rd, hl_we, hl_out;
	logic [31:3] hl_a;
	logic [63:0] hl_wd;
	logic [7:0]  hl_be;
	logic [1:0]  dma_out;
	wire         cde_go = (cde_dma_rd || cde_dma_we) && !hl_out;
	wire         hl_go = (hl_we || (hl_rd && dma_out == 2'd0)) && !cde_go && !hl_out && !rst;
	assign dma_rd = cde_go ? cde_dma_rd : hl_go && hl_rd;
	assign dma_we = cde_go ? cde_dma_we : hl_go && hl_we;
	assign dma_a  = cde_go ? cde_dma_a : hl_a;
	assign dma_wd = cde_go ? cde_dma_wd : hl_wd;
	assign dma_be = cde_go ? cde_dma_be : hl_be;
	assign cde_dma_busy = dma_busy || hl_out;
	always_ff @(posedge clk)
		if (rst) begin dma_out <= 2'd0; hl_out <= 1'b0; end
		else
		begin
			dma_out <= dma_out + 2'(dma_rd && !dma_busy) - 2'(dma_ready);
			if (hl_go && hl_rd && !dma_busy) hl_out <= 1'b1;
			else if (dma_ready) hl_out <= 1'b0;
		end
	// verilator lint_off PINCONNECTEMPTY
	m2_hlink #(.CD(1'b1)) hlink
	(
		.clk, .rst,
		.door(32'h0), .pend(1'b0), .ack(),
		.m_rd(hl_rd), .m_we(hl_we), .m_a(hl_a), .m_wd(hl_wd), .m_be(hl_be),
		.m_taken(hl_go && !dma_busy), .m_ready(dma_ready && hl_out), .m_dout(dout),
		.ev_v, .ev_kind, .ev_d, .ev_taken, .cd_v, .cd_w, .cd_busy, .disc, .card_in(), .synced, .idle
	);
	// verilator lint_on PINCONNECTEMPTY
	assign w_cd_v = cd_v; assign w_cd_w = cd_w; assign w_cd_busy = cd_busy;
	assign w_i_sts = cde.lc_i_sts; assign w_i_dma1 = cde.lc_i_dma1;
	assign w_ev_taken = ev_taken; assign w_ev_kind = ev_kind;
	assign w_why = {!idle, ev_v, cd_busy, !cde.cdport.sts_ok, cde.cdport.tick_pend || cde.cdport.p2_v, cde.cdport.c_left != 3'd0};
endmodule
