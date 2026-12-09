// (the console build's only, M2_CONSOLE: files.qip lists it for every build)
`ifdef M2_CONSOLE
// m2_lccd: the M2 console's CD drive (the "LCCD" behind the "Babette" interface), at the level the M2 OS's driver talks to
// it, as MAME's 3dom2.cpp models it (its lccd_* functions; the OS's own driver is src/devices/cdrom/m2cd.c of the M2 tree).
//
// The CPU sends command bytes (CD_CMD_WRT; bit 8 there is the "status FIFO empty" handshake instead) and reads tagged
// status packets (CD_STS_RD: 0x100 | a byte while bytes remain). The drive answers each command with a packet, and with
// reports (its state, the Q subcode, the disc switch) when they are enabled. While playing, a frame goes by every
// 1 / (75 x speed) s; with a data format and CD DMA channel 0 armed, each frame's 2,344-byte block (a header with the
// frame's MSF, 2,048 data bytes, 288 bytes of ECC as zeros, a completion word) is written to memory at CPAD.
//
// The disc is a plain ISO, one data track: its sectors come in from outside (sec_req for an LBA, then 2,048 bytes in
// order on sec_v / sec_d, as fast as sec_rdy allows). Its table of contents is made up: track 1 at 00:02:00, the
// lead-out at sectors + 150 frames. Memory writes leave as 64-bit words with byte lanes (bw_*), for the bus port the
// CPUs' caches watch.
//
// Not here, as MAME: CD audio, more than one track, seek and spin-up times, READ_FIRMWARE / GET_WDATA (an error packet).
`default_nettype none
module m2_lccd #(
	parameter int STS_DELAY = 1333,     // clocks from a packet waiting (or the FIFO emptied) to its delivery: 20 us
	parameter int FRAME_1X  = 888889    // clocks a frame at 1x (66.67 MHz / 75)
) (
	input  logic        clk,
	input  logic        rst,

	input  logic        disc,           // an image is mounted
	input  logic [23:0] nsect,          // its 2,048-byte sectors

	// the CDE's registers that are the drive's: a write's strobe in the clock of the write; a read's value in the clock
	// of its address, sts_re the clock it is taken (it moves on to the next byte)
	input  logic        cmd_we,         // CD_CMD_WRT (0x028)
	input  logic [8:0]  cmd_wd,
	input  logic        sts_re,         // CD_STS_RD (0x02C)
	output logic [31:0] sts_rd,
	input  logic        dr_we,          // the CD DMA registers 0x300-0x33C: dr_a = offset bits 5:2 (bit 5: channel 2)
	input  logic        dr_clr,         // (the +0x400 address: clear the bits given)
	input  logic [5:2]  dr_a,
	input  logic [31:0] dr_wd,
	output logic [31:0] dr_rd,
	output logic        i_cmd,          // a clock's pulse each: CD_CMD_WRT_DONE, STS_RD_DONE | STS_FL_DONE, CD_DMA1_DONE
	output logic        i_sts,
	output logic        i_dma1,

	// the disc's data
	output logic        sec_req,        // a pulse: send sector sec_lba's 2,048 bytes
	output logic [23:0] sec_lba,
	input  logic        sec_v,
	input  logic [7:0]  sec_d,
	output logic        sec_rdy,        // a byte on sec_v is taken in this clock

	// memory writes
	output logic        bw_v,
	output logic [31:3] bw_a,
	output logic [63:0] bw_d,
	output logic [7:0]  bw_be,
	input  logic        bw_taken
);
	localparam logic [7:0] T_LED = 8'h01, T_SPEED = 8'h04, T_SPIN = 8'h05, T_FORMAT = 8'h06, T_PPSO = 8'h08, T_SEEK = 8'h09,
		T_CHECKWO = 8'h0a, T_CIP = 8'h0b, T_QCODE = 8'h0c, T_SWITCH = 8'h0d, T_FIRMWARE = 8'h20, T_MECH = 8'h21,
		T_WDATA = 8'h24, T_RDERR = 8'h82, T_READID = 8'h83;
	localparam logic [7:0] S_OPEN = 8'd0, S_STOP = 8'd1, S_PAUSE = 8'd2, S_PLAY = 8'd3, S_SEEKING = 8'd13;
	localparam logic [31:0] C_RESET = 32'h200, C_CURR = 32'h80, C_NEXT = 32'h40, C_FOREVER = 32'h20;
	localparam logic [18:0] LEADIN = 19'd150;

	function automatic logic [2:0] cmd_len(input logic [7:0] t);
		case (t)
			T_CHECKWO, T_RDERR: cmd_len = 3'd1;
			T_LED, T_SPIN, T_PPSO, T_CIP, T_QCODE, T_SWITCH: cmd_len = 3'd2;
			T_SPEED, T_FORMAT: cmd_len = 3'd3;
			T_SEEK, T_FIRMWARE, T_MECH, T_WDATA: cmd_len = 3'd4;
			T_READID: cmd_len = 3'd7;
			default: cmd_len = 3'd1;
		endcase
	endfunction
	// a BCD byte + 1 (0..99)
	function automatic logic [7:0] bcd_inc(input logic [7:0] b);
		bcd_inc = b[3:0] == 4'd9 ? {b[7:4] + 4'd1, 4'd0} : {b[7:4], b[3:0] + 4'd1};
	endfunction
	// an MSF (BCD) + one frame
	function automatic logic [23:0] msf_inc(input logic [23:0] m);
		if (m[7:0] != 8'h74) msf_inc = {m[23:8], bcd_inc(m[7:0])};
		else if (m[15:8] != 8'h59) msf_inc = {m[23:16], bcd_inc(m[15:8]), 8'h00};
		else msf_inc = {bcd_inc(m[23:16]), 16'h0000};
	endfunction

	// ---- the drive's state ------------------------------------------------------------------------------------------
	logic [7:0]  st, fmt, speed, cip_r, q_r, sw_r;
	logic [18:0] frame;                 // frames from 00:00:00
	logic [23:0] msf;                   // the same, BCD MSF
	logic        leadin;
	logic [1:0]  toc;                   // the lead-in's Q report: track 1, A0, A1, A2 in turn
	logic [23:0] leadout_msf;
	wire  [18:0] leadout = 19'(nsect) + LEADIN;
	logic [31:0] cntl [0:1];
	logic [31:0] cpad [0:1], ccnt [0:1], npad [0:1], ncnt [0:1];

	// ---- the status side: a ring of waiting packets, their lengths, and the CPU's 12-byte FIFO ------------------------
	logic [7:0]  ring [0:63];
	logic [5:0]  r_w, r_r;              // byte pointers
	logic [3:0]  l_fifo [0:15];
	logic [3:0]  l_w, l_r;
	wire  [4:0]  n_pk = 5'(l_w - l_r);  // packets waiting
	logic [7:0]  fifo [0:11];
	logic [3:0]  f_n, f_p;
	logic        sts_ok;                // the CPU has said its FIFO is empty
	logic        armed;
	logic [10:0] arm_n;
	logic        d_act;                 // copying waiting packets into the FIFO, a byte a clock
	logic [3:0]  d_left;                // bytes left of the packet being copied
	logic [3:0]  d_lw;                  // the packets waiting when the copy began (the later ones wait for the next)
	assign sts_rd = f_p < f_n ? {23'h0, 1'b1, fifo[f_p]} : 32'h0;

	// the packet being built and pushed into the ring
	logic [7:0]  pk [0:11];
	logic [3:0]  pk_n, pk_i;

	// ---- command bytes: a small FIFO, then the command being assembled ------------------------------------------------
	logic [7:0]  cb [0:15];
	logic [3:0]  cb_w, cb_r;
	logic [7:0]  cmd [0:6];
	logic [2:0]  cmd_n;

	// ---- the executor -----------------------------------------------------------------------------------------------
	typedef enum logic [4:0] {
		E_IDLE, E_TAKE, E_CMD, E_PUSH, E_PUSHL, E_SEEK1, E_CONV, E_SEEK2, E_SEEK3, E_PPSO2, E_REPORT2, E_TICK, E_QREP,
		E_STEP, E_SETST
	} est_t;
	est_t        e, e_ret, s_ret, q_next;
	logic [7:0]  s_new;                 // E_SETST's state
	logic        tick_pend;             // a frame went by while the executor was busy
	// the converter: binary frames -> BCD MSF (subtraction loops)
	logic [18:0] cv_rem;
	logic [23:0] cv_msf;
	logic [1:0]  cv_ph;
	logic        cv_lo;                 // converting the lead-out (at reset / a new disc), not a seek
	logic        disc_q;
	logic [23:0] nsect_q;

	// ---- the frame clock --------------------------------------------------------------------------------------------
	logic [19:0] f_n_clk;
	logic [19:0] f_period;
	always_comb
		case (speed)
			8'd1: f_period = 20'(FRAME_1X);
			8'd2: f_period = 20'(FRAME_1X / 2);
			8'd3: f_period = 20'(FRAME_1X / 3);
			8'd4: f_period = 20'(FRAME_1X / 4);
			8'd5: f_period = 20'(FRAME_1X / 5);
			8'd6: f_period = 20'(FRAME_1X / 6);
			8'd7: f_period = 20'(FRAME_1X / 7);
			default: f_period = 20'(FRAME_1X / 8);
		endcase
	wire         playing = st == S_PLAY;

	// ---- the sector engine ------------------------------------------------------------------------------------------
	logic        x_go;                  // the executor starts a block
	logic        x_busy;
	logic [11:0] x_pos;                 // 0..2343
	logic [11:0] x_len;
	logic [31:0] x_base;
	logic [23:0] x_msf;
	logic [63:0] w_d;
	logic [7:0]  w_be;
	logic [31:3] w_a;
	logic        w_full;                // the word waits for the bus
	logic        x_flush;
	logic [23:0] x_msf_n, x_lba_n;      // the block's MSF and LBA, as the frame was when it was started
	logic [31:0] x_base_n;              // its address and length, as the channel's registers were then
	logic [11:0] x_len_n;
	localparam logic [11:0] BLK = 12'd2344;
	wire         x_data = x_pos >= 12'd4 && x_pos < 12'd2052;
	// (big-endian words: byte k of the 4 is bits 31-8k; 3 - k is ~k; the completion starts at 2,340, a multiple of 4)
	wire  [7:0]  x_byte = x_pos < 12'd4 ? 8'({x_msf, 8'h01} >> {~x_pos[1:0], 3'b000}) :
	                      x_data ? sec_d :
	                      x_pos >= 12'd2340 ? 8'({x_msf, 8'h00} >> {~x_pos[1:0], 3'b000}) : 8'h00;
	wire  [31:0] x_addr = x_base + 32'(x_pos);
	wire         x_write = x_pos < x_len;
	// a byte can go this clock: the data (if it's a data byte) is there, and a full word isn't in the way
	wire         x_can = x_busy && !x_flush && (!x_data || sec_v) && !(w_full || (x_write && w_be != 8'h0 && x_addr[31:3] != w_a));
	assign sec_rdy = x_can && x_data;
	assign bw_v = w_full;
	assign bw_a = w_a;
	assign bw_d = w_d;
	assign bw_be = w_be;

	always_comb
		case (dr_a[4:2])
			3'd0: dr_rd = cntl[dr_a[5]];
			3'd2: dr_rd = cpad[dr_a[5]];
			3'd3: dr_rd = ccnt[dr_a[5]];
			default: dr_rd = 32'h0;
		endcase

	always_ff @(posedge clk)
	begin
		i_cmd <= 1'b0; i_sts <= 1'b0; i_dma1 <= 1'b0;
		sec_req <= 1'b0;
		x_go <= 1'b0;
		if (rst)
		begin
			st <= S_OPEN; fmt <= 8'h70; speed <= 8'd2; cip_r <= 8'd0; q_r <= 8'd0; sw_r <= 8'd0;
			frame <= LEADIN; msf <= 24'h000200; leadin <= 1'b0; toc <= 2'd0;
			r_w <= 6'd0; r_r <= 6'd0; l_w <= 4'd0; l_r <= 4'd0; f_n <= 4'd0; f_p <= 4'd0; sts_ok <= 1'b1; armed <= 1'b0; d_act <= 1'b0;
			x_busy <= 1'b0;
			cb_w <= 4'd0; cb_r <= 4'd0; cmd_n <= 3'd0;
			e <= E_IDLE; tick_pend <= 1'b0; disc_q <= 1'b0; nsect_q <= 24'd0; leadout_msf <= 24'h000200;
			for (int i = 0; i < 2; i++) begin cntl[i] <= 32'h0; cpad[i] <= 32'h0; ccnt[i] <= 32'h0; npad[i] <= 32'h0; ncnt[i] <= 32'h0; end
			f_n_clk <= 20'd0;
		end
		else
		begin
			// ---- the CPU's accesses --------------------------------------------------------------------------------
			if (cmd_we)
			begin
				i_cmd <= 1'b1;
				if (cmd_wd[8])
				begin
					// the status FIFO is empty: the next packet may come, 20 us on
					sts_ok <= 1'b1; f_n <= 4'd0; f_p <= 4'd0; armed <= 1'b1; arm_n <= 11'(STS_DELAY);
				end
				else if (4'(cb_w + 4'd1) != cb_r)
				begin
					cb[cb_w] <= cmd_wd[7:0]; cb_w <= cb_w + 4'd1;
				end
			end
			if (sts_re && f_p < f_n) f_p <= f_p + 4'd1;
			if (dr_we)
				case (dr_a[4:2])
					3'd0:
					begin
						logic [31:0] nc;
						nc = dr_clr ? cntl[dr_a[5]] & ~dr_wd : cntl[dr_a[5]] | dr_wd;
						if ((nc & C_RESET) != 32'h0) begin cntl[dr_a[5]] <= 32'h0; cpad[dr_a[5]] <= 32'h0; ccnt[dr_a[5]] <= 32'h0; npad[dr_a[5]] <= 32'h0; ncnt[dr_a[5]] <= 32'h0; end
						else cntl[dr_a[5]] <= nc;
					end
					3'd2: cpad[dr_a[5]] <= dr_clr ? cpad[dr_a[5]] & ~dr_wd : dr_wd;
					3'd3: ccnt[dr_a[5]] <= dr_clr ? ccnt[dr_a[5]] & ~dr_wd : dr_wd;
					3'd6: npad[dr_a[5]] <= dr_clr ? npad[dr_a[5]] & ~dr_wd : dr_wd;
					3'd7: ncnt[dr_a[5]] <= dr_clr ? ncnt[dr_a[5]] & ~dr_wd : dr_wd;
					default: ;
				endcase

			// ---- delivery: 20 us after arming, the packets then waiting that fit in 12 bytes go to the FIFO together -------
			if (armed && !d_act)
			begin
				if (arm_n != 11'd0) arm_n <= arm_n - 11'd1;
				// (not in the middle of a command: MAME's drive does a command at once, all its packets waiting together; and no
				// block on its way to memory: MAME moves a block at once, so its DMA1_DONE always comes before a packet queued
				// in the same frame, e.g. the PAUSE at the lead-out after the last sector, and the OS's CD driver counts on that)
				else if (e == E_IDLE && !x_busy && !x_go)
				begin
					armed <= 1'b0;
					if (sts_ok && n_pk != 5'd0)
					begin
						d_act <= 1'b1; d_left <= l_fifo[l_r]; d_lw <= l_w; f_n <= 4'd0; f_p <= 4'd0;
					end
				end
			end
			else if (d_act)
			begin
				if (d_left != 4'd0)
				begin
					fifo[f_n] <= ring[r_r]; f_n <= f_n + 4'd1; r_r <= r_r + 6'd1; d_left <= d_left - 4'd1;
				end
				else if (4'(l_r + 4'd1) != d_lw && 5'(f_n) + 5'(l_fifo[4'(l_r + 4'd1)]) <= 5'd12)
				begin
					l_r <= l_r + 4'd1; d_left <= l_fifo[4'(l_r + 4'd1)];
				end
				else
				begin
					l_r <= l_r + 4'd1; d_act <= 1'b0; sts_ok <= 1'b0; i_sts <= 1'b1;
				end
			end

			// ---- the frame clock -----------------------------------------------------------------------------------
			if (playing)
			begin
				if (f_n_clk + 20'd1 >= f_period) begin f_n_clk <= 20'd0; tick_pend <= 1'b1; end
				else f_n_clk <= f_n_clk + 20'd1;
			end
			else f_n_clk <= 20'd0;

			// ---- the executor --------------------------------------------------------------------------------------
			case (e)
				E_IDLE:
					if (disc != disc_q || nsect != nsect_q)
					begin
						// a disc in or out: the lead-out's MSF, and the state (MAME's reset: PAUSE with a disc, OPEN without)
						disc_q <= disc; nsect_q <= nsect;
						st <= disc ? S_PAUSE : S_OPEN;
						cv_rem <= leadout; cv_msf <= 24'h0; cv_ph <= 2'd0; cv_lo <= 1'b1; e <= E_CONV;
					end
					else if (tick_pend) begin tick_pend <= 1'b0; e <= E_TICK; end
					else if (cb_r != cb_w)
					begin
						cmd[cmd_n] <= cb[cb_r]; cb_r <= cb_r + 4'd1;
						e <= E_TAKE;
					end
				E_TAKE:
					// the command whole?
					if (cmd_n + 3'd1 >= cmd_len(cmd[0])) begin cmd_n <= 3'd0; e <= E_CMD; end
					else begin cmd_n <= cmd_n + 3'd1; e <= E_IDLE; end
				E_CMD:
				begin
					// the command's own packet (its tag, and for some more bytes); then what it does
					for (int i = 0; i < 12; i++) pk[i] <= 8'h00;
					pk[0] <= cmd[0]; pk_n <= 4'd1; pk_i <= 4'd0; e_ret <= E_IDLE;
					case (cmd[0])
						T_READID: begin pk[5] <= 8'h30; pk[6] <= 8'h01; pk_n <= 4'd12; end
						T_MECH: begin pk[2] <= 8'h02; pk_n <= 4'd8; end
						T_SPEED: begin speed <= cmd[1] == 8'd0 ? 8'd1 : cmd[1] > 8'd8 ? 8'd8 : cmd[1]; f_n_clk <= 20'd0; end
						T_FORMAT: fmt <= cmd[1];
						T_CHECKWO: pk_n <= 4'd9;
						T_FIRMWARE, T_WDATA: begin pk[0] <= cmd[0] | 8'h80; pk_n <= 4'd8; end
						T_PPSO: e_ret <= E_PPSO2;
						T_SEEK: e_ret <= disc ? E_SEEK1 : E_IDLE;
						T_CIP: begin if (cmd[1] != 8'd1) cip_r <= cmd[1]; if (cmd[1] != 8'd0) e_ret <= E_REPORT2; end
						T_QCODE: begin if (cmd[1] != 8'd1) q_r <= cmd[1]; if (cmd[1] == 8'd1) e_ret <= E_REPORT2; end
						T_SWITCH: begin if (cmd[1] != 8'd1) sw_r <= cmd[1]; if (cmd[1] != 8'd0) e_ret <= E_REPORT2; end
						default: ;
					endcase
					e <= E_PUSH;
				end
				E_PUSH:
					// the packet's bytes into the ring, one a clock (dropped if the ring is full: it isn't, in use)
					if (pk_i == pk_n) e <= E_PUSHL;
					else
					begin
						ring[r_w] <= pk[pk_i]; r_w <= r_w + 6'd1; pk_i <= pk_i + 4'd1;
					end
				E_PUSHL:
				begin
					l_fifo[l_w] <= pk_n; l_w <= l_w + 4'd1;
					if (sts_ok && !armed) begin armed <= 1'b1; arm_n <= 11'(STS_DELAY); end
					e <= e_ret;
				end
				E_REPORT2:
				begin
					// a report after the command's own packet: CIP (the state), Q subcode, or the switch
					for (int i = 0; i < 12; i++) pk[i] <= 8'h00;
					pk_i <= 4'd0; e_ret <= E_IDLE;
					case (cmd[0])
						T_CIP: begin pk[0] <= 8'h1b; pk[1] <= st; pk_n <= 4'd2; e <= E_PUSH; end
						T_SWITCH: begin pk[0] <= 8'h1d; pk[1] <= disc ? 8'h02 : 8'h01; pk_n <= 4'd3; e <= E_PUSH; end
						default: begin q_next <= E_IDLE; e <= E_QREP; end   // T_QCODE: the Q report, now
					endcase
				end
				E_PPSO2:
				begin
					s_new <= !disc ? S_OPEN : cmd[1] == 8'd0 ? S_OPEN : cmd[1] == 8'd1 ? S_STOP : cmd[1] == 8'd2 ? S_PAUSE :
					         cmd[1] == 8'd3 ? S_PLAY : st;
					s_ret <= E_IDLE; e <= E_SETST;
				end
				E_SEEK1:
				begin
					frame <= {cmd[1][2:0], cmd[2], cmd[3]};
					leadin <= {cmd[1][2:0], cmd[2], cmd[3]} < LEADIN;
					toc <= 2'd0;
					cv_rem <= {cmd[1][2:0], cmd[2], cmd[3]}; cv_msf <= 24'h0; cv_ph <= 2'd0; cv_lo <= 1'b0;
					e <= E_CONV;
				end
				E_CONV:
					// minutes (4,500 frames), seconds (75), frames, each by subtraction
					case (cv_ph)
						2'd0: if (cv_rem >= 19'd4500) begin cv_rem <= cv_rem - 19'd4500; cv_msf[23:16] <= bcd_inc(cv_msf[23:16]); end else cv_ph <= 2'd1;
						2'd1: if (cv_rem >= 19'd75) begin cv_rem <= cv_rem - 19'd75; cv_msf[15:8] <= bcd_inc(cv_msf[15:8]); end else cv_ph <= 2'd2;
						2'd2: if (cv_rem != 19'd0) begin cv_rem <= cv_rem - 19'd1; cv_msf[7:0] <= bcd_inc(cv_msf[7:0]); end else cv_ph <= 2'd3;
						default:
							if (cv_lo) begin leadout_msf <= cv_msf; e <= E_IDLE; end
							else begin msf <= cv_msf; e <= E_SEEK2; end
					endcase
				E_SEEK2: begin s_new <= S_SEEKING; s_ret <= E_SEEK3; e <= E_SETST; end
				E_SEEK3: begin s_new <= S_PAUSE; s_ret <= E_IDLE; e <= E_SETST; end
				E_SETST:
					// a new state, and its report when reports ask for it (MAME's lccd_set_state)
					if (s_new == st) e <= s_ret;
					else
					begin
						st <= s_new; f_n_clk <= 20'd0;
						if (cip_r == 8'd3 || (cip_r == 8'd2 && s_new != S_SEEKING))
						begin
							for (int i = 0; i < 12; i++) pk[i] <= 8'h00;
							pk[0] <= 8'h1b; pk[1] <= s_new; pk_n <= 4'd2; pk_i <= 4'd0; e_ret <= s_ret; e <= E_PUSH;
						end
						else e <= s_ret;
					end
				E_TICK:
					// a frame of play (MAME's lccd_sector_tick): a Q report if they're on and fewer than 2 packets wait, then
					// the frame's step
					if (!playing) e <= E_IDLE;
					else if (q_r >= 8'd2 && n_pk < 5'd2) begin q_next <= E_STEP; e <= E_QREP; end
					else e <= E_STEP;
				E_QREP:
					// the Q subcode report (MAME's lccd_queue_qcode_report): in the lead-in the table of contents in turn
					if (!disc) e <= q_next;
					else
					begin
						logic [7:0] tno, pt;
						logic [23:0] pm;
						if (leadin)
						begin
							tno = 8'h00;
							case (toc)
								2'd0: begin pt = 8'h01; pm = 24'h000200; end
								2'd1: begin pt = 8'ha0; pm = 24'h010000; end
								2'd2: begin pt = 8'ha1; pm = 24'h010000; end
								default: begin pt = 8'ha2; pm = leadout_msf; end
							endcase
							toc <= toc + 2'd1;
						end
						else begin tno = 8'h01; pt = 8'h01; pm = msf; end
						pk[0] <= 8'h1c; pk[1] <= 8'h41; pk[2] <= tno; pk[3] <= pt;
						pk[4] <= msf[23:16]; pk[5] <= msf[15:8]; pk[6] <= msf[7:0]; pk[7] <= 8'h00;
						pk[8] <= pm[23:16]; pk[9] <= pm[15:8]; pk[10] <= pm[7:0]; pk[11] <= 8'h00;
						pk_n <= 4'd11; pk_i <= 4'd0; e_ret <= q_next; e <= E_PUSH;
					end
				E_STEP:
					// the frame's step (none in the lead-in): its block if DMA is armed, the next frame, the lead-out's PAUSE
					// The channel's registers move on here, when the block is taken, as MAME's lccd_transfer_sector does all at
					// once (the CPU's writes from now on are for the next block); the block's bytes follow, then DMA1_DONE.
					// (a CPU write to them this clock: the step waits a clock, so the write isn't lost)
					if (!playing || leadin) e <= E_IDLE;
					else if (dr_we) e <= E_STEP;
					else
					begin
						if ((fmt[7:5] == 3'b010 || fmt[7:5] == 3'b011) && (cntl[0] & C_CURR) != 32'h0 && !x_busy)
						begin
							x_go <= 1'b1; x_msf_n <= msf; x_lba_n <= 24'(frame - LEADIN);
							x_base_n <= cpad[0]; x_len_n <= ccnt[0] < 32'(BLK) ? 12'(ccnt[0]) : BLK;
							if ((cntl[0] & C_NEXT) != 32'h0)
							begin
								cpad[0] <= npad[0]; ccnt[0] <= ncnt[0];
								if ((cntl[0] & C_FOREVER) == 32'h0) cntl[0] <= cntl[0] & ~C_NEXT;
							end
							else cntl[0] <= cntl[0] & ~C_CURR;
						end
						frame <= frame + 19'd1; msf <= msf_inc(msf);
						if (frame + 19'd1 >= leadout) begin s_new <= S_PAUSE; s_ret <= E_IDLE; e <= E_SETST; end
						else e <= E_IDLE;
					end
				default: e <= E_IDLE;
			endcase

			// ---- the sector engine ---------------------------------------------------------------------------------
			if (x_go)
			begin
				x_busy <= 1'b1; x_pos <= 12'd0; x_base <= x_base_n; x_msf <= x_msf_n; x_len <= x_len_n;
				sec_req <= 1'b1; sec_lba <= x_lba_n;
				w_be <= 8'h0; w_full <= 1'b0; x_flush <= 1'b0;
			end
			else if (x_busy)
			begin
				if (w_full)
				begin
					if (bw_taken) begin w_full <= 1'b0; w_be <= 8'h0; end
				end
				else if (x_flush)
				begin
					// the block is in memory: DMA1_DONE (the channel moved on when it was taken: E_STEP)
					x_busy <= 1'b0; x_flush <= 1'b0; i_dma1 <= 1'b1;
				end
				else if (x_write && w_be != 8'h0 && x_addr[31:3] != w_a) w_full <= 1'b1;   // the word before goes first
				else if (x_can)
				begin
					if (x_write)
					begin
						w_d[8 * x_addr[2:0] +: 8] <= x_byte; w_be[x_addr[2:0]] <= 1'b1; w_a <= x_addr[31:3];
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
