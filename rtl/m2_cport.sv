// (the console build's only, M2_CONSOLE: files.qip lists it for every build)
`ifdef M2_CONSOLE
// m2_cport: the BDA's control port (the console build: M2_CONSOLE), the pads' daisy chain. The OS's driver (M2 3.0
// devices/controlport/ControlPort.c) sets a sample up each field and collects it at the next VBL or at its DMA-done interrupt.
//
// The registers (includes/hardware/bda.h, BDACP_BASE 0x00070000): +0x00 CPIS (interrupt status: bit 0 DMA done, 1 output
// underrun, 2 input overrun), +0x04 CPIE (their enables), +0x08 CPCFG1, +0x0C CPCFG2 (the clocks; kept), +0x10 CPST (the line
// a sample starts), +0x14 CPIA (the input buffer), +0x18 CPOA (the output buffer; not read: the pads need none of it), +0x1C
// CPCT (the count; a write with bit 31 starts). Each reads back as written; bit 31 of CPCT clears and CPIS bit 0 sets when the
// sample is in.
//
// A sample, as the M2 emulator's console machines time it (mame 3dom2.cpp m2_ctrlport_device): the VDU's line count
// (VLOC, as CPST counts) reaches CPST; then the start-of-field pulse, 8 lines high and 8 low (the driver's comments, after the
// Opera spec); then about 6 us a bit at either clock (3 us high, 3 low: the FZ-35S hasn't been measured). Then the chain's bytes
// go to CPIA .. CPIA + count - 1, through the bus's DMA port (so both CPUs' caches see them): pad 1, pad 2, then the end of the
// chain and the pull-ups (0xFF). A CPST the count never shows (0, or past the field) starts after 600 lines (two fields).
//
// The pads: the 3DO (Opera) pad, 16 bits: 100 D U R L A B C P X R L 0 0; or the M2 pad, 64 bits (tasks/eventbroker:
// EventBroker.c sizes it by its ID 101, ControlPadDriver.c decodes it): 101 D U R L A B C D E F S X R L 0000000, the stick's X,
// its Y (0-255), the right trigger's travel (high four bits) and the left's (low four), 0, 0. (S is Play, X Stop.)
//
// The FZ-35S (fz35): its own PS/2 keyboard and mouse interfaces head the chain, present with nothing plugged in (the unit's
// event broker lists them first and second, the pads after them: type 0x04, 72 bits in, 24 out). Each is a long-ID device
// (EventBroker.c's parse: ID 0x04, then 0x7B: the in-length byte follows, out (0xB + 1) x 2 = 24 bits; then 0x08: in
// (8 + 1) x 8 = 72 bits, these three bytes included), then 6 data bytes. The data bytes are 0 here: no PS/2 byte received, no
// error (the ROM's driverlet_4.eb reads the count of received bytes from bits 7:5 of the fifth byte; 0, nothing to report).
// The 24 bits the OS sends each of them (the PS/2 commands) are in the output buffer, which nothing here reads.
//
// The DMA port's words: little-endian lanes, the byte at A + i in bits 8i + 7 : 8i, byte enable i (rtl/m2_hlink.sv).
`default_nettype none
module m2_cport #(
	parameter int BYTE_CLK = 3200,      // a byte's time at 6 us a bit: 48 us at 66.67 MHz
	parameter bit SLIM = 1'b0           // 1: only the bits that do something are kept (CPIS / CPIE 2:0, CPST 10:0, CPCT 31 and 15:0,
	                                    // CPIA); CPCFG1, CPCFG2, CPOA and the other bits read 0 here (their read-back is for the
	                                    // register table, rtl/m2_stubs.sv)
) (
	input  logic        clk,
	input  logic        rst,

	// the registers (0x0007xxxx): a read's value in the clock of its address, a write in that clock
	input  logic [4:2]  a,
	input  logic        we,
	input  logic [31:0] wd,
	output logic [31:0] rd,

	input  logic [10:0] vloc,           // the VDU's line count as VLOC reads it (rtl/m2_bda.sv), a new value each line

	// the pads: M2 pads or 3DO pads; each pad's buttons {D U R L A B C D2 E F S X R L} (D2 E F: the M2 pad's three more),
	// its stick (0-255, 128 the middle) and its triggers (0-15)
	input  logic        m2pad,
	input  logic [13:0] btn1, btn2,
	input  logic [7:0]  x1, y1, x2, y2,
	input  logic [3:0]  lt1, rt1, lt2, rt2,
	input  logic        fz35,           // the FZ-35S: its keyboard and mouse interfaces ahead of the pads

	// the writes into M2 RAM: through the bus's DMA port (rtl/m2_boot.sv: its lowest turn)
	output logic        m_we,
	output logic [31:3] m_a,
	output logic [63:0] m_wd,
	output logic [7:0]  m_be,
	input  logic        m_taken,        // (a clock: this write is taken)

	output logic        intr            // BDA line 22 (INT_BDA_PB): while CPIS & CPIE
);
	logic [31:0] cpis, cpie, cfg1, cfg2, cpst, cpia, cpoa, cpct;
	// (what a write keeps of each)
	localparam logic [31:0] K_IS = SLIM ? 32'h00000007 : 32'hffffffff, K_ST = SLIM ? 32'h000007ff : 32'hffffffff,
	                        K_CT = SLIM ? 32'h8000ffff : 32'hffffffff, K_RB = SLIM ? 32'h00000000 : 32'hffffffff;

	always_comb
		case (a)
			3'd0: rd = cpis;
			3'd1: rd = cpie;
			3'd2: rd = cfg1;
			3'd3: rd = cfg2;
			3'd4: rd = cpst;
			3'd5: rd = cpia;
			3'd6: rd = cpoa;
			default: rd = cpct;
		endcase
	assign intr = (cpis[2:0] & cpie[2:0]) != 3'd0;

	// ---- the chain's bytes: pad 1's, then pad 2's (2 or 8 each); the rest 0xFF. Taken from the pads as each is written (the
	// writes of a sample take a few hundred clocks) ---------------------------------------------------------------------
	function automatic logic [63:0] m2w(input logic [13:0] b, input logic [7:0] x, input logic [7:0] y, input logic [3:0] lt,
	                                     input logic [3:0] rt);
		return {3'b101, b, 7'd0, x, y, rt, lt, 16'd0};
	endfunction
	// verilator lint_off UNUSEDSIGNAL
	function automatic logic [15:0] opw(input logic [13:0] b);   // (b[6:4]: the M2 pad's D2 E F, which this pad hasn't)
		// {D U R L A B C} {S X R L}: the Opera pad has no D2 E F
		return {3'b100, b[13:7], b[3:0], 2'b00};
	endfunction
	// verilator lint_on UNUSEDSIGNAL
	wire [127:0] sm = {m2w(btn1, x1, y1, lt1, rt1), m2w(btn2, x2, y2, lt2, rt2)};
	wire [127:0] so = {opw(btn1), opw(btn2), 96'hffffffff_ffffffff_ffffffff};
	wire [127:0] sv = m2pad ? sm : so;
	wire [4:0]   s_n = m2pad ? 5'd16 : 5'd4;

	// ---- the sample's time, then its writes, a byte each -----------------------------------------------------------------
	typedef enum logic [2:0] { C_IDLE, C_LINE, C_PULSE, C_BITS, C_WRITE, C_DONE } cst_t;
	cst_t        st;
	logic [10:0] vq;
	logic [9:0]  lines;                 // lines waited for CPST (to 600), then the pulse's (to 16)
	localparam int BW = $clog2(BYTE_CLK);
	logic [BW - 1:0] bt;                // clocks left of this byte's time
	logic [8:0]  len;                   // bytes to write (0-256)
	logic [8:0]  k;                     // the byte: counted down from len in the bytes' time, up from 0 as they are written
	wire         newline = vloc != vq;

	wire  [31:0] wa = cpia + 32'(k);    // byte k's address
	// (the FZ-35S: bytes 0-17 the keyboard's and the mouse's records, 04 7B 08 00 00 00 00 00 00 each; the pads' from 18)
	wire         kb = fz35 && k < 9'd18;
	wire  [4:0]  kr = k[4:0] < 5'd9 ? k[4:0] : k[4:0] - 5'd9;  // (kb) the byte in its record
	wire  [7:0]  rb = kr == 5'd0 ? 8'h04 : kr == 5'd1 ? 8'h7b : kr == 5'd2 ? 8'h08 : 8'h00;
	wire  [8:0]  kp = fz35 ? k - 9'd18 : k;                    // the pads' byte (!kb)
	wire  [7:0]  wb = kb ? rb : kp < 9'(s_n) ? sv[127 - 8 * kp[3:0] -: 8] : 8'hff;
	assign m_we = st == C_WRITE;
	assign m_a = wa[31:3];
	assign m_wd = {8{wb}};
	assign m_be = 8'h01 << wa[2:0];

	always_ff @(posedge clk)
		if (rst)
		begin
			cpis <= 32'h0; cpie <= 32'h0; cfg1 <= 32'h0; cfg2 <= 32'h0; cpst <= 32'h0; cpia <= 32'h0; cpoa <= 32'h0; cpct <= 32'h0;
			st <= C_IDLE; vq <= 11'd0; lines <= 10'd0; bt <= '0; len <= 9'd0; k <= 9'd0;
		end
		else
		begin
			vq <= vloc;
			case (st)
				C_LINE:
					if (newline)
					begin
						if (vloc == cpst[10:0] || lines == 10'd599) begin st <= C_PULSE; lines <= 10'd0; end
						else lines <= lines + 10'd1;
					end
				C_PULSE:
					if (newline)
					begin
						if (lines == 10'd15) begin st <= C_BITS; k <= len; bt <= BW'(BYTE_CLK - 1); end
						else lines <= lines + 10'd1;
					end
				// (len bytes' time: len x BYTE_CLK clocks; one clock for none)
				C_BITS:
					if (k == 9'd0 || (bt == '0 && k == 9'd1))
					begin
						k <= 9'd0;
						st <= len == 9'd0 ? C_DONE : C_WRITE;
					end
					else if (bt == '0) begin k <= k - 9'd1; bt <= BW'(BYTE_CLK - 1); end
					else bt <= bt - 1'b1;
				C_WRITE:
					if (m_taken)
					begin
						if (k + 9'd1 == len) st <= C_DONE;
						else k <= k + 9'd1;
					end
				C_DONE:
				begin
					cpct[31] <= 1'b0;
					cpis[0] <= 1'b1;
					st <= C_IDLE;
				end
				default: ;
			endcase
			if (we)
				case (a)
					3'd0: cpis <= wd & K_IS;
					3'd1: cpie <= wd & K_IS;
					3'd2: cfg1 <= wd & K_RB;
					3'd3: cfg2 <= wd & K_RB;
					3'd4: cpst <= wd & K_ST;
					3'd5: cpia <= wd;
					3'd6: cpoa <= wd & K_RB;
					default:
					begin
						cpct <= wd & K_CT;
						// (a start: the count's low 16 bits, as the emulator's, at most 256; 0 writes nothing but finishes)
						if (wd[31])
						begin
							st <= C_LINE; lines <= 10'd0;
							len <= wd[15:0] == 16'd0 ? 9'd0 : wd[15:0] > 16'd256 ? 9'd256 : 9'(wd[15:0]);
						end
					end
				endcase
		end
endmodule
`endif
