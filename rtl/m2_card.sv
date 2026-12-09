// (the console build's only, M2_CONSOLE: files.qip lists it for every build)
`ifdef M2_CONSOLE
// m2_card: the M2 console's storage card in the core (M2_CARD_CORE, the 3DOM2 core): the card on the far side of the CDE's
// MicroSlot port (rtl/m2_cde.sv keeps the port's registers), its 128 KB loaded from and saved to the SD card through MiSTer's
// stock hps_io image slot, as other console cores keep their saves. No card code in Main.
//
// The card is the one the M2 emulator's m2_storagecard_device is (3dom2.cpp) and the bench's reference sim/card/ref/m2_card.cpp is:
// 128 KB of AT29C flash in 128-byte sectors; the packets SELECT (slot 0), RESET, IDENTIFY (card ID 0x00), ATTENREG (the
// attention byte: 0x01 "new card" once after power-on or insertion, then 0x00); the commands (6 bytes: opcode, address
// 23:0, length - 1 15:0) READ 0x00, READCONFIG 0x01, WRITE 0x80; the config space (StorageCardROM at 0: 10 00 00 00 00;
// the tiny volume at 0x800000 with the empty signature the development and FZ-35S boot ROMs accept, DC_NOKEY).
//
// The card answers one byte at a time, as a serial card does: INFULL (v) while a byte waits; the CPU's read of RWS (pop)
// takes it, and the next byte follows. A word to RWS (sync) or WO (a packet) or the port's RESET drops what is left of an
// answer and a half-received command, as the CDE's input FIFO was emptied then. A new READ / READCONFIG answer takes the
// place of one not read to its end (the OS never leaves one: the reference would queue it). The answer's first byte shows
// FIRST_CLKS + 3 clocks after the clock of the command's last word, each next byte NEXT_CLKS + 3 clocks after the clock of
// the CPU's read of the one before (the DDR3 image: plus the byte's DDR3 read, tens of clocks). The real card's byte time
// is not in the specification: 0 is the fastest pace; the OS driver accepts it (it polls INFULL up to 40 us a byte,
// devices/operator/microslot.c), as it does MAME's instant card. The real figure needs a real card (the FZ-35S has none:
// it saves to its hard disk). OUTFULL: never (M2_CARD_M10K); with the DDR3 image while a WRITE's byte waits for DDR3 (the OS polls OUTFULL
// before and after each byte it writes, up to 40 us, as for a serial card; a byte written while OUTFULL may be lost).
//
// Where the 128 KB are:
//   - DDR3 (the default), through the bus's DMA port (m_*: a byte a request, its word's address and byte enable), in the 512 KB
//     block the MPEG unit and the host link share: 0x00000-0x0FFFF at DDR3 0x30450000 (bus 0x58050000), 0x10000-0x1FFFF at
//     0x30470000 (bus 0x58070000), the two free pieces (MPEG 0x30400000-0x3044FFFF, the link 0x30460000-0x30469FFF). The SD
//     side goes through a 1 KB buffer (one M10K), a request of 2 blocks at a time
//   - M2_CARD_M10K: 128 blocks of block RAM, two ports (the M2's, the SD side's), a request of 32 blocks at a time
// The SD side (one hps_io image slot, 512-byte blocks: KonamiM2.sv's "Storage card", stock Main's "S" entry):
//   - a mount of 128 KB: loaded (busy: KonamiM2.sv holds the M2 in reset for it only while the M2 is in reset anyway, at the
//     core's start or a reset); the card is in the slot from then on. A mount while the M2 runs is a card swap, as on the
//     real machine: the slot is empty (CARDLESS) while the image loads, a command or answer under way is dropped, and the
//     card then comes in as a new card (ATTN; the OS's MicroSlot driver sees it at its next look, about once a second,
//     and has dipir look at it: devices/operator/microslot.c). The old card's unsaved writes aren't written anywhere:
//     Main has the new file open by then (the OSD's opening, before the pick, starts the old card's write-back). Main makes new
//     cards: an empty file picked in the OSD is formatted by Main (the image the M2 OS's own format makes) before the core
//     sees it, so a mount is a whole card
//   - anything else, an image of 0 bytes too (an older Main's empty file): no card
//   - written back whole when the OSD opens, if the M2 has written the card since the last write-back (dirty), as other
//     MiSTer console cores save their memory cards; a write during a write-back marks the card again (the next OSD opening
//     writes it)
// The card is in the slot (to the M2) when an image is loaded and opt_in was set at the M2's last reset.
`default_nettype none
module m2_card #(
	parameter int FIRST_CLKS = 0,       // the answer's first byte: FIRST_CLKS + 3 clocks after the command's last word
	parameter int NEXT_CLKS = 0         // each next byte: NEXT_CLKS + 3 clocks after the CPU's read of the one before
) (
	input  logic        clk,
	input  logic        m2_rst,         // the M2's reset: the card's power-on (the image and the SD side go on)

	// the CDE's MicroSlot (rtl/m2_cde.sv): a word the CPU writes (w: the register 0 RWS, 1 WI, 2 WOB, 3 WO; the byte), the
	// port's RESET, the CPU's read of RWS while v; the card's byte and its status lines
	input  logic        w,
	input  logic [1:0]  wreg,
	input  logic [7:0]  wd,
	input  logic        prst,
	input  logic        pop,
	output logic        v,
	output logic [7:0]  q,
	output logic        cardless,
	output logic        attn,
	output logic        outfull,

	// hps_io's image slot for the card (its bit of img_mounted, img_readonly, img_size, sd_*), the OSD's state, the
	// OSD's "card in the slot"
	input  logic        opt_in,
	input  logic        mounted,
	// verilator lint_off UNUSEDSIGNAL
	input  logic        readonly,       // (not used: a read-only card image is loaded as any other)
	// verilator lint_on UNUSEDSIGNAL
	input  logic [63:0] size,
	output logic [31:0] sd_lba,
	output logic        sd_rd,
	output logic        sd_wr,
	input  logic        sd_ack,
	// verilator lint_off UNUSEDSIGNAL
	input  logic [13:0] sd_buff_addr,   // (the DDR3 image: 9:0)
	// verilator lint_on UNUSEDSIGNAL
	input  logic [7:0]  sd_buff_dout,
	output logic [7:0]  sd_buff_din,
	input  logic        sd_buff_wr,
	input  logic        osd,
	output logic        busy            // loading: the M2 waits in reset
`ifndef M2_CARD_M10K
	,
	// the bus's DMA port (rtl/m2_boot.sv: the lowest turn): a read or write of a word, taken; a read's data (only this
	// module's read is out while it waits)
	output logic        m_rd,
	output logic        m_we,
	output logic [31:3] m_a,
	output logic [63:0] m_wd,
	output logic [7:0]  m_be,
	input  logic        m_taken,
	input  logic        m_ready,
	input  logic [63:0] m_dout
`ifdef M2_BOTH
	,
	// the machine (the OSD's Machine option, taken at reset): on the FZ-35S, which has no card slot here, a second image
	// slot (mounted_s: its bit of img_mounted; KonamiM2.sv routes this module's requests and acknowledges to the machine's
	// slot) holds the M2X board's battery-backed RAM, M2XSRAM (128 KB at DDR3 0x30C00000, rtl/m2_boot.sv): its file is
	// loaded into it and written back from it as the card's is. Each file is loaded and written on its own machine only.
	// sram_w: a CPU wrote M2XSRAM (marks it for the next write-back). A change of machine loads the new machine's file
	input  logic        sram,
	input  logic        sram_w,
	input  logic        mounted_s
`endif
`endif
);
	// ---- the SD side's state -----------------------------------------------------------------------------------------------
	typedef enum logic [1:0] { H_NONE, H_LOAD, H_READY } hst_t;
	// verilator lint_off PROCASSINIT
	hst_t        h_st = H_NONE;         // (no card until an image is mounted; not reset)
	// verilator lint_on PROCASSINIT
	logic        h_ack;                 // sd_ack seen for this request
	logic        dirty, trig, osd_q;
	// verilator lint_off UNUSEDSIGNAL
	logic        saving;                // (a write-back is going on; the DDR3 image: c_st says it, this is for the reader)
	// verilator lint_on UNUSEDSIGNAL
	logic        m_wr;                  // the M2 side writes a byte of the image this clock (a WRITE's data)
	assign busy = h_st == H_LOAD;

	// ---- the M2 side's state ---------------------------------------------------------------------------------------------
	localparam int DW = $clog2((FIRST_CLKS > NEXT_CLKS ? FIRST_CLKS : NEXT_CLKS) + 2);
	logic        inn, opt, sel, newc;
	logic [2:0]  c_n;                   // command bytes received
	logic [7:0]  c_op;
	logic [31:0] c_b;                   // the next four: address 23:0, length - 1 15:8 (7:0 is the last byte, wd)
	logic [16:0] w_left;                // a WRITE's data bytes still to come
	logic [24:0] w_a;
	logic [1:0]  r_kind;                // the answer: 0 none, 1 the image, 2 the config space, 3 one byte (r_fix)
	logic [24:0] r_addr;
	logic [16:0] r_left;
	logic [7:0]  r_fix;
	logic [DW-1:0] dly;
	assign inn = h_st == H_READY && opt;
	assign cardless = !(inn && sel);
	assign attn = inn && sel && newc;
	wire         data = w && wreg == 2'd2 && sel && inn;
	assign m_wr = data && w_left != 17'd0 && w_a[24:17] == 8'd0;
	// the answer wants its next byte now (dly run out, none waiting)
	wire         want = r_kind != 2'd0 && r_left != 17'd0 && !v && dly == '0 && !pop;
	wire         in_img = r_addr[24:17] == 8'd0;

	// the config space: the StorageCardROM at 0, the tiny volume at 0x800000 (112 bytes, the signature's 64 zero), else 0xFF
	function automatic logic [7:0] cfg(input logic [24:0] a);
		if (a[24:3] == 22'd0) return a[2:0] == 3'd0 ? 8'h10 : a[2:0] < 3'd5 ? 8'h00 : 8'hff;
		if (a[24:7] != 18'h10000 || a[6:4] == 3'd7) return 8'hff;
		case (a[6:0])
			7'h00: return 8'hc2;
			7'h01: return 8'ha5;
			7'h03: return 8'h70;
			7'h05: return 8'h08;
			7'h07: return 8'h02;
			7'h12: return 8'h02;
			7'h15: return 8'h03;
			7'h17: return 8'h18;
			7'h1f: return 8'h01;
			default: return 8'h00;
		endcase
	endfunction

	// the image's byte for the answer: img_ok when img_d has the byte at r_addr this clock (want), img_go: take it
	logic        img_ok;
	logic [7:0]  img_d;
	wire         take = want && (r_kind != 2'd1 || !in_img || img_ok);

`ifdef M2_CARD_M10K
	// ==== the image in block RAM: 128 KB, two ports (A the M2's, B the SD side's) ==========================================
	// (8K x 1 blocks: 128 M10K, a 16-way choice a bit on each port's read; 1K x 8 would need a 128-way one)
	// verilator lint_off MULTIDRIVEN
	(* ramstyle = "M10K, no_rw_check", max_depth = 8192 *) logic [7:0] mem [0:131071];
	logic [16:0] a_a, b_a;
	logic        a_we, b_we;
	logic [7:0]  a_d, b_d, a_q, b_q;
	always_ff @(posedge clk) begin if (a_we) mem[a_a] <= a_d; a_q <= mem[a_a]; end
	always_ff @(posedge clk) begin if (b_we) mem[b_a] <= b_d; b_q <= mem[b_a]; end
	// verilator lint_on MULTIDRIVEN
	assign sd_buff_din = b_q;
	assign outfull = 1'b0;
	logic [2:0]  h_n;                   // the request: 16 KB each (32 blocks: KonamiM2.sv's sd_blk_cnt 31)
	assign sd_lba = {24'd0, h_n, 5'd0};
	// the M2's side: a WRITE's byte at once; the answer's byte read at r_addr the clock before (r_ph), unless a write was
	logic        r_ph;
	assign img_ok = r_ph;
	assign img_d = a_q;
	always_comb
	begin
		a_a = m_wr ? w_a[16:0] : r_addr[16:0];
		a_we = m_wr;
		a_d = wd;
		b_a = {h_n, sd_buff_addr};
		b_we = h_st == H_LOAD && sd_ack && sd_buff_wr;
		b_d = sd_buff_dout;
	end
	always_ff @(posedge clk) r_ph <= want && !take && !m_wr && r_kind == 2'd1 && in_img;
	wire         chunk_last = h_n == 3'd7;
`else
	// ==== the image in DDR3, through the bus's DMA port, a byte a request ===============================================
	// the 1 KB buffer between hps_io and DDR3 (port H hps_io's, port X the copy's)
	(* ramstyle = "M10K, no_rw_check" *) logic [7:0] bb [0:1023];
	logic [9:0]  x_a;
	logic        x_we;
	logic [7:0]  x_d, x_q, h_q;
	wire         h_we = h_st == H_LOAD && sd_ack && sd_buff_wr;
	always_ff @(posedge clk) begin if (h_we) bb[sd_buff_addr[9:0]] <= sd_buff_dout; h_q <= bb[sd_buff_addr[9:0]]; end
	always_ff @(posedge clk) begin if (x_we) bb[x_a] <= x_d; x_q <= bb[x_a]; end
	assign sd_buff_din = h_q;
	logic [6:0]  h_n;                   // the request: 1 KB each (2 blocks: KonamiM2.sv's sd_blk_cnt 1)
	assign sd_lba = {24'd0, h_n, 1'b0};
	wire         chunk_last = h_n == 7'd127;
	// a byte's word on the bus: card 0x00000-0x0FFFF at 0x58050000, 0x10000-0x1FFFF at 0x58070000
	function automatic logic [31:3] bus_a(input logic [16:3] a);
		return {16'h5805 | {14'd0, a[16], 1'b0}, a[15:3]};
	endfunction
	// the M2's WRITE byte waiting for DDR3 (OUTFULL)
	logic        wp_v;
	logic [16:0] wp_a;
	logic [7:0]  wp_d;
	assign outfull = wp_v;
	// the copy between the buffer and DDR3, a byte at a time: c_i the byte in the KB; c_ph (B2D) its byte is in x_q
	typedef enum logic [1:0] { C_IDLE, C_B2D, C_D2B, C_SD } cst_t;
	cst_t        c_st;
	logic [9:0]  c_i;
	logic        c_ph;
	wire  [16:0] cp_a = {h_n, c_i};
	// our read out (one at a time): the answer's (o_stale: a word written to the port since: not taken) or the copy's; o_a
	// its byte in the word that comes back
	logic        o_m2, o_cp, o_stale;
	logic [2:0]  o_a;
	wire  [7:0]  o_d = m_dout[8 * o_a +: 8];
	assign img_ok = o_m2 && m_ready && !o_stale;
	assign img_d = o_d;
	// the request on the port: registers, held until taken (rq_who 0 the M2's write, 1 the answer's read, 2 the copy's
	// read, 3 the copy's write). The next is chosen while none waits: the M2's write, then the answer's read, then the
	// copy's; reads one at a time, none in reset. (From registers: the bus's choice and DDR3's port follow straight on)
	logic        rq_v;
	logic [1:0]  rq_who;
	logic [16:0] rq_a;
	logic [7:0]  rq_d;
	wire         rq_rd = rq_who == 2'd1 || rq_who == 2'd2;
	wire         rq_go = rq_v && m_taken;
	assign m_rd = rq_v && rq_rd;
	assign m_we = rq_v && !rq_rd;
`ifdef M2_BOTH
	// (on the FZ-35S: M2XSRAM's addresses, 0x3FC00000 on, byte for byte: the file holds its bytes in the CPU's order)
	assign m_a = sram ? {15'h1fe0, rq_a[16:3]} : bus_a(rq_a[16:3]);
`else
	assign m_a = bus_a(rq_a[16:3]);
`endif
	assign m_wd = {8{rq_d}};
	assign m_be = 8'h01 << rq_a[2:0];
	always_comb
	begin
		// the buffer's port X: B2D's reads, D2B's writes
		x_a = c_i;
		x_we = c_st == C_D2B && o_cp && m_ready;
		x_d = o_d;
	end
`endif

	// ---- the SD side -----------------------------------------------------------------------------------------------------
`ifdef M2_BOTH
`ifndef M2_CARD_M10K
	// (two slots, one a machine: the machine's own slot's mount loads its file; the other slot's mount only notes whether
	// it brought a whole 128 KB image (img_size is valid with its own pulse only), so that a change of machine can load
	// the new machine's file, as a new mount of it would. A write to M2XSRAM marks it for the next write-back, not while
	// it loads)
	// verilator lint_off PROCASSINIT
	logic        sram_q = 1'b0, c_ok = 1'b0, s_ok = 1'b0;
	// verilator lint_on PROCASSINIT
	always_ff @(posedge clk)
	begin
		sram_q <= sram;
		if (mounted) c_ok <= size == 64'h20000;
		if (mounted_s) s_ok <= size == 64'h20000;
	end
	wire         reload = sram != sram_q;
	wire         mnt = sram ? mounted_s : mounted;
	// (a mount of the machine's own slot in the clock of a change of machine: its size is the one this clock)
	wire         whole = mnt ? size == 64'h20000 : (sram ? s_ok : c_ok);
	wire         ext_w = sram_w && h_st == H_READY;
`else
	wire         reload = 1'b0, ext_w = 1'b0, mnt = mounted;
	wire         whole = size == 64'h20000;
`endif
`endif
	always_ff @(posedge clk)
	begin
		osd_q <= osd;
		if (osd && !osd_q) trig <= 1'b1;
`ifdef M2_BOTH
		if (m_wr || ext_w) dirty <= 1'b1;
`else
		if (m_wr) dirty <= 1'b1;
`endif
`ifdef M2_CARD_M10K
		case (h_st)
			H_LOAD:
				// a request until it is acknowledged, then the next when its acknowledge ends
				if (sd_ack) begin sd_rd <= 1'b0; h_ack <= 1'b1; end
				else if (h_ack)
				begin
					h_ack <= 1'b0;
					h_n <= h_n + 1'b1;
					if (chunk_last) begin h_st <= H_READY; dirty <= 1'b0; end
					else sd_rd <= 1'b1;
				end
			H_READY:
				if (saving)
				begin
					if (sd_ack) begin sd_wr <= 1'b0; h_ack <= 1'b1; end
					else if (h_ack)
					begin
						h_ack <= 1'b0;
						h_n <= h_n + 1'b1;
						if (chunk_last) saving <= 1'b0;
						else sd_wr <= 1'b1;
					end
				end
				else if (trig)
				begin
					trig <= 1'b0;
					if (dirty) begin saving <= 1'b1; dirty <= m_wr; h_n <= '0; sd_wr <= 1'b1; end
				end
			default: ;
		endcase
`else
		// a KB at a time: load = the request (hps_io fills the buffer), then B2D; save = D2B, then the request (hps_io reads
		// the buffer)
		case (c_st)
			C_SD:
				if (sd_ack) begin sd_rd <= 1'b0; sd_wr <= 1'b0; h_ack <= 1'b1; end
				else if (h_ack)
				begin
					h_ack <= 1'b0;
					c_i <= 10'd0; c_ph <= 1'b0;
					if (h_st == H_LOAD) c_st <= C_B2D;
					else
					begin
						h_n <= h_n + 1'b1;
						if (chunk_last) begin c_st <= C_IDLE; saving <= 1'b0; end
						else c_st <= C_D2B;
					end
				end
			C_B2D:
				// the buffer's byte (asked the clock before), then its write to DDR3, then the next
				if (!c_ph) c_ph <= 1'b1;
				else if (rq_go && rq_who == 2'd3)
				begin
					c_ph <= 1'b0; c_i <= c_i + 10'd1;
					if (c_i == 10'h3ff)
					begin
						h_n <= h_n + 1'b1;
						if (!chunk_last) begin c_st <= C_SD; sd_rd <= 1'b1; end
						else begin c_st <= C_IDLE; h_st <= H_READY; dirty <= 1'b0; end
					end
				end
			C_D2B:
				// a byte from DDR3 into the buffer, the next; then the request
				if (o_cp && m_ready)
				begin
					c_i <= c_i + 10'd1;
					if (c_i == 10'h3ff) begin c_st <= C_SD; sd_wr <= 1'b1; end
				end
			default:    // C_IDLE: a write-back starts
				if (h_st == H_READY && trig)
				begin
					trig <= 1'b0;
					if (dirty) begin saving <= 1'b1; dirty <= m_wr; h_n <= '0; c_st <= C_D2B; c_i <= 10'd0; end
				end
		endcase
		// the next request, while none waits
		if (rq_go) rq_v <= 1'b0;
		else if (!rq_v)
		begin
			if (wp_v) begin rq_v <= 1'b1; rq_who <= 2'd0; rq_a <= wp_a; rq_d <= wp_d; end
			else if (!o_m2 && !o_cp && !m2_rst && want && r_kind == 2'd1 && in_img)
			begin
				rq_v <= 1'b1; rq_who <= 2'd1; rq_a <= r_addr[16:0]; o_stale <= 1'b0;
			end
			else if (!o_m2 && !o_cp && !m2_rst && c_st == C_D2B) begin rq_v <= 1'b1; rq_who <= 2'd2; rq_a <= cp_a; end
			else if (c_st == C_B2D && c_ph) begin rq_v <= 1'b1; rq_who <= 2'd3; rq_a <= cp_a; rq_d <= x_q; end
		end
		// our read out, whose, its byte; a word to the port while the answer's read waits or is out makes it stale (the
		// answer it was for may be dropped or another)
		if (rq_go && rq_rd) begin o_m2 <= rq_who == 2'd1; o_cp <= rq_who == 2'd2; o_a <= rq_a[2:0]; end
		else if (m_ready) begin o_m2 <= 1'b0; o_cp <= 1'b0; end
		if ((o_m2 || (rq_v && rq_who == 2'd1)) && (w || prst)) o_stale <= 1'b1;
		// (the bus drops its reads out in a reset, and takes none: a read waiting is dropped, asked again after)
		if (m2_rst) begin o_m2 <= 1'b0; o_cp <= 1'b0; if (rq_v && rq_rd) rq_v <= 1'b0; end
`endif
		// a new image: what was going on with the old one stops (Main serves one request at a time, between mounts)
`ifdef M2_BOTH
		// (the machine's own slot's mount, or a change of machine: the new machine's file, if its slot has a whole image)
		if (mnt || reload)
		begin
			sd_rd <= 1'b0; sd_wr <= 1'b0; h_ack <= 1'b0; h_n <= '0; saving <= 1'b0; trig <= 1'b0; dirty <= 1'b0;
`ifndef M2_CARD_M10K
			c_i <= 10'd0; c_ph <= 1'b0; c_st <= C_IDLE; rq_v <= 1'b0;
			if (whole) c_st <= C_SD;
`endif
			// (a whole card is loaded; anything else, 0 bytes too, is no card)
			if (whole) begin h_st <= H_LOAD; sd_rd <= 1'b1; end
`else
		if (mounted)
		begin
			sd_rd <= 1'b0; sd_wr <= 1'b0; h_ack <= 1'b0; h_n <= '0; saving <= 1'b0; trig <= 1'b0; dirty <= 1'b0;
`ifndef M2_CARD_M10K
			c_i <= 10'd0; c_ph <= 1'b0; c_st <= C_IDLE; rq_v <= 1'b0;
			if (size == 64'h20000) c_st <= C_SD;
`endif
			// (a whole card is loaded; anything else, 0 bytes too, is no card)
			if (size == 64'h20000) begin h_st <= H_LOAD; sd_rd <= 1'b1; end
`endif
			else h_st <= H_NONE;
		end
	end

	// ---- the M2 side -----------------------------------------------------------------------------------------------------
	always_ff @(posedge clk)
	begin
`ifndef M2_CARD_M10K
		// the WRITE's byte to DDR3
		if (rq_go && rq_who == 2'd0) wp_v <= 1'b0;
		if (m_wr) begin wp_v <= 1'b1; wp_a <= w_a[16:0]; wp_d <= wd; end
		if (mounted) wp_v <= 1'b0;
`endif
		// the answer's next byte
		if (pop) begin v <= 1'b0; dly <= DW'(NEXT_CLKS); end
		else if (r_kind != 2'd0 && r_left != 17'd0 && !v && dly != '0) dly <= dly - 1'b1;
		if (take)
		begin
			v <= 1'b1;
			q <= r_kind == 2'd1 ? (in_img ? img_d : 8'hff) : r_kind == 2'd2 ? cfg(r_addr) : r_fix;
			r_addr <= r_addr + 25'd1;
			r_left <= r_left - 17'd1;
		end
		if (w)
			case (wreg)
				2'd0: begin sel <= 1'b0; c_n <= 3'd0; w_left <= 17'd0; r_kind <= 2'd0; v <= 1'b0; end   // sync: let go
				2'd3:   // a packet: SELECT, or (selected) RESET, IDENTIFY, ATTENREG
				begin
					c_n <= 3'd0; w_left <= 17'd0; r_kind <= 2'd0; v <= 1'b0;
					if ((wd & 8'hf3) == 8'h40) sel <= wd[3:2] == 2'd0;
					else if (sel && (wd == 8'h80 || wd == 8'ha0))
					begin
						if (inn) begin r_kind <= 2'd3; r_left <= 17'd1; r_fix <= wd == 8'ha0 ? {7'd0, newc} : 8'h00; end
						dly <= DW'(FIRST_CLKS);
						if (wd == 8'ha0) newc <= 1'b0;
					end
				end
				2'd2:   // a byte: a WRITE's data, else a command's
					if (data)
					begin
						if (w_left != 17'd0) begin w_a <= w_a + 25'd1; w_left <= w_left - 17'd1; end
						else if (c_n != 3'd5)
						begin
							if (c_n == 3'd0) c_op <= wd; else c_b <= {c_b[23:0], wd};
							c_n <= c_n + 3'd1;
						end
						else
						begin
							c_n <= 3'd0;
							case (c_op)
								8'h00, 8'h01:   // READ, READCONFIG (a new answer in place of any left)
								begin
									r_kind <= c_op[0] ? 2'd2 : 2'd1; r_addr <= {1'b0, c_b[31:8]}; r_left <= 17'({c_b[7:0], wd}) + 17'd1;
									v <= 1'b0; dly <= DW'(FIRST_CLKS);
								end
								8'h80: begin w_a <= {1'b0, c_b[31:8]}; w_left <= 17'({c_b[7:0], wd}) + 17'd1; end   // WRITE: the data follows
								default: ;
							endcase
						end
					end
				default: ;  // WI: no use in the OS
			endcase
		if (prst) begin c_n <= 3'd0; w_left <= 17'd0; r_kind <= 2'd0; v <= 1'b0; end
		// a card taken out (a new image mounted: the slot is empty while it loads): a command or answer under way is
		// dropped, as a pulled card drops it; until a card is in, it is a new card for when it comes (ATTN, ATTENREG 0x01)
		if (mounted) begin c_n <= 3'd0; w_left <= 17'd0; r_kind <= 2'd0; v <= 1'b0; end
		if (h_st != H_READY) newc <= 1'b1;
		if (m2_rst)
		begin
			sel <= 1'b0; newc <= 1'b1; c_n <= 3'd0; w_left <= 17'd0; r_kind <= 2'd0; v <= 1'b0; dly <= '0;
			opt <= opt_in;
		end
	end
endmodule
`endif
