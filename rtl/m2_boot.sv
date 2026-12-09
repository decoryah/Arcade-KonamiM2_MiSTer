// m2_boot: the CPU bring-up machine, until the rest of the board is in. ppc1 and ppc2 (rtl/ppc_pipe.sv, the float units between
// them: rtl/ppc_fpx.sv) run the boot ROM from DDR3, with main RAM in DDR3 too; the CDE (rtl/m2_cde.sv) is there, and the other
// registers the boot ROM touches are plain registers that keep what is written, their reset values what MAME's power-on trace
// reads (work/cap/boot/p1.tr).
//
//   0x20000000-0x201fffff, 0xfff00000-0xffffffff   the boot ROM (DDR3 0x30000000 +; M2_BOTH's CD console: 0x30200000 +), written by the download
//   0x40000000-0x40ffffff                          main RAM (DDR3 0x31000000 +)
//   0x00010000-0x0003ffff                          the BDA's PowerBus, memory and video line registers (rtl/m2_bda.sv)
//   0x04000000-0x0400ffff                          the CDE
//   0x37000000-0x37ffffff                          Konami's I/O (rtl/m2_kio.sv)
//   0x3f000000-0x3fffffff                          the CD drive (rtl/m2_atapi.sv), its disc at DDR3 0x32000000 +
//   0x3c000000-0x3fffffff (the console build)      BIOBUS slot 7, empty: reads 0, writes dropped
//   anything else                                  the register stubs (32-bit; 16 of them), but the CPU ID (fixed_rd)
//
// Each CPU reaches memory through its caches (rtl/ppc_cache.sv), which see every write the others make, so memory is coherent,
// as MAME's is. The download writes DDR3 directly, under reset.
//
// PPC_CACHE_KB (a build option, default 32): each cache's size, instruction and data sides each (rtl/ppc_cache.sv's KB). 4 is
// the 602's own (4 KB a side, the data side two-way, 32-byte lines; its instruction side is two-way too, here direct-mapped):
// the board's speed and slowdowns, and much less block RAM; 32 runs faster than the board.
// (not a `define here: Quartus carries a macro into the files it reads next, so KonamiM2.sv would see it defined, and its OSD
// setting would go: CACHE_KB below)
`default_nettype none
module m2_boot #(
	parameter int TICK = 8              // clocks a DEC / TB tick (the bus clock / 4)
) (
	input  logic        clk,
	input  logic        rst,
	input  logic        dec2_off,       // CPU 2 takes no decrementer exception (KonamiM2.sv's OSD; see the README)

	// the download: bytes from 0, one a clock at most; ld_wait holds the next. ld_sel: 0 the boot ROM, 1 the CD image, 2 the EEPROM, 4 the YMZ280B's samples,
	// 3 the M48T58's 8 KB then a byte for the board (bit 0: RAM 2 x 8 MB, not 2 x 4 MB; bit 4: the arcade monitor, 512 x 384); a game
	// without an M48T58 has no index 3. The saved file (the MRA's nvram, index 2) is the EEPROM's 128 bytes, then for a game with an
	// M48T58 its 8 KB: index 2's bytes from 128 go to the M48T58. The console build: 5 its RAM image; M2_BOTH: 6 and 7 the CD console's boot ROM
	input  logic        ld_wr,
	input  logic [2:0]  ld_sel,
	input  logic [25:0] ld_addr,
	input  logic [7:0]  ld_data,
	output logic        ld_wait,
	input  logic [6:0]  ee_ua,          // the EEPROM's upload: its byte at ee_ua, a clock later
	output logic [7:0]  ee_ud,
	output logic        ee_chg,         // a clock: the game wrote the EEPROM
	input  logic [64:0] rtc,            // hps_io's RTC, for the M48T58's clock
	input  logic [12:0] tk_ua,          // the M48T58's upload: its byte at tk_ua, a few clocks later
	output logic [7:0]  tk_ud,
	output logic        tk_chg,         // a clock: the game wrote the M48T58's memory

	// DDR3 (MiSTer's DDRAM_*, on clk)
	input  logic        ddr_busy,
	output logic [7:0]  ddr_burstcnt,
	output logic [28:0] ddr_addr,
	input  logic [63:0] ddr_dout,
	input  logic        ddr_dout_ready,
	output logic        ddr_rd,
	output logic [63:0] ddr_din,
	output logic [7:0]  ddr_be,
	output logic        ddr_we,

`ifdef Z_SDRAM
	// the Triangle Engine's Z buffer in the SDRAM (rtl/m2_zmem.sv): its clock (twice clk, in phase) and pins
	input  logic        clk_mem,
	input  logic        sd_late,
	output logic [12:0] sd_a,
	output logic [1:0]  sd_ba,
	output logic [1:0]  sd_dqm,
	output logic        sd_nras,
	output logic        sd_ncas,
	output logic        sd_nwe,
	output logic [15:0] sd_dq_o,
	output logic        sd_dq_oe,
	input  logic [15:0] sd_dq_i,
`endif

	// video: the raster (rtl/m2_vtiming.sv), and the VDU's picture
	input  logic [9:0]  hpos,
	input  logic [8:0]  vpos,
`ifdef VDU_P480
	input  logic        p480,           // (480p output: rtl/m2_vdu.sv, rtl/m2_vtiming.sv)
	input  logic [9:0]  p_hpos,
	input  logic        p_half,
`endif
`ifdef M2_CONSOLE
	input  logic        vfield,         // (the console build: the raster's field, rtl/m2_vtiming.sv)
`endif
	output logic [23:0] rgb,
	output logic        vdu_on,
`ifdef M2_CONSOLE
	output logic        vdu_f1,         // (the console build: the field the VDU is on is the second, rtl/m2_vdu.sv)
`endif
	output logic [15:0] audio_l,
	output logic [15:0] audio_r,

	// the CPUs' caches' size, each side (rtl/ppc_cache.sv's size: 0 PPC_CACHE_KB, 1 half, 2 a quarter, 3 an eighth), taken at reset
	input  logic [1:0]  cache_size,

	// the pause (KonamiM2.sv, for screenshots): pause holds the machine (both CPUs at their next instruction, their DEC and TB, the
	// DSP's, the CD audio's and the YMZ280B's samples, so the sound stops); what's started (a TE list, a DMA, the CD's reads) finishes
	// and waits, and the picture stays. step (a clock, while paused) runs the machine to the next frame's start
	input  logic        pause,
	input  logic        step,

	// the CD's audio: a raw image of the disc on the SD card
	input  logic        cd_mounted,
	output logic [31:0] sd_lba,
	output logic        sd_rd,
	input  logic        sd_ack,
	input  logic        sd_wr,
	input  logic [7:0]  sd_d,

	// the inputs, active low (rtl/m2_kio.sv)
	input  logic [7:0]  in_p1,
	input  logic [7:0]  in_dsw,
	input  logic [15:0] in_p4,
	input  logic [15:0] in_p6,
	input  logic [15:0] in_p5,          // Evil Night's gun switches and aim (rtl/m2_guns.sv)
	input  logic [9:0]  gun_x [0:2],
	input  logic [8:0]  gun_y [0:2],
`ifdef M2_CONSOLE
	// the console's pads on the control port (rtl/m2_cport.sv): M2 pads (else 3DO pads); each player's buttons
	// {D U R L A B C D2 E F Play Stop R L}, stick (0-255, 128 the middle) and triggers (0-15)
	input  logic        pp_m2pad,
	input  logic [13:0] pp_btn [0:1],
	input  logic [7:0]  pp_x [0:1],
	input  logic [7:0]  pp_y [0:1],
	input  logic [3:0]  pp_lt [0:1],
	input  logic [3:0]  pp_rt [0:1],
`ifdef M2_CARD_CORE
	// the storage card in the core (rtl/m2_card.sv, M2_3DOM2): the OSD's "card in the slot", its image slot in hps_io (its
	// bit of img_mounted, img_readonly, img_size, the SD block port), the OSD's state; busy: loading, the machine waits
	input  logic        card_opt,
	input  logic        card_mounted,
`ifdef M2_BOTH
	input  logic        sram_mounted,   // (the FZ-35S's M2XSRAM file, image 2: rtl/m2_card.sv)
`endif
	input  logic        card_readonly,
	input  logic [63:0] card_size,
	output logic [31:0] card_lba,
	output logic        card_rd,
	output logic        card_wr,
	input  logic        card_ack,
	input  logic [13:0] card_baddr,
	input  logic [7:0]  card_bdout,
	output logic [7:0]  card_bdin,
	input  logic        card_bwr,
	input  logic        card_osd,
	output logic        card_busy,
`endif
`ifdef M2_3DOM2
	// the OSD's "Test station bit" (rtl/m2_cde.sv: VISA_DIS's DIPIR_SPECIAL at reset)
	input  logic        tstation,
`endif
`ifdef M2_FZ35
	// (the FZ-35S) the HPS's EXT_BUS, for Main's IDE drives (rtl/m2_m2x.sv): in, its bits 35:33 and 31:16; out, 32 and
	// 15:0
	input  logic [2:0]  ext_ctl,
	input  logic [15:0] ext_in,
	output logic        ext_oe,
	output logic [15:0] ext_out,
	// (the machine, taken at reset: 0 the CD console, 1 the FZ-35S. Every difference between the two machines follows it)
	input  logic        fz35,
	// the OSD's "DVD-ROM seek time": the FZ-35S drive's seek and read times (rtl/m2_m2x.sv)
	input  logic        fz35_seek,
`endif
`endif

	// what each CPU is doing: the last instruction retired, how many, the last exception taken (and how many);
	// the last register stub access
	output logic [31:0] st_pc [0:1],
	output logic [31:0] st_count [0:1],
	output logic [4:0]  st_exc [0:1],
	output logic [15:0] st_nexc [0:1],
	output logic [31:0] st_dev_a,
	output logic [31:0] st_dev_d,
	output logic        st_dev_w,
	output logic [31:0] st_ndev,

	// bench: the retires (ppc_pipe's), each CPU's
	output logic        retire,
	output logic        retire2,
	output logic [31:0] ipc0_o,
	output logic [31:0] ipc_o,
	output logic        p2_retire,
	output logic        p2_retire2,
	output logic [31:0] p2_ipc0_o,
	output logic [31:0] p2_ipc_o
);
`ifdef PPC_CACHE_KB
	localparam int CACHE_KB = `PPC_CACHE_KB;
`else
	localparam int CACHE_KB = 32;
`endif
	localparam int N = 2;

	// ---- the map ------------------------------------------------------------------------------------------------------
	// a ROM or RAM address's DDR3 byte address (from 0x30000000), or none (a register stub)
	typedef struct packed { logic mem; logic rom; logic [27:0] a; } map_t;
	function automatic map_t map(input logic [31:0] a);
		map_t m;
`ifdef M2_BOTH
		// (the boot ROM: the machine's own, 2 MB each, the FZ-35S's at DDR3 0x30000000, the CD console's at 0x30200000 (the
		// download: below); the same bytes at the same CPU addresses as with one ROM)
		m.mem = 1'b1; m.rom = 1'b1; m.a = {6'h0, !fz35, a[20:0]};
		if (a[31:20] == 12'hfff) m.a = {6'h0, !fz35, 1'b0, a[19:0]};
`else
		m.mem = 1'b1; m.rom = 1'b1; m.a = {7'h0, a[20:0]};
		if (a[31:20] == 12'hfff) m.a = {8'h0, a[19:0]};
`endif
		else if (a[31:21] == 11'h100) ;                          // 0x20000000-0x201fffff
		else if (a[31:24] == 8'h40) begin m.rom = 1'b0; m.a = {4'h1, a[23:0]}; end
`ifdef M2_FZ35
		// (the FZ-35S) M2XSRAM, the M2X board's battery-backed RAM: memory, 128 KB at DDR3 0x30C00000, mirrored through
		// 0x3FC00000-0x3FFFFFFF (measured on an FZ-35S: 128 KB, the same bytes every 0x20000 above it)
		else if (fz35 && a[31:22] == 10'h0ff) begin m.rom = 1'b0; m.a = {11'h060, a[16:0]}; end
`endif
		else m.mem = 1'b0;
		return m;
	endfunction

	// ---- the CPUs and their caches -------------------------------------------------------------------------------------
	logic [N-1:0] rs;                   // each CPU's reset
	logic [N-1:0] c_rd, c_we, c_busy, c_ready;
	logic [31:3]  c_a [0:N-1];
	logic [7:0]   c_burst [0:N-1];
	logic [7:0]   c_be [0:N-1];
	logic [63:0]  c_wd [0:N-1];
	logic [N-1:0] c_u_req, c_u_we;
	logic [N-1:0] c_u_ack;
	logic [31:0]  c_u_pa [0:N-1];
	logic [3:0]   c_u_size [0:N-1];
	logic [63:0]  c_u_wd [0:N-1];
	logic [63:0]  u_rdata;
	logic [N-1:0] sn_v;                 // a write by another master: its line
	logic [31:5]  sn_a;
	logic         sn_t;
	logic [N-1:0] c_ret, c_ret2;
	logic [3:0]   c_pf [0:N-1], c_perf [0:N-1];
	logic         ppc1_int, ppc2_int;
`ifdef M2_FZ35
	logic [N-1:0] c_sres;               // (the FZ-35S: each CPU's system reset exception, the CDE's soft reset: below)
`endif
	logic [31:0]  c_ipc [0:N-1];
	logic [31:0]  c_ipc0 [0:N-1];
	logic [4:0]   c_exc [0:N-1];
	ppc_fpu_pkg::fp_req_t fp_req [0:N-1];
	ppc_fpu_pkg::fp_res_t fp_res;

	// the pause: held unless a step is running (to the next frame's start: below, with vdu_frame)
	logic stepping;
	wire hold = pause && !stepping;

	// DEC and TB
	logic [2:0] tick_n;
	always_ff @(posedge clk) tick_n <= rst || tick_n == 3'(TICK - 1) ? 3'd0 : tick_n + 3'd1;
	wire dec_tick = tick_n == 3'(TICK - 1) && !hold;

	ppc_fpx #(.TWO(1'b1)) fpx (.clk, .rst, .req0(fp_req[0]), .req1(fp_req[1]), .res(fp_res));

	genvar g;
	generate
	for (g = 0; g < N; g++)
	begin : g_cpu
		logic        if_req, if_rdy, if_kill, if_valid;
		logic [31:0] if_pa, if_data, if_va, d_va;
		logic        d_req, d_kill, d_we, d_rdy, d_valid;
		logic [31:0] d_pa;
		logic [3:0]  d_size;
		logic [63:0] d_wdata, d_rdata;
		// verilator lint_off UNUSEDSIGNAL
		map_t        m_if, m_d;
		// verilator lint_on UNUSEDSIGNAL
		assign m_if = map(if_pa);
		assign m_d = map(d_pa);
		// verilator lint_off PINCONNECTEMPTY
		// (no fast multiply: the device is too full for it)
		ppc_pipe #(.FWD(1'b0), .BENCH(1'b0), .FP_EXT(1'b1), .FP_ID(g != 0)) cpu (
			.clk, .rst(rs[g]),
			.if_req, .if_va, .if_rdy, .if_pa, .if_kill, .if_valid, .if_data,
			.d_req, .d_va, .d_kill, .d_we, .d_pa, .d_size, .d_wdata, .d_rdy, .d_valid, .d_rdata,
			.int_ext(g == 0 ? ppc1_int : ppc2_int), .dec_tick, .dec_int_off(g != 0 && dec2_off), .tb_tick(dec_tick),
`ifdef M2_FZ35
			.sreset(c_sres[g]),
`endif
			.retire(c_ret[g]), .retire2(c_ret2[g]), .ipc0_o(c_ipc0[g]), .iop0_o(), .ipc_o(c_ipc[g]), .iop_o(), .exc_o(c_exc[g]),
			.timer_read_o(), .pc_o(), .gpr_o(), .fpr_o(),
			.cr_o(), .lr_o(), .ctr_o(), .xer_o(), .msr_o(), .srr0_o(), .srr1_o(), .fpscr_o(), .gpr_pend_o(), .fpr_pend_o(),
			.perf_o(c_perf[g]), .perf_pc_o(),
			.dbg_hold(hold), .dbg_idle(), .dbg_we(1'b0), .dbg_idx(11'd0), .dbg_val(64'd0), .dbg_int(2'd0),
			.fp_req(fp_req[g]), .fp_res
		);
		// verilator lint_on PINCONNECTEMPTY
		ppc_cache #(.KB(CACHE_KB)) cache
		(
			.clk, .rst(rs[g]), .size(cache_size), .sn_v(sn_v[g]), .sn_a,
			.if_req, .if_va, .if_rdy, .if_pa, .if_kill, .if_valid, .if_data, .i_mem(m_if.mem),
			.d_req, .d_va, .d_kill, .d_we, .d_pa, .d_size, .d_wdata, .d_rdy, .d_valid, .d_rdata,
			.d_mem(m_d.mem), .d_cacheable(m_d.mem), .d_writable(!m_d.rom),
			.u_req(c_u_req[g]), .u_pa(c_u_pa[g]), .u_we(c_u_we[g]), .u_size(c_u_size[g]), .u_wdata(c_u_wd[g]), .u_ack(c_u_ack[g]), .u_rdata,
			.mem_rd(c_rd[g]), .mem_we(c_we[g]), .mem_a(c_a[g]), .mem_burst(c_burst[g]), .mem_wd(c_wd[g]), .mem_be(c_be[g]),
			.mem_busy(c_busy[g]), .mem_ready(c_ready[g]), .mem_dout(ddr_dout), .pf(c_pf[g])
		);

		// status
		always_ff @(posedge clk)
			if (rst)
			begin
				st_pc[g] <= 32'h0; st_count[g] <= 32'h0; st_exc[g] <= 5'd0; st_nexc[g] <= 16'h0;
			end
			else if (c_ret[g])
			begin
				st_pc[g] <= c_ipc[g];
				st_count[g] <= st_count[g] + (c_ret2[g] ? 32'd2 : 32'd1);
				if (c_exc[g] != 5'd0) begin st_exc[g] <= c_exc[g]; st_nexc[g] <= st_nexc[g] + 16'd1; end
			end
	end
	endgenerate

	assign retire = c_ret[0];
	assign retire2 = c_ret2[0];
	assign ipc0_o = c_ipc0[0];
	assign ipc_o = c_ipc[0];
	assign p2_retire = c_ret[1];
	assign p2_retire2 = c_ret2[1];
	assign p2_ipc0_o = c_ipc0[1];
	assign p2_ipc_o = c_ipc[1];

	// ---- DDR3 ----------------------------------------------------------------------------------------------------------
	logic        ld_pend;
	logic [25:0] ld_a;
	logic        ld_ymz;
	logic        ld_cd;
`ifdef M2_CONSOLE
	// verilator lint_off PROCASSINIT
	logic        ld_ram = 1'b0;         // (download 5, the console build's RAM image: M2 RAM from 0x40F00000, DDR3 0x31F00000)
`ifdef M2_BOTH
	// (the download's boot ROM byte goes to the CD console's area; and a download 6, the CD console's own pick, has come
	// since the core was loaded: no reset, as a reset comes between the downloads Main sends at the core's start)
	logic        ld_romc = 1'b0;
	logic        romc_pick = 1'b0;
`endif
	// verilator lint_on PROCASSINIT
`endif
	logic [7:0]  ld_d;
	logic        dma_rd, dma_we;
	logic [31:3] dma_a;
	logic [63:0] dma_wd;
	logic [7:0]  dma_be;
	// the CDE's own DMA (it shares the bus's DMA port with the audio DSP's DMA out of a FIFO: below)
	logic        cde_dma_rd, cde_dma_we, cde_dma_busy;
	logic [31:3] cde_dma_a;
	logic [63:0] cde_dma_wd;
	logic [7:0]  cde_dma_be;

	logic [2:0]  q_own [0:11];
	logic [3:0]  q_n;
	logic        vdu_m_rd, vdu_m_four, vdu_m_busy, vdu_m_ready;
	logic [31:3] vdu_m_a;
	logic        ata_m_rd, ata_m_busy, ata_m_ready;
	logic [31:3] ata_m_a;
`ifdef M2_CONSOLE
	// the console's CD drive's disc (below, by the ATAPI drive's place)
	logic        lc_sec_req, lc_sec_v, lc_sec_rdy;
`ifdef M2_CDPORT
	logic        cp_ev_v, cp_ev_taken, cp_cd_v, cp_cd_busy, cp_sl_rd, cp_disc, cp_synced, cp_idle;
	logic [2:0]  cp_ev_kind;
	logic [9:0]  cp_ev_d;
`ifdef M2_3DOM2
	logic        ms_w, ms_prst, ms_pop, ms_v, ms_cardless, ms_attn, ms_outfull;
	logic [1:0]  ms_wreg;
	logic [7:0]  ms_wdat, ms_q;
`endif
	logic [61:0] cp_cd_w;
	logic [31:3] cp_sl_a;
`endif
	logic [23:0] lc_sec_lba;
	logic [7:0]  lc_sec_d;
	// verilator lint_off PROCASSINIT
	logic [23:0] lc_nsect = 24'd0;
	// verilator lint_on PROCASSINIT
`endif
	logic        dsp_m_rd, dsp_m_busy, dsp_m_ready;
	logic [31:3] dsp_m_a;
	// (the audio DSP's DMA out of a FIFO, on the bus's DMA port below; every build)
	// verilator lint_off UNUSEDSIGNAL
	logic        dw_we, dw_taken;
	logic [31:3] dw_a;
	logic [63:0] dw_wd;
	logic [7:0]  dw_be;
	// verilator lint_on UNUSEDSIGNAL
	logic        mpg_m_rd;
	// verilator lint_off UNUSEDSIGNAL
	logic        mpg_m_busy, mpg_m_ready;   // (not used in a build without MPEG_CTL)
	// verilator lint_on UNUSEDSIGNAL
	logic [31:3] mpg_m_a;
`ifdef MPEG_HPS
	logic        mpg_m_we, mpg_hold;
	logic [63:0] mpg_m_wd;
	logic [7:0]  mpg_m_be;
`endif
	logic        te_m_rd, te_m_we, te_m_busy, te_m_ready, te_busy;
	logic [23:0] v_rgb;
	logic [31:3] te_m_a;
	logic [63:0] te_m_wd;
	logic [7:0]  te_m_be;
	logic [4:0]  te_int;
	logic [31:3] g_a;
	logic        g_rd, g_we;
	logic [7:0]  g_burst, g_be;
	logic [63:0] g_wd;
	logic        ymz_m_rd;
	// verilator lint_off UNUSEDSIGNAL
	logic        ymz_m_busy, ymz_m_ready;   // (not used in a build with NO_GUN_BOARD)
	// verilator lint_on UNUSEDSIGNAL
	logic [21:3] ymz_rom_a;
	wire  [31:3] ymz_m_a = {6'h15, 4'd0, ymz_rom_a};
	logic        dma_busy, dma_ready;
`ifdef DDR_REQ_REG
	logic        ddr_stall;             // (the request register below holds a request DDR3 has not taken)
`endif
	m2_bus bus
	(
		.clk, .rst, .hold(ld_pend),
		.c_rd, .c_we, .c_a, .c_burst, .c_wd, .c_be, .c_busy, .c_ready,
		.dma_rd, .dma_we, .dma_a, .dma_wd, .dma_be, .dma_busy, .dma_ready,
		.ata_rd(ata_m_rd), .ata_a(ata_m_a), .ata_busy(ata_m_busy), .ata_ready(ata_m_ready),
		.dsp_rd(dsp_m_rd), .dsp_a(dsp_m_a), .dsp_busy(dsp_m_busy), .dsp_ready(dsp_m_ready),
		.ymz_rd(ymz_m_rd), .ymz_a(ymz_m_a), .ymz_busy(ymz_m_busy), .ymz_ready(ymz_m_ready),
		.mpg_rd(mpg_m_rd), .mpg_a(mpg_m_a), .mpg_busy(mpg_m_busy), .mpg_ready(mpg_m_ready),
`ifdef MPEG_HPS
		.mpg_we(mpg_m_we), .mpg_wd(mpg_m_wd), .mpg_be(mpg_m_be),
`endif
		.vdu_rd(vdu_m_rd), .vdu_four(vdu_m_four), .vdu_a(vdu_m_a), .vdu_busy(vdu_m_busy), .vdu_ready(vdu_m_ready),
		.te_rd(te_m_rd), .te_we(te_m_we), .te_a(te_m_a), .te_wd(te_m_wd), .te_be(te_m_be), .te_busy(te_m_busy), .te_ready(te_m_ready),
`ifdef DDR_REQ_REG
		.ddr_busy(ddr_stall), .ddr_dout_ready,
`else
		.ddr_busy, .ddr_dout_ready,
`endif
		.g_rd, .g_we, .g_a, .g_burst, .g_wd, .g_be,
		.sn_v, .sn_t, .sn_a, .q_own, .q_n
	);
	// verilator lint_off UNUSEDSIGNAL
	map_t        m_g;
	// verilator lint_on UNUSEDSIGNAL
	// (the CD image's address is the drive's own: no CPU sees it)
`ifdef MPEG_HPS
`define M2_HPS_BLOCK
`endif
`ifdef M2_CONSOLE
`define M2_HPS_BLOCK
`endif
`ifdef M2_HPS_BLOCK
	// (and the block the MPEG unit shares with the ARM's decoder, MPEG_HPS: 512 KB at DDR3 0x30400000, after the ROM, before a debug
	// build's rings at 0x30800000; the unit's own addresses for it, 0x58000000 +, are no CPU's either. The console build's host
	// link, rtl/m2_hlink.sv, has its block in it too, at 0x58060000)
	localparam logic [27:19] MPEG_BASE = 9'h008;
	assign m_g = g_a[31:27] == 5'b01011 ? map_t'({1'b1, 1'b1, MPEG_BASE, g_a[18:3], 3'b000}) :
		g_a[31:27] == 5'b01010 ? map_t'({1'b1, 1'b1, g_a[26] ? 3'b011 : g_a[25] ? 3'b010 : 3'b001, g_a[24:3], 3'b000}) : map({g_a, 3'b000});
`else
	assign m_g = g_a[31:27] == 5'b01010 ? map_t'({1'b1, 1'b1, g_a[26] ? 3'b011 : g_a[25] ? 3'b010 : 3'b001, g_a[24:3], 3'b000}) : map({g_a, 3'b000});
`endif
`ifdef M2_BOTH
	wire [27:3] ld_ddr = ld_ram ? {8'h1f, ld_a[19:3]} : ld_ymz ? {6'b011000, ld_a[21:3]} : ld_cd ? {ld_a[25] ? 3'b010 : 3'b001, ld_a[24:3]} : {6'h0, ld_romc, ld_a[20:3]};
`elsif M2_CONSOLE
	wire [27:3] ld_ddr = ld_ram ? {8'h1f, ld_a[19:3]} : ld_ymz ? {6'b011000, ld_a[21:3]} : ld_cd ? {ld_a[25] ? 3'b010 : 3'b001, ld_a[24:3]} : {7'h0, ld_a[20:3]};
`else
	wire [27:3] ld_ddr = ld_ymz ? {6'b011000, ld_a[21:3]} : ld_cd ? {ld_a[25] ? 3'b010 : 3'b001, ld_a[24:3]} : {7'h0, ld_a[20:3]};
`endif
	// verilator lint_off UNUSEDSIGNAL
	logic        vdu_frame, vdu_flip;   // (vdu_frame: the pause's step; both for M2_FPS)
	// verilator lint_on UNUSEDSIGNAL
	always_ff @(posedge clk) stepping <= rst || !pause ? 1'b0 : step ? 1'b1 : vdu_frame ? 1'b0 : stepping;
`ifdef M2_FPS
	// a debug build's frame rate (rtl/m2_fps.sv): its writes go in the clocks nothing else uses DDR3
	logic        fps_wr;
	logic [28:0] fps_a;
	logic [63:0] fps_d;
`ifdef DDR_REQ_REG
	wire         fps_go = fps_wr && !ld_pend && !g_rd && !g_we && !ddr_stall;
`else
	wire         fps_go = fps_wr && !ld_pend && !g_rd && !g_we && !ddr_busy;
`endif
	m2_fps fps
	(
		.clk, .rst, .frame(vdu_frame), .flip(vdu_flip),
		.ret1({c_ret[0] && c_ret2[0], c_ret[0] && !c_ret2[0]}), .ret2({c_ret[1] && c_ret2[1], c_ret[1] && !c_ret2[1]}),
		.wr(fps_wr), .wr_ok(fps_go), .wr_a(fps_a), .wr_d(fps_d)
	);
`elsif DDR_REQ_REG
	wire         fps_go = 1'b0;         // (no frame-rate writes in this build)
	wire  [28:0] fps_a = 29'd0;
	wire  [63:0] fps_d = 64'd0;
`endif
`ifdef DDR_REQ_REG
	// DDR_REQ_REG: the request goes to DDR3 through a register, a clock later. The choice of master, the memory map and the
	// mux of the request then end in this register, not in the HPS port, whose place on the chip is fixed. The register holds
	// its request while DDR3 is busy (ddr_stall, the masters' busy then) and takes the next one in the clock its own is taken,
	// so requests still go one a clock, in the order the bus took them. A request taken here is the bus's "took": its read
	// is queued and its write snooped then, a clock or more before DDR3 has it, in the same order as before.
	wire  [7:0]  rq_burstcnt = ld_pend || fps_go ? 8'd1 : g_burst;
	wire  [28:0] rq_addr = fps_go ? fps_a : {4'b0011, ld_pend ? ld_ddr : m_g.a[27:3]};
	wire         rq_we = ld_pend || g_we || fps_go;
	wire  [63:0] rq_din = fps_go ? fps_d : ld_pend ? {8{ld_d}} : g_wd;
	wire  [7:0]  rq_be = fps_go ? 8'hff : ld_pend ? 8'h01 << ld_a[2:0] : g_be;
	assign ddr_stall = (ddr_rd || ddr_we) && ddr_busy;
	// (no request at power-up, before rst: the strobes' initial values, which Quartus keeps as their power-up levels. No
	// reset: it could drop a request DDR3 has not taken. Always, not always_ff, for the initial values)
	initial begin ddr_rd = 1'b0; ddr_we = 1'b0; end
	always @(posedge clk)
		if (!ddr_stall)
		begin
			ddr_rd <= g_rd; ddr_we <= rq_we;
			ddr_burstcnt <= rq_burstcnt; ddr_addr <= rq_addr; ddr_din <= rq_din; ddr_be <= rq_be;
		end
`elsif M2_FPS
	assign ddr_burstcnt = ld_pend || fps_go ? 8'd1 : g_burst;
	assign ddr_addr = fps_go ? fps_a : {4'b0011, ld_pend ? ld_ddr : m_g.a[27:3]};
	assign ddr_rd = g_rd;
	assign ddr_we = ld_pend || g_we || fps_go;
	assign ddr_din = fps_go ? fps_d : ld_pend ? {8{ld_d}} : g_wd;
	assign ddr_be = fps_go ? 8'hff : ld_pend ? 8'h01 << ld_a[2:0] : g_be;
`else
	assign ddr_burstcnt = ld_pend ? 8'd1 : g_burst;
	assign ddr_addr = {4'b0011, ld_pend ? ld_ddr : m_g.a[27:3]};
	assign ddr_rd = g_rd;
	assign ddr_we = ld_pend || g_we;
	assign ddr_din = ld_pend ? {8{ld_d}} : g_wd;
	assign ddr_be = ld_pend ? 8'h01 << ld_a[2:0] : g_be;
`endif

	// ---- the CPUs' resets (rst, or the CDE's: the CPU that asks): held until DDR3 has answered all its caches asked (so nothing
	// it answers reaches a request made after) -----------------------------------------------------------------------------
	logic        soft_rst, u_last;
	logic [1:0]  rs_n [0:N-1];          // (the CPU needs more than a clock of it)
	generate
	for (g = 0; g < N; g++)
	begin : g_rs
`ifdef M2_FZ35
		// (the FZ-35S: the CDE's soft reset is the system reset exception, 0x100, the CPU's state kept: the ROM's boot code
		// writes RESET_CNTL, runs isyncs, and its 0x100 handler goes back to SRR0 when SRR0 is in that run. A 602 takes SRESET
		// as that exception. It goes to both CPUs, one line: the M2 OS readies the slave CPU for it before it asks (the 3.0
		// kernel's SoftReset, SLAVE_SRESETPREP: MSR[IP] set, HID0 cleaned "so bootcode won't complain", then the slave dozes
		// in RAM), and the boot code's reset handler sends a slave back to doze in the ROM ("Identify slave CPUs and make them
		// doze"), out of the RAM the next OS is loaded into. How the M2X board wires it is not measured)
		// (a reset pulse on the CD console, the asking CPU's; the exception on the FZ-35S)
		wire sft = soft_rst && u_last == (g != 0) && !fz35;
		assign c_sres[g] = soft_rst && fz35;
`else
		wire sft = soft_rst && u_last == (g != 0);
`endif
		logic out;
		always_comb
		begin
			out = 1'b0;
			for (int j = 0; j < 12; j++) if (q_n > 4'(j) && q_own[j] == 3'(g)) out = 1'b1;
		end
		always_ff @(posedge clk)
		begin
			rs_n[g] <= sft ? 2'd3 : rs_n[g] != 2'd0 ? rs_n[g] - 2'd1 : 2'd0;
			rs[g] <= rst || sft || rs_n[g] != 2'd0 || (rs[g] && out);
		end
	end
	endgenerate

	// ---- the download -------------------------------------------------------------------------------------------------
	assign ld_wait = ld_pend;
	always_ff @(posedge clk)
`ifdef M2_CONSOLE
		// 5: the RAM image (the M2 development system's boot image and its debugger info block, where the host debugger put
		// them: MAME's konamim2.cpp machine_reset), its first 1 MB: M2 RAM 0x40F00000-0x40FFFFFF
		if (ld_wr && ld_sel == 3'd5) begin ld_pend <= 1'b1; ld_a <= ld_addr; ld_d <= ld_data; ld_cd <= 1'b0; ld_ymz <= 1'b0; ld_ram <= 1'b1; end
		else
`endif
`ifdef M2_BOTH
		// 6 and 7: the CD console's boot ROM, into its area (DDR3 0x30200000 +; 0, the FZ-35S's, at 0x30000000 below).
		// KonamiM2.sv: 6 a ROM picked in the CD console's "Load Boot ROM", 7 its default file (boot1.rom), not taken once
		// a 6 has come, as Main sends a remembered pick before the default file when the core starts
		if (ld_wr && ld_sel[2:1] == 2'b11 && !(ld_sel[0] && romc_pick)) begin ld_pend <= 1'b1; ld_a <= ld_addr; ld_d <= ld_data; ld_cd <= 1'b0; ld_ymz <= 1'b0; ld_ram <= 1'b0; end
		else
`endif
`ifdef M2_CONSOLE
		if (ld_wr && !ld_sel[1] && ld_sel != 3'd5) begin ld_pend <= 1'b1; ld_a <= ld_addr; ld_d <= ld_data; ld_cd <= ld_sel[0]; ld_ymz <= ld_sel[2]; ld_ram <= 1'b0; end
`else
		if (ld_wr && !ld_sel[1]) begin ld_pend <= 1'b1; ld_a <= ld_addr; ld_d <= ld_data; ld_cd <= ld_sel[0]; ld_ymz <= ld_sel[2]; end
`endif
`ifdef DDR_REQ_REG
		else if (!ddr_stall) ld_pend <= 1'b0;
`else
		else if (!ddr_busy) ld_pend <= 1'b0;
`endif
`ifdef M2_BOTH
	always_ff @(posedge clk)
		if (ld_wr)
		begin
			ld_romc <= ld_sel[2:1] == 2'b11;
			if (ld_sel == 3'd6) romc_pick <= 1'b1;
		end
`endif

	// ---- the registers: one CPU's access at a time: the choice, the access, the answer, a clock each ----------------------
	logic [N-1:0] u_pend;
	logic        s_clr;
`ifdef M2_FZ35
	// (the FZ-35S: no access is chosen in the clock an IDE register access is made, as the IDE controller reads a
	// chosen byte register in its choice clock: rtl/m2_m2x.sv)
	logic        ide_hold;
`ifdef MPEG_HPS
	wire         n_req = u_pend != 2'b00 && !mpg_hold && !s_clr && !ide_hold;
`else
	wire         n_req = u_pend != 2'b00 && !s_clr && !ide_hold;
`endif
`elsif MPEG_HPS
	wire         n_req = u_pend != 2'b00 && !mpg_hold && !s_clr;   // (the MPEG unit's log of its register writes has room)
`else
	wire         n_req = u_pend != 2'b00 && !s_clr;         // (not while the stubs' table is cleared after a reset)
`endif
	wire         n_s = !u_pend[0];
	logic        u_req, u_s, a_req, a_s, a_we;
	logic [31:0] u_pa;
	logic        u_we;
	logic [3:0]  u_size, a_size;
	logic [63:0] u_wdata;
	logic [31:0] a_w;
	logic [1:0]  a_off;
	always_ff @(posedge clk)
		if (rst) begin u_pend <= 2'b00; u_last <= 1'b0; c_u_ack <= 2'b00; u_req <= 1'b0; a_req <= 1'b0; end
		else
		begin
			u_pend <= (u_pend & ~(n_req ? (2'b01 << n_s) : 2'b00)) | c_u_req;
			u_req <= n_req; u_s <= n_s;
			u_pa <= c_u_pa[n_s]; u_we <= c_u_we[n_s]; u_size <= c_u_size[n_s]; u_wdata <= c_u_wd[n_s];
			a_req <= u_req; a_s <= u_s;
			c_u_ack <= a_req ? (2'b01 << a_s) : 2'b00;
			if (u_req) u_last <= u_s;
		end

	// ---- the register stubs -------------------------------------------------------------------------------------------
	// (rtl: m2_stubs, below: a word written at an address no device has is kept and read back)
	logic [31:0] s_d;

	// bytes [off, off + n) of a word, big-endian, right-aligned
	function automatic logic [63:0] rd_bytes(input logic [63:0] w, input logic [2:0] off, input logic [3:0] n);
		logic [63:0] v;
		v = 64'h0;
		for (int j = 0; j < 8; j++)
			if (4'(j) < n && 32'(off) + j < 8) v = {v[55:0], w[8 * (32'(off) + j) +: 8]};
		return v;
	endfunction

	// the registers whose reads MAME 0.289 makes constants (3dom2.cpp): CPUID (which CPU, and the DSW's video resolution: bit 30 set for
	// Low Res, the TV's raster; clear for High Res, the arcade monitor's, with arc)
	function automatic logic fixed_rd(input logic [31:2] a, input logic s, input logic hi, output logic [31:0] v);
		v = {s, !hi, 30'h0};
		return {a, 2'b00} == 32'h10000000;
	endfunction

	// ---- the BDA's registers, and the CDE ---------------------------------------------------------------------------------
	wire         u_cde = u_pa[31:16] == 16'h0400;
	wire         u_bda = u_pa[31:20] == 12'h000;
`ifdef M2_CONSOLE
	wire         u_pp = u_bda && u_pa[19:16] == 4'h7;   // 0x00070000-0x0007ffff: the control port (rtl/m2_cport.sv)
	logic        pp_int;            // (BDA line 22, INT_BDA_PB: the control port's DMA done)
	logic [8:0]  bda_line;          // (the BDA's video line: the control port's start line counts it)
`endif
	wire         u_kio = u_pa[31:24] == 8'h37;
`ifdef M2_FZ35
	// (the FZ-35S: no Konami drive at 0x3F000000; the M2X board's devices are there and around it, below)
	wire         u_ata = !fz35 && u_pa[31:24] == 8'h3f;
`else
	wire         u_ata = u_pa[31:24] == 8'h3f;
`endif
	wire         u_te = u_pa[31:16] == 16'h0004;
	// (0x000C0000-0x000FFFFF: reads of the TRAM, answered by the TE; writes as before. rtl/m2_te.sv, rule CPU-TRAM; every build)
	wire         u_tram = u_bda && u_pa[19:18] == 2'b11;
	wire         u_dsp = u_pa[31:16] == 16'h0006;
`ifdef MPEG_CTL
	wire         u_mpg = u_pa[31:16] == 16'h0008;
`else
	wire         u_mpg = 1'b0;          // (no MPEG unit in this build: its registers are stubs, as before it had one)
`endif
	wire         u_tk = u_pa[31:14] == 18'h0db00;       // 0x36c00000-0x36c03fff
`ifdef M2_CONSOLE
	wire         u_br = u_pa[31:12] == 20'h03000;       // 0x03000000-0x03000fff: the Bridgit (the console build)
`endif
`ifdef M2_FZ35
	wire         u_ymz = !fz35 && u_pa[31:4] == 28'h3e80000;     // (the CD console only)
	// The FZ-35S's M2X board: its IDE controller (rtl/m2_m2x.sv) at 0x35000000-0x3500001F and its data window
	// 0x35C00000-0x35FFFFFF. The rest are register stubs (what is written reads back) with the bytes that read fixed values,
	// as measured on an FZ-35S at rest:
	//   M2X registers 0x3F800000-0x3F80000F: 00 00 44 00 03 05 05 00 00 60 11 00 00 00 00 00. Bytes 1, 5 and 6 are the ones
	//     the boot ROM writes: they read back what was written; the others read the measured value. Byte 0 bit 6 is the IDE
	//     interrupt request (0 at rest; that it is the request is MAME's FZ-35S machine, not measured). Byte 9 bits 5 and 6
	//     tell the ROM the battery clock and M2XSRAM are fitted
	//   M2XPARA 0x3E800000-0x3E80000F: bytes 0-3 read FF FF 41 00 (byte 2 bit 6: the video output is a TV); bytes 4-15 read
	//     back what was written (measured at rest: bytes 4-7 00 00 80 00)
	//   the two PC16550 UARTs 0x3E000000 and 0x3E400000 (8 bytes each: nothing on their lines; an idle one measured reads line
	//     status 0x60, "transmitter empty", interrupt identification 0x01, "none pending"; the scratch register keeps what is
	//     written, which is how the ROM finds them)
	//   the battery clock (an RTC-4553 on four byte lines at 0x3D000000): reads 0 (its data-out byte measured 00 at rest)
	// All else in BIOBUS slot 7 reads 0 and drops writes. (On an FZ-35S slot 7 is an undriven bus there: its words read
	// F7F7 in the low half and change in the high half. Not modeled.) M2XSRAM is memory (map(), above)
	// (the M2X board's addresses are decoded on the FZ-35S only)
	wire         u_ide = fz35 && (u_pa[31:5] == 27'h1a80000 || u_pa[31:22] == 10'h0d7);
	wire         u_m2x = fz35 && u_pa[31:4] == 28'h3f80000;
	wire         u_para = fz35 && u_pa[31:4] == 28'h3e80000;
	wire         u_uart = fz35 && (u_pa[31:3] == 29'h07c00000 || u_pa[31:3] == 29'h07c80000);
	logic        m2x_intrq, m2x_slave, a_ide, cd_wr;
	logic [15:0] cd_wd;
	logic [31:0] m2x_rd;
`else
	wire         u_ymz = u_pa[31:4] == 28'h3e80000;     // 0x3e800000-0x3e80000f: the YMZ280B, on Evil Night's sub board
`endif
	logic [31:0] cde_rd, bda_rd, te_rd, dsp_rd, mpg_rd;
	logic        dsp_int, mpg_int;
	logic [15:0] kio_rd, atapi_rd;
	logic        cde_int;
	logic        cd_rd, cd_valid, cd_int;
	logic [15:0] cd_d;
	// verilator lint_off PINCONNECTEMPTY
	// the board, from the download (kept through a reset)
`ifdef M2_3DOM2
	// (the console as 3DOM2 in _Console has no MRA to send it: the development card's, 2 x 8 MB of RAM, no arcade bits)
	wire         ram8 = 1'b1, cd_stream = 1'b0, arc = 1'b0;
`else
	logic        ram8 = 1'b0;
	// verilator lint_off UNUSEDSIGNAL
	// verilator lint_off PROCASSINIT
	logic        cd_stream = 1'b0;      // (bit 3: the CD's data sectors from the mounted image, not memory; only with CD_STREAM)
	// verilator lint_on PROCASSINIT
	// verilator lint_on UNUSEDSIGNAL
	// verilator lint_off PROCASSINIT
	logic        arc = 1'b0;            // (bit 4: the arcade monitor's raster, 512 x 384, and High Res in CPUID: Hell Night's)
	// verilator lint_on PROCASSINIT
	always_ff @(posedge clk)
		if (ld_wr && ld_sel == 3'd3 && ld_addr == 26'h2000) begin ram8 <= ld_data[0]; cd_stream <= ld_data[3]; arc <= ld_data[4]; end
`endif
	m2_bda bda
	(
		.clk, .rst, .arc, .vpos,
`ifdef M2_CONSOLE
		.field(vfield),
`endif
		.mcfg0(ram8 ? 32'h0000b400 : 32'h00004800),     // (5: 8 MB, 2: 4 MB, as MAME's ramsize_to_mcfg_field)
		.a(u_pa[19:2]), .we(u_req && u_we && u_bda), .wd(u_wdata[31:0]), .rd(bda_rd),
`ifdef M2_CONSOLE
		.lines({te_int, mpg_int, dsp_int, 2'b00, pp_int, 18'h0, cde_int, 3'b000}),
		.ppc1_int, .ppc2_int, .line(bda_line)
`else
		.lines({te_int, mpg_int, dsp_int, 21'h0, cde_int, 3'b000}),
		.ppc1_int, .ppc2_int, .line()
`endif
	);
	// verilator lint_on PINCONNECTEMPTY
	// verilator lint_off PINCONNECTEMPTY
	m2_cde cde
	(
		.clk, .rst,
		.a(u_pa[15:2]), .we(u_req && u_we && u_cde), .wd(u_wdata[31:0]), .rd(cde_rd),
		.soft_rst, .intr(cde_int),
		.dma_rd(cde_dma_rd), .dma_we(cde_dma_we), .dma_a(cde_dma_a), .dma_wd(cde_dma_wd), .dma_be(cde_dma_be),
		.dma_busy(cde_dma_busy), .dma_ready, .dma_dout(ddr_dout),
		.ata_rd(cd_rd), .ata_valid(cd_valid), .ata_d(cd_d)
`ifdef M2_FZ35
		, .gpio1(m2x_intrq), .slave(m2x_slave), .ata_wr(cd_wr), .ata_wd(cd_wd)
		, .fz35
`endif
`ifdef M2_CONSOLE
		, .re(u_req && !u_we && u_cde), .disc(lc_nsect != 24'd0), .nsect(lc_nsect),
		.sec_req(lc_sec_req), .sec_lba(lc_sec_lba), .sec_v(lc_sec_v), .sec_d(lc_sec_d), .sec_rdy(lc_sec_rdy)
`ifdef M2_CDPORT
		, .ev_v(cp_ev_v), .ev_kind(cp_ev_kind), .ev_d(cp_ev_d), .ev_taken(cp_ev_taken),
		.cd_v(cp_cd_v), .cd_w(cp_cd_w), .cd_busy(cp_cd_busy),
		.sl_rd(cp_sl_rd), .sl_a(cp_sl_a), .sl_busy(ata_m_busy), .sl_ready(ata_m_ready),
		.hl_disc(cp_disc), .hl_synced(cp_synced), .hl_idle(cp_idle)
`ifdef M2_3DOM2
		, .ms_w, .ms_wreg, .ms_wdat, .ms_prst, .ms_pop, .ms_v, .ms_q, .ms_cardless, .ms_attn, .ms_outfull, .tstation
`endif
`endif
`endif
	);
	// verilator lint_on PINCONNECTEMPTY
`ifdef M2_3DOM2
`ifndef M2_CARD_CORE
	m2_error_M2_3DOM2_needs_M2_CARD_CORE m2_3dom2_needs_card();   // (the storage card is the core's, rtl/m2_card.sv)
`endif
`endif
`ifdef M2_BOTH
	// (the CD console and the FZ-35S's M2X board, one machine or the other at a time, by the OSD's Machine option)
`ifndef M2_FZ35
	m2_error_M2_BOTH_needs_M2_FZ35 m2_both_needs_fz35();
`endif
`ifndef M2_3DOM2
	m2_error_M2_BOTH_needs_M2_3DOM2 m2_both_needs_3dom2();
`endif
`endif
`ifdef M2_CARD_CORE
	// the storage card in the core, on the CDE's MicroSlot (rtl/m2_card.sv); its power-on is the machine's reset
`ifndef M2_CARD_M10K
	// (its 128 KB in DDR3, through the DMA port below: the port's lowest turn)
	logic        cc_rd, cc_we, cc_out, cc_taken, cc_ready;
	logic [31:3] cc_a;
	logic [63:0] cc_wd;
	logic [7:0]  cc_be;
`ifdef M2_BOTH
	// (on the FZ-35S the card's image slot holds M2XSRAM: a CPU's write the bus takes there, 0x3FC00000-0x3FFFFFFF, marks
	// it for the next write-back. Only the CPUs write it: the CDE's DMA ends a write to BIOBUS slot 7 at once, and the
	// card's own loading writes are not CPU writes)
	logic        sram_w;
	always_ff @(posedge clk)
		sram_w <= fz35 && ((c_we[0] && !c_busy[0] && c_a[0][31:22] == 10'h0ff) || (c_we[1] && !c_busy[1] && c_a[1][31:22] == 10'h0ff));
`endif
`endif
	m2_card card
	(
		.clk, .m2_rst(rst),
		.w(ms_w), .wreg(ms_wreg), .wd(ms_wdat), .prst(ms_prst), .pop(ms_pop),
		.v(ms_v), .q(ms_q), .cardless(ms_cardless), .attn(ms_attn), .outfull(ms_outfull),
		.opt_in(card_opt), .mounted(card_mounted), .readonly(card_readonly), .size(card_size),
		.sd_lba(card_lba), .sd_rd(card_rd), .sd_wr(card_wr), .sd_ack(card_ack),
		.sd_buff_addr(card_baddr), .sd_buff_dout(card_bdout), .sd_buff_din(card_bdin), .sd_buff_wr(card_bwr),
		.osd(card_osd), .busy(card_busy)
`ifndef M2_CARD_M10K
		, .m_rd(cc_rd), .m_we(cc_we), .m_a(cc_a), .m_wd(cc_wd), .m_be(cc_be), .m_taken(cc_taken), .m_ready(cc_ready),
		.m_dout(ddr_dout)
`ifdef M2_BOTH
		, .sram(fz35), .sram_w, .mounted_s(sram_mounted)
`endif
`endif
	);
`endif
`ifdef M2_CONSOLE
	// The host link's writes into M2 RAM (the console build): through the bus's DMA port, which tells both CPUs' caches
	// of every write, as the real Bridgit's PowerBus writes are snooped by the 602s. The host's writes written straight
	// into DDR3 aren't seen by a cache holding the line (dipir spins on its command channel's busy flag: dipir/hostutil.c).
	// The host link (rtl/m2_hlink.sv) also reads its block in DDR3 through this port. The CDE's own DMA goes first, except
	// while the link's read is out (then the CDE waits: the port's data comes back marked only "the DMA port's"), and the
	// link reads only when no read of the CDE's is out.
	logic        hl_rd, hl_we, hl_out;
	logic [31:3] hl_a;
	logic [63:0] hl_wd;
	logic [7:0]  hl_be;
	logic [1:0]  dma_out;           // (the port's reads out, either side's)
`ifdef M2_CARD_CORE
`ifndef M2_CARD_M10K
	wire         cde_go = (cde_dma_rd || cde_dma_we) && !hl_out && !cc_out;
`else
	wire         cde_go = (cde_dma_rd || cde_dma_we) && !hl_out;
`endif
`else
	wire         cde_go = (cde_dma_rd || cde_dma_we) && !hl_out;
`endif
	// (none in reset: a read taken then would come back after dma_out's clear and take it below zero for good)
	wire         hl_go = (hl_we || (hl_rd && dma_out == 2'd0)) && !cde_go && !hl_out && !rst;
	// The control port's writes (the pads' bytes, at most 256 a sample): the port's lowest turn. It only writes, so it has no
	// read out to wait for; every write on the port is told to the caches like the others'
	logic        pp_we;
	logic [31:3] pp_a;
	logic [63:0] pp_wd;
	logic [7:0]  pp_be;
	// The audio DSP's DMA out of a FIFO (two bytes a write, IMSA's): after the CD's and the host link's, before the pads'. It
	// only writes, as the control port
	wire         dw_go = dw_we && !cde_go && !hl_go && !hl_out && !rst;
	assign dw_taken = dw_go && !dma_busy;
	wire         pp_go = pp_we && !cde_go && !hl_go && !dw_go && !hl_out && !rst;
`ifdef M2_CARD_CORE
`ifndef M2_CARD_M10K
	// The storage card's image in DDR3 (rtl/m2_card.sv): after the pads', the last. Its writes go in reset too (the card loads
	// while the machine waits); its reads, one at a time, as the link's: none in reset, none while another read is out, and
	// no other read while its read is out
	wire         cc_go = (cc_we || (cc_rd && dma_out == 2'd0 && !rst)) && !cde_go && !hl_go && !dw_go && !pp_go && !hl_out && !cc_out;
	assign cc_taken = cc_go && !dma_busy;
	assign cc_ready = dma_ready && cc_out;
	assign dma_rd = cde_go ? cde_dma_rd : hl_go ? hl_rd : cc_go && cc_rd;
	assign dma_we = cde_go ? cde_dma_we : hl_go ? hl_we : dw_go || pp_go || (cc_go && cc_we);
	assign dma_a  = cde_go ? cde_dma_a : hl_go ? hl_a : dw_go ? dw_a : pp_go ? pp_a : cc_a;
	assign dma_wd = cde_go ? cde_dma_wd : hl_go ? hl_wd : dw_go ? dw_wd : pp_go ? pp_wd : cc_wd;
	assign dma_be = cde_go ? cde_dma_be : hl_go ? hl_be : dw_go ? dw_be : pp_go ? pp_be : cc_be;
	assign cde_dma_busy = dma_busy || hl_out || cc_out;
	always_ff @(posedge clk)
		if (rst) cc_out <= 1'b0;
		else if (cc_go && cc_rd && !dma_busy) cc_out <= 1'b1;
		else if (dma_ready) cc_out <= 1'b0;
`else
	assign dma_rd = cde_go ? cde_dma_rd : hl_go && hl_rd;
	assign dma_we = cde_go ? cde_dma_we : hl_go ? hl_we : dw_go || pp_go;
	assign dma_a  = cde_go ? cde_dma_a : hl_go ? hl_a : dw_go ? dw_a : pp_a;
	assign dma_wd = cde_go ? cde_dma_wd : hl_go ? hl_wd : dw_go ? dw_wd : pp_wd;
	assign dma_be = cde_go ? cde_dma_be : hl_go ? hl_be : dw_go ? dw_be : pp_be;
	assign cde_dma_busy = dma_busy || hl_out;
`endif
`else
	assign dma_rd = cde_go ? cde_dma_rd : hl_go && hl_rd;
	assign dma_we = cde_go ? cde_dma_we : hl_go ? hl_we : dw_go || pp_go;
	assign dma_a  = cde_go ? cde_dma_a : hl_go ? hl_a : dw_go ? dw_a : pp_a;
	assign dma_wd = cde_go ? cde_dma_wd : hl_go ? hl_wd : dw_go ? dw_wd : pp_wd;
	assign dma_be = cde_go ? cde_dma_be : hl_go ? hl_be : dw_go ? dw_be : pp_be;
	assign cde_dma_busy = dma_busy || hl_out;
`endif
	// the VLOC count of the BDA's line (rtl/m2_bda.sv vl(): the raster's line + 1), which CPST counts
	wire  [10:0] pp_vloc = 11'(bda_line) + 11'd1;
	logic [31:0] pp_rd;
	m2_cport cport
	(
		.clk, .rst,
		.a(u_pa[4:2]), .we(u_req && u_we && u_pp), .wd(u_wdata[31:0]), .rd(pp_rd),
		.vloc(pp_vloc),
		.m2pad(pp_m2pad), .btn1(pp_btn[0]), .btn2(pp_btn[1]), .x1(pp_x[0]), .y1(pp_y[0]), .x2(pp_x[1]), .y2(pp_y[1]),
		.lt1(pp_lt[0]), .rt1(pp_rt[0]), .lt2(pp_lt[1]), .rt2(pp_rt[1]),
`ifdef M2_FZ35
		.fz35,
`else
		.fz35(1'b0),
`endif
		.m_we(pp_we), .m_a(pp_a), .m_wd(pp_wd), .m_be(pp_be), .m_taken(pp_go && !dma_busy),
		.intr(pp_int)
	);
	always_ff @(posedge clk)
		if (rst) begin dma_out <= 2'd0; hl_out <= 1'b0; end
		else
		begin
			dma_out <= dma_out + 2'(dma_rd && !dma_busy) - 2'(dma_ready);
			if (hl_go && hl_rd && !dma_busy) hl_out <= 1'b1;
			else if (dma_ready) hl_out <= 1'b0;
		end
	logic [31:0] br_door;
	logic        br_pend, br_ack;
`ifdef M2_CDPORT
	// (M2_CDPORT: the CD drive's logic is the host's; rtl/m2_cdport.sv in the CDE is the core's side, the link carries it)
`ifdef M2_3DOM2
	// (the card in the core: the link without its CARD path, version 2, the CD drive alone)
	m2_hlink #(.CD(1'b1)) hlink
`else
	m2_hlink #(.CD(1'b1)) hlink
`endif
	(
		.clk, .rst,
		.door(br_door), .pend(br_pend), .ack(br_ack),
		.m_rd(hl_rd), .m_we(hl_we), .m_a(hl_a), .m_wd(hl_wd), .m_be(hl_be),
		.m_taken(hl_go && !dma_busy), .m_ready(dma_ready && hl_out), .m_dout(ddr_dout),
		.ev_v(cp_ev_v), .ev_kind(cp_ev_kind), .ev_d(cp_ev_d), .ev_taken(cp_ev_taken),
		.cd_v(cp_cd_v), .cd_w(cp_cd_w), .cd_busy(cp_cd_busy), .disc(cp_disc),
`ifdef M2_3DOM2
		// verilator lint_off PINCONNECTEMPTY
		.card_in(),
		// verilator lint_on PINCONNECTEMPTY
`else
		// verilator lint_off PINCONNECTEMPTY
		.card_in(),
		// verilator lint_on PINCONNECTEMPTY
`endif
		.synced(cp_synced), .idle(cp_idle)
	);
`else
	// verilator lint_off PINCONNECTEMPTY
	m2_hlink hlink
	(
		.clk, .rst,
		.door(br_door), .pend(br_pend), .ack(br_ack),
		.m_rd(hl_rd), .m_we(hl_we), .m_a(hl_a), .m_wd(hl_wd), .m_be(hl_be),
		.m_taken(hl_go && !dma_busy), .m_ready(dma_ready && hl_out), .m_dout(ddr_dout),
		.ev_v(1'b0), .ev_kind(3'd0), .ev_d(10'd0), .ev_taken(), .cd_v(), .cd_w(), .cd_busy(1'b0), .disc(), .card_in(), .synced(), .idle()
	);
	// verilator lint_on PINCONNECTEMPTY
`endif
`else
	// The bus's DMA port: the CDE's DMA, then the audio DSP's DMA out of a FIFO (the chip's)
	wire         cde_go = cde_dma_rd || cde_dma_we;
	wire         dw_go = dw_we && !cde_go && !rst;
	assign dw_taken = dw_go && !dma_busy;
	assign dma_rd = cde_dma_rd;
	assign dma_we = cde_go ? cde_dma_we : dw_go;
	assign dma_a  = cde_go ? cde_dma_a : dw_a;
	assign dma_wd = cde_go ? cde_dma_wd : dw_wd;
	assign dma_be = cde_go ? cde_dma_be : dw_be;
	assign cde_dma_busy = dma_busy;
`endif
	m2_vdu vdu
	(
		.clk, .rst, .arc,
		.a(u_pa[5:2]), .we(u_req && u_we && u_pa[31:8] == 24'h000300), .wd(u_wdata[31:0]),
`ifdef M2_CONSOLE
		.hpos, .vpos, .rgb(v_rgb), .on(vdu_on), .frame(vdu_frame), .flip(vdu_flip), .f1(vdu_f1),
		.field(vfield),
`else
		.hpos, .vpos, .rgb(v_rgb), .on(vdu_on), .frame(vdu_frame), .flip(vdu_flip),
`endif
`ifdef VDU_P480
		.p480, .p_hpos, .p_half,
`endif
		.m_rd(vdu_m_rd), .m_four(vdu_m_four), .m_a(vdu_m_a), .m_busy(vdu_m_busy), .m_ready(vdu_m_ready), .m_dout(ddr_dout)
	);
	// verilator lint_off PINCONNECTEMPTY
	m2_te te
	(
		.clk, .rst,
		.a(u_pa[15:2]), .we(u_req && u_we && u_te), .wd(u_wdata[31:0]), .rd(te_rd),
		.pre_a(c_u_pa[n_s][19:2]),
		.intr(te_int),
		.m_rd(te_m_rd), .m_we(te_m_we), .m_a(te_m_a), .m_wd(te_m_wd), .m_be(te_m_be), .m_busy(te_m_busy), .m_ready(te_m_ready), .m_dout(ddr_dout),
`ifdef Z_SDRAM
		.clk_mem, .sd_late, .sd_ready(), .z_idle(), .sd_a, .sd_ba, .sd_dqm, .sd_nras, .sd_ncas, .sd_nwe, .sd_dq_o, .sd_dq_oe, .sd_dq_i,
`endif
		.busy(te_busy)
	);
	// verilator lint_on PINCONNECTEMPTY
`ifdef M2_HWPROF
	// a debug build's profile over the picture (rtl/m2_prof.sv)
	m2_prof prof
	(
		.clk, .rst,
		.ev({c_perf[0] == 4'd8, c_perf[0] == 4'd7, c_perf[0] == 4'd6, c_perf[0] == 4'd5, c_perf[0] == 4'd4, c_perf[0] == 4'd3, c_perf[0] == 4'd2, c_perf[0] == 4'd1,
		      c_pf[0], c_ret[0], te_busy}),
		.hpos, .vpos, .rgb_in(v_rgb), .rgb
	);
`else
	assign rgb = v_rgb;
`endif
	// the MPEG unit: its control, no pictures (rtl/m2_mpeg.sv); only in a build with MPEG_CTL (Battle Tryst's)
`ifdef MPEG_CTL
	m2_mpeg mpeg
	(
		.clk, .rst,
		.a(u_pa[9:2]), .we(u_req && u_we && u_mpg), .wd(u_wdata[31:0]), .rd(mpg_rd), .intr(mpg_int),
`ifdef MPEG_HPS
		.m_we(mpg_m_we), .m_wd(mpg_m_wd), .m_be(mpg_m_be), .hold(mpg_hold),
`endif
		.m_rd(mpg_m_rd), .m_a(mpg_m_a), .m_busy(mpg_m_busy), .m_ready(mpg_m_ready), .m_dout(ddr_dout)
	);
`else
	assign mpg_rd = 32'h0;
	assign mpg_int = 1'b0;
	assign mpg_m_rd = 1'b0;
	assign mpg_m_a = '0;
`endif
	// 44.1 kHz, from 66.67 MHz
	logic [10:0] dac_n;
	logic [15:0] dac_l, dac_r;
	// (none while the pause holds: the DSP, the CD audio and the YMZ280B wait)
	wire         dac_tick = dac_n == 11'd1511 && !hold;
	wire         dac_half = dac_n == 11'd755 && !hold;
	always_ff @(posedge clk) dac_n <= rst || dac_tick ? 11'd0 : hold ? dac_n : dac_n + 11'd1;
`ifdef DSPP_FAST
	// (the audio DSP that takes a code word a clock, as the chip; same ports)
	m2_dspp_fast dsp
`else
	m2_dspp dsp
`endif
	(
		.clk, .rst,
		.pre_a(c_u_pa[n_s][11:2]), .a(u_pa[15:2]), .we(u_req && u_we && u_dsp), .wd(u_wdata[31:0]), .rd(dsp_rd), .intr(dsp_int),
		.m_rd(dsp_m_rd), .m_a(dsp_m_a), .m_busy(dsp_m_busy), .m_ready(dsp_m_ready), .m_dout(ddr_dout),
		.mw_we(dw_we), .mw_a(dw_a), .mw_wd(dw_wd), .mw_be(dw_be), .mw_taken(dw_taken),
		.dac_tick, .dac_l, .dac_r
	);
	logic        cd_play, cd_stop, cd_playing, cd_finished, cd_paused;
	logic [7:0]  cd_vol_l, cd_vol_r;
	logic [23:0] cd_lba, cd_len, cd_pos;
	// verilator lint_off UNUSEDSIGNAL
	logic [15:0] cda_l, cda_r;
	// verilator lint_on UNUSEDSIGNAL
	// the mounted image's SD port: the audio's and the drive's (a data sector, when it streams them) in turn, each until its read's done
	logic [31:0] cda_sd_lba, ata_sd_lba;
	logic        cda_sd_rd, ata_sd_rd, sd_ack1;
	logic [1:0]  sd_own;                // nobody, the audio, the drive
	always_ff @(posedge clk)
	begin
		sd_ack1 <= sd_ack;
		if (rst) sd_own <= 2'd0;
		else if (sd_own == 2'd0) sd_own <= ata_sd_rd ? 2'd2 : cda_sd_rd ? 2'd1 : 2'd0;
		else if (sd_ack1 && !sd_ack) sd_own <= 2'd0;
	end
	assign sd_lba = sd_own == 2'd2 ? ata_sd_lba : cda_sd_lba;
	assign sd_rd = (sd_own == 2'd1 && cda_sd_rd) || (sd_own == 2'd2 && ata_sd_rd);
	// (the image hasn't the 2 s between the data track and the first of the audio; the data track's own sectors are never played)
`ifdef M2_CONSOLE
	// (the console build, stage 0: no CD audio yet, and no Konami drive; the console's drive comes later. A stub, for fit 1)
	assign cd_pos = 24'd0; assign cd_playing = 1'b0; assign cd_finished = 1'b0;
	assign cda_sd_lba = 32'd0; assign cda_sd_rd = 1'b0; assign cda_l = 16'd0; assign cda_r = 16'd0;
`else
	m2_cdda #(.LBA0(24'd150)) cdda
	(
		.clk, .rst, .tick(dac_tick),
		.play(cd_play), .lba(cd_lba), .len(cd_len), .stop(cd_stop), .paused(cd_paused), .pos(cd_pos), .playing(cd_playing), .finished(cd_finished),
		.mounted(cd_mounted), .sd_lba(cda_sd_lba), .sd_rd(cda_sd_rd), .sd_ack(sd_ack && sd_own == 2'd1), .sd_wr(sd_wr && sd_own == 2'd1), .sd_d,
		.l(cda_l), .r(cda_r)
	);
`endif
	// the mix, as MAME's: the DSP at full, the CD at half and at the game's volume
	function automatic logic [15:0] mix(input logic [15:0] d, input logic [14:0] c);
		logic signed [16:0] s;
		s = 17'($signed(d)) + 17'($signed(c));
		return s[16] == s[15] ? s[15:0] : s[16] ? 16'h8000 : 16'h7fff;
	endfunction
	// verilator lint_off UNUSEDSIGNAL
	logic signed [24:0] cdv_l, cdv_r;
	// verilator lint_on UNUSEDSIGNAL
	logic [15:0] mix0_l, mix0_r;
	function automatic logic [15:0] mix_ymz(input logic [15:0] a, input logic signed [15:0] b);
		logic signed [16:0] s;
		s = 17'($signed(a)) + 17'(b);
		return s[16] == s[15] ? s[15:0] : s[16] ? 16'h8000 : 16'h7fff;
	endfunction
	// the YMZ280B (Evil Night's sub board): its samples are in DDR3, its registers at 0x3e800000, the select at +0 and the data at +2, a byte in bits 15:8 of a 16-bit access,
	// as the game makes them (MAME's unit mask allows the byte lanes of any size)
	logic [7:0]  ymz_ext, ymz_st;
	logic signed [15:0] ymz_l, ymz_r;
	// the gun games' sub board's YMZ280B: not in a build with NO_GUN_BOARD (Heat of Eleven's, Battle Tryst's), and never with MPEG_CTL,
	// as the MPEG unit and the YMZ280B are both master 7 of the bus (rtl/m2_bus.sv)
`ifdef MPEG_CTL
`ifndef NO_GUN_BOARD
	m2_error_MPEG_CTL_needs_NO_GUN_BOARD mpeg_ctl_needs_no_gun_board();   // (a build with MPEG_CTL must also set NO_GUN_BOARD)
`endif
`endif
`ifndef NO_GUN_BOARD
	wire         ymz_wr = u_req && u_we && u_ymz;
	wire         ymz_rd = u_req && !u_we && u_ymz;
	m2_ymz280b ymz
	(
		.clk, .rst, .tick(dac_half || dac_tick),
		.sel_we(ymz_wr && (u_size == 4'd4 || !u_pa[1])), .sel_d(u_size == 4'd4 ? u_wdata[31:24] : u_size == 4'd2 ? u_wdata[15:8] : u_wdata[7:0]),
		.dat_we(ymz_wr && (u_size == 4'd4 || u_pa[1])), .dat_d(u_size == 4'd1 ? u_wdata[7:0] : u_wdata[15:8]),
		.ext_rd(ymz_rd && !u_pa[1]), .st_rd(ymz_rd && (u_pa[1] || u_size == 4'd4)), .ext_q(ymz_ext), .st_q(ymz_st),
		.m_rd(ymz_m_rd), .m_a(ymz_rom_a), .m_busy(ymz_m_busy), .m_ready(ymz_m_ready), .m_dout(ddr_dout),
		.out_l(ymz_l), .out_r(ymz_r), .rnd_done(), .rnd_l(), .rnd_r()
	);
`else
	// (NO_GUN_BOARD: no YMZ280B; its registers read 0, it adds nothing to the sound, and master 7 of the bus is the MPEG unit's or no one's)
	assign ymz_ext = 8'h00; assign ymz_st = 8'h00;
	assign ymz_l = 16'sd0; assign ymz_r = 16'sd0;
	assign ymz_m_rd = 1'b0; assign ymz_rom_a = '0;
`endif
	always_ff @(posedge clk)
	begin
		cdv_l <= $signed(cda_l) * $signed({1'b0, cd_vol_l});
		cdv_r <= $signed(cda_r) * $signed({1'b0, cd_vol_r});
		mix0_l <= mix(dac_l, cdv_l[23:9]);
		mix0_r <= mix(dac_r, cdv_r[23:9]);
		// on the 44.1 kHz tick only: the YMZ280B's value changes when its round ends, which is later or sooner as DDR3 answers, and
		// MiSTer's audio filter, running far faster than 44.1 kHz, hears that wander as static under every sound
		if (dac_tick)
		begin
			audio_l <= mix_ymz(mix0_l, ymz_l);
			audio_r <= mix_ymz(mix0_r, ymz_r);
		end
	end
	// (the CD's data sectors streamed from the mounted image: only in a build with CD_STREAM, for its read-ahead ring's 32 KB of block RAM)
`ifdef CD_STREAM
	wire         ata_stream = cd_stream && cd_mounted;
`else
	wire         ata_stream = 1'b0;
`endif
`ifdef M2_CONSOLE
	// (the console build, stage 0: no ATAPI drive. Its registers read 0; no interrupt, no memory or SD reads, no CD audio commands.
	// The console's LCCD drive takes its place later, and with it CD_STREAM's ring again)
`ifdef M2_FZ35
	assign atapi_rd = 16'd0; assign cd_int = 1'b0;
	// (the FZ-35S) the M2X board's IDE controller (rtl/m2_m2x.sv): the CPU's accesses from the register path, its reads
	// answered in the answer clock (below, u_rdata); the CDE's DMA reads of the data window; the drives' interrupt request
	// (GPIO1 on the CDE, and an M2X register bit above); Main's side on the EXT_BUS
	m2_m2x m2x
	(
		.clk, .rst,
		.pre(fz35 && n_req && c_u_pa[n_s][31:5] == 27'h1a80000 && !c_u_we[n_s]), .pre_a(c_u_pa[n_s][4:0]),
		.req(u_req && u_ide), .we(u_we), .win(u_pa[22]), .a(u_pa[4:0]), .size(u_size), .wd(u_wdata[31:0]), .rd(m2x_rd),
		.ata_rd(cd_rd), .ata_wr(cd_wr), .ata_wd(cd_wd), .ata_valid(cd_valid), .ata_d(cd_d), .intrq(m2x_intrq), .slave(m2x_slave),
		.ext_ctl, .ext_in, .ext_oe, .ext_out, .seek_on(fz35_seek)
	);
	always_ff @(posedge clk) if (u_req) a_ide <= u_ide && !u_we;
	assign ide_hold = u_req && u_ide;
`else
	assign atapi_rd = 16'd0; assign cd_int = 1'b0; assign cd_valid = 1'b0; assign cd_d = 16'd0;
`endif
	assign ata_sd_lba = 32'd0; assign ata_sd_rd = 1'b0;
	assign cd_play = 1'b0; assign cd_stop = 1'b0; assign cd_lba = 24'd0; assign cd_len = 24'd0; assign cd_paused = 1'b0;
	assign cd_vol_l = 8'd0; assign cd_vol_r = 8'd0;
	// The console's CD drive (rtl/m2_lccd.sv, in the CDE) reads its disc, a plain ISO downloaded as index 1 (DDR3 0x32000000
	// on, the bus's 0x50000000: sector n at 0x50000000 + 2,048 n), through the ATAPI drive's port on the bus: 4 words (32
	// bytes) a read, handed to the drive a byte at a time. The disc's size: the download's last byte. (A large disc, IMSA's
	// 670 MB, will stream from the SD card instead: later)
	typedef enum logic [1:0] { R_IDLE, R_REQ, R_WAIT, R_OUT } rst_t;
	rst_t        r_st;
	logic [31:3] r_a;
	logic [6:0]  r_left;                // 32-byte reads left of the sector
	logic [255:0] r_buf;
	logic [1:0]  r_w;                   // words of the read in
	logic [4:0]  r_b;                   // the byte handed over next
`ifdef M2_CDPORT
	// (M2_CDPORT: the port reads its block slots through this port itself; the reader below has nothing to do)
	assign ata_m_rd = cp_sl_rd;
	assign ata_m_a = cp_sl_a;
`else
	assign ata_m_rd = r_st == R_REQ;
	assign ata_m_a = r_a;
`endif
	assign lc_sec_v = r_st == R_OUT;
	assign lc_sec_d = r_buf[8 * r_b +: 8];
	always_ff @(posedge clk)
		if (rst) r_st <= R_IDLE;
		else
			case (r_st)
				R_IDLE: if (lc_sec_req) begin r_a <= 29'h0a000000 + 29'({lc_sec_lba, 8'h00}); r_left <= 7'd64; r_st <= R_REQ; end
				R_REQ: if (!ata_m_busy) begin r_w <= 2'd0; r_st <= R_WAIT; end
				R_WAIT:
					if (ata_m_ready)
					begin
						r_buf[64 * r_w +: 64] <= ddr_dout; r_w <= r_w + 2'd1;
						if (r_w == 2'd3) begin r_b <= 5'd0; r_st <= R_OUT; end
					end
				R_OUT:
					if (lc_sec_rdy)
					begin
						r_b <= r_b + 5'd1;
						if (r_b == 5'd31)
						begin
							r_a <= r_a + 29'd4; r_left <= r_left - 7'd1;
							r_st <= r_left == 7'd1 ? R_IDLE : R_REQ;
						end
					end
			endcase
	// the disc's size, in sectors, from the download (index 1's last byte)
	always_ff @(posedge clk)
		if (ld_wr && ld_sel == 3'd1) lc_nsect <= 24'(ld_addr[25:11]) + 24'd1;
`else
	m2_atapi cd
	(
		.clk, .rst,
		.a(u_pa[4:1]), .re(u_req && !u_we && u_ata), .we(u_req && u_we && u_ata), .wd(u_wdata[15:0]), .rd(atapi_rd), .intrq(cd_int),
		.ata_rd(cd_rd), .ata_valid(cd_valid), .ata_d(cd_d),
		.m_rd(ata_m_rd), .m_a(ata_m_a), .m_busy(ata_m_busy), .m_ready(ata_m_ready), .m_dout(ddr_dout),
		.stream(ata_stream), .sd_lba(ata_sd_lba), .sd_rd(ata_sd_rd), .sd_ack(sd_ack && sd_own == 2'd2), .sd_wr(sd_wr && sd_own == 2'd2), .sd_d,
		.play(cd_play), .play_stop(cd_stop), .play_lba(cd_lba), .play_len(cd_len), .pos(cd_pos), .playing(cd_playing), .finished(cd_finished),
		.paused(cd_paused), .vol_l(cd_vol_l), .vol_r(cd_vol_r)
	);
`endif
	// the M48T58 (rtl/m2_tk.sv): 8 KB and a clock, a byte in bits 15:8 of each 16-bit address. Read from the address coming up, as the
	// DSP's are. Loaded from index 3's first 8 KB (the MRA's image), then from the saved file (index 2 from byte 128). A file saved
	// before the M48T58 was (the EEPROM's 128 bytes alone) comes from Main padded with zeros: the image's first byte is never 0 (its
	// first line is the game's ID, "GX636", "GN810", ...), so a 0 there leaves the MRA's image as it was
	logic [7:0]  tk_q;
`ifdef M2_CONSOLE
	// (the console build: no M48T58 and no Konami I/O; their addresses read 0, nothing saved)
	assign tk_q = 8'h00; assign tk_ud = 8'h00; assign tk_chg = 1'b0;
	assign kio_rd = 16'h0000; assign ee_ud = 8'h00; assign ee_chg = 1'b0;
`else
	logic        tk_sv;             // the saved file's M48T58 part is real (set at its byte 128, before its other bytes come)
	always_ff @(posedge clk) if (ld_wr && ld_sel == 3'd2 && ld_addr == 26'd128) tk_sv <= ld_data != 8'h00;
	wire         tk_ld3 = ld_wr && ld_sel == 3'd3 && !ld_addr[13];
	wire         tk_ld2 = ld_wr && ld_sel == 3'd2 && ld_addr >= 26'd128 && ld_addr < 26'd128 + 26'd8192 &&
	                      (ld_addr == 26'd128 ? ld_data != 8'h00 : tk_sv);
	wire  [12:0] tk_lda = tk_ld3 ? ld_addr[12:0] : 13'(ld_addr - 26'd128);
	m2_tk tk
	(
		.clk, .rtc,
		.ld_we(tk_ld3 || tk_ld2), .ld_a(tk_lda), .ld_d(ld_data),
		.we(u_req && u_we && u_tk), .wa(u_pa[13:1]), .wd(u_wdata[15:8]),
		.cpu_rd(c_u_pa[n_s][31:14] == 18'h0db00), .ra(c_u_pa[n_s][13:1]), .rd(tk_q),
		.ua(tk_ua), .ud(tk_ud), .chg(tk_chg)
	);
	m2_kio kio
	(
		.clk, .rst,
		.a(u_pa[23:1]), .we(u_req && u_we && u_kio), .wd(u_wdata[15:0]), .rd(kio_rd),
		.ata_int(cd_int), .in_p1, .in_dsw, .in_p4, .in_p6, .in_p5, .gun_x, .gun_y,
		.ee_wr(ld_wr && ld_sel == 3'd2 && ld_addr < 26'd128), .ee_a(ld_addr[6:0]), .ee_d(ld_data), .ee_ua, .ee_ud, .ee_chg
	);
`endif

	// ---- the Bridgit (the console build): the M2 development card's host link, as MAME's konamim2.cpp bridgit_r / _w ----
	// +0x00 reads the device ID (0x00020000: Bridgit); +0x34 (BR_MISC_REG) is the doorbell: the OS writes count << 16 | 0x8000
	// (hardware/debugger.h: 0x81 a request waiting, 0x82 the monitor stopped, 0x83 channel empty, <= 0x40 that many console
	// characters) and reads it until it is 0 again (DEBUGGER_ACK). "Channel empty" needs no host: taken at once. The rest
	// (console text too: the host prints it) wait for the host's br_ack (rtl/m2_hlink.sv). Other registers read 0 and drop writes.
`ifdef M2_CONSOLE
	logic [31:0] br_rd;
`ifdef M2_BOTH
	// (on the CD console; on the FZ-35S, which has no development card, its page reads 0 and drops writes)
	// (the doorbell register reads the doorbell word while it waits for the host, else 0: br_mv. A refused write clears it
	// but not br_pend; the word itself, br_door, changes only on a doorbell write)
	logic        br_mv;
	always_comb br_rd = fz35 ? 32'h0 : u_pa[11:2] == 10'h000 ? 32'h00020000 : u_pa[11:2] == 10'h00d && br_mv ? br_door : 32'h0;
	wire  [15:0] br_count = u_wdata[31:16];
	always_ff @(posedge clk)
		if (rst) begin br_mv <= 1'b0; br_pend <= 1'b0; br_door <= 32'h0; end
		else if (u_req && u_we && u_br && u_pa[11:2] == 10'h00d && !fz35)
		begin
			br_door <= u_wdata[31:0];
			if (u_wdata[15:0] == 16'h8000 && ((br_count >= 16'h0001 && br_count <= 16'h0040) || br_count == 16'h0081 || br_count == 16'h0082))
				begin br_mv <= 1'b1; br_pend <= 1'b1; end
			else
				br_mv <= 1'b0;
		end
		else if (br_ack) begin br_mv <= 1'b0; br_pend <= 1'b0; end
`elsif M2_CONSOLE
	logic [31:0] br_misc;
	always_comb br_rd = u_pa[11:2] == 10'h000 ? 32'h00020000 : u_pa[11:2] == 10'h00d ? br_misc : 32'h0;
	wire  [15:0] br_count = u_wdata[31:16];
	always_ff @(posedge clk)
		if (rst) begin br_misc <= 32'h0; br_pend <= 1'b0; br_door <= 32'h0; end
		else if (u_req && u_we && u_br && u_pa[11:2] == 10'h00d)
		begin
			br_door <= u_wdata[31:0];
			// ("empty": taken now; a console line, a request or a monitor stop: for the host)
			if (u_wdata[15:0] == 16'h8000 && ((br_count >= 16'h0001 && br_count <= 16'h0040) || br_count == 16'h0081 || br_count == 16'h0082))
				begin br_misc <= u_wdata[31:0]; br_pend <= 1'b1; end
			else
				br_misc <= 32'h0;
		end
		else if (br_ack) begin br_misc <= 32'h0; br_pend <= 1'b0; end
`endif
`endif
	// a write that is kept: not a device's (the BDA's megabyte has the Triangle Engine, the DSP and the MPEG unit in it)
`ifdef M2_CONSOLE
	// (the console build: BIOBUS slot 7, 0x3C000000-0x3FFFFFFF, is empty on a console: it reads 0 and drops writes, below.
	// A stub there would keep what is written, and a boot ROM's probe of a PC16550 serial card in slot 7 (scratch register,
	// 0x3C000007: 0x00, 0x5A, 0x00, 0xA5 written and read back) would find one)
`ifdef M2_FZ35
	// (the FZ-35S: but for the M2X board's register stubs there, above; and the IDE controller's writes are its own)
	wire         u_s7 = u_pa[31:26] == 6'b001111 && !(u_m2x || u_para || u_uart);
	wire         s_wr = u_we && !(u_cde || u_bda || u_kio || u_ata || u_dsp || u_tk || u_ymz || u_br || u_s7 || u_ide);
`else
	wire         u_s7 = u_pa[31:26] == 6'b001111;
	wire         s_wr = u_we && !(u_cde || u_bda || u_kio || u_ata || u_dsp || u_tk || u_ymz || u_br || u_s7);
`endif
`else
	wire         s_wr = u_we && !(u_cde || u_bda || u_kio || u_ata || u_dsp || u_tk || u_ymz);
`endif
`ifdef M2_CONSOLE
	// (the console build: no table of stubs. An address no device has reads 0 and drops writes: a machine keeps nothing
	// there (an FZ-35S's empty BIOBUS slot 7 is an undriven bus, not an echo). In the boot bench no program wrote such an
	// address or read anything but 0 from one: the 3.3 ROM and IMSA on the CD console, the FZ-35S ROM with PonPon and the
	// GM kiosk. What the FZ-35S's M2X board keeps is below)
	assign s_clr = 1'b0;
	// verilator lint_off UNUSEDSIGNAL
	wire         s_wr_unused = s_wr;
	// verilator lint_on UNUSEDSIGNAL
`ifdef M2_FZ35
	// The M2X board's bytes that are written and read back (the ROM writes and reads them):
	//  - the M2X registers at 0x3F800000: byte 1 (0x3F800001) and bytes 5-6 (0x3F800005-6), the bytes the reads above take
	//    from here; the rest of the block reads its fixed bytes
	//  - the two PC16550 UARTs (0x3E000000, 0x3E400000), as the 16550's registers are: IER (4 bits), LCR, MCR (5 bits) and
	//    SCR kept; DLL and DLM in place of RBR and IER while LCR bit 7 (DLAB) is set; RBR reads 0 (nothing comes in: no
	//    cable here), THR's and FCR's writes go nowhere; IIR, LSR fixed as above (01, 60); MSR reads 0 (not measured on an
	//    FZ-35S). The ROM's probe writes and reads back the scratch register, SCR (offset 7)
	// All 0 after a reset.
	function automatic logic [31:0] put_w(input logic [31:0] was, input logic [1:0] off, input logic [3:0] n, input logic [63:0] wd);
		logic [31:0] v;
		v = was;
		for (int j = 0; j < 4; j++)
			if (4'(j) < n && 32'(off) + j < 4)
				v[8 * (3 - (32'(off) + j)) +: 8] = wd[8 * (32'(n) - 1 - j) +: 8];
		return v;
	endfunction
	function automatic logic [3:0] put_m(input logic [1:0] off, input logic [3:0] n);   // the bytes a write reaches (0 the word's first)
		logic [3:0] m;
		m = 4'h0;
		for (int j = 0; j < 4; j++)
			if (4'(j) < n && 32'(off) + j < 4) m[32'(off) + j] = 1'b1;
		return m;
	endfunction
	logic [7:0]  x_m1, x_m5, x_m6;
	logic [3:0]  x_ier [0:1];
	logic [7:0]  x_lcr [0:1], x_scr [0:1], x_dll [0:1], x_dlm [0:1];
	logic [4:0]  x_mcr [0:1];
	wire         x_u = u_pa[22];        // (which UART)
	always_comb
	begin
		s_d = 32'h0;
		if (u_m2x) s_d = u_pa[3:2] == 2'd0 ? {8'h0, x_m1, 16'h0} : {8'h0, x_m5, x_m6, 8'h0};
		if (u_uart)
			s_d = u_pa[2] ? {3'h0, x_mcr[x_u], 8'h00, 8'h00, x_scr[x_u]} :
			      {x_lcr[x_u][7] ? x_dll[x_u] : 8'h00, x_lcr[x_u][7] ? x_dlm[x_u] : {4'h0, x_ier[x_u]}, 8'h00, x_lcr[x_u]};
	end
	always_ff @(posedge clk)
		if (rst)
		begin
			x_m1 <= 8'h0; x_m5 <= 8'h0; x_m6 <= 8'h0;
			for (int i = 0; i < 2; i++)
			begin
				x_ier[i] <= 4'h0; x_lcr[i] <= 8'h0; x_scr[i] <= 8'h0; x_dll[i] <= 8'h0; x_dlm[i] <= 8'h0; x_mcr[i] <= 5'h0;
			end
		end
		else if (u_req && u_we)
		begin
			logic [31:0] nw;
			logic [3:0]  m;
			nw = put_w(s_d, u_pa[1:0], u_size, u_wdata);
			m = put_m(u_pa[1:0], u_size);
			if (u_m2x && u_pa[3:2] == 2'd0 && m[1]) x_m1 <= nw[23:16];
			if (u_m2x && u_pa[3:2] == 2'd1 && m[1]) x_m5 <= nw[23:16];
			if (u_m2x && u_pa[3:2] == 2'd1 && m[2]) x_m6 <= nw[15:8];
			if (u_uart && !u_pa[2])
			begin
				if (m[0] && x_lcr[x_u][7]) x_dll[x_u] <= nw[31:24];
				if (m[1]) begin if (x_lcr[x_u][7]) x_dlm[x_u] <= nw[23:16]; else x_ier[x_u] <= nw[19:16]; end
				if (m[3]) x_lcr[x_u] <= nw[7:0];
			end
			if (u_uart && u_pa[2])
			begin
				if (m[0]) x_mcr[x_u] <= nw[28:24];
				if (m[3]) x_scr[x_u] <= nw[7:0];
			end
		end
`else
	assign s_d = 32'h0;
`endif
`else
	m2_stubs stubs (
		.clk, .rst,
		.na(c_u_pa[n_s][31:2]), .req(u_req), .pa(u_pa), .keep(s_wr), .size(u_size), .wdata(u_wdata),
		.d(s_d), .clr(s_clr)
	);
`endif

`ifdef M2_FZ35
	// (the FZ-35S: a read of the IDE controller is answered now, rtl/m2_m2x.sv)
	wire  [31:0] a_wv = a_ide ? m2x_rd : a_w;
	always_ff @(posedge clk)
		if (a_req) u_rdata <= a_we ? 64'h0 : rd_bytes({a_wv[7:0], a_wv[15:8], a_wv[23:16], a_wv[31:24], 32'h0} >> 32, {1'b0, a_off}, a_size);
`else
	always_ff @(posedge clk)
		if (a_req) u_rdata <= a_we ? 64'h0 : rd_bytes({a_w[7:0], a_w[15:8], a_w[23:16], a_w[31:24], 32'h0} >> 32, {1'b0, a_off}, a_size);
`endif

	always_ff @(posedge clk)
	begin
		if (rst)
		begin
			st_ndev <= 32'h0; st_dev_a <= 32'h0; st_dev_d <= 32'h0; st_dev_w <= 1'b0;
		end
		else if (u_req)
		begin
			// the 32-bit word at the address (an access inside it, in its bytes)
			logic [31:0] w, fv;
			w = s_d;
			if (u_cde) w = cde_rd;
			if (u_te || u_tram) w = te_rd;
			else if (u_dsp) w = dsp_rd;
			else if (u_mpg) w = mpg_rd;
`ifdef M2_CONSOLE
			else if (u_pp) w = pp_rd;
`endif
			else if (u_bda) w = bda_rd;
			if (u_kio) w = {2{kio_rd}};
			if (u_ata) w = {2{atapi_rd}};
			if (u_tk) w = {2{tk_q, 8'h00}};
			if (u_ymz) w = {ymz_ext, 8'h00, ymz_st, 8'h00};
`ifdef M2_CONSOLE
			if (u_br) w = br_rd;
			if (u_s7) w = 32'h0;                // (slot 7 empty: above)
`endif
`ifdef M2_FZ35
			// (the M2X board's stubs' inputs: above, by u_ide)
			if (u_m2x) w = u_pa[3:2] == 2'd0 ? {1'b0, m2x_intrq, 6'h0, s_d[23:16], 16'h4400} :
			               u_pa[3:2] == 2'd1 ? {8'h03, s_d[23:8], 8'h00} : u_pa[3:2] == 2'd2 ? 32'h00601100 : 32'h0;
			if (u_para && u_pa[3:2] == 2'd0) w = 32'hffff4100;
			if (u_uart) w = u_pa[2] ? s_d | 32'h00600000 : {s_d[31:16], 8'h01, s_d[7:0]};
`endif
			if (!u_we && fixed_rd(u_pa[31:2], u_s, arc, fv)) w = fv;
			a_w <= u_we ? 32'h0 : w;
			a_we <= u_we; a_off <= u_pa[1:0]; a_size <= u_size;
			st_ndev <= st_ndev + 32'd1;
			st_dev_a <= u_pa;
			st_dev_w <= u_we;
			st_dev_d <= u_we ? u_wdata[31:0] : w;
		end
	end
`ifdef VERILATOR
`ifdef M2_CONSOLE
	// +stublog (the bench only): every register access the stubs' table answers or keeps, no device's ("STUB g"), and the
	// FZ-35S's M2X board registers whose bytes come from the table ("STUB m"): read or write, the address, the word
	// written or the table's word, the asking CPU's last retired instruction
	logic stublog;
	initial stublog = $test$plusargs("stublog");
`ifdef M2_FZ35
	wire         st_m = u_m2x || u_uart;
	wire         st_dev = u_cde || u_bda || u_kio || u_ata || u_tk || u_ymz || u_br || u_s7 || u_ide || u_m2x || u_para || u_uart;
`else
	wire         st_m = 1'b0;
	wire         st_dev = u_cde || u_bda || u_kio || u_ata || u_tk || u_ymz || u_br || u_s7;
`endif
	always_ff @(posedge clk)
		if (stublog && !rst && u_req)
		begin
			// verilator lint_off UNUSEDSIGNAL
			logic [31:0] fv2;
			// verilator lint_on UNUSEDSIGNAL
			if (st_m || (!st_dev && (u_we || !fixed_rd(u_pa[31:2], u_s, arc, fv2))))
				$display("STUB %s %s %08x size %0d %08x pc %08x", st_m ? "m" : "g", u_we ? "w" : "r", u_pa, u_size,
				         u_we ? u_wdata[31:0] : s_d, c_ipc[u_s]);
		end
`endif
`endif
`ifdef M2_PROF
	// a frame's worth of clocks at a time: the Triangle Engine, each CPU, the bus
	longint p_n, p_te, p_tewait, p_lists, p_go[0:7], p_ddrb;
	longint p_ret[0:1], p_il[0:1], p_dl[0:1], p_wf[0:1], p_dr[0:1], p_wn[0:1];
	logic   p_te1;
	always_ff @(posedge clk)
	begin
		p_te1 <= te.busy;
		p_n <= p_n + 1;
		p_te <= p_te + longint'(te.busy);
		p_tewait <= p_tewait + longint'((te_m_rd || te_m_we) && te_m_busy);
		p_lists <= p_lists + longint'(te.busy && !p_te1);
		p_ddrb <= p_ddrb + longint'(ddr_busy);
		if (bus.took) p_go[bus.who] <= p_go[bus.who] + 1;
		for (int j = 0; j < 2; j++)
		begin
			p_ret[j] <= p_ret[j] + longint'(c_ret[j]) + longint'(c_ret[j] && c_ret2[j]);
		end
		p_il[0] <= p_il[0] + longint'(g_cpu[0].cache.i_st != 0);
		p_il[1] <= p_il[1] + longint'(g_cpu[1].cache.i_st != 0);
		p_dl[0] <= p_dl[0] + longint'(g_cpu[0].cache.d_st == 3);
		p_dl[1] <= p_dl[1] + longint'(g_cpu[1].cache.d_st == 3);
		p_wf[0] <= p_wf[0] + longint'(g_cpu[0].cache.d_st == 2);
		p_wf[1] <= p_wf[1] + longint'(g_cpu[1].cache.d_st == 2);
		p_dr[0] <= p_dr[0] + longint'(g_cpu[0].cache.d_st == 5 || g_cpu[0].cache.d_st == 6);
		p_dr[1] <= p_dr[1] + longint'(g_cpu[1].cache.d_st == 5 || g_cpu[1].cache.d_st == 6);
		p_wn[0] <= p_wn[0] + longint'(g_cpu[0].cache.w_push);
		p_wn[1] <= p_wn[1] + longint'(g_cpu[1].cache.w_push);
		if (rst || p_n == 1122000)
		begin
			if (!rst) $display("PROF te %0d wait %0d lists %0d | go c0 %0d c1 %0d dma %0d ata %0d vdu %0d te %0d dsp %0d | ddrb %0d | p1 ret %0d il %0d dl %0d wf %0d dr %0d wn %0d | p2 ret %0d il %0d dl %0d wf %0d dr %0d wn %0d",
				p_te, p_tewait, p_lists, p_go[0], p_go[1], p_go[2], p_go[3], p_go[4], p_go[5], p_go[6], p_ddrb,
				p_ret[0], p_il[0], p_dl[0], p_wf[0], p_dr[0], p_wn[0], p_ret[1], p_il[1], p_dl[1], p_wf[1], p_dr[1], p_wn[1]);
			p_n <= 0; p_te <= 0; p_tewait <= 0; p_lists <= 0; p_ddrb <= 0;
			for (int j = 0; j < 8; j++) p_go[j] <= 0;
			for (int j = 0; j < 2; j++) begin p_ret[j] <= 0; p_il[j] <= 0; p_dl[j] <= 0; p_wf[j] <= 0; p_dr[j] <= 0; p_wn[j] <= 0; end
		end
	end
`endif
endmodule

// m2_stubs: the register stubs. A word written at an address no device has is kept and read back. The words are in a table
// of 256 (block RAM), each at the place its address folds to, with the rest of the address beside it: a second address that
// folds to the same place takes it over. (Before: 16 entries in flip-flops, compared in parallel, the oldest
// replaced.) An access is known a clock early (na, the address the choice takes: the table is read on it), then made (req,
// pa; keep: a write to keep): d is the word kept at pa, 0 if none. The table is cleared after a reset: 256 clocks (clr) in
// which there must be no access. sim/stubs: against an exact model.
// With STUB_CHECK (simulation) an exact model is kept beside it here too: "STUB differs" if the table ever answers otherwise,
// i.e. two addresses in use met in one place; "STUB new" for each address kept.
module m2_stubs (
	input  logic        clk,
	input  logic        rst,
	input  logic [31:2] na,
	input  logic        req,
	input  logic [31:0] pa,
	input  logic        keep,
	input  logic [3:0]  size,
	input  logic [63:0] wdata,
	output logic [31:0] d,
	output logic        clr
);
	function automatic logic [7:0] fold(input logic [31:2] a);
		return a[9:2] ^ a[17:10] ^ a[25:18] ^ {2'b00, a[31:26]};
	endfunction
	// a write's word: the word there with the access's bytes in it
	function automatic logic [31:0] put(input logic [31:0] was, input logic [1:0] off, input logic [3:0] n, input logic [63:0] wd);
		logic [31:0] v;
		v = was;
		for (int j = 0; j < 4; j++)
			if (4'(j) < n && 32'(off) + j < 4)
				v[8 * (3 - (32'(off) + j)) +: 8] = wd[8 * (32'(n) - 1 - j) +: 8];
		return v;
	endfunction
	(* ramstyle = "no_rw_check" *) logic [54:0] mem [0:255];       // {used, address 31:10, the word}
	logic [54:0] q, fw;                 // the entry read; the last one written (the table's, a clock before it can be read)
	logic [7:0]  fwi, ci;
	logic        fwv;
	wire  [7:0]  ui = fold(pa[31:2]);
	wire  [54:0] e = fwv && fwi == ui ? fw : q;
	wire         hit = e[54] && e[53:32] == pa[31:10];
	assign d = hit ? e[31:0] : 32'h0;
	wire  [31:0] w = put(d, pa[1:0], size, wdata);
	wire         wr = req && keep;
	always_ff @(posedge clk)
	begin
		q <= mem[fold(na)];
		if (clr || wr) mem[clr ? ci : ui] <= clr ? 55'h0 : {1'b1, pa[31:10], w};
		if (rst) begin clr <= 1'b1; ci <= 8'd0; fwv <= 1'b0; end
		else if (clr)
		begin
			ci <= ci + 8'd1;
			if (ci == 8'hff) clr <= 1'b0;
		end
		else if (wr) begin fw <= {1'b1, pa[31:10], w}; fwi <= ui; fwv <= 1'b1; end
	end
`ifdef STUB_CHECK
	logic [31:0] exact [logic [31:2]];
	always_ff @(posedge clk)
		if (rst) exact.delete();
		else if (req)
		begin
			logic [31:0] x;
			x = exact.exists(pa[31:2]) ? exact[pa[31:2]] : 32'h0;
			if (x != d) $display("STUB differs %08x: the table %08x, exactly %08x", pa, d, x);
			if (wr)
			begin
				if (!exact.exists(pa[31:2])) $display("STUB new %08x at %02x, %0d kept", {pa[31:2], 2'b00}, ui, exact.size() + 1);
				exact[pa[31:2]] = put(x, pa[1:0], size, wdata);
			end
		end
`endif
endmodule
