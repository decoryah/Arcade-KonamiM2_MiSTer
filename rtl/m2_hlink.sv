// (the console build's only, M2_CONSOLE: files.qip lists it for every build)
`ifdef M2_CONSOLE
// m2_hlink: the console build's host link to the MiSTer's ARM (the modified Main runs the host, hps/m2hostd/src; the
// protocol is hps/m2hostd/PROTOCOL.md). The M2
// development card's Bridgit doorbell (rtl/m2_boot.sv) is answered by a program on the ARM, as MAME's konamim2.cpp answers it:
// this module posts each doorbell that waits for the host into a word of DDR3 the ARM polls, and takes the ARM's answers from
// a ring of entries in DDR3: "write these bytes of M2 RAM" (through the bus's DMA port, so both CPUs' caches see them, as
// the real Bridgit's PowerBus writes are snooped) and "acknowledge the doorbell" (in order, after the writes before it).
// The ARM reads M2 RAM itself, straight from DDR3.
//
// The block (offsets from BASE, the bus's address of DDR3 0x30460000: in the 512 KB the MPEG unit shares with its daemon):
//   +0x000  door (FPGA): [63] waiting, [55:48] the reset count, [47:32] the doorbell's number since reset, [31:0] its value
//   +0x008  head (FPGA): [63:32] 0x4D32484C ("M2HL"), [31:24] the reset count, [23:16] version 1, [15:0] entries taken
//           (written after each reset, once the tail is read, and after each batch of entries)
//   +0x040  tail (ARM):  [15:0] entries written
//   +0x1000 the ring (ARM): 512 entries of 8 bytes, entry n at +0x1000 + 8 * (n mod 512):
//           [63:62] kind (1 write, 2 acknowledge, else nothing), [61:58] byte enables (bit i: the byte at A + i),
//           [55:34] A[23:2] (M2 RAM, 0x40000000 + A), [31:0] the bytes at A .. A + 3 (bits 8i + 7:8i the byte at A + i)
// All words little-endian 64-bit as the core's DDR3 port stores them (the ARM's native load gives the value).
//
// With CD = 1 (a build with M2_CDPORT; PROTOCOL.md "Version 2") the link also carries the CD drive, whose logic is the
// host's (rtl/m2_cdport.sv is the core's side): the head word says version 2, and
//   +0x010  events (FPGA): [31:24] the reset count, [15:0] events written since the reset (after the event itself)
//   +0x800  the event ring (FPGA): 256 entries; event n: [63:56] kind (1 a write to CD_CMD_WRT, 2 a frame's tick, 3 a
//           state query the port answered itself), [55:48] n's low 8 bits, [31:0] its data
//   the tail word's [63:48]: the events the host has answered (all its answers to them are in the ring before this
//           tail); idle = that count is this side's, and the ring is all taken: the port may answer a state query itself
//   the ring's kind 3: for the CD port (its bits 61:0 handed over; the next entry waits until the port is done with it:
//           that keeps a frame's block, its interrupt and the status packets after it in order)
//   the tail word: [47:32] 0x4832 and [31:24] the reset count when the host has seen this reset; then [16]: a disc is in
//           (a tail of before the host came, or of another session, says nothing about the disc: the CDE waits for it)
// With CARD = 1 the head word says version 3 and the tail word's [17] is read as "a card is in the slot": that was for a
// storage card kept by the host. No build sets it: the 3DOM2 build's card is in the core (rtl/m2_card.sv), and the 3-bit
// event kinds and 10-bit event data are wider than the CD port needs for the same reason.
// and the tail is read every 2^FAST_LOG2 clocks for 2^HOLD_LOG2 clocks after a CD event (the boot ROM asks the drive
// its state between sectors, 3.3 ms apart: an answer has to be well under that).
module m2_hlink #(
	parameter logic [31:3] BASE = 29'h0B00C000,   // (0x58060000 >> 3)
	parameter int POLL_LOG2 = 12,                 // the tail read every 2^POLL_LOG2 clocks when idle (about 60 us)
	parameter bit CD = 1'b0,
	parameter bit CARD = 1'b0,                    // (needs CD)
	parameter int FAST_LOG2 = 8,                  // (about 4 us)
	parameter int HOLD_LOG2 = 23                  // (about 126 ms)
) (
	input  logic        clk,
	input  logic        rst,
	input  logic [31:0] door,       // the doorbell's value (rtl/m2_boot.sv br_door)
	input  logic        pend,       // a doorbell waits for the host
	output logic        ack,        // a clock's pulse: the doorbell is answered
	output logic        m_rd,
	output logic        m_we,
	output logic [31:3] m_a,
	output logic [63:0] m_wd,
	output logic [7:0]  m_be,
	input  logic        m_taken,    // the read or write went this clock
	input  logic        m_ready,    // the read's data (only this module's read is out while it waits)
	input  logic [63:0] m_dout,
	// the CD port (CD = 1; else ev_v 0, cd_busy 0)
	input  logic        ev_v,       // an event waits
	input  logic [2:0]  ev_kind,    // 0: a write to CD_CMD_WRT; 1: a frame's tick; 2: a state query answered by the port;
	                                // (CARD) 3: a MicroSlot word; 4: the MicroSlot's RESET
	input  logic [9:0]  ev_d,
	output logic        ev_taken,   // (a clock: its entry is written)
	output logic        cd_v,       // a ring entry of kind 3, a clock's pulse
	output logic [61:0] cd_w,
	input  logic        cd_busy,
	output logic        disc,       // the tail word's bit 16, from a host that has seen this reset
	output logic        card_in,    // (CARD) the tail word's bit 17: the host has a card in the slot
	output logic        synced,     // such a tail has been read since the reset
	output logic        idle        // the host has answered every event, and its answers are all taken
);
	typedef enum logic [3:0] { S_SYNC, S_SYNCW, S_IDLE, S_TAILW, S_ENTW, S_WR, S_PUT, S_EV, S_EVN, S_CD } st_t;
	st_t         st;
	logic [15:0] head, tail, seq;
	logic [7:0]  epoch = 8'd0;          // (not reset: counts the resets, so the ARM sees one)
	logic        waiting, door_dirty, head_dirty, pend_q, put_door, rst_q;
	logic [POLL_LOG2-1:0] tmr;
	// the ring entry last read (one copy: a RAM write's byte enables, address and word are its fields; a CD port entry is
	// all of it, cd_w. The CD port reads cd_w while cd_busy, and this module waits in S_CD till then, reading no entry)
	logic [61:0] ent;
	wire  [3:0]  e_be = ent[61:58];
	wire  [23:2] e_a = ent[55:34];
	wire  [31:0] e_d = ent[31:0];
	assign cd_w = ent;
	logic [15:0] evn;                   // events written since the reset
	logic [HOLD_LOG2-1:0] hold;         // the quick poll's time left
	wire         ev_go = CD && ev_v;
	logic [15:0] ev_ack;                // the events the host has answered, as the last tail said
	logic        card_q;
	assign card_in = CARD && card_q;
	assign idle = CD && synced && st == S_IDLE && !door_dirty && !head_dirty && head == tail && ev_ack == evn && !ev_v;

	wire         unused = &{1'b0, m_dout[57:56], m_dout[33:32]};
	always_ff @(posedge clk) rst_q <= rst;
	always_ff @(posedge clk) if (rst_q && !rst) epoch <= epoch + 8'd1;

	always_comb
	begin
		m_rd = 1'b0; m_we = 1'b0; m_a = BASE; m_wd = 64'h0; m_be = 8'hff;
		case (st)
			S_SYNC: begin m_rd = 1'b1; m_a = BASE + 29'd8; end
			S_IDLE:
				if (door_dirty || head_dirty || ev_go) ;
				else if (head != tail) begin m_rd = 1'b1; m_a = BASE + 29'h200 + 29'(head[8:0]); end
				else if (tmr == '0) begin m_rd = 1'b1; m_a = BASE + 29'd8; end
			S_EV:
			begin
				m_we = 1'b1;
				m_a = BASE + 29'h100 + 29'(evn[7:0]);
				m_wd = {5'd0, ev_kind + 3'd1, evn[7:0], 16'h0, 22'h0, ev_d};
			end
			S_EVN:
			begin
				m_we = 1'b1;
				m_a = BASE + 29'd2;
				m_wd = {32'h0, epoch, 8'h0, evn};
			end
			S_WR:
			begin
				m_we = 1'b1;
				m_a = {8'h40, e_a[23:3]};
				m_wd = {e_d, e_d};          // (m_be picks the half: DDR3 writes only the enabled bytes)
				m_be = e_a[2] ? {e_be, 4'h0} : {4'h0, e_be};
			end
			S_PUT:
			begin
				m_we = 1'b1;
				m_a = put_door ? BASE : BASE + 29'd1;
				m_wd = put_door ? {waiting, 7'd0, epoch, seq, door} : {32'h4D32484C, epoch, CARD ? 8'd3 : CD ? 8'd2 : 8'd1, head};
			end
			default: ;
		endcase
	end

	always_ff @(posedge clk)
	begin
		ack <= 1'b0;
		ev_taken <= 1'b0; cd_v <= 1'b0;
		if (hold != '0) hold <= hold - 1'b1;
		pend_q <= pend;
		if (pend && !pend_q) begin seq <= seq + 16'd1; waiting <= 1'b1; door_dirty <= 1'b1; end
		if (tmr != '0) tmr <= tmr - 1'b1;   // (held at 0 until the tail's read goes)
		case (st)
			S_SYNC: if (m_taken) st <= S_SYNCW;
			S_SYNCW: if (m_ready) begin head <= m_dout[15:0]; tail <= m_dout[15:0]; head_dirty <= 1'b1; st <= S_IDLE; end
			S_IDLE:
				if (door_dirty) begin put_door <= 1'b1; door_dirty <= 1'b0; st <= S_PUT; end
				else if (head_dirty) begin put_door <= 1'b0; head_dirty <= 1'b0; st <= S_PUT; end
				else if (ev_go) st <= S_EV;
				else if (m_taken)
				begin
					st <= head != tail ? S_ENTW : S_TAILW;
					// (the next look at the tail: soon while the CD drive is in use)
					if (head == tail) begin tmr <= '1; if (CD && hold != '0) tmr <= {{(POLL_LOG2 - FAST_LOG2){1'b0}}, {FAST_LOG2{1'b1}}}; end
				end
			S_TAILW:
				if (m_ready)
				begin
					tail <= m_dout[15:0];
					if (m_dout[47:32] == 16'h4832 && m_dout[31:24] == epoch) begin disc <= m_dout[16]; card_q <= CARD && m_dout[17]; synced <= 1'b1; ev_ack <= m_dout[63:48]; end
					st <= S_IDLE;
				end
			// an event: its entry, then the count that says it is there
			S_EV: if (m_taken) begin ev_taken <= 1'b1; st <= S_EVN; evn <= evn + 16'd1; hold <= '1; end
			S_EVN: if (m_taken) st <= S_IDLE;
			// the CD port is working on an entry: the next one waits (two clocks for cd_busy to show)
			S_CD: if (!cd_v && !cd_busy) st <= S_IDLE;
			S_ENTW:
				if (m_ready)
				begin
					ent <= m_dout[61:0];
					head <= head + 16'd1;
					if (head + 16'd1 == tail) head_dirty <= 1'b1;
					if (m_dout[63:62] == 2'd1) st <= S_WR;
					else if (CD && m_dout[63:62] == 2'd3) begin cd_v <= 1'b1; st <= S_CD; end
					else
					begin
						if (m_dout[63:62] == 2'd2 && waiting) begin ack <= 1'b1; waiting <= 1'b0; door_dirty <= 1'b1; end
						st <= S_IDLE;
					end
				end
			S_WR: if (m_taken) st <= S_IDLE;
			S_PUT: if (m_taken) st <= S_IDLE;
			default: st <= S_IDLE;
		endcase
		if (rst)
		begin
			st <= S_SYNC; head <= 16'd0; tail <= 16'd0; seq <= 16'd0; waiting <= 1'b0; door_dirty <= 1'b0; head_dirty <= 1'b0;
			pend_q <= 1'b0; tmr <= '0;
			evn <= 16'd0; hold <= '0; synced <= 1'b0; ev_taken <= 1'b0; cd_v <= 1'b0; card_q <= 1'b0;
		end
	end
endmodule
`endif
