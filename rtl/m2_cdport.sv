// (the console build's only, M2_CONSOLE: files.qip lists it for every build)
`ifdef M2_CONSOLE
// m2_cdport: the console's CD drive as the CPU sees it, with the drive's logic on the MiSTer's ARM (the modified Main runs
// the host of hps/m2hostd/src; the drive itself is hps/m2hostd/src/m2lccd.h, MAME's file; the protocol:
// hps/m2hostd/PROTOCOL.md "Version 2"). In place of
// rtl/m2_lccd.sv (the whole drive in the core) in a build with M2_CDPORT. Here is what must answer in the same clock, or by
// the CPU's latest write:
//  - CD_CMD_WRT: CD_CMD_WRT_DONE at once (the OS's driver spins on it); its 9 bits go to the host as an event; bit 8 ("the
//    status FIFO is empty") empties the FIFO here.
//  - CD_STS_RD: the 12-byte status FIFO, filled by the host, a whole fill at a time, with its interrupt at the end.
//  - CD DMA channel 0's registers, and the landing of a frame's block (MAME's m2lccd::drive::land): when the host's block
//    arrives and CURR_VALID is set, min(CCNT, 2344) bytes go to CPAD through the bus port the CPUs' caches watch, then
//    CD_DMA1_DONE; NEXT moves to CURRENT when the block is taken (or CURR_VALID clears), so the CPU's writes from then on are
//    for the next block. (The OS's sector interrupt writes the next buffer's address: it has to be here before the next
//    frame, which it wouldn't be by way of the ARM. Channel 1, subcode, takes writes and does nothing.)
//  - The frame clock: a counter with the period the host sets; each period a tick goes to the host as an event.
//  - The drive-state query (the command 0B 01, "report the state now": the boot ROM sends one before each look for a
//    block, and starts its read again when the answer takes longer than a sector): answered here, with the state the host
//    gave with its last timer setting, when nothing is outstanding with the host (no event it hasn't answered, none on
//    its way, no entry being worked on) and the CPU has said the status FIFO is empty. Then the answer is the one the
//    host would give. Otherwise the query goes to the host like any command, in order. The host is told of each answer
//    given here (an event with the state: for its log, and it checks the state against the drive's).
//  - Two blocks are never closer than three quarters of a frame: after a stall of the host its frames come in a burst,
//    and the OS's sector interrupt must have written the next buffer's address before the next block is taken.
// Order: the host link gives this module one ring entry at a time and waits for cd_busy to fall, so a frame's block, its
// CD_DMA1_DONE and the status fills after it reach the CPU in the order the drive made them.
`default_nettype none
module m2_cdport #(
	parameter logic [31:3] SLOT_BASE = 29'h0B00C400     // the block slots on the bus (0x58062000 >> 3; 4 KB = 0x200 words each)
) (
	input  logic        clk,
	input  logic        rst,

	// the CDE's registers that are the drive's (as rtl/m2_lccd.sv's)
	input  logic        cmd_we,         // CD_CMD_WRT (0x028)
	input  logic [8:0]  cmd_wd,
	input  logic        sts_re,         // CD_STS_RD (0x02C)
	output logic [31:0] sts_rd,
	input  logic        dr_we,          // the CD DMA registers 0x300-0x33C: dr_a = offset bits 5:2 (bit 5: channel 2)
	input  logic        dr_clr,
	input  logic [5:2]  dr_a,
	input  logic [31:0] dr_wd,
	output logic [31:0] dr_rd,
	output logic        i_cmd,          // a clock's pulse each: CD_CMD_WRT_DONE, STS_RD_DONE | STS_FL_DONE, CD_DMA1_DONE
	output logic        i_sts,
	output logic        i_dma1,

	// to the host link: events (the oldest waits on ev_*, taken in the clock of ev_taken)
	output logic        ev_v,
	output logic [1:0]  ev_kind,        // 0: a write to CD_CMD_WRT (ev_d its 9 bits); 1: a frame's tick (ev_d[7:0] the timer's
	output logic [8:0]  ev_d,           // number); 2: a state query answered here (ev_d[7:0] the state given)
	input  logic        ev_taken,
	input  logic        hl_idle,        // the host link: the host has answered every event, and its answers are all taken
	// from the host link: a ring entry of kind 3 (cd_w its bits 61:0), a clock's pulse; no other while cd_busy
	input  logic        cd_v,
	input  logic [61:0] cd_w,
	output logic        cd_busy,

	// the block slots in DDR3: the ATAPI drive's port on the bus (4 words a read)
	output logic        m_rd,
	output logic [31:3] m_a,
	input  logic        m_busy,
	input  logic        m_ready,
	input  logic [63:0] m_dout,

	// memory writes (the CDE's DMA port)
	output logic        bw_v,
	output logic [31:3] bw_a,
	output logic [63:0] bw_d,
	output logic [7:0]  bw_be,
	input  logic        bw_taken
);
	localparam logic [31:0] C_RESET = 32'h200, C_CURR = 32'h80, C_NEXT = 32'h40, C_FOREVER = 32'h20;
	localparam logic [11:0] BLK = 12'd2344;
	// a command's bytes after its first (as m2lccd.h's cmd_length)
	function automatic logic [2:0] cmd_more(input logic [7:0] t);
		case (t)
			8'h01, 8'h05, 8'h08, 8'h0b, 8'h0c, 8'h0d: cmd_more = 3'd1;
			8'h04, 8'h06: cmd_more = 3'd2;
			8'h09, 8'h20, 8'h21, 8'h24: cmd_more = 3'd3;
			8'h83: cmd_more = 3'd6;
			default: cmd_more = 3'd0;
		endcase
	endfunction

	// ---- CD DMA channel 0 ---------------------------------------------------------------------------------------------
	logic [31:0] cntl, cpad, ccnt, npad, ncnt;
	always_comb
		case ({dr_a[5], dr_a[4:2]})
			4'd0: dr_rd = cntl;
			4'd2: dr_rd = cpad;
			4'd3: dr_rd = ccnt;
			default: dr_rd = 32'h0;
		endcase

	// ---- the status FIFO ----------------------------------------------------------------------------------------------
	logic [7:0]  fifo [0:11];
	logic [3:0]  f_n, f_p;
	assign sts_rd = f_p < f_n ? {23'h0, 1'b1, fifo[f_p]} : 32'h0;
	// a fill's entry being put in, a byte a clock
	logic        s_act, s_last, s_first;
	logic [2:0]  s_left;
	logic [2:0]  s_i;                   // the next status byte's place in cd_w[47:0] (the host link holds it: cd_busy)
	wire  [7:0]  s_byte = 8'({16'h0, cd_w[47:0]} >> {s_i, 3'b000});
	// the state query answered here
	logic [7:0]  d_state;               // the drive's state, from the host's last timer setting
	logic        sts_ok;                // the CPU has said the status FIFO is empty since the last fill
	logic        l_fill;                // the fill in the FIFO was made here: its "FIFO empty" isn't the host's business
	logic        hold_v;                // a command's first byte 0B is kept back: the query may be answered here
	logic [2:0]  c_left;                // bytes still to come of the command being passed on
	logic        p2_v;                  // (a second event to push: the byte after a kept-back 0B that goes to the host after all)
	logic [7:0]  p2_b;

	// ---- events for the host: a small FIFO ----------------------------------------------------------------------------
	(* ramstyle = "MLAB, no_rw_check" *) logic [10:0] evq [0:15];
	logic [3:0]  e_w, e_r;
	assign ev_v = e_w != e_r;
	assign {ev_kind, ev_d} = evq[e_r];
	logic        tick_pend;             // a frame went by in the clock of a command word: its event goes next

	// ---- the frame clock ----------------------------------------------------------------------------------------------
	logic [19:0] period, f_cnt;
	logic [7:0]  tid;
	// (f_cnt < period always: it starts again at 0 with each new period and with each tick, so >= is ==)
	wire         tick = period != 20'd0 && f_cnt + 20'd1 == period;

	// ---- a block's landing: the slot's bytes in order (the reader), into memory words (the mover) ------------------------
	typedef enum logic [1:0] { R_IDLE, R_REQ, R_WAIT, R_OUT } rst_t;
	rst_t        r_st;
	logic [31:3] r_a;
	logic [6:0]  r_left;                // 32-byte reads left
	// a read's four words: in block RAM as they come; the one whose bytes go out is the RAM's output, r_q: word 0 while the
	// words come in (it is written three clocks or more before the bytes start), then the word r_b is in, the next one
	// asked in the clock its last byte is taken (a word's eight bytes take eight clocks at least)
	(* ramstyle = "M10K, no_rw_check" *) logic [63:0] r_mem [0:3];
	logic [63:0] r_q;
	logic [1:0]  r_w;
	logic [4:0]  r_b;
	logic        b_wait;                // the block's entry is here; it is taken in a clock without a CPU write to the registers
	logic [2:0]  b_slot;
	logic [19:0] b_gap;                 // clocks until the next block may be taken
	logic        x_busy;
	logic [11:0] x_pos, x_len;
	logic [31:0] x_base;
	logic [63:0] w_d;
	logic [7:0]  w_be;
	logic [31:3] w_a;
	logic        w_full, x_flush;
	wire         r_v = r_st == R_OUT;
	wire  [7:0]  r_d = r_q[8 * r_b[2:0] +: 8];
	wire  [31:0] x_addr = x_base + 32'(x_pos);
	wire         x_write = x_pos < x_len;
	// (while x_write and w_be != 0 the byte before was written into w_a's word, so x_addr is in another word exactly when
	// it starts one: x_addr[2:0] == 0)
	// a byte can go this clock: it is there, and a full word isn't in the way
	wire         x_can = x_busy && !x_flush && r_v && !(w_full || (x_write && w_be != 8'h0 && x_addr[2:0] == 3'd0));
	// (the reader's bytes after the block's last: let go)
	wire         r_take = x_can || (r_v && (!x_busy || x_flush));
	assign m_rd = r_st == R_REQ;
	assign m_a = r_a;
	assign bw_v = w_full;
	assign bw_a = w_a;
	assign bw_d = w_d;
	assign bw_be = w_be;
	assign cd_busy = s_act || b_wait || x_busy || r_st != R_IDLE;
	// nothing is outstanding with the host: what it would answer a state query with is d_state
	wire         idle = hl_idle && !ev_v && !cd_busy && !cd_v && !tick_pend && !p2_v;

	always_ff @(posedge clk) r_q <= r_mem[r_st == R_WAIT ? 2'd0 : r_take && r_b[2:0] == 3'd7 ? r_b[4:3] + 2'd1 : r_b[4:3]];

	always_ff @(posedge clk)
	begin
		i_cmd <= 1'b0; i_sts <= 1'b0; i_dma1 <= 1'b0;
		if (rst)
		begin
			cntl <= 32'h0; cpad <= 32'h0; ccnt <= 32'h0; npad <= 32'h0; ncnt <= 32'h0;
			f_n <= 4'd0; f_p <= 4'd0; s_act <= 1'b0;
			d_state <= 8'd0; sts_ok <= 1'b1; l_fill <= 1'b0; hold_v <= 1'b0; c_left <= 3'd0; p2_v <= 1'b0; b_gap <= 20'd0;
			e_w <= 4'd0; e_r <= 4'd0; tick_pend <= 1'b0;
			period <= 20'd0; f_cnt <= 20'd0; tid <= 8'd0;
			r_st <= R_IDLE; b_wait <= 1'b0; x_busy <= 1'b0; w_full <= 1'b0; x_flush <= 1'b0; w_be <= 8'h0;
		end
		else
		begin
			// ---- the frame clock ------------------------------------------------------------------------------------
			if (period != 20'd0) f_cnt <= tick ? 20'd0 : f_cnt + 20'd1;

			// ---- the CPU's accesses ---------------------------------------------------------------------------------
			if (ev_taken && ev_v) e_r <= e_r + 4'd1;
			begin
				logic        push;
				logic [10:0] pd;
				push = 1'b0; pd = 11'd0;
				if (cmd_we)
				begin
					i_cmd <= 1'b1;
					if (cmd_wd[8])
					begin
						// "the status FIFO is empty": the host's to know, unless the fill was made here
						f_n <= 4'd0; f_p <= 4'd0; sts_ok <= 1'b1;
						if (l_fill) l_fill <= 1'b0;
						else begin push = 1'b1; pd = {2'd0, cmd_wd}; end
					end
					else if (hold_v)
					begin
						hold_v <= 1'b0;
						if (cmd_wd[7:0] == 8'h01 && idle && sts_ok)
						begin
							// the state query, answered here: its tag and the state report in one fill, as the host makes it
							fifo[0] <= 8'h0b; fifo[1] <= 8'h1b; fifo[2] <= d_state; f_n <= 4'd3; f_p <= 4'd0;
							i_sts <= 1'b1; sts_ok <= 1'b0; l_fill <= 1'b1;
							push = 1'b1; pd = {2'd2, 1'b0, d_state};
						end
						else
						begin
							// to the host after all: the byte kept back, then this one
							push = 1'b1; pd = {2'd0, 9'h00b};
							p2_v <= 1'b1; p2_b <= cmd_wd[7:0];
						end
					end
					else if (c_left == 3'd0)
					begin
						if (cmd_wd[7:0] == 8'h0b && idle && sts_ok) hold_v <= 1'b1;
						else begin push = 1'b1; pd = {2'd0, cmd_wd}; c_left <= cmd_more(cmd_wd[7:0]); end
					end
					else begin push = 1'b1; pd = {2'd0, cmd_wd}; c_left <= c_left - 3'd1; end
					if (tick) tick_pend <= 1'b1;
				end
				else if (p2_v)
				begin
					push = 1'b1; pd = {2'd0, 1'b0, p2_b}; p2_v <= 1'b0;
					if (tick) tick_pend <= 1'b1;
				end
				else if (tick || tick_pend)
				begin
					push = 1'b1; pd = {2'd1, 1'b0, tid};
					tick_pend <= 1'b0;
				end
				if (push) begin evq[e_w] <= pd; e_w <= e_w + 4'd1; end
			end
			if (sts_re && f_p < f_n) f_p <= f_p + 4'd1;
			if (dr_we && !dr_a[5])
				case (dr_a[4:2])
					3'd0:
					begin
						logic [31:0] nc;
						nc = dr_clr ? cntl & ~dr_wd : cntl | dr_wd;
						if ((nc & C_RESET) != 32'h0) begin cntl <= 32'h0; cpad <= 32'h0; ccnt <= 32'h0; npad <= 32'h0; ncnt <= 32'h0; end
						else cntl <= nc;
					end
					3'd2: cpad <= dr_clr ? cpad & ~dr_wd : dr_wd;
					3'd3: ccnt <= dr_clr ? ccnt & ~dr_wd : dr_wd;
					3'd6: npad <= dr_clr ? npad & ~dr_wd : dr_wd;
					3'd7: ncnt <= dr_clr ? ncnt & ~dr_wd : dr_wd;
					default: ;
				endcase

			// ---- the host's entries ---------------------------------------------------------------------------------
			if (cd_v)
				case (cd_w[61:58])
					4'd1:
					begin
						// status bytes: [55] the fill's first (the FIFO emptied), [54] its last, [50:48] how many, [47:0] the bytes
						s_act <= 1'b1; s_first <= cd_w[55]; s_last <= cd_w[54]; s_left <= cd_w[50:48]; s_i <= 3'd0;
					end
					4'd2:
					begin
						// the frame timer: [39:32] its number, [19:0] the period (0: off); the count starts again
						// ([47:40]: the drive's state, for the state query answered here)
						period <= cd_w[19:0]; tid <= cd_w[39:32]; f_cnt <= 20'd0; d_state <= cd_w[47:40];
					end
					4'd3: begin b_wait <= 1'b1; b_slot <= cd_w[2:0]; end
					default: ;
				endcase
			// (a fill of the host's waits while one made here is still the CPU's to read: until its "FIFO empty")
			if (s_act && !l_fill)
			begin
				if (s_first) begin f_n <= 4'd0; f_p <= 4'd0; s_first <= 1'b0; end
				else if (s_left != 3'd0 && f_n < 4'd12)
				begin
					fifo[f_n] <= s_byte; f_n <= f_n + 4'd1; s_i <= s_i + 3'd1; s_left <= s_left - 3'd1;
				end
				else
				begin
					s_act <= 1'b0;
					if (s_last) begin i_sts <= 1'b1; sts_ok <= 1'b0; end
				end
			end

			// ---- a block's landing ------------------------------------------------------------------------------------
			// The channel's registers move on when the block is taken (the CPU's writes from now on are for the next one);
			// the bytes follow, then CD_DMA1_DONE. A block for a channel that isn't armed is dropped.
			if (b_gap != 20'd0) b_gap <= b_gap - 20'd1;
			if (b_wait && !dr_we && b_gap == 20'd0)
			begin
				b_wait <= 1'b0;
				if ((cntl & C_CURR) != 32'h0)
				begin
					b_gap <= period - {2'b00, period[19:2]};
					x_busy <= 1'b1; x_pos <= 12'd0; x_base <= cpad; x_len <= ccnt < 32'(BLK) ? 12'(ccnt) : BLK;
					w_be <= 8'h0; w_full <= 1'b0; x_flush <= 1'b0;
					r_a <= SLOT_BASE + 29'({b_slot, 9'h000}); r_left <= 7'd74; r_st <= R_REQ;
					if ((cntl & C_NEXT) != 32'h0)
					begin
						cpad <= npad; ccnt <= ncnt;
						if ((cntl & C_FOREVER) == 32'h0) cntl <= cntl & ~C_NEXT;
					end
					else cntl <= cntl & ~C_CURR;
				end
			end
			// the reader: 74 reads of 32 bytes (2,368: the block's 2,344 and 24 let go)
			case (r_st)
				R_REQ: if (!m_busy) begin r_w <= 2'd0; r_st <= R_WAIT; end
				R_WAIT:
					if (m_ready)
					begin
						r_mem[r_w] <= m_dout; r_w <= r_w + 2'd1;
						if (r_w == 2'd3) begin r_b <= 5'd0; r_st <= R_OUT; end
					end
				R_OUT:
					if (r_take)
					begin
						r_b <= r_b + 5'd1;
						if (r_b == 5'd31)
						begin
							r_a <= r_a + 29'd4; r_left <= r_left - 7'd1;
							r_st <= r_left == 7'd1 ? R_IDLE : R_REQ;
						end
					end
				default: ;
			endcase
			// the mover (as rtl/m2_lccd.sv's sector engine: 64-bit words with byte lanes, CPAD's alignment as it comes)
			if (x_busy)
			begin
				if (w_full)
				begin
					if (bw_taken) begin w_full <= 1'b0; w_be <= 8'h0; end
				end
				else if (x_flush)
				begin
					x_busy <= 1'b0; x_flush <= 1'b0; i_dma1 <= 1'b1;
				end
				else if (x_write && w_be != 8'h0 && x_addr[2:0] == 3'd0) w_full <= 1'b1;   // the word before goes first
				else if (x_can)
				begin
					if (x_write)
					begin
						w_d[8 * x_addr[2:0] +: 8] <= r_d; w_be[x_addr[2:0]] <= 1'b1; w_a <= x_addr[31:3];
					end
					if (x_pos == BLK - 12'd1)
					begin
						if (x_write || w_be != 8'h0) w_full <= 1'b1;
						x_flush <= 1'b1;
					end
					else x_pos <= x_pos + 12'd1;
				end
			end
		end
	end
endmodule
`endif
