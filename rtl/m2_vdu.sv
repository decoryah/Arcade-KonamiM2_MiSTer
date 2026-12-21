// m2_vdu: the VDU, what MAME 0.289 makes of it (3dom2.cpp, screen_update), a line at a time: it follows the display list (VDL) from
// FV0A, a block of lines at a time, each block a header (DMA control, the frame buffer's address, the next block), control words and
// lines of the buffer. Each line is read into a line buffer while the line before it is shown.
//
// Places are MAME's: a line's x from 0 at the start of a 768 pixel line, shown from 126 (the console: from 112, HSTART, as the FZ-35S);
// lines from 0, shown from 20 (the console: 15), to 259. With arc
// (the arcade monitor's raster, set_arcres(): rtl/m2_vtiming.sv), x shown from 104 and lines from 26 to 409, as MAME's visible area.
// The VDU's other features (interpolation, dither, the second field) MAME doesn't draw, and nor does this (the console build: the
// second field, below).
//
// A block marked VDOUBLE (vertical interpolation: the AV word's bit 3, with LDUPPER and VINT): the arcade builds show each of its
// lines twice. The console build (M2_CONSOLE) shows it as any other block, each of its lines once: the chip interpolates between a
// line and the next, it does not repeat lines. A Panasonic FZ-35S shows a 320 x 240 view whose lists ask for it at its normal
// 240-row height, and the M2 OS gives such a block the field's display line count (devices/bdavideo/bdavdl.c), one source line a
// display line. The interpolation itself isn't drawn.
//
// The two fields (the console build, M2_CONSOLE): the M2 OS gives an interlaced view two lists, FV0A's and FV1A's, each with every other
// row of the frame buffer: FV1A's has the buffer's first row, FV0A's the second (devices/bdavideo/bdavdl.c; the M2 emulator's
// screen_update draws them so). The raster gives the field (rtl/m2_vtiming.sv: always interlaced on the console, 263 lines then 262):
// field 0 takes FV1A's list (the upper rows; FV0A's if FV1A is not set), field 1 FV0A's. f1 is the field of the list being read: the
// raster's next field from the last line of the one before. The arcade builds: FV0A's every frame and f1 = 0, as before.
//
// 480p (VDU_P480, a console build's option; p480 on): both lists every field, so a field's 240 lines give the frame's 480 rows. List
// A is the one field 0 takes (FV1A's, FV0A's if FV1A is 0), list B FV0A's, each walked as above by its own walker with its own two
// line buffers; both take their list's start in the same clock (ha, hb: at the line start before the field's first line) and read
// together, one read out each on the memory port. The raster's line v shows A's line in its first half and B's in its second
// (rtl/m2_vtiming.sv p_*: two lines of 2142 and 2143 clocks, a pixel every 2 clocks), so the output's line 2v is the buffer's row
// 2v and line 2v + 1 its row 2v + 1, as the M2 emulator's screen_update puts the two lists. With FV1A 0 (one list: a 240-line
// picture) B is idle and A's line is shown twice. p480 off: everything as without the macro.
`default_nettype none
module m2_vdu (
	input  logic        clk,
	input  logic        rst,
	input  logic        arc,            // the arcade monitor's raster (512 x 384), not the TV's

	// the registers: writes (reads are 0, as MAME's; VLOC and VINT are rtl/m2_bda.sv's)
	input  logic [5:2]  a,
	input  logic        we,
	input  logic [31:0] wd,

	// the raster (rtl/m2_vtiming.sv)
	input  logic [9:0]  hpos,           // from 0 where a line starts being shown: pixels shown from MAME's x 126
	input  logic [8:0]  vpos,           // from 0 where a frame starts being shown: MAME's line - 20 (the console: - 15)
	output logic [23:0] rgb,
	output logic        on,             // something to show: the list's been set
	output logic        frame,          // a frame's list starts (a clock), and flip with it if what the last frame showed differs
	output logic        flip,           // from the one before (its blocks' buffer addresses: a game flips by changing its list in memory)
`ifdef M2_CONSOLE
	output logic        f1,             // the field being read and then shown is the second (the lower rows)
	input  logic        field,          // the raster's field (rtl/m2_vtiming.sv)
`endif
`ifdef VDU_P480
	input  logic        p480,           // 480p (the OSD's)
	input  logic [9:0]  p_hpos,         // the 480p raster's pixel, as hpos (rtl/m2_vtiming.sv)
	input  logic        p_half,         // the 480p raster's line is the second half of the raster's line: list B's
`endif

	// memory
	output logic        m_rd,
	output logic        m_four,         // 4 words, the address aligned; else one
	output logic [31:3] m_a,
	input  logic        m_busy,
	input  logic        m_ready,
	input  logic [63:0] m_dout
);
	// MAME's m_vtotal (the list's lines), m_vstart (the first shown), m_hstart, and the raster's last line
	wire  [8:0]  VTOTAL = arc ? 9'd410 : 9'd260;
`ifdef M2_CONSOLE
	wire  [8:0]  V_SHOWN = arc ? 9'd26 : 9'd15;    // (the console: the OS's picture from its list's line 15; rtl/m2_vtiming.sv VVIS0 and rtl/m2_bda.sv vstart must stay equal)
`else
	wire  [8:0]  V_SHOWN = arc ? 9'd26 : 9'd20;
`endif
`ifdef M2_CONSOLE
	// (the console: from x 112, the OS's HSTART, as a Panasonic FZ-35S shows a view: all 640 columns of one at left edge 0, and one
	// moved 16 right loses its last 16 or so: FZ-35S vidhw v1; the M2 emulator's console screens alike)
	wire  [9:0]  X_SHOWN = arc ? 10'd104 : 10'd112;
`else
	wire  [9:0]  X_SHOWN = arc ? 10'd104 : 10'd126;
`endif
`ifdef M2_CONSOLE
	wire  [8:0]  V_LAST = arc ? 9'd415 : field ? 9'd261 : 9'd262;      // (field 0 has 263 lines)
`else
	wire  [8:0]  V_LAST = arc ? 9'd415 : 9'd261;
`endif

	logic [31:0] fv0a;
	logic [1:0]  vrst;
	always_ff @(posedge clk)
		if (rst) begin fv0a <= 32'h0; vrst <= 2'b00; end
		else if (we)
			case (a)
				4'd4: fv0a <= wd;           // 0x10
				4'd13: vrst <= wd[1:0];     // 0x34
				default: ;
			endcase
	assign on = fv0a != 32'h0 && vrst == 2'b00;
`ifdef M2_CONSOLE
	logic [31:0] fv1a;
	always_ff @(posedge clk)
		if (rst) fv1a <= 32'h0;
		else if (we && a == 4'd5) fv1a <= wd;      // 0x14
	wire         f1_nx = !arc && !field;        // the field whose list starts now, on the last line of the one before
	wire  [31:0] fv_nx = !f1_nx && fv1a != 32'h0 ? fv1a : fv0a;
`endif

	// ---- the line buffers: one shown, one being read ----------------------------------------------------------------------
	logic        bank;                  // being shown
	logic [8:0]  bwa;
	logic        bwe;
	logic [8:0]  bra;
	logic [63:0] bq;
	ppc_ram #(.W(64), .AW(10)) lbuf (.clk, .we(bwe), .wa({!bank, bwa}), .wd(m_dout), .ra({bank, bra}), .rd(bq));

	// ---- following the list ----------------------------------------------------------------------------------------------
	typedef enum logic [3:0] { S_WAIT, S_NEW, S_WORD, S_WORDW, S_CMD, S_LINE, S_FETCH, S_FETCHW, S_DONE, S_RR, S_RRW } st_t;
	st_t         st;
	logic [8:0]  ln;                    // the line being got ready
	logic [8:0]  v;                     // the line the list has got to
	logic        go;                    // a line has started
	// verilator lint_off UNUSEDSIGNAL
	logic [31:0] addr, ctl, lower, next;
	// verilator lint_on UNUSEDSIGNAL
	logic [5:0]  nw;
	logic [1:0]  w_i;
	logic        in_hdr;
	logic [8:0]  b_left;                // lines left of the block
	logic        have;                  // in a block
	logic        live;                  // the list's been followed from the frame's start
`ifdef M2_CONSOLE
	logic [10:0] hs, hw;
	logic        hd, fmt32;
`else
	logic        rep;                   // the line again (VDOUBLE)
	logic [10:0] hs, hw;
	logic        hd, vd, fmt32;
`endif
	logic [31:0] w32;                   // a word of the list
	assign w32 = {m_dout[7:0], m_dout[15:8], m_dout[23:16], m_dout[31:24]};
	wire  [31:0] w32_hi = {m_dout[39:32], m_dout[47:40], m_dout[55:48], m_dout[63:56]};
	wire  [31:0] w = addr[2] ? w32_hi : w32;

	logic [31:0] f_a;                   // the fetch's next address
	logic [8:0]  f_n;                   // bursts left
	logic [1:0]  f_beat;
	logic [8:0]  f_w;

	// what the next line is
	logic        n_show;
	logic [4:0]  n_off;
	logic [10:0] n_hs, n_hw;
	logic        n_hd, n_fmt;
	// what this line is
	logic        c_show;
	logic [4:0]  c_off;
	logic [10:0] c_hs, c_hw;
	logic        c_hd, c_fmt;

	logic [31:0] sig, sig_last;         // the frame's shown buffers (its blocks' addresses, rotated in), and the last frame's
`ifdef M2_CONSOLE
	logic [31:0] sig_last1;             // (the second field's last)
`endif

	logic [8:0]  vpos_q;
	wire         l_start = vpos != vpos_q;
	// The block's buffer address again, late in its first line: the chip takes the address at the end of the raster line its first
	// line is read in (VLOC changing to the next; FZ-35S vlatch), and the M2 OS's
	// buffer swap (stompomatic.c) reads VLOC once and writes the header up to a line later, counting on that. The header and the
	// first line are read at the line's start as before (the line's whole time for its fetch); the address word is read once more
	// RR_W clocks before the line's end, and if it changed, the block's lines after the first come from the new buffer (the first,
	// already fetched, from the old). A block of one line, or with no DMA, isn't read again. The raster line: 857 pixels of 5
	// clocks (the arcade monitor's 673 of 4)
`ifndef VDU_RR_W
`define VDU_RR_W 300
`endif
	logic [12:0] lclk;                  // clocks since the raster line started
	always_ff @(posedge clk) lclk <= l_start ? 13'd0 : lclk == 13'h1fff ? lclk : lclk + 13'd1;
	wire  [12:0] rr_at = arc ? 13'(2692 - `VDU_RR_W) : 13'(4285 - `VDU_RR_W);
	wire         rr_time = lclk >= rr_at;
	logic        rr_due;                // the block's address is to be read again this line
	logic [31:2] rr_a;                  // where (the header's address word)
	logic [31:0] rr_v;                  // and what was taken
	wire  [31:0] rr_w = rr_a[2] ? w32_hi : w32;
	wire  [8:0]  shown = vpos + V_SHOWN;           // the line shown now, 0-261 (0-415)
	wire  [8:0]  shown_nx = shown >= V_LAST ? 9'd0 : shown + 9'd1;

`ifdef VDU_P480
	wire         a_rd = st == S_WORD || st == S_FETCH || st == S_RR;
	wire         a_four = st == S_FETCH;
	wire  [31:3] a_a = st == S_FETCH ? f_a[31:3] : st == S_RR ? rr_a[31:3] : addr[31:3];
	logic        a_busy, a_ready;       // (list A's side of the port shared with list B's walker: below)
	// 480p: the two lists' starts, taken in one clock: the line start before the field's first line (each walker takes its list in
	// S_NEW, a clock or more after it). hb_on: list B is walked this field (480p, FV1A set, the VDU on)
	logic [31:0] ha, hb;
	logic        hb_on;
	always_ff @(posedge clk)
		if (rst) begin ha <= 32'h0; hb <= 32'h0; hb_on <= 1'b0; end
		else if (l_start && shown_nx == 9'd0)
		begin
			ha <= fv1a != 32'h0 ? fv1a : fv0a;
			hb <= fv0a;
			hb_on <= p480 && fv1a != 32'h0 && on;
		end
	// (list A's walker below takes the port's busy and ready through these: its side of the shared port)
`define M2_VDU_A_BUSY a_busy
`define M2_VDU_A_READY a_ready
`else
	assign m_rd = st == S_WORD || st == S_FETCH || st == S_RR;
	assign m_four = st == S_FETCH;
	assign m_a = st == S_FETCH ? f_a[31:3] : st == S_RR ? rr_a[31:3] : addr[31:3];
`define M2_VDU_A_BUSY m_busy
`define M2_VDU_A_READY m_ready
`endif
	assign bwe = st == S_FETCHW && `M2_VDU_A_READY;
	assign bwa = f_w;

	always_ff @(posedge clk)
	begin
		vpos_q <= vpos;
		frame <= 1'b0; flip <= 1'b0;
		if (rst)
		begin
			st <= S_WAIT; go <= 1'b0; bank <= 1'b0; c_show <= 1'b0; n_show <= 1'b0; have <= 1'b0; live <= 1'b0; v <= 9'd0;
`ifdef M2_CONSOLE
			hs <= 11'd0; hw <= 11'd0; hd <= 1'b0; fmt32 <= 1'b0; ln <= 9'd0;
			f1 <= 1'b0;
`else
			hs <= 11'd0; hw <= 11'd0; hd <= 1'b0; vd <= 1'b0; fmt32 <= 1'b0; rep <= 1'b0; ln <= 9'd0;
`endif
		end
		else
		begin
			if (l_start) go <= 1'b1;
			case (st)
				S_WAIT:
					if (rr_due && rr_time && !go && !l_start) st <= S_RR;
					else if (go || l_start)
					begin
						go <= 1'b0;
						rr_due <= 1'b0;
						// the line got ready is now shown
						bank <= !bank;
						c_show <= n_show; c_off <= n_off; c_hs <= n_hs; c_hw <= n_hw; c_hd <= n_hd; c_fmt <= n_fmt;
						n_show <= 1'b0;
						ln <= shown_nx;
						st <= S_NEW;
					end
				S_NEW:
					if (ln == 9'd0)
					begin
						// (the field: FV1A's list has the upper rows, f1 = 0; a field's buffers are compared with its own last ones)
`ifdef VDU_P480
						v <= 9'd0; addr <= p480 ? ha : fv_nx; have <= 1'b0;
						f1 <= f1_nx && !p480;
`elsif M2_CONSOLE
						v <= 9'd0; addr <= fv_nx; have <= 1'b0;
						f1 <= f1_nx;
`else
						v <= 9'd0; addr <= fv0a; have <= 1'b0; rep <= 1'b0;
`endif
						live <= on;
`ifdef M2_CONSOLE
						frame <= 1'b1; flip <= sig != (f1 ? sig_last1 : sig_last); sig <= 32'h0;
						if (f1) sig_last1 <= sig; else sig_last <= sig;
`else
						frame <= 1'b1; flip <= sig != sig_last; sig_last <= sig; sig <= 32'h0;
`endif
						if (on) begin w_i <= 2'd0; in_hdr <= 1'b1; st <= S_WORD; end
						else st <= S_WAIT;
					end
					else if (!on || !live || ln >= VTOTAL) st <= S_WAIT;
					else if (have) st <= S_LINE;
					else begin addr <= next; w_i <= 2'd0; in_hdr <= 1'b1; st <= S_WORD; end
				S_WORD: if (!`M2_VDU_A_BUSY) st <= S_WORDW;
				S_WORDW:
					if (`M2_VDU_A_READY)
					begin
						addr <= addr + 32'd4;
						if (in_hdr)
						begin
							case (w_i)
								2'd0: ctl <= w;
								2'd1: begin lower <= w; if (ctl[21]) sig <= {sig[26:0], sig[31:27]} ^ w; rr_a <= addr[31:2]; rr_v <= w; rr_due <= ctl[21] && ctl[8:0] != 9'd1; end
								2'd2: ;
								default: next <= w;
							endcase
							w_i <= w_i + 2'd1;
							if (w_i == 2'd3)
							begin
								// (words count the header)
								in_hdr <= 1'b0;
								nw <= ctl[14:9] - 6'd4;
								st <= ctl[14:9] > 6'd4 ? S_WORD : S_CMD;
							end
							else st <= S_WORD;
						end
						else
						begin
							case (w[31:29])
								3'b101:
								begin
									if (w[17]) hs <= w[28:18];
									if (w[5]) hw <= w[16:6];
									if (w[2]) hd <= w[4];
`ifndef M2_CONSOLE
									if (w[1]) vd <= w[3];
`endif
								end
								3'b110:
									if (w[12]) fmt32 <= w[23];
								default: ;
							endcase
							nw <= nw - 6'd1;
							st <= nw > 6'd1 ? S_WORD : S_CMD;
						end
					end
				S_CMD:
				begin
					// a block's lines: 0 for the rest
					have <= 1'b1;
					b_left <= ctl[8:0] != 9'd0 ? ctl[8:0] : VTOTAL - v;
`ifndef M2_CONSOLE
					rep <= 1'b0;
`endif
					st <= S_LINE;
				end
				S_LINE:
				begin
					n_hs <= hs; n_hw <= hw; n_hd <= hd; n_fmt <= fmt32;
					if (ln < V_SHOWN || !ctl[21])
					begin
						// nothing to read
						st <= S_DONE;
					end
					else
					begin
						n_show <= 1'b1;
						n_off <= lower[4:0];
						f_a <= {lower[31:5], 5'd0};
						f_w <= 9'd0;
						f_beat <= 2'd0;
						// (bytes + 31 to the next 32; a line buffer's 512 words at most)
						begin
							logic [13:0] bytes;
							bytes = fmt32 ? {1'b0, hw, 2'b00} : {2'b00, hw, 1'b0};
							bytes = bytes + {9'd0, lower[4:0]} + 14'd31;
							f_n <= bytes[13:5] > 9'd128 ? 9'd128 : bytes[13:5];
							st <= bytes[13:5] == 9'd0 ? S_DONE : S_FETCH;
						end
					end
				end
				S_FETCH: if (!`M2_VDU_A_BUSY) st <= S_FETCHW;
				S_FETCHW:
					if (`M2_VDU_A_READY)
					begin
						f_w <= f_w + 9'd1;
						f_beat <= f_beat + 2'd1;
						if (f_beat == 2'd3)
						begin
							f_a <= f_a + 32'd32;
							f_n <= f_n - 9'd1;
							// (if the line's started, what's been read must do)
							st <= f_n > 9'd1 && !go && !l_start ? S_FETCH : S_DONE;
						end
					end
				S_RR:	// (left if the next line starts first)
					if (!`M2_VDU_A_BUSY) st <= S_RRW;
					else if (go || l_start) begin rr_due <= 1'b0; st <= S_WAIT; end
				S_RRW:
					if (`M2_VDU_A_READY)
					begin
						// (changed: the lines after the first from the new buffer, as far into it as the first had come)
						if (rr_w != rr_v) lower <= lower + (rr_w - rr_v);
						rr_due <= 1'b0;
						st <= S_WAIT;
					end
				S_DONE:
				begin
`ifdef M2_CONSOLE
					// on through the list (each line of a block once, VDOUBLE or not: above)
					if (ctl[21]) lower <= lower + 32'({ctl[31:24], 5'd0});
					b_left <= b_left - 9'd1;
					if (b_left <= 9'd1) have <= 1'b0;
`else
					// on through the list
					if (!ctl[21] || !vd || rep)
					begin
						rep <= 1'b0;
						if (ctl[21]) lower <= lower + 32'({ctl[31:24], 5'd0});
						b_left <= b_left - 9'd1;
						if (b_left <= 9'd1) have <= 1'b0;
					end
					else rep <= 1'b1;
`endif
					v <= v + 9'd1;
					st <= S_WAIT;
				end
				default: st <= S_WAIT;
			endcase
		end
	end

`ifdef VDU_P480
	// ---- 480p: list B's walker, the port it shares with list A's ------------------------------------------------------------
	// list B's walker: list A's states and line buffers, the same code with b_ names (no frame, flip or f1)
	logic        b_bank;
	logic        b_bwe;
	logic [63:0] b_bq;
	st_t         b_st;
	logic [8:0]  b_ln, b_v;
	logic        b_go;
	// verilator lint_off UNUSEDSIGNAL
	logic [31:0] b_addr, b_ctl, b_lower, b_next;
	// verilator lint_on UNUSEDSIGNAL
	logic [5:0]  b_nw;
	logic [1:0]  b_w_i;
	logic        b_in_hdr, b_have, b_live;
	logic [8:0]  b_b_left;
	logic [10:0] b_hs, b_hw;
	logic        b_hd, b_fmt32;
	wire  [31:0] b_w = b_addr[2] ? w32_hi : w32;
	logic        b_rr_due;
	logic [31:2] b_rr_a;
	logic [31:0] b_rr_v;
	wire  [31:0] b_rr_w = b_rr_a[2] ? w32_hi : w32;
	logic [31:0] b_f_a;
	logic [8:0]  b_f_n, b_f_w;
	logic [1:0]  b_f_beat;
	logic        b_n_show, b_n_hd, b_n_fmt;
	logic [4:0]  b_n_off;
	logic [10:0] b_n_hs, b_n_hw;
	logic        b_c_show, b_c_hd, b_c_fmt;
	logic [4:0]  b_c_off;
	logic [10:0] b_c_hs, b_c_hw;
	logic        b_busy, b_ready;
	wire         b_rd = b_st == S_WORD || b_st == S_FETCH || b_st == S_RR;
	wire         b_four = b_st == S_FETCH;
	wire  [31:3] b_a = b_st == S_FETCH ? b_f_a[31:3] : b_st == S_RR ? b_rr_a[31:3] : b_addr[31:3];
	assign b_bwe = b_st == S_FETCHW && b_ready;
	ppc_ram #(.W(64), .AW(10)) b_lbuf (.clk, .we(b_bwe), .wa({!b_bank, b_f_w}), .wd(m_dout), .ra({b_bank, bra}), .rd(b_bq));

	always_ff @(posedge clk)
	begin
		if (rst)
		begin
			b_st <= S_WAIT; b_go <= 1'b0; b_bank <= 1'b0; b_c_show <= 1'b0; b_n_show <= 1'b0; b_have <= 1'b0; b_live <= 1'b0; b_v <= 9'd0;
			b_hs <= 11'd0; b_hw <= 11'd0; b_hd <= 1'b0; b_fmt32 <= 1'b0; b_ln <= 9'd0;
		end
		else
		begin
			if (l_start) b_go <= 1'b1;
			case (b_st)
				S_WAIT:
					if (b_rr_due && rr_time && !b_go && !l_start) b_st <= S_RR;
					else if (b_go || l_start)
					begin
						b_go <= 1'b0;
						b_rr_due <= 1'b0;
						b_bank <= !b_bank;
						b_c_show <= b_n_show; b_c_off <= b_n_off; b_c_hs <= b_n_hs; b_c_hw <= b_n_hw; b_c_hd <= b_n_hd; b_c_fmt <= b_n_fmt;
						b_n_show <= 1'b0;
						b_ln <= shown_nx;
						b_st <= S_NEW;
					end
				S_NEW:
					if (b_ln == 9'd0)
					begin
						b_v <= 9'd0; b_addr <= hb; b_have <= 1'b0;
						b_live <= hb_on;
						if (hb_on) begin b_w_i <= 2'd0; b_in_hdr <= 1'b1; b_st <= S_WORD; end
						else b_st <= S_WAIT;
					end
					else if (!on || !b_live || b_ln >= VTOTAL) b_st <= S_WAIT;
					else if (b_have) b_st <= S_LINE;
					else begin b_addr <= b_next; b_w_i <= 2'd0; b_in_hdr <= 1'b1; b_st <= S_WORD; end
				S_WORD: if (!b_busy) b_st <= S_WORDW;
				S_WORDW:
					if (b_ready)
					begin
						b_addr <= b_addr + 32'd4;
						if (b_in_hdr)
						begin
							case (b_w_i)
								2'd0: b_ctl <= b_w;
								2'd1: begin b_lower <= b_w; b_rr_a <= b_addr[31:2]; b_rr_v <= b_w; b_rr_due <= b_ctl[21] && b_ctl[8:0] != 9'd1; end
								2'd2: ;
								default: b_next <= b_w;
							endcase
							b_w_i <= b_w_i + 2'd1;
							if (b_w_i == 2'd3)
							begin
								b_in_hdr <= 1'b0;
								b_nw <= b_ctl[14:9] - 6'd4;
								b_st <= b_ctl[14:9] > 6'd4 ? S_WORD : S_CMD;
							end
							else b_st <= S_WORD;
						end
						else
						begin
							case (b_w[31:29])
								3'b101:
								begin
									if (b_w[17]) b_hs <= b_w[28:18];
									if (b_w[5]) b_hw <= b_w[16:6];
									if (b_w[2]) b_hd <= b_w[4];
								end
								3'b110:
									if (b_w[12]) b_fmt32 <= b_w[23];
								default: ;
							endcase
							b_nw <= b_nw - 6'd1;
							b_st <= b_nw > 6'd1 ? S_WORD : S_CMD;
						end
					end
				S_CMD:
				begin
					b_have <= 1'b1;
					b_b_left <= b_ctl[8:0] != 9'd0 ? b_ctl[8:0] : VTOTAL - b_v;
					b_st <= S_LINE;
				end
				S_LINE:
				begin
					b_n_hs <= b_hs; b_n_hw <= b_hw; b_n_hd <= b_hd; b_n_fmt <= b_fmt32;
					if (b_ln < V_SHOWN || !b_ctl[21]) b_st <= S_DONE;
					else
					begin
						b_n_show <= 1'b1;
						b_n_off <= b_lower[4:0];
						b_f_a <= {b_lower[31:5], 5'd0};
						b_f_w <= 9'd0;
						b_f_beat <= 2'd0;
						begin
							logic [13:0] bytes;
							bytes = b_fmt32 ? {1'b0, b_hw, 2'b00} : {2'b00, b_hw, 1'b0};
							bytes = bytes + {9'd0, b_lower[4:0]} + 14'd31;
							b_f_n <= bytes[13:5] > 9'd128 ? 9'd128 : bytes[13:5];
							b_st <= bytes[13:5] == 9'd0 ? S_DONE : S_FETCH;
						end
					end
				end
				S_FETCH: if (!b_busy) b_st <= S_FETCHW;
				S_FETCHW:
					if (b_ready)
					begin
						b_f_w <= b_f_w + 9'd1;
						b_f_beat <= b_f_beat + 2'd1;
						if (b_f_beat == 2'd3)
						begin
							b_f_a <= b_f_a + 32'd32;
							b_f_n <= b_f_n - 9'd1;
							b_st <= b_f_n > 9'd1 && !b_go && !l_start ? S_FETCH : S_DONE;
						end
					end
				S_RR:	// (left if the next line starts first)
					if (!b_busy) b_st <= S_RRW;
					else if (b_go || l_start) begin b_rr_due <= 1'b0; b_st <= S_WAIT; end
				S_RRW:
					if (b_ready)
					begin
						if (b_rr_w != b_rr_v) b_lower <= b_lower + (b_rr_w - b_rr_v);
						b_rr_due <= 1'b0;
						b_st <= S_WAIT;
					end
				S_DONE:
				begin
					if (b_ctl[21]) b_lower <= b_lower + 32'({b_ctl[31:24], 5'd0});
					b_b_left <= b_b_left - 9'd1;
					if (b_b_left <= 9'd1) b_have <= 1'b0;
					b_v <= b_v + 9'd1;
					b_st <= S_WAIT;
				end
				default: b_st <= S_WAIT;
			endcase
		end
	end

	// The port: a read out for each walker at most, so two in all (rtl/m2_bus.sv keeps the order of every master's reads: the answers
	// come in the order taken). A asks first; a request shown while the port is busy is held, the same one, until taken (k_v, k_b).
	// o_*: whose reads are out, in order, and the first one's words left
	logic        k_v, k_b;              // a request shown while busy: held for (k_b: B's)
	logic [1:0]  o_n;                   // reads out
	logic        o_b0, o_b1;            // whose: the first out, the second (B's: 1)
	logic [1:0]  o_left;                // the first's words left - 1
	logic        o_four1;               // the second's size
	wire         g_b = k_v ? k_b : !a_rd && b_rd;
	wire         g_any = a_rd || b_rd;
	assign m_rd = g_any;
	assign m_four = g_b ? b_four : a_four;
	assign m_a = g_b ? b_a : a_a;
	assign a_busy = m_busy || g_b;
	assign b_busy = m_busy || !g_b;
	wire         take = g_any && !m_busy;
	wire         o_last = m_ready && o_left == 2'd0;
	assign a_ready = m_ready && !o_b0;
	assign b_ready = m_ready && o_b0;
	always_ff @(posedge clk)
		if (rst) begin k_v <= 1'b0; k_b <= 1'b0; o_n <= 2'd0; o_b0 <= 1'b0; o_b1 <= 1'b0; o_left <= 2'd0; o_four1 <= 1'b0; end
		else
		begin
			k_v <= g_any && m_busy;
			k_b <= g_b;
			case ({take, o_last})
				2'b10:
				begin
					if (o_n == 2'd0) begin o_b0 <= g_b; o_left <= m_four ? 2'd3 : 2'd0; end
					else begin o_b1 <= g_b; o_four1 <= m_four; if (m_ready) o_left <= o_left - 2'd1; end
					o_n <= o_n + 2'd1;
				end
				2'b01:
				begin
					o_b0 <= o_b1; o_left <= o_four1 ? 2'd3 : 2'd0;
					o_n <= o_n - 2'd1;
				end
				2'b11:
				begin
					// (the first's last word, and a new read: it's the second's place now, or the first's if it was the only one)
					if (o_n == 2'd1) begin o_b0 <= g_b; o_left <= m_four ? 2'd3 : 2'd0; end
					else begin o_b0 <= o_b1; o_left <= o_four1 ? 2'd3 : 2'd0; o_b1 <= g_b; o_four1 <= m_four; end
				end
				default: if (m_ready) o_left <= o_left - 2'd1;
			endcase
		end
`endif

	// ---- the pixels ------------------------------------------------------------------------------------------------------
`ifdef M2_CONSOLE
	// (the pixel one ahead of hpos: rgb comes two clocks after hpos moves (bq, then rgb), and the output takes it at ce_pix, the
	// clock after the tick, with that tick's hblank: so without this each pixel came out a place late, column 0 at x 1 and column
	// 639 not shown (vidhw on a MiSTer Pi clone). A pixel lasts 5 or 6 clocks, so the next one's colour is ready in time. The
	// arcade builds have the same lag; left for now). hpos + 1 in hpos's own 10 bits: the shown line's first pixel is fetched
	// while hpos is the blank pixel before it, 1023 (h - hvis0 wrapped), so 1023 + 1 must be 0 (else x 0 stayed black;
	// the line's buffer is already the shown one then: it swaps when vpos moves, at the raster line's start)
`ifdef VDU_P480
	wire  [9:0]  hn = (p480 ? p_hpos : hpos) + 10'd1;
`else
	wire  [9:0]  hn = hpos + 10'd1;
`endif
	wire [10:0]  x = 11'(hn) + 11'(X_SHOWN);
`else
	wire [10:0]  x = 11'(hpos) + 11'(X_SHOWN);
`endif
`ifndef VDU_P480
	wire [10:0]  i0 = x - c_hs;
	wire [10:0]  i = c_hd ? {1'b0, i0[10:1]} : i0;
	wire         in_px = c_show && x >= c_hs && i < c_hw;
	// verilator lint_off UNUSEDSIGNAL
	wire [12:0]  b = (c_fmt ? {i, 2'b00} : {1'b0, i, 1'b0}) + 13'(c_off);
	assign bra = {b[11:3]};
	logic        p_in;
	logic [2:0]  p_b;
	// verilator lint_on UNUSEDSIGNAL
	logic        p_fmt;
	wire [31:0]  q32 = p_b[2] ? {bq[39:32], bq[47:40], bq[55:48], bq[63:56]} : {bq[7:0], bq[15:8], bq[23:16], bq[31:24]};
	// verilator lint_off UNUSEDSIGNAL
	wire [15:0]  q16 = p_b[1] ? q32[15:0] : q32[31:16];
	// verilator lint_on UNUSEDSIGNAL
	always_ff @(posedge clk)
	begin
		p_in <= in_px; p_b <= b[2:0]; p_fmt <= c_fmt;
		rgb <= !p_in ? 24'h0
			: p_fmt ? q32[23:0]
			: {q16[14:10], q16[14:12], q16[9:5], q16[9:7], q16[4:0], q16[4:2]};
	end
`else
	// (480p: a raster line's second half is list B's line, when B is walked this field; else A's again)
	wire         use_b = p480 && p_half && hb_on;
	wire         s_show = use_b ? b_c_show : c_show;
	wire [4:0]   s_off = use_b ? b_c_off : c_off;
	wire [10:0]  s_hs = use_b ? b_c_hs : c_hs;
	wire [10:0]  s_hw = use_b ? b_c_hw : c_hw;
	wire         s_hd = use_b ? b_c_hd : c_hd;
	wire         s_fmt = use_b ? b_c_fmt : c_fmt;
	logic        p_useb;
	always_ff @(posedge clk) p_useb <= use_b;
	wire [63:0]  bqm = p_useb ? b_bq : bq;
	wire [10:0]  i0 = x - s_hs;
	wire [10:0]  i = s_hd ? {1'b0, i0[10:1]} : i0;
	wire         in_px = s_show && x >= s_hs && i < s_hw;
	// verilator lint_off UNUSEDSIGNAL
	wire [12:0]  b = (s_fmt ? {i, 2'b00} : {1'b0, i, 1'b0}) + 13'(s_off);
	assign bra = {b[11:3]};
	logic        p_in;
	logic [2:0]  p_b;
	// verilator lint_on UNUSEDSIGNAL
	logic        p_fmt;
	wire [31:0]  q32 = p_b[2] ? {bqm[39:32], bqm[47:40], bqm[55:48], bqm[63:56]} : {bqm[7:0], bqm[15:8], bqm[23:16], bqm[31:24]};
	// verilator lint_off UNUSEDSIGNAL
	wire [15:0]  q16 = p_b[1] ? q32[15:0] : q32[31:16];
	// verilator lint_on UNUSEDSIGNAL
	always_ff @(posedge clk)
	begin
		p_in <= in_px; p_b <= b[2:0]; p_fmt <= s_fmt;
		rgb <= !p_in ? 24'h0
			: p_fmt ? q32[23:0]
			: {q16[14:10], q16[14:12], q16[9:5], q16[9:7], q16[4:0], q16[4:2]};
	end
`endif
`undef M2_VDU_A_BUSY
`undef M2_VDU_A_READY
endmodule
