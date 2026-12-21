// m2_cde: the CDE, what MAME 0.289 makes of it (3dom2.cpp): its registers (slot 4, 0x04000000; +0x400 clears the bits given,
// on the ones that have it), and its two DMA channels, from the BioBus to memory.
//
// A DMA moves bytes in address order, 8 bytes at most to a memory write. Its source is memory (the ROM), or the ATA data port at
// 0x3f000000 (16 bits a read, the first byte in bits 15:8), whichever slot the address says. The registers it was started with
// count down as it goes.
`default_nettype none
module m2_cde #(
	parameter int ID_READY = 16667      // clocks from UNIQ_ID_CMD to its interrupt (250 us)
) (
	input  logic        clk,
	input  logic        rst,

	// the registers: a read's value in the clock of its address, a write in that clock
	input  logic [15:2] a,
	input  logic        we,
	input  logic [31:0] wd,
	output logic [31:0] rd,
	output logic        soft_rst,       // RESET_CNTL bit 0: a pulse, the CPU's
	output logic        intr,

	// memory: as ppc_cache's port, one word a request; dma_a the address on the bus
	output logic        dma_rd,
	output logic        dma_we,
	output logic [31:3] dma_a,
	output logic [63:0] dma_wd,
	output logic [7:0]  dma_be,
	input  logic        dma_busy,
	input  logic        dma_ready,
	input  logic [63:0] dma_dout,

	// the ATA data port: ata_rd a clock, ata_valid with its value on a later one
	output logic        ata_rd,
	input  logic        ata_valid,
	input  logic [15:0] ata_d
`ifdef M2_FZ35
	,
	// (the FZ-35S) the M2X board's IDE drives' interrupt request, on GPIO1; a slave drive there (SYSTEM_CONF); a DMA's
	// write of the IDE data register: ata_wr a clock, its word (the first byte from memory in bits 7:0, the ATA bus's low
	// byte), done when ata_valid comes
	input  logic        gpio1,
	input  logic        slave,
	output logic        ata_wr,
	output logic [15:0] ata_wd
	,
	// (the machine, taken at reset: 0 the CD console, 1 the FZ-35S)
	input  logic        fz35
`endif
`ifdef M2_CONSOLE
	,
	// the console's CD drive (rtl/m2_lccd.sv, inside): re is a register read's clock (CD_STS_RD moves on); the disc; its
	// sectors' bytes from outside
	input  logic        re,
	input  logic        disc,
	input  logic [23:0] nsect,
	output logic        sec_req,
	output logic [23:0] sec_lba,
	input  logic        sec_v,
	input  logic [7:0]  sec_d,
	output logic        sec_rdy
`ifdef M2_CDPORT
	,
	// the CD port (rtl/m2_cdport.sv, inside, in place of m2_lccd): its events and entries to and from the host link
	// (rtl/m2_hlink.sv), its block slots' reads (the ATAPI drive's port on the bus; the data on dma_dout), the disc
	output logic        ev_v,
	output logic [2:0]  ev_kind,        // (0-2 the CD port's; 3 and 4 were a host-side storage card's, unused now)
	output logic [9:0]  ev_d,
	input  logic        ev_taken,
	input  logic        cd_v,
	input  logic [61:0] cd_w,
	output logic        cd_busy,
	output logic        sl_rd,
	output logic [31:3] sl_a,
	input  logic        sl_busy,
	input  logic        sl_ready,
	input  logic        hl_disc,
	input  logic        hl_synced,
	input  logic        hl_idle
`ifdef M2_3DOM2
	,
	// the storage card in the core (rtl/m2_card.sv): each word the CPU writes to RWS / WI / WOB / WO (ms_w: the register,
	// the byte), the port's RESET, the CPU's read of RWS while INFULL; the card's byte, INFULL, CARDLESS, ATTN, OUTFULL
	output logic        ms_w,
	output logic [1:0]  ms_wreg,
	output logic [7:0]  ms_wdat,
	output logic        ms_prst,
	output logic        ms_pop,
	input  logic        ms_v,
	input  logic [7:0]  ms_q,
	input  logic        ms_cardless,
	input  logic        ms_attn,
	input  logic        ms_outfull,
	// the OSD's "Test station bit": VISA_DIS starts with DIPIR_SPECIAL (below)
	input  logic        tstation
`endif
`endif
`endif
);
	localparam logic [31:0] I_SDBG_WRT_DONE = 32'h10000000, I_ID_READY = 32'h00100000, I_DMA2_DONE = 32'h00000100,
		I_DMA1_DONE = 32'h00000080;
	localparam logic [31:0] C_RESET = 32'h200, C_CURR_VALID = 32'h80, C_DIRECTION = 32'h400;

	logic [31:0] sdbg_cntl, int_status, int_enable, visa_dis;
	logic        bblock_en;
	logic [15:11] dev_setup [0:7];      // (what a DMA needs of them)
	logic [31:0] dma_cntl [0:1];
	logic [31:0] dma_cbad [0:1];
	logic [31:0] dma_cpad [0:1];
	logic [31:0] dma_ccnt [0:1];
	logic [14:0] id_n;
	logic        id_run;
`ifdef M2_CONSOLE
	logic [31:0] lc_sts, lc_dr, bblock, lc_pend;    // (the CD drive's: below)
	logic        lc_i_cmd, lc_i_sts, lc_i_dma1;
`endif
`ifdef M2_FZ35
	logic        gp_q;                  // (GPIO1 a clock before: its rise)
	always_ff @(posedge clk) gp_q <= !rst && gpio1;
	// (DEVn_SETUP and DEVn_CYCLE_TIME as written, entry {n, 0} and {n, 1} of one small memory, each with a "written since
	// the reset" bit; DEV5/6/7_CONF as written: below)
	(* ramstyle = "MLAB" *) logic [23:0] dv_mem [0:15];
	logic [15:0] dv_ok;
	logic [8:0]  dv_conf [0:2];
	logic        ms_full;               // (MICRO_STATUS's OUTFULL: below)
`endif

	assign intr = (int_status & int_enable) != 32'h0;

	wire  [15:0] ba = {a, 2'b00};
	wire         clr = ba[10];
	wire  [15:0] wa = {ba[15:11], 1'b0, ba[9:0]};
	wire         wch = ba[5];
`ifdef M2_FZ35
	// (the FZ-35S's slot registers' memory: the entry at the access's address, 0 if not written since the reset: below)
	wire  [3:0]  dv_i = ba[5:2];
	wire  [23:0] dv_q = dv_ok[dv_i] ? dv_mem[dv_i] : 24'h0;
`endif
	function automatic logic [31:0] cw(input logic [31:0] r, input logic [31:0] d, input logic c);
		return c ? r & ~d : d;
	endfunction
	function automatic logic [31:0] cs(input logic [31:0] r, input logic [31:0] d, input logic c);
		return c ? r & ~d : r | d;
	endfunction

`ifdef M2_CDPORT
`ifdef M2_3DOM2
	// (the storage card's MicroSlot, the card in the core: the clock bits here, the rest is the card's, rtl/m2_card.sv)
	logic [1:0]  ms_clk;
	wire         ms_we = we && !clr && wa[15:4] == 12'h029;
	wire         ms_st = we && !clr && wa == 16'h02a0;
	wire  [7:0]  ms_in_q = ms_q;
	wire  [31:0] ms_status = {25'h0, ms_outfull, ms_v, ms_attn, ms_cardless, 1'b0, ms_clk};
	// (no card on the FZ-35S: the card hears nothing then)
	assign ms_w = ms_we && !fz35;
	assign ms_wreg = wa[3:2];
	assign ms_wdat = wd[7:0];
	assign ms_prst = ms_st && wd[2] && !fz35;
	assign ms_pop = re && ba == 16'h0290 && ms_v && !fz35;
`endif
`endif

	always_comb
`ifdef M2_CONSOLE
	begin
`endif
		case (ba)
			16'h0000: rd = 32'h00010000;            // DEVICE_ID
			16'h000c: rd = sdbg_cntl;
			16'h0018: rd = int_status;
			16'h001c: rd = int_enable;
			16'h0204: rd = 32'h00000080;            // BBLOCK
			16'h0208: rd = {31'h0, bblock_en};
			16'h0224: rd = 32'hffffffff;            // UNIQ_ID_RD
`ifdef M2_CONSOLE
			// the M2 development card, as MAME's 3do_m2d16 has it (konamim2.cpp m2_devcard: board DEVCARD, Asahi audio, US,
			// DENC encoder; the ROM prints "SysCfg 0xe366180d"), and MICRO_STATUS "cardless" (0x08: with the LCCD drive, as
			// MAME's 3dom2.cpp reports it; else dipir looks for devices that aren't there)
			16'h0280: rd = 32'he366180d;            // SYSTEM_CONF
			16'h0284: rd = visa_dis;
`ifdef M2_3DOM2
			16'h0290: rd = {24'h0, ms_in_q};        // MICRO_RWS: the card's next byte, bits 31:8 zero (the OS compares the word)
			16'h02a0: rd = ms_status;               // MICRO_STATUS
`else
			16'h02a0: rd = 32'h00000008;            // MICRO_STATUS
`endif
`else
			16'h0280: rd = 32'h63659000;            // SYSTEM_CONF: SYSCONFIG_ARCADE
			16'h0284: rd = visa_dis;
			16'h02a0: rd = 32'h00000020;            // MICRO_STATUS
`endif
			16'h1000: rd = dma_cntl[0];
			16'h1020: rd = dma_cntl[1];
			default:  rd = 32'h0;
		endcase
`ifdef M2_CONSOLE
		// the CD drive's: CD_STS_RD, the CD DMA registers 0x300-0x33C, and BBLOCK as MAME has it with a drive (CD-ROM blocked,
		// and "needs dipir" with a disc in)
		if (ba == 16'h002c) rd = lc_sts;
		if (ba[15:6] == 10'h00c) rd = lc_dr;
		if (ba == 16'h0204) rd = bblock;
`endif
`ifdef M2_FZ35
		// (the FZ-35S: measured on an FZ-35S with its hard disk and DVD-ROM drive, under the running OS)
		// DEVICE_ID 0x0F010401. DEV_DETECT 0x84 (0x80: BIOBUS slot 5's device, the M2X board's IDE controller; the ROM
		// looks for its drives only with it). MICRO_STATUS 0x48: CARDLESS (no storage card) and OUTFULL. With no card nothing
		// takes a byte the CPU writes, so OUTFULL is a flag set by a write to the MicroSlot's data registers (0x290-0x29C)
		// and cleared only by a reset or the port's RESET bit; 0x08 before the first write (when it is set and whether the
		// port reset clears it are not measured: the unit was measured under the running OS, after dipir's writes).
		// SYSTEM_CONF 0xF9FBFCEF. Read inverted, its board field says "M2X" (8); bit 26 clear, an IDE master; bit 25 clear,
		// an IDE slave: here it follows the slave Main has mounted, so without a hard disk it reads 0xFBFBFCEF (that value
		// is not measured)
		// (these on the FZ-35S only; and there the CD console's LCCD port, its CD DMA registers and the storage card's byte
		// read 0: the FZ-35S has no LCCD drive, and the core's storage card is the CD console's only)
		if (fz35) begin
		if (ba == 16'h002c || ba[15:6] == 10'h00c || ba == 16'h0290) rd = 32'h0;
		if (ba == 16'h0000) rd = 32'h0f010401;
		if (ba == 16'h0200) rd = 32'h00000084;
		if (ba == 16'h0280) rd = {6'b111110, !slave, 25'h1fbfcef};
		if (ba == 16'h02a0) rd = {25'h0, ms_full, 6'h08};
		// the BIOBUS slots' setup, cycle time and configuration registers: they read back what was written (measured on an
		// FZ-35S under the OS: DEV5_CONF 0x106, DEV5_SETUP 0x4929, DEV5_CYCLE_TIME 0x5, DEV6_SETUP 0x37F77, DEV6_CYCLE_TIME
		// 0xFE7EFF, ...; the widest values need 18 and 24 bits); 0 after a reset, as the OS's IDE driver finds DEV5_SETUP
		if (ba[15:6] == 10'h009) rd = {8'h0, dv_q};
		if (ba == 16'h020c) rd = {23'h0, dv_conf[0]};
		if (ba == 16'h0214) rd = {23'h0, dv_conf[1]};
		if (ba == 16'h022c) rd = {23'h0, dv_conf[2]};
		end
`endif
`ifdef M2_CONSOLE
	end
`endif

`ifdef M2_FZ35
	// (the FZ-35S) the slots' registers as written: a write, or a clear at +0x400, as the other registers. DEVn_SETUP and
	// DEVn_CYCLE_TIME in one small memory (16 x 24, a MLAB), read in the access clock at the access's address, written at
	// its end: a word not written since the reset reads 0 (dv_ok), and a clear works on what is read, so every value
	// reads as from flip-flops, a read in the clock after a write included. SETUP keeps 18 bits (bits 23:18 stored as 0)
	always_ff @(posedge clk)
		if (we && wa[15:6] == 10'h009)
			dv_mem[dv_i] <= wa[2] ? 24'(cw({8'h0, dv_q}, wd, clr)) : {6'h0, 18'(cw({8'h0, dv_q}, wd, clr))};
	always_ff @(posedge clk)
		if (rst) dv_ok <= 16'h0;
		else if (we && wa[15:6] == 10'h009) dv_ok[dv_i] <= 1'b1;
	always_ff @(posedge clk)
		if (rst) ms_full <= 1'b0;
		else if (we && !clr && wa[15:4] == 12'h029) ms_full <= 1'b1;
		else if (we && !clr && wa == 16'h02a0 && wd[2]) ms_full <= 1'b0;
	always_ff @(posedge clk)
		if (rst)
			for (int j = 0; j < 3; j++) dv_conf[j] <= 9'h0;
		else if (we)
		begin
			if (wa == 16'h020c) dv_conf[0] <= 9'(cw({23'h0, dv_conf[0]}, wd, clr));
			if (wa == 16'h0214) dv_conf[1] <= 9'(cw({23'h0, dv_conf[1]}, wd, clr));
			if (wa == 16'h022c) dv_conf[2] <= 9'(cw({23'h0, dv_conf[2]}, wd, clr));
		end
`endif

	// ---- a DMA ----------------------------------------------------------------------------------------------------------
`ifdef M2_FZ35
	// (the FZ-35S: and from memory to the IDE data register, 16 bits a write: X_AW, X_AWW)
	typedef enum logic [3:0] { X_IDLE, X_BYTE, X_RD, X_RDW, X_ATA, X_ATAW, X_WR, X_END, X_AW, X_AWW } xst_t;
	logic        x_out;                 // the DMA goes from memory to the IDE data register
	logic        x_nul;                 // its source has nothing behind it: its bytes are 0
`else
	typedef enum logic [3:0] { X_IDLE, X_BYTE, X_RD, X_RDW, X_ATA, X_ATAW, X_WR, X_END } xst_t;
`endif
	xst_t        x_st;
	logic        x_ch;
	logic [31:0] x_src, x_dst;
	logic [31:0] x_cnt;
	logic        x_io, x_ata;
	logic [63:0] s_buf;
`ifdef M2_CONSOLE
	// s_ok: s_buf holds the word x_src is in (set by the word's read; cleared when x_src steps into the next word, which
	// it does only by +1: the same as comparing a tag of the word read with x_src[31:3]. The console build: the arcade
	// builds compare the tag)
`else
	logic [31:3] s_tag;
`endif
	logic        s_ok;
	logic [15:0] a_buf;
	logic        a_ok, a_lo;
	logic [63:0] d_buf;
	logic [7:0]  d_be;
	logic [31:3] d_tag;
	logic        x_last;                // the write is the last

	wire         x_start0 = dma_cntl[0][7];
	wire         x_start1 = dma_cntl[1][7];
	wire [7:0]   s_byte = s_buf[8 * x_src[2:0] +: 8];
	wire         d_have = d_be != 8'h0;
`ifdef M2_FZ35
	assign ata_wr = x_st == X_AW;
	assign ata_wd = a_buf;
`endif

`ifdef M2_CONSOLE
	// the CD drive (the console build): its registers, its interrupts, its blocks' writes on this DMA port when the CDE's
	// own DMA isn't using it
	logic        lc_bw_v;
	logic [31:3] lc_bw_a;
	logic [63:0] lc_bw_d;
	logic [7:0]  lc_bw_be;
	wire         x_port = x_st == X_RD || x_st == X_WR;
`ifdef M2_CDPORT
	logic        bb_init;
	assign sec_req = 1'b0; assign sec_lba = 24'd0; assign sec_rdy = 1'b0;
	logic        cp_ev_v, cp_ev_taken, cp_busy;
	logic [1:0]  cp_ev_kind;
	logic [8:0]  cp_ev_d;
`ifdef M2_3DOM2
	// ---- the storage card's MicroSlot, the card in the core (rtl/m2_card.sv) --------------------------------------------
	// The CPU's words go straight to the card, its bytes straight back (no FIFOs, no host link): only the clock bits are
	// kept here, read back as written. The link carries the CD drive alone (rtl/m2_hlink.sv with CARD 0, version 2)
	always_ff @(posedge clk) if (rst) ms_clk <= 2'd0; else if (ms_st) ms_clk <= wd[1:0];
	assign ev_v = cp_ev_v;
	assign ev_kind = {1'b0, cp_ev_kind};
	assign ev_d = {1'b0, cp_ev_d};
	assign cp_ev_taken = ev_taken;
	assign cd_busy = cp_busy;
`else
	assign ev_v = cp_ev_v;
	assign ev_kind = {1'b0, cp_ev_kind};
	assign ev_d = {1'b0, cp_ev_d};
	assign cp_ev_taken = ev_taken;
	assign cd_busy = cp_busy;
`endif
	m2_cdport cdport
	(
		.clk, .rst,
		.cmd_we(we && wa == 16'h0028), .cmd_wd(wd[8:0]),
		.sts_re(re && ba == 16'h002c), .sts_rd(lc_sts),
		.dr_we(we && wa[15:6] == 10'h00c), .dr_clr(clr), .dr_a(wa[5:2]), .dr_wd(wd), .dr_rd(lc_dr),
		.i_cmd(lc_i_cmd), .i_sts(lc_i_sts), .i_dma1(lc_i_dma1),
		.ev_v(cp_ev_v), .ev_kind(cp_ev_kind), .ev_d(cp_ev_d), .ev_taken(cp_ev_taken), .hl_idle, .cd_v, .cd_w, .cd_busy(cp_busy),
		.m_rd(sl_rd), .m_a(sl_a), .m_busy(sl_busy), .m_ready(sl_ready), .m_dout(dma_dout),
		.bw_v(lc_bw_v), .bw_a(lc_bw_a), .bw_d(lc_bw_d), .bw_be(lc_bw_be), .bw_taken(lc_bw_v && !x_port && !dma_busy)
	);
`else
	m2_lccd lccd
	(
		.clk, .rst, .disc, .nsect,
		.cmd_we(we && wa == 16'h0028), .cmd_wd(wd[8:0]),
		.sts_re(re && ba == 16'h002c), .sts_rd(lc_sts),
		.dr_we(we && wa[15:6] == 10'h00c), .dr_clr(clr), .dr_a(wa[5:2]), .dr_wd(wd), .dr_rd(lc_dr),
		.i_cmd(lc_i_cmd), .i_sts(lc_i_sts), .i_dma1(lc_i_dma1),
		.sec_req, .sec_lba, .sec_v, .sec_d, .sec_rdy,
		.bw_v(lc_bw_v), .bw_a(lc_bw_a), .bw_d(lc_bw_d), .bw_be(lc_bw_be), .bw_taken(lc_bw_v && !x_port && !dma_busy)
	);
`endif
	assign dma_rd = x_st == X_RD;
	assign dma_we = x_st == X_WR || (!x_port && lc_bw_v);
	assign dma_a = x_st == X_WR ? d_tag : x_st == X_RD ? x_src[31:3] : lc_bw_a;
	assign dma_wd = x_port ? d_buf : lc_bw_d;
	assign dma_be = x_port ? d_be : lc_bw_be;
`else
	assign dma_rd = x_st == X_RD;
	assign dma_we = x_st == X_WR;
	assign dma_a = x_st == X_WR ? d_tag : x_src[31:3];
	assign dma_wd = d_buf;
	assign dma_be = d_be;
`endif
	assign ata_rd = x_st == X_ATA;

	wire [7:0] x_byte = x_ata ? (a_lo ? a_buf[7:0] : a_buf[15:8]) : s_byte;

	always_ff @(posedge clk)
	begin
		soft_rst <= 1'b0;
		if (rst)
		begin
`ifdef M2_3DOM2
			sdbg_cntl <= 32'h0; int_status <= 32'h0; int_enable <= 32'h0;
			// (DIPIR_SPECIAL, 0x200, with the OSD's "Test station bit" Set, the default: the bit dipir's test station device sets
			// and that "stays set permanently" (the M2 3.0 dipir source, dipir.tstation.c); while it is set dipir runs without
			// the key check (m2dipir.c InitDipirControl: DC_NOKEY), so a retail boot ROM boots unsigned discs and takes an
			// unsigned storage card. Off is the stock console, which checks the key. A soft reset keeps it)
			visa_dis <= tstation && !fz35 ? 32'h00000200 : 32'h0;     // (not on the FZ-35S)
`else
			sdbg_cntl <= 32'h0; int_status <= 32'h0; int_enable <= 32'h0; visa_dis <= 32'h0;
`endif
			bblock_en <= 1'b1;
			dma_cntl[0] <= 32'h0; dma_cntl[1] <= 32'h0;
`ifdef M2_CONSOLE
`ifdef M2_CDPORT
			// (the disc is the host's to say: the bit comes when the host has answered this reset. The boot image's first
			// line of console text waits for the host too, so the boot ROM looks at BBLOCK after that)
`ifdef M2_BOTH
			// (on the FZ-35S: the CD-ROM blocked, and the device in BIOBUS slot 5 needs dipir, DEV5_DIPIR: the boot code
			// dipirs the IDE drives only with it. As MAME's FZ-35S machine, not measured. The host's disc bit is not taken then)
			bblock <= fz35 ? 32'h00000084 : 32'h00000080; bb_init <= fz35; lc_pend <= 32'h0;
`else
			bblock <= 32'h00000080; bb_init <= 1'b0; lc_pend <= 32'h0;
`endif
`else
			bblock <= disc ? 32'h00000088 : 32'h00000080; lc_pend <= 32'h0;
`endif
`endif
			id_run <= 1'b0;
			x_st <= X_IDLE;
		end
		else
		begin
			// UNIQ_ID_CMD's wait
			if (id_run)
			begin
				if (id_n == 15'd0) begin id_run <= 1'b0; int_status <= int_status | I_ID_READY; end
				id_n <= id_n - 15'd1;
			end

			case (x_st)
				X_IDLE:
					if (x_start0 || x_start1)
					begin
						logic ch;
						ch = !x_start0;
`ifdef VERILATOR
`ifdef M2_CONSOLE
`ifdef M2_FZ35
						// (the bench for the FZ-35S: which way, as PowerBus to BioBus is new here)
						if ((dma_cntl[ch] & C_DIRECTION) != 32'h0)
							$display("CDE DMA: channel %0d starts, memory %08x -> BioBus %08x, %0d bytes", ch, dma_cpad[ch], dma_cbad[ch], dma_ccnt[ch]);
						else
`endif
						$display("CDE DMA: channel %0d starts, %08x -> %08x, %0d bytes", ch, dma_cbad[ch], dma_cpad[ch], dma_ccnt[ch]);
`endif
`endif
						x_ch <= ch;
						x_src <= dma_cbad[ch]; x_dst <= dma_cpad[ch]; x_cnt <= dma_ccnt[ch];
`ifdef M2_FZ35
						// (the FZ-35S: the source is the IDE data register at 0x35C00000-0x35FFFFFF, rtl/m2_m2x.sv)
						x_ata <= fz35 && dma_cbad[ch][31:22] == 10'h0d7;     // (the CD console: no ATA source)
`else
						x_ata <= dma_cbad[ch][31:24] == 8'h3f;
`endif
						x_io <= dev_setup[dma_cbad[ch][28:26]][15:13] != 3'd0;
						s_ok <= 1'b0; a_ok <= 1'b0; a_lo <= 1'b0; d_be <= 8'h0;
`ifdef M2_FZ35
						// (the FZ-35S: PowerBus to BioBus, memory at CPAD to the IDE data register at CBAD, held, as the
						// OS's hard disk driver writes its sectors; as MAME's FZ-35S machine, not measured. Another BioBus
						// destination ends at once, as before)
						begin
							logic out;
							out = fz35 && (dma_cntl[ch] & C_DIRECTION) != 32'h0 && dma_cbad[ch][31:22] == 10'h0d7;
							x_out <= out;
							// (on the FZ-35S, a source in BIOBUS slot 7, 0x3C000000-0x3FFFFFFF: no memory behind it, so its bytes
							// are 0, as the CPU reads them there; MAME's FZ-35S machine leaves it unmapped)
							x_nul <= fz35 && dma_cbad[ch][31:26] == 6'b001111;      // (the FZ-35S only)
							if (out) begin x_src <= dma_cpad[ch]; x_ata <= 1'b0; end
							x_st <= (dma_ccnt[ch] == 32'h0 || ((dma_cntl[ch] & C_DIRECTION) != 32'h0 && !out)) ? X_END : X_BYTE;
						end
`else
						x_st <= (dma_ccnt[ch] == 32'h0 || (dma_cntl[ch] & C_DIRECTION) != 32'h0) ? X_END : X_BYTE;
`endif
					end
				X_BYTE:
`ifdef M2_FZ35
					if (x_out)
					begin
						// (memory to the IDE data register: two bytes in address order, the first the ATA bus's low byte, then
						// the write; an odd last byte is dropped)
						if (x_cnt == 32'h0) x_st <= X_END;
						else if (!s_ok) x_st <= X_RD;
						else
						begin
							if (a_lo) a_buf[15:8] <= s_byte; else a_buf[7:0] <= s_byte;
							a_lo <= !a_lo;
							x_src <= x_src + 32'd1;
							if (x_src[2:0] == 3'd7) s_ok <= 1'b0;
							x_cnt <= x_cnt - 32'd1;
							if (a_lo) x_st <= X_AW;
						end
					end
					else
`endif
					if (x_cnt == 32'h0)
					begin
						if (d_have) begin x_last <= 1'b1; x_st <= X_WR; end
						else x_st <= X_END;
					end
`ifdef M2_CONSOLE
					// (d_tag is x_dst - 1's word while d_have: the word before is done when x_dst starts a word)
					else if (d_have && x_dst[2:0] == 3'd0) begin x_last <= 1'b0; x_st <= X_WR; end
					else if (x_ata && !a_ok) x_st <= X_ATA;
					else if (!x_ata && !s_ok) x_st <= X_RD;
`else
					else if (d_have && d_tag != x_dst[31:3]) begin x_last <= 1'b0; x_st <= X_WR; end
					else if (x_ata && !a_ok) x_st <= X_ATA;
					else if (!x_ata && !(s_ok && s_tag == x_src[31:3])) x_st <= X_RD;
`endif
					else
					begin
						d_buf[8 * x_dst[2:0] +: 8] <= x_byte;
						d_be[x_dst[2:0]] <= 1'b1;
						d_tag <= x_dst[31:3];
						x_dst <= x_dst + 32'd1;
						x_cnt <= x_cnt - 32'd1;
						if (x_ata)
						begin
							a_lo <= !a_lo;
							if (a_lo) a_ok <= 1'b0;
						end
`ifdef M2_CONSOLE
						else
						begin
							x_src <= x_src + (x_io ? 32'd0 : 32'd1);
							if (!x_io && x_src[2:0] == 3'd7) s_ok <= 1'b0;
						end
`else
						else x_src <= x_src + (x_io ? 32'd0 : 32'd1);
`endif
					end
				X_RD: if (!dma_busy) x_st <= X_RDW;
				X_RDW:
					if (dma_ready)
					begin
`ifdef M2_FZ35
						s_buf <= x_nul ? 64'h0 : dma_dout; s_ok <= 1'b1;
`else
`ifdef M2_CONSOLE
						s_buf <= dma_dout; s_ok <= 1'b1;
`else
						s_buf <= dma_dout; s_tag <= x_src[31:3]; s_ok <= 1'b1;
`endif
`endif
						x_st <= X_BYTE;
					end
				X_ATA: x_st <= X_ATAW;
				X_ATAW:
					if (ata_valid)
					begin
						a_buf <= ata_d; a_ok <= 1'b1;
						x_st <= X_BYTE;
					end
`ifdef M2_FZ35
				X_AW: x_st <= X_AWW;
				X_AWW: if (ata_valid) x_st <= X_BYTE;
`endif
				X_WR:
					if (!dma_busy)
					begin
						d_be <= 8'h0;
						x_st <= x_last ? X_END : X_BYTE;
					end
				X_END:
				begin
					dma_cntl[x_ch] <= dma_cntl[x_ch] & ~C_CURR_VALID;
					dma_ccnt[x_ch] <= 32'h0;
					int_status <= int_status | (x_ch ? I_DMA2_DONE : I_DMA1_DONE);
					x_st <= X_IDLE;
				end
				default: x_st <= X_IDLE;
			endcase

`ifdef M2_CONSOLE
			// the CD drive's interrupts (CD_CMD_WRT_DONE, STS_RD_DONE | STS_FL_DONE, CD_DMA1_DONE): kept until a clock where
			// nothing else writes int_status (the CDE's DMA end, the CPU's writes), then set
			begin
				logic [31:0] lp;
				lp = lc_pend | (lc_i_cmd ? 32'h20 : 32'h0) | (lc_i_sts ? 32'h18 : 32'h0) | (lc_i_dma1 ? 32'h400 : 32'h0);
`ifdef M2_FZ35
				// (the FZ-35S: GPIO1_INT, 0x04, as the IDE interrupt request rises; MAME's FZ-35S machine with
				// M2_EXTINT=gpio1, the wiring the OS's DVD driver works with there. Not measured on the board)
				// (on the FZ-35S only; and there the LCCD port's interrupts are not raised: it has no LCCD drive)
				if (fz35) lp = lc_pend | ((gpio1 && !gp_q) ? 32'h4 : 32'h0);
`endif
				if (lp != 32'h0 && x_st != X_END && !(we && (wa == 16'h0014 || wa == 16'h0018)))
				begin
					int_status <= int_status | lp; lc_pend <= 32'h0;
				end
				else lc_pend <= lp;
			end
`ifdef M2_CDPORT
			if (!bb_init && hl_synced) begin bblock[3] <= hl_disc; bb_init <= 1'b1; end
`endif
			if (we && wa == 16'h0204) bblock <= cs(bblock, wd, clr);
`endif
			if (we)
			begin
				case (wa)
					16'h000c: sdbg_cntl <= cw(sdbg_cntl, wd, clr);
					16'h0014: int_status <= int_status | I_SDBG_WRT_DONE;
					16'h0018: int_status <= cw(int_status, wd, clr);
					16'h001c: int_enable <= cs(int_enable, wd, clr);
					16'h0020:
						if (wd[0])
						begin
							soft_rst <= 1'b1;
							bblock_en <= 1'b0;
						end
					16'h0220: begin id_run <= 1'b1; id_n <= 15'(ID_READY - 1); end
`ifdef M2_CONSOLE
					// (the console build) BBLOCK_EN: 1 after power-on, 0 after a soft reset (above), and set again by a write of
					// bit 0: dipir's last step sets it ("DisallowAllUnblocks", the M2 3.0 dipir source, chan.powerbus.c), and the boot
					// code reads it to tell a hard reset from a soft one (bootvectors.s, bootstrap.c). A Panasonic FZ-35S reads 1
					// while its OS runs. The source never clears it but by a soft reset, so the clear address does nothing here.
					// (What it locks while set, as the source's comment says and the FZ-35S's VISA_DIS shows, is not modeled:
					// nothing here depends on it)
					16'h0208: if (!clr && wd[0]) bblock_en <= 1'b1;
					// VISA_DIS: a write sets the bits given, a write at +0x400 clears them, as the M2 3.0 boot code and dipir use it:
					// plain writes set its flags one at a time (ROMAPP_BOOT, DIPIR_SPECIAL, NOT_1ST_DIPIR: m2dipir.c, boot.c,
					// dipir.tstation.c) and the clear address clears them; a plain write that replaced the register would drop
					// DIPIR_SPECIAL when dipir sets NOT_1ST_DIPIR. Measured on a Panasonic FZ-35S: after boot its VISA_DIS holds
					// the bits of three separate plain writes (0x400, 0x020, 0xA00: 0xE20), so a plain write sets bits; the clear
					// address on VISA_DIS is not measured. (On a running FZ-35S writes to it are ignored, a lock after dipir that
					// is not modeled here.) The arcade builds keep the old write
					16'h0284: visa_dis <= cs(visa_dis, wd, clr);
`else
					16'h0284: visa_dis <= cw(visa_dis, wd, clr);
`endif
					16'h1000, 16'h1020:
					begin
						logic [31:0] nc;
						nc = cw(dma_cntl[wch], wd, clr);
						if ((dma_cntl[wch] & C_RESET) == 32'h0 && (nc & C_RESET) != 32'h0) nc = 32'h0;
						dma_cntl[wch] <= nc;
					end
					16'h1004, 16'h1024: dma_cbad[wch] <= cw(dma_cbad[wch], wd, clr);
					16'h1008, 16'h1028: dma_cpad[wch] <= cw(dma_cpad[wch], wd, clr);
					16'h100c, 16'h102c: dma_ccnt[wch] <= cw(dma_ccnt[wch], wd, clr);
					default:
						if (wa[15:6] == 10'h009 && !wa[2]) // 0x240-0x27c: DEVn_SETUP
						begin
							// verilator lint_off UNUSEDSIGNAL
							logic [31:0] ns;
							// verilator lint_on UNUSEDSIGNAL
							ns = cw({16'h0, dev_setup[wa[5:3]], 11'h0}, wd, clr);
							dev_setup[wa[5:3]] <= ns[15:11];
						end
				endcase
			end
		end
	end
endmodule
