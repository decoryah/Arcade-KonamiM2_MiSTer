// m2_te: the BDA's Triangle Engine, what MAME 0.289 makes of it (3dom2_te.cpp), the same sums wherever they show in the pixels:
//
//   the list      instructions from memory at IRP: register writes (a line buffer's worth of memory at a time) and vertices
//   setup         a triangle's slopes in single precision, the same order of operations as MAME's C (te_fadd, te_fmul); X and Y are whole
//                 numbers from the start, so the edge steps are integers
//   the walk      edges, then spans, handing pixels to a pipeline: Z first, as nothing else matters if it fails
//   texture       perspective (the ROM's first guess, one Newton-Raphson step), TRAM and the palette (PIP), point or bilinear, the blend
//                 with the iterated colour
//   destination   source and Z through write-back caches (te_cache), the blend, the discards, the writes; a list that stops flushes them
//
// The texture loads: MMDMA, PIPLOAD, compressed TEXLOAD (TE_COMPRESSED: Battle Tryst's), uncompressed TEXLOAD (every
// build; it uses the compressed load's reader and packer). A value that a span's
// first pixel has made negative goes to the texture sums as if 0, where MAME's are unsigned.
`default_nettype none

// The Z buffer's size in 8 KB blocks, from the block a game's Z starts in (a qsf VERILOG_MACRO can change it). At 16 bits a pixel: Polystars 320 x 224,
// Total Vice and Evil Night 320 x 240, all within 20. Heat of Eleven's Low Res 640 x 240 takes 38, Hell Night's 512 x 384 takes 48.
// With Z_SDRAM the Z buffer's in the board's SDRAM instead, at RAM's own addresses, so any size and place: Z_BLOCKS is then only how much of what
// a list clearing it draws goes there (1 MB).
// The Z cache's size with Z_SDRAM: 2^Z_CACHE_IB lines of 32 bytes
`ifndef Z_CACHE_IB
`define Z_CACHE_IB 7
`endif
`ifndef Z_BLOCKS
`ifdef Z_SDRAM
`define Z_BLOCKS 128
`else
`define Z_BLOCKS 20
`endif
`endif
// Features a build can leave out (a qsf VERILOG_MACRO), for room: the registers' bits for them are kept 0 as they're written, so what they'd
// drive goes. By the M2 emulator's census of what the games draw with (scratch census_apply.py), none of these is used by Battle Tryst:
//   TE_NO_FB32         32-bit destination and source pixels (DBDESTCNTL / DBSRCCNTL bit 0)
//   TE_NO_ALPHACTL     the source and destination alpha controls (DBSRCALPHACNTL, DBDESTALPHACNTL)
//   TE_NO_WCLIPIN      the W clip's inside discard (DBUSERGENCTL bit 8)
//   TE_NO_DISCARD_A, TE_NO_DISCARD_RGB, TE_NO_DISCARD_Z   the alpha, RGB and Z-clip discards (DBDISCARDCTL bits 0, 1, 3)
`ifdef TE_NO_FB32
`define TE_M_FB32 32'hfffffffe
`else
`define TE_M_FB32 32'hffffffff
`endif
`ifdef TE_NO_WCLIPIN
`define TE_M_USER 32'hfffffeff
`else
`define TE_M_USER 32'hffffffff
`endif
`ifdef TE_NO_DISCARD_A
`define TE_M_DA 32'h1
`else
`define TE_M_DA 32'h0
`endif
`ifdef TE_NO_DISCARD_RGB
`define TE_M_DRGB 32'h2
`else
`define TE_M_DRGB 32'h0
`endif
`ifdef TE_NO_DISCARD_Z
`define TE_M_DZ 32'h8
`else
`define TE_M_DZ 32'h0
`endif
`define TE_M_DISCARD (~(`TE_M_DA | `TE_M_DRGB | `TE_M_DZ))
`ifdef TE_NO_ALPHACTL
`define TE_M_ALPHA 32'h0
`else
`define TE_M_ALPHA 32'hffffffff
`endif
module m2_te (
	input  logic        clk,
	input  logic        rst,

	// the registers, 0x00040000 +: a read's value in the clock of its address
	input  logic [15:2] a,
	input  logic        we,
	input  logic [31:0] wd,
	output logic [31:0] rd,
	// (the address of the CPU's access coming up, a clock before a: the block RAMs the CPU reads are read with it;
	// bits 19:16 0xC-0xF a read of the TRAM's addresses, 0x000C0000 +, else a's)
	input  logic [19:2] pre_a,

	output logic [4:0]  intr,           // the lines' levels: general, deferred, immediate, list end, window clip

	// memory
	output logic        m_rd,           // (4 words)
	output logic        m_we,           // (one)
	output logic [31:3] m_a,
	output logic [63:0] m_wd,
	output logic [7:0]  m_be,
	input  logic        m_busy,
	input  logic        m_ready,
	input  logic [63:0] m_dout,
`ifdef Z_SDRAM

	// the Z buffer's SDRAM (rtl/m2_zmem.sv): its clock, twice clk and in phase; the pins but its clock, chip select and clock enable
	input  logic        clk_mem,
	input  logic        sd_late,        // its read data a clock later
	output logic        sd_ready,
	output logic        z_idle,         // (nothing on its way to the SDRAM: the bench)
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
`ifdef TE_WATCH
	// (a debug build's: what the engine was doing when the OS reset it. The OS's TE driver resets it (TEMasterMode's RSET, bit 0)
	// after its one-second timeout and after an instruction the TE doesn't have. w_n counts the writes that set the bit (InitTE
	// makes two a reset); w_first / w_last are the state at the first and the latest of them that found the engine not idle:
	// {st[6:0], l_end, l_mid, l_ret, start_p, run_stop, w_on, p_any, gc_icntl[5:0], vf_i[3:0], rcnt[7:0], gc_ist[15:0],
	//  2'b00, gc_irp[29:0], 2'b00, gc_iwp[29:0], vn[15:0]} = 128 bits)
	output logic [15:0] w_n,
	output logic [127:0] w_first,
	output logic [127:0] w_last,
	// (and what the list control did in the period that ended at the last w_tick, a pulse the debug unit gives, once a second say:
	// w2 = {the longest run of clocks an IO was open (from STRT / RSTRT to its stop's interrupt) [31:0],
	//       the longest the TE was suspended between instructions, I_STOP with l_end, an IO open [31:0],
	//       the longest it was suspended inside one, I_WAIT [31:0],
	//       the longest it was in any other state with an IO open (drawing, or stuck) [31:0], and the state that run ended in [6:0], 1'b0,
	//       clocks stopped with an IO open and no interrupt raised for it (I_STOP, not l_end: must be 0) [23:0],
	//       instructions it doesn't have (ist bit 13) [7:0], list ends (bit 10: suspends and stops) [15:0], stops' interrupts (bit 9) [15:0]}
	//  = 200 bits. Each count stops at its largest value)
	input  logic        w_tick,
	output logic [199:0] w2,
`endif

	output logic        busy
);
	// verilator lint_off UNUSEDSIGNAL
	typedef logic signed [26:0] val_t;
	localparam int A_R = 0, A_G = 1, A_B = 2, A_A = 3, A_UW = 4, A_VW = 5, A_W = 6;
`ifdef TE_COMPRESSED
	localparam bit TXCOMP = 1'b1;       // compressed TEXLOADs (Battle Tryst's build)
`else
	localparam bit TXCOMP = 1'b0;       // without TE_COMPRESSED a compressed TEXLOAD isn't decoded, as before there was a decoder
`endif
	// uncompressed TEXLOADs, on the compressed load's reader and packer: every build (the chip has them;
	// an emulator census of the arcade titles is no reason to leave them out). Without TE_COMPRESSED
	// the reader and packer are built for them alone
	localparam bit TXUNC = 1'b1;

	typedef enum logic [6:0] {
		I_STOP, I_WAIT, I_FLUSH, I_FETCH, I_REGS, I_REGW, I_AFTER, T_LOAD, T_MM,
		V_NEXT, V_FIELD, V_DONE,
		S_SORT, S_AR, S_FD, S_FDE, S_DIV0, S_DIV1, S_DIV2, S_XYS, S_FC,
		S_ATTR, S_Q1, S_Q2, S_Q3, S_Q4, S_OP, S_FX1, S_JOB,
		E_START, E_NEXT,
		P_RUN
	} st_t;
	st_t         st;
	logic        hg_fl, hg_fs;          // (rule DB-HANG, below: RSET ended a stopped walk; the caches' write-back for it, under way)
	assign busy = st != I_STOP || hg_fl;   // (also while it waits for IWP inside an instruction: I_WAIT)

	// ---- the registers --------------------------------------------------------------------------------------------------
	logic [31:0] gc_master, gc_idata, gc_ddata, gc_dcntl, gc_iwp, gc_irp, gc_ien, gc_ist;
	logic [5:0]  gc_icntl;              // TEICntl: STRT RSTRT STPI STPL STEP INT, its own register (a write doesn't touch the master mode)
	logic [2:0]  es_cntl;
	logic [31:0] tm_cntl, tm_ldcntl, tm_addr, tm_pip, tm_tab, tm_lod0, tm_src, tm_count, tm_uvmax, tm_uvmask, tm_exp;
	logic [31:0] tm_lod1, tm_lod2, tm_lod3; // the coarser levels' places in TRAM (bytes)
	logic [31:0] tm_c0, tm_c1, tm_c2, tm_c3;
	logic [31:0] tm_st01, tm_st23;      // a compressed load's source texel formats: types 0 and 1, 2 and 3 (16 bits each, the low half first)
	logic [31:0] db_super, db_user, db_discard, db_fbclip, db_xwin, db_ywin, db_dctl, db_dbase, db_dstride, db_sctl, db_sbase, db_sstride,
		db_soff, db_zctl, db_zbase, db_zoff, db_zclip, db_ssb, db_constin, db_tmul, db_tc0, db_tc1, db_smul, db_sc0, db_sc1, db_alu,
		db_sa, db_da, db_dac, db_dma, db_dmb;

	function automatic logic [31:0] md(input logic [31:0] r, input logic [31:0] d, input logic [1:0] m);
		case (m)
			2'd0: return d;
			2'd2: return r | d;
			2'd3: return r & ~d;
			default: return r;
		endcase
	endfunction

	// The list's register write. A CPU's write in the same clock goes first and the list's waits a clock (ls_hold: the state
	// machine stands still for it). The CPU does write while a list runs: a low-latency title moves IWP all through a frame, and
	// such a write used to be lost when it met a register word of the list: the TE then stopped short at the old IWP, for the
	// rest of the frame if it was the frame's last (IronBlood's missing pieces and, with the IO open till the stop, its pauses)
	logic        ls_we;
	logic [15:2] ls_a;
	logic [31:0] ls_d;
	wire         ls_hold = ls_we && we;
	wire         r_we = ls_we || we;
	wire  [15:2] r_a = we ? a : ls_a;
	wire  [31:0] r_d = we ? wd : ls_d;
	wire  [2:0]  r_unit = r_a[15:13];
	wire  [1:0]  r_mode = r_a[12:11];
	wire  [8:0]  r_reg = r_a[10:2];
	wire  [31:0] ic_new = md(32'h0, r_d, r_mode);
	// (the texture mapper: registers the spec marks RW take the data word as a direct write in every mode; those marked RWSC set /
	// clear as a mask and take mode 01 (Reg# + 0x0800) as a direct write; the blender's set / clear stay masks and its mode 01 is
	// ignored. Bulldog ASIC Specification (1995) 6.3.2.2 p23 / 6.5.3.1.5 p70 (mode 01 not a set or clear, ignored) refuted: FZ-35S settle5 SC / s2, settle6c
	// 108 / 108: rules GC-SC, GC-M01)
	wire  [1:0]  tm_m = r_mode == 2'd1 ? 2'd0 : r_mode;
	// A list write to a supervisor register (§ in the Bulldog ASIC Specification (1995) 6.3.2's tables: TEMasterMode, TEICntlData, TEICntl, IWP, IRP, IntEn,
	// IntStat, Vertex Control, the set-up's registers, ESCapAddr / Data, TxtCntl, Snoop, SuperGenControl, FBClip, DestCntl,
	// DestBaseAddr, DestXStride, ZBaseAddr, ZClip) is not done and raises SuperInt; the TE goes on (6.5.2.1.7; FZ-35S settle5 s1,
	// s1v, s1t, s1i, s1f, settle6d iwp / sdb / stx: rule GC-SUPER). A list write to 0x46450 (TxtSrcExp in the Bulldog ASIC Specification (1993)) raises the
	// illegal-instruction error; the TE goes on (settle3 EX: rule GC-46450)
	wire         r_list = ls_we && !we;
	wire         r_sup = r_list && (r_unit == 3'd0 ? (r_reg == 9'd0 || r_reg == 9'd2 || r_reg == 9'd3 || (r_reg >= 9'd6 && r_reg <= 9'd10))
		: r_unit == 3'd1 ? 1'b1 : r_unit == 3'd2 ? (r_reg == 9'd1 || r_reg == 9'd2) : r_unit == 3'd3 ? r_reg == 9'h100
		: r_unit == 3'd4 ? (r_reg == 9'd0 || r_reg == 9'd1 || r_reg == 9'd6 || (r_reg >= 9'd9 && r_reg <= 9'd11) || r_reg == 9'd17
			|| r_reg == 9'd19) : 1'b0);
	wire         r_x450 = r_list && r_unit == 3'd3 && r_reg == 9'h114;
	wire  [31:0] mm_new = md(gc_master, r_d, r_mode);
	logic        irp_early;             // at the list's end, with pixels still on their way or the caches not yet written back
	// The blender's Status register (DB 0x48010): 16 bits, AnyRend 0, ZFuncStat 3:1, ALUStat 12:4, ZClip 13, WinClip 14, FBClip 15 (IBM bits
	// 16-31: a list writing ffffffff reads 0000ffff). Drawing sets AnyRend (a written pixel), WinClip and FBClip (a pixel the window or the
	// frame buffer clips), ZClip (a pixel outside the Z window: st_zclip), ZFuncStat (the Z test's answer, > = <) and ALUStat (each
	// channel's ALU result <, =, > 0) for pixels no discard but Z's takes, ALUStat only when blending; IntStat's AnyRendInt (15),
	// WinClipInt (11) and FBClipInt (18) latch as those bits are set, by drawing or by a write, whatever IntEn says; ALUStatInt and
	// ZFuncStatInt never do. FZ-35S privprobe UNIT_RESULTS.md section 4 items 1-7: rules CPU-ST, CPU-INT. In
	// every build: the arcade boards have the same chip (CPUST stays as a name for the rule's logic)
	localparam bit CPUST = 1'b1;
	logic [15:0] db_stat;
	logic [15:0] st_ev;                 // (this clock's drawing events, in Status's bits)

	// The CPU's reads of the set-up, the edge walker, the texture mapper, the blender and the TRAM (rules CPU-READ, CPU-TRAM, CPU-RSV:
	// FZ-35S privprobe UNIT_RESULTS.md sections 3.2, 5, 6; Bulldog ASIC Specification (1995) pages 26-27, 53, 215). The chip keeps what was written; so
	// does this, in block RAMs read a clock ahead with pre_a (pa_r: pre_a a clock on, the access's own address):
	//   - the set-up's slots, 0x42000 + 64 x slot + 4 x word (slot A, B, C = 0, 1, 2; words x y r g b a W uW vW): sv_ram, written as the
	//     vertices' memory is (vram, x and y with it: the colours as trunc(c x 255)), each word in TE floating point (sign 31, the 7-bit
	//     exponent offset 63 that drops IEEE exponent bit 6, the 24-bit mantissa with its leading 1 visible: the same, page 215; 10.0 =
	//     42a00000). The words after vW (the set-up's intermediates, iv1-21) and the fourth slot (0x420C0 +) are not written: they
	//     read 0 (the chip shows its working values there: not built). Vertex State (0x42100): VCNT, TSORT
	//   - the edge walker's, texture mapper's and blender's registers (ES 0x44000 / 4, TM 0x46400 - 0x4644C, DB 0x48000 - 0x48084 but
	//     Status): rs_ram, each write's result (set / clear / direct, as the register's own write) written a clock after the write
	//     (its old value read from rs_rmw, a copy); cleared after a reset, as the registers are. Two writes to one register in
	//     consecutive clocks (a CPU's and a list's held one, or two CPUs') leave the first's value: a list writes one every two clocks
	//   - the TRAM, 0x000C0000 +, every 16 KB through 0xCFFFF (address bits 19:16 0xC, the low 14 the index); 0xD0000 - 0xFFFFF read
	//     0a000001 (the PowerBus controller's ID word on that unit: FITTED, the bus's answer or a decode outside the TE, not separable).
	//     The TRAM's read port is fetch_a's, taken when the TE is stopped and its pipeline empty (cpu_ton); while the TE runs, its
	//     pipeline keeps the port and the CPU reads whatever word the pipeline last read (the spec is silent: UNTESTED)
	// Reserved addresses read 0 (Bulldog ASIC Specification (1995) page 22; privprobe 21 of 23), the PIP (0x46000 - 0x463FF) and ESCapData too (not built).
	// In every build: the arcade boards have the same chip (CPURD a name for the rule's logic; rtl/m2_boot.sv's TRAM decode)
	localparam bit CPURD = 1'b1;
	logic [19:2] pa_r;
	logic [31:0] sv_q, rs_q, cpu_tq;
	logic [4:0]  cpu_vs;
	logic        cpu_ton;
	always_ff @(posedge clk) pa_r <= CPURD ? pre_a : 18'h0;
	// (the rs_ram index: ES 0-63, TM 64-127, DB 128-191; a write to a register the chip has: lists not to supervisor ones)
	function automatic logic [7:0] rs_ix(input logic [2:0] u, input logic [5:0] r);
		return {u[2], u[0] && !u[2], r};
	endfunction
	wire         rs_wok = r_we && !r_sup && ((r_unit == 3'd2 && r_reg <= 9'd1) || (r_unit == 3'd3 && r_reg >= 9'h100 && r_reg <= 9'h113)
		|| (r_unit == 3'd4 && r_reg <= 9'd33 && r_reg != 9'd4));
	// (the texture mapper's registers the spec marks RW take the word whatever the mode (above: tm_m); the rest set / clear)
	wire         rs_dir = r_unit == 3'd3 && ((r_reg[4:0] >= 5'd5 && r_reg[4:0] <= 5'd12) || r_reg[4]);
	logic        rs_v, rs_es, rs_clr;
	logic [7:0]  rs_wa, rs_cn;
	logic [31:0] rs_d, rs_qr;
	logic [1:0]  rs_m;
	wire  [31:0] rs_new = md(rs_qr, rs_d, rs_m) & (rs_es ? 32'h7 : 32'hffffffff);
	te_ram #(.W(32), .AW(8)) rs_rmw (.clk, .we(CPURD && (rs_v || rs_clr)), .wa(rs_clr ? rs_cn : rs_wa), .wd(rs_clr ? 32'h0 : rs_new),
		.re(1'b1), .ra(rs_ix(r_unit, r_reg[5:0])), .rd(rs_qr));
	te_ram #(.W(32), .AW(8)) rs_ram (.clk, .we(CPURD && (rs_v || rs_clr)), .wa(rs_clr ? rs_cn : rs_wa), .wd(rs_clr ? 32'h0 : rs_new),
		.re(1'b1), .ra(rs_ix(pre_a[15:13], pre_a[7:2])), .rd(rs_q));
	always_ff @(posedge clk)
		if (rst || !CPURD) begin rs_v <= 1'b0; rs_clr <= CPURD; rs_cn <= 8'd0; end
		else
		begin
			rs_v <= rs_wok;
			rs_wa <= rs_ix(r_unit, r_reg[5:0]);
			rs_d <= r_d;
			rs_m <= rs_dir ? 2'd0 : r_unit == 3'd3 ? tm_m : r_mode;
			rs_es <= r_unit == 3'd2 && r_reg == 9'd0;
			if (rs_clr) begin rs_cn <= rs_cn + 8'd1; if (rs_cn == 8'hbf) rs_clr <= 1'b0; end
		end

	always_comb
	begin
		rd = 32'h0;
		if (pa_r[19])
			rd = pa_r[17:16] == 2'd0 ? cpu_tq : 32'h0a000001;
		else if (a[15:13] == 3'd0)
			case (a[10:2])
				9'd0: rd = gc_master;
				9'd2: rd = gc_idata;
				9'd3: rd = 32'(gc_icntl);
				9'd4: rd = gc_ddata;
				9'd5: rd = gc_dcntl;
				// (the instruction pointers read back as physical addresses, as MAME's: the OS adds the RAM base back, TEPaused())
				9'd6: rd = {2'b00, gc_iwp[29:0]};
				// (IRP reads one word short while the engine is busy, and its end only once the list's pixels are out and the caches
				// written back: a program that waits for IRP to reach a list's end and then writes the registers itself, as IMSA does
				// between its clearing, scene and shadow lists, would else change the destination under lines still in the color
				// cache, and those meant for the Z buffer went to memory. A chip has no cache to write back)
				9'd7: rd = {2'b00, irp_early ? gc_irp[29:0] - 30'd4 : gc_irp[29:0]};
				9'd8: rd = gc_ien;
				9'd9: rd = gc_ist;
				default: ;
			endcase
		else if (CPUST && a[15:13] == 3'd4 && a[10:2] == 9'd4)
			rd = 32'(db_stat);
		else if (a[15:13] == 3'd1)
			rd = a[10:8] == 3'd0 ? sv_q : a[10:2] == 9'h040 ? 32'(cpu_vs) : 32'h0;
		else if (a[15:13] == 3'd2 || a[15:13] == 3'd4 ? a[10:8] == 3'd0 : a[15:13] == 3'd3 && a[10:8] == 3'd4)
			rd = rs_q;
	end

	assign intr = {gc_ist[11], gc_ist[10], gc_ist[9], gc_ist[8], (gc_ist[15:8] & gc_ien[15:8]) != 8'h0};

	wire         m_dtext = gc_master[1];
	wire         m_dshade = gc_master[2];
	wire         m_dblend = gc_master[3];
	wire         m_dzbuf = gc_master[4];
	wire         m_ddith = gc_master[5];   // DDith: no dither, whatever DBUSERGENCTL asks (BDA spec 6.10)
	wire         dith_on = db_user[4] && !m_ddith && !db_dctl[0];   // (DitherEn: "Enable dithering for output to 555", 16-bit only)

	// ---- TRAM and the palette --------------------------------------------------------------------------------------------
	logic        ld_tram, ld_pip;
	logic [11:0] ld_ta;
	logic [7:0]  ld_pa;
	logic [31:0] ld_d, ld_d2;
	logic        ld_two;
	wire         r_pip = r_we && r_unit == 3'd3 && !r_reg[8];
	logic        pe, pu;                // the pixel pipeline moves; so do the stages before the texels
	logic        t_hold, p_any, serial, serial_sp, sp_wait;

	// ---- memory: the list's line buffer and the cache, never both at once ------------------------------------------------
	logic        z_wn, c_rn, c_wn, c_rs32, c_wwait;
	logic [27:0] z_wa, c_ra, c_wa;
	logic [15:0] z_wd;
	logic [31:0] c_wd, c_q;
	logic [3:0]  c_wbe;
	logic        z_rn;
	logic [31:0] z_ra_full;
	logic        zw_stall, zr_stall, cr_stall, cw_stall;
	logic        c_flush, cc_flushed, c_fdone, zc_flushed, z_fdone;
	logic        c_req, m_owned;
	logic        cs_n, cd_n;            // the lines the color cache is told of ahead (below, with the walk): to read, to write
	logic [27:5] cs_na, cd_na;
	logic        cm_rd, cm_we;
	logic [31:3] cm_a;
	logic [63:0] cm_wd;
	logic [7:0]  cm_be;
	assign pe = !(zw_stall || zr_stall || cr_stall || cw_stall);
	assign pu = pe && !t_hold;
	// The Z buffer's apart from RAM: nothing but this engine looks at one (the CPUs store only past its end), so memory needn't hear of it.
	// A list clearing it draws in its place through the colour cache: what that has for there goes to the Z buffer instead of to memory
	// (every build, as the chip, whose Z buffer is memory: to the Z buffer and to memory. IMSA shows the Z buffer's memory as a picture: its wipe from the
	// menus into a race draws every other frame there, with the Z base left where it was, and the VDU reads memory)
	logic        cc_sink, sink_wait;
	wire         cc_sinks = db_dbase == db_zbase && 15'(cm_a[27:13] - db_zbase[27:13]) < 15'(`Z_BLOCKS);
	logic [15:0] z_q;
`ifdef Z_SDRAM
	// in the SDRAM, at RAM's addresses, through a cache of its own (te_zc). Both caches are emptied when a list stops, so a clearing list (no Z
	// of its own) finds none of the Z buffer in the Z cache, and the lines it draws go straight to the SDRAM
	logic        z_fwd, z_more, z_more2, z_nv;
	logic [31:0] z_naddr;
	logic        zl_rd, zl_rbusy, zl_ready, zl_we, zl_wfull, zc_we;
	logic [24:5] zl_ra, zl_wa, zc_wa, zk_ln;
	logic        zk_hit;
	logic [255:0] zl_rdata, zl_wdata, zc_wd;
	logic [31:0] zl_wbe, zc_wbe;
	logic        z_nrd;
	te_zc #(.IB(`Z_CACHE_IB)) zc (.clk, .rst, .r_n(z_rn), .r_na(z_ra_full[24:1]), .r_adv(pu), .q(z_q), .r_stall(zr_stall),
		.w_n(z_wn), .w_na(z_wa[24:1]), .w_adv(pe), .wd(z_wd), .w_stall(zw_stall), .fwd(z_fwd), .more(z_more), .more2(z_more2), .nr_v(z_nv), .nr_ln(z_naddr[24:5]), .flush(c_flush), .flushed(zc_flushed),
		.nrd(z_nrd), .l_rd(zl_rd), .l_ra(zl_ra), .l_rbusy(zl_rbusy), .l_ready(zl_ready), .l_rdata(zl_rdata),
		.l_we(zc_we), .l_wa(zc_wa), .l_wdata(zc_wd), .l_wbe(zc_wbe), .l_wfull(zl_wfull), .k_ln(zk_ln), .k_hit(zk_hit), .k_c(zk_c));

	// The fast clear: a line a clearing list fills with one value (all of a Z buffer but its edges) isn't written. A bit says so, in a map of the
	// 32 K lines from the Z base, and the Z cache takes such a line as that value without reading the SDRAM. A line written to the SDRAM clears its
	// bit, one partly written is first made whole with the value. The value's the first such line's; a reset or a new Z base clears the map (32 K
	// clocks: meanwhile no bit's set or used). Two copies of the map: the Z cache's look, and the clearing list's.
	logic        zk_walk, zk_cv, zk_we, zk_wd, zk_q, zk_sq, zk_in, zk_inq;
	logic [14:0] zk_wi, zk_wa;
	logic [15:0] zk_c;
	logic [31:0] zk_base;
	wire  [19:0] zk_d = zk_ln - db_zbase[24:5];
	te_ram #(.W(1), .AW(15)) zk_z (.clk, .we(zk_we), .wa(zk_wa), .wd(zk_wd), .re(1'b1), .ra(zk_d[14:0]), .rd(zk_q));
	always_ff @(posedge clk) zk_inq <= zk_d[19:15] == 5'd0;
`ifdef TE_NO_FASTCLEAR
	// (an experiment's build: no line is ever left to the map, every cleared line goes to the SDRAM; to tell on a board whether a
	// fault comes from the fast clear)
	assign zk_hit = 1'b0;
`else
	assign zk_hit = zk_q && zk_inq && !zk_walk;
`endif

	// a clearing list's line, the colour cache's four words of it: its bit looked at, then the bit set, or the line to the queue when the Z
	// cache isn't putting one there
	logic [255:0] sk_d;
	logic [31:0] sk_be;
	logic [24:5] sk_a;
	logic        sk_full, sk_look;
	wire  [19:0] sk_off = sk_a - db_zbase[24:5];
	wire         sk_in = sk_off[19:15] == 5'd0;
	te_ram #(.W(1), .AW(15)) zk_s (.clk, .we(zk_we), .wa(zk_wa), .wd(zk_wd), .re(1'b1), .ra(sk_off[14:0]), .rd(zk_sq));
	logic        sk_one;                // one value all through
	always_comb
	begin
		sk_one = sk_be == 32'hffffffff;
		for (int i = 1; i < 16; i++) if (sk_d[16 * i +: 16] != sk_d[15:0]) sk_one = 1'b0;
	end
`ifdef TE_NO_FASTCLEAR
	wire         sk_fast = 1'b0;
	wire         sk_old = 1'b0;
`else
	wire         sk_fast = sk_one && sk_in && !zk_walk && (!zk_cv || sk_d[15:0] == zk_c);
	wire         sk_old = zk_sq && sk_in && !zk_walk;  // (the line's the value: what isn't written here is that)
`endif
	logic [255:0] sk_m;
	always_comb for (int i = 0; i < 32; i++) sk_m[8 * i +: 8] = sk_be[i] ? sk_d[8 * i +: 8] : i[0] ? zk_c[15:8] : zk_c[7:0];
	wire         sk_go = sk_full && !sk_look && !zc_we && (sk_fast || !zl_wfull);
	assign sink_wait = sk_full;
	wire  [19:0] zc_off = zc_wa - db_zbase[24:5];
	always_ff @(posedge clk)
	begin
		zk_we <= 1'b0;
		if (rst) begin sk_full <= 1'b0; sk_look <= 1'b0; zk_walk <= 1'b1; zk_wi <= 15'd0; zk_cv <= 1'b0; zk_base <= db_zbase; end
		else
		begin
			sk_look <= 1'b0;
			if (cc_sink && !sk_full)
			begin
				sk_d[64 * cm_a[4:3] +: 64] <= cm_wd;
				sk_be <= (cm_a[4:3] == 2'd0 ? 32'h0 : sk_be) | (32'(cm_be) << {cm_a[4:3], 3'b000});
				sk_a <= cm_a[24:5];
				if (cm_a[4:3] == 2'd3) begin sk_full <= 1'b1; sk_look <= 1'b1; end
			end
			if (sk_go) sk_full <= 1'b0;
			// the map's one write a clock: the walk, a line the Z cache puts out, a clearing list's line
			if (zk_walk)
			begin
				zk_we <= 1'b1; zk_wa <= zk_wi; zk_wd <= 1'b0;
				zk_wi <= zk_wi + 15'd1;
				if (zk_wi == 15'h7fff) zk_walk <= 1'b0;
			end
			else if (zc_we && !zl_wfull) begin zk_we <= zc_off[19:15] == 5'd0; zk_wa <= zc_off[14:0]; zk_wd <= 1'b0; end
			else if (sk_go && sk_in)
			begin
				zk_we <= 1'b1; zk_wa <= sk_off[14:0]; zk_wd <= sk_fast;
				if (sk_fast) begin zk_c <= sk_d[15:0]; zk_cv <= 1'b1; end
			end
			if (db_zbase != zk_base) begin zk_base <= db_zbase; zk_walk <= 1'b1; zk_wi <= 15'd0; zk_cv <= 1'b0; end
		end
	end
	assign zl_we = zc_we || (sk_go && !sk_fast);
	assign zl_wa = zc_we ? zc_wa : sk_a;
	assign zl_wdata = zc_we ? zc_wd : sk_old ? sk_m : sk_d;
	assign zl_wbe = zc_we ? zc_wbe : sk_old ? 32'hffffffff : sk_be;
	m2_zmem zmem (.clk, .rst, .clk_mem, .rd_late(sd_late), .ready(sd_ready),
		.l_rd(zl_rd), .l_ra(zl_ra), .l_rbusy(zl_rbusy), .l_ready(zl_ready), .l_rdata(zl_rdata),
		.l_we(zl_we), .l_wa(zl_wa), .l_wdata(zl_wdata), .l_wbe(zl_wbe), .l_wfull(zl_wfull), .idle(z_idle),
		.sd_a, .sd_ba, .sd_dqm, .sd_nras, .sd_ncas, .sd_nwe, .sd_dq_o, .sd_dq_oe, .sd_dq_i);
`else
	// here, in block RAM, which never waits
	logic        x_v;
	logic [27:3] x_a;
	logic [63:0] x_wd;
	logic [7:0]  x_be;
	always_ff @(posedge clk)
	begin
		x_v <= cc_sink;
		x_a <= cm_a[27:3]; x_wd <= cm_wd; x_be <= cm_be;
	end
	assign sink_wait = 1'b0;
	assign zr_stall = 1'b0;
	assign zc_flushed = 1'b1;
	te_z zb_ram (.clk, .rst, .z_base(db_zbase[27:13]), .x_v, .x_a, .x_wd, .x_be, .r_na(z_ra_full[27:1]), .r_adv(pu), .q(z_q),
		.w_n(z_wn), .w_na(z_wa[27:1]), .w_adv(pe), .wd(z_wd), .w_stall(zw_stall));
`endif
	te_cache cc (.clk, .rst, .sink_in(cc_sinks), .m_sink(cc_sink), .sink_wait, .r_n(c_rn), .r_na(c_ra[27:1]), .r_ns32(c_rs32), .r_adv(pe), .q(c_q), .r_stall(cr_stall),
		.w_n(c_wn), .w_na(c_wa[27:1]), .w_ns32(db_dctl[0]), .w_nfour(fc_q[74]), .w_adv(pe), .w_wait(c_wwait && cr_stall), .wd(c_wd), .be(c_wbe), .w_stall(cw_stall),
		.flush(c_flush), .flushed(cc_flushed), .s_n(cs_n), .s_na(cs_na), .d_n(cd_n), .d_na(cd_na), .m_req(c_req), .m_gnt(m_owned),
		.m_rd(cm_rd), .m_we(cm_we), .m_a(cm_a), .m_wd(cm_wd), .m_be(cm_be), .m_busy, .m_ready, .m_dout);

	// the port goes to one of them until it's finished. A write-back can outlast the pixels, so the list's fetches and a texture load take turns with them
	logic        m_other, lb_go;
	always_ff @(posedge clk)
		if (rst) m_owned <= 1'b0;
		else if (!m_owned)
		begin
			if (!m_other && !lb_go && c_req) m_owned <= 1'b1;
		end
		else if (!c_req) m_owned <= 1'b0;

	// the list's two lines, one for each value of address bit 5: while the engine's busy with what it has read and no pixel wants memory, the next line comes in
	logic [31:5] lb_tag [0:1];
	logic [31:5] lb_a, f_nx;
	logic [1:0]  lb_ok;
	logic        lb_rd, lb_wait, lb_inv, lb_dead, pf_need;
	logic [1:0]  lb_n;
	logic [31:0] mm_src;
	logic [27:0] mm_n;
	// a compressed load (BDA spec 6.8.8.1, as MAME's M2 driver has it): source bits, MSB first, from the source window, cx_n bits past
	// the pointer loaded; texels out, packed MSB first into whole words, in cx_out's low cx_on bits. A control byte a clock; texels two a
	// clock (a run's, and a string's of colours alone), as the chip (FZ-35S, tehw).
	// The source window: a 64-bit shift register (cx_acc), the older word on top, a word in as it is taken (first byte at the top),
	// its cx_n bits left at the foot. The compressed loader takes indexed and no-color types only (the M2 SDK's
	// documentation does not support literal formats in compressed textures): a literal source type or a literal destination is an unsupported mode, decoded as an index (below)
	logic        mm_cmp;
	logic [63:0] cx_acc;
	logic [63:0] cx_out;
	logic [6:0]  cx_n, cx_on;
	logic        cx_grp;                // in a control byte's texels
	logic        cx_str, cx_tr, cx_ssb, cx_have;
	logic [5:0]  cx_cbits;
	logic [3:0]  cx_ab;
	logic [6:0]  cx_cnt;
	logic [1:0]  cx_n0;                 // (rule LD-14) the control's count mod 4, a group of four passed, its byte lane, whether it ticks
	logic        cx_g1;
	logic [1:0]  cx_cl;
	logic        cx_tk;
	wire  [1:0]  cx_ph = cx_n0 - cx_cnt[1:0];   // (the next texel's place in its group of four)
	logic [31:0] cx_cnst, cx_val;
	logic        cx_pe;                 // a texel for the packer, two clocks after it's decoded (cx_pv)
	logic [1:0]  cx_fs;                 // the texel's field to read next: its ssb, alpha, then colour (a clock each, the first two if it has them)
	logic        cx_tssb;               // (what's been read of it)
	logic [14:0] cx_talpha;
	logic [31:0] cx_pv;
	logic        cx_p2;                 // two texels in it: a string's two, or a run's one twice
	logic        cx_e, cx_r2;           // the clock before: a texel (cx_v1) or two (cx_r2: cx_v2 the second)
	// (cx_v1, cx_v2: the bits read for it, the field as the extractor handed it on; the texel's value is made from them in the next
	// clock, with the decoder's context, which a clock that reads a colour field leaves as it is (no control byte, no step, no
	// alpha or SSB read in it). cx_cv: a colour read (else a run's texel again, cx_val, or an uncompressed piece); cx_t1, cx_t2:
	// rule LD-14's ticks; cx_tq: the constant's low bits for them. Timing only: the value's adder no longer follows the shift)
	logic [31:0] cx_v1, cx_v2;
	logic        cx_cv, cx_t1, cx_t2;
	logic [3:0]  cx_tq;
	// (a compressed load's count: a 24-bit down-counter, tested for 0 before each control byte (count 0 writes nothing), its control's
	// texels taken off as they are written, so a count that ends inside a control wraps to 2^24 - k and the decoder reads on until a
	// later control leaves exactly 0: FZ-35S fmtc4, fmtc5 hk_* / hz_*, fmtc6 h32x, fmtc7 h7_t64, fmtc11 h11_x2: rule LD-1)
	logic [23:0] cx_left;
	// an uncompressed load (BDA spec 6.8.2.8; TXTLDWIDTH, here tm_uvmax: the destination row's bits in 31:16, the source rows' stride in
	// bits in 15:0; the rows in tm_count; the first source bit TxtLdSrcBase and TXTLDCNTL 2:0): each row's bits from whole source words,
	// read from the word that holds its first bit (the bits before it dropped), up to 32 bits a clock through the source window, cx_k1 and the packer.
	// The destination's a whole word. The last word's bits after the load's end are those of the source word that holds the load's last
	// bit, at the same places (as the FZ-35S, tehw v8 page 3c); the word after it is kept
	logic        mm_unc;
	logic [27:0] ux_rows;               // rows to come after this one
	logic [15:0] ux_rem;                // this row's bits still to take
	logic [34:0] ux_sb;                 // the next row's first source bit (byte address, bit)
	logic [4:0]  ux_drop;               // bits before the row's first, in the first word read for it
	logic        ux_dp;                 // (that word not yet in)
	logic        ux_seek;               // the next row's source isn't where this one ended: the reader starts again at ux_sb
	logic        ux_end;                // the load's last bit taken
	logic [31:0] ux_aw;                 // the source word (MSB first) that holds the load's last bit
	logic [5:0]  cx_k1, cx_k2;          // an uncompressed piece's bits (1 to 32), with cx_v1 and with cx_pv
	wire  [6:0]  ux_k = ux_rem >= 16'd32 ? 7'd32 : 7'(ux_rem[5:0]);
	// (after each row the source pointer moves (SrcRowBits - DstRowBits) mod 2^16 bits past the bits read: a row's start is the last
	// one's plus SrcRowBits, plus 2^16 where SrcRowBits < DstRowBits. Bulldog ASIC Specification (1995) 6.8.8.1.2 p181 read as a 16-bit field; FZ-35S settle6b
	// U1 36 / 36: rule LD-U16)
	wire  [16:0] ux_adv = {tm_uvmax[15:0] < tm_uvmax[31:16], tm_uvmax[15:0]};
	logic [3:0]  vf_i;
	logic [4:0]  v_fl;                  // shaded, textured, perspective, new, replace
	// A point instruction (ID 4) is consumed with its vertices' fields (as a vertex instruction's, by its flags) and does nothing:
	// no pixel, no error, the list goes on (FZ-35S settle5 s7, 20 probes, junk in the coordinates' spare bits too: rule GC-POINT,
	// fitted; Bulldog ASIC Specification (1995) R1 8's one pixel a vertex refuted). v_pt: the instruction is one
	logic        v_pt;
	wire         f_shad = v_fl[0], f_text = v_fl[1], f_prsp = v_fl[2], f_new = v_fl[3], f_rm = v_fl[4];
	wire         v_have = vf_i < 4'd2 || (vf_i < 4'd6 ? f_shad : vf_i == 4'd6 ? f_prsp : f_text);
	wire  [31:0] f_a = gc_irp;
	wire         f_ok = lb_ok[f_a[5]] && lb_tag[f_a[5]] == f_a[31:5];
	wire         f_want = st == I_FETCH || st == I_REGS || (st == V_FIELD && vf_i != 4'd9 && v_have);
	wire         pf_st = (st >= V_NEXT && st <= E_START) || st == I_FETCH || st == I_REGS || st == I_REGW;
	// (the lines' eight words: in the logic's small memory, read in the clock of the address, not 512 flip-flops)
	wire  [63:0] f_w64;
	te_mlab #(.W(64), .AW(3)) lb (.clk, .we(!rst && lb_wait && m_ready), .wa({lb_a[5], lb_n}), .wd(m_dout), .ra(f_a[5:3]), .rd(f_w64));
	wire  [31:0] f_raw = f_a[2] ? f_w64[63:32] : f_w64[31:0];
	wire  [31:0] f_w = {f_raw[7:0], f_raw[15:8], f_raw[23:16], f_raw[31:24]};

	// a texture load streams: lines asked for ahead of what's taken, a word a clock when they keep up. A beat's readable the clock after next
	logic [26:0] ms_a;
	logic [28:0] ms_left;               // bytes still to ask for, from the first line's start
	logic        ms_more;               // some (ms_left above 0: set with it, so the memory request doesn't wait on the compare)
	logic [4:0]  ms_req, ms_wp, ms_wpd, ms_rp;
	logic [1:0]  ms_skip;               // beats of the first line before the source
	// (TxtCount is 24 bits, bits 24-27 ignored: FZ-35S settle3 C24, rule LD-C24)
	wire [23:0]  tm_cnt = tm_count[23:0];
	wire [28:0]  ml_ld = 29'(tm_cnt) + 29'(tm_src[4:0]);
	wire [4:0]   ms_out = ms_req - ms_rp;
	wire         ms_rd = st == T_MM && ms_more && ms_out <= 5'd12 && !m_owned;   // (a write-back asking waits for the load: m_other)
	wire         ms_have = ms_wpd != ms_rp;
	// a compressed load's destination texel: colour (an index, or three literal components), alpha, SSB, as the texture memory holds them
	wire  [5:0]  cx_dcb = tm_exp[10] ? (tm_exp[12] ? 6'(tm_exp[3:0]) * 6'd3 : 6'(tm_exp[3:0])) : 6'd0;
	wire  [3:0]  cx_dab = tm_exp[11] ? tm_exp[7:4] : 4'd0;
	wire         cx_dsb = tm_exp[9];
	wire  [5:0]  cx_dbits = cx_dcb + 6'(cx_dab) + 6'(cx_dsb);
	// (a compressed or uncompressed load takes the next word while the window has room for it: 32 bits or fewer left)
	wire         ms_tka = st == T_MM && mm_n != 28'd0 && ms_have;
	wire         ms_tkc = cx_n <= 7'd32 && !(mm_unc && (ux_seek || ux_end));
	wire         ms_take = ms_tka && (!(mm_cmp || mm_unc) || ms_tkc);
	// (ux_seek and ux_end count in an uncompressed load only; both reset. A build that never cleared them (no reset) had Quartus
	// start them at 1: tested bare here, ux_seek kept every compressed load from taking a word, the list never ended and Battle
	// Tryst hung at its select screen)
	// (a whole word in one clock, when source and place are in step and it's the texture memory)
	wire         ms_two = ms_skip == 2'd0 && !mm_pip && !mm_cmp && !mm_unc && mm_src[2:0] == 3'd0 && !mm_dst[2] && mm_n >= 28'd8;
	wire         ms_pop = ms_take && (ms_skip != 2'd0 || mm_src[2] || ms_two);
	wire [4:0]   ms_rn = ms_rp + 5'(ms_pop);
	logic [63:0] ms_q;
	// (a word that comes while the color cache has the port is the cache's: a line it asked for ahead of pixels that have since gone)
	wire         ms_in = m_ready && !m_owned;
	te_ram #(.W(64), .AW(4)) ms_f (.clk, .we(st == T_MM && ms_in), .wa(ms_wp[3:0]), .wd(m_dout), .re(1'b1), .ra(ms_rn[3:0]), .rd(ms_q));
	wire [31:0]  ms_raw = mm_src[2] ? ms_q[63:32] : ms_q[31:0];
	// A decoded texel's colour field (hc: the texel has colour bits v): its index plus the constant's bits 7:0 (the constant's alone
	// without colour bits). (A literal type or destination, unsupported: its widths (three components) are kept, so the stream is
	// read in step and the load ends by TXTCOUNT like any other, but its color bits are taken as one index: no literal expansion)
	// Rule LD-14 (tick2): an I8 source into an index of 4 bits or fewer (indexed, not transparent) writes the constant's index
	// (bits 7:0, masked) in place of some texels of each control: in groups of four from texel 0, a string whose control byte
	// was at byte lane 0 the first two of every group after the first that has 2 or more texels from its start; otherwise the
	// last two of every whole group (FZ-35S, fmtc9 n9t 1,162 + n9r 22,247 texels, 0 misses; UNIT_RESULTS
	// s5 rule 14)
	// (a texel at place i of its group, g1: after the first group, c: texels left with it; 2 or more left from the group's start
	// for the first pair, a whole group for the last pair)
	function automatic logic cx_tick(input logic [1:0] i, input logic g1, input logic [6:0] c);
		if (!cx_tk || mm_unc) return 1'b0;
		if (cx_str && cx_cl == 2'd0) return g1 && !i[1] && (i[0] || c >= 7'd2);
		return i[1] && (i[0] || c >= 7'd2);
	endfunction
	// (only an index of 4 bits or fewer ticks: the low four bits are all it changes)
	// (c: the constant's low four bits, as the control the texel came from had them)
	function automatic logic [31:0] cx_tv(input logic [31:0] v, input logic t, input logic [3:0] c);
		logic [3:0] m;
		m = 4'((5'd1 << cx_dcb[2:0]) - 5'd1);
		return t ? {v[31:4], (v[3:0] & ~m) | (c & m)} : v;
	endfunction
	// (one adder: the index plus the constant's bits 7:0)
	function automatic logic [31:0] cx_map(input logic [31:0] v, input logic hc);
		return (hc ? v : 32'd0) + 32'(cx_cnst[7:0]);
	endfunction
	// (a control byte's type fields: colour bits and rule LD-14's tick, worked out ahead for the four types from their registers,
	// the byte's bits 7:6 picking one. Timing only)
	function automatic logic [5:0] cx_cbf(input logic [15:0] t);
		return t[10] ? (t[12] ? 6'(t[3:0]) * 6'd3 : 6'(t[3:0])) : 6'd0;
	endfunction
	function automatic logic cx_tkf(input logic [15:0] t);
		return tm_exp[3:0] <= 4'd4 && !t[8] && t[10] && t[3:0] == 4'd8;
	endfunction
	wire  [3:0][5:0] cx_cbt = {cx_cbf(tm_st23[31:16]), cx_cbf(tm_st23[15:0]), cx_cbf(tm_st01[31:16]), cx_cbf(tm_st01[15:0])};
	wire  [3:0]      cx_tkt = {cx_tkf(tm_st23[31:16]), cx_tkf(tm_st23[15:0]), cx_tkf(tm_st01[31:16]), cx_tkf(tm_st01[15:0])};
	// a source not on a word boundary: each word out is the end of one read and the start of the next (the first byte's in bits 7:0)
	logic        ms_arm;
	logic [31:0] ms_prev;
	logic [31:0] ms_w;
	// MMDMA and PIP loads from source byte k = 1..3: ceil((k + n) / 4) aligned reads, max(reads - 1, 1) words written, each the four
	// source bytes from src + 4i on; with one read only, that read rotated left by k bytes (the shifter with the word as its own
	// previous one: mm_one). FZ-35S settle3 M1, settle6b m1 / P6: rules LD-M1, LD-P6
	logic        mm_one;
	wire  [24:0] mm_kn = 25'(tm_cnt) + 25'(tm_src[1:0]);
	wire  [24:0] mm_kn1 = mm_kn - 25'd1;
	// A count-0 load makes one fetch: from a 32-byte-aligned source the whole line, else one word through the shifter (FZ-35S settle7
	// pz7, settle8 61 cells: rule LD-LINE; Bulldog ASIC Specification (1995) 6.8.2.8.3, a count of 0 meaning no fetch, refuted). In
	// every build: the arcade boards have the same chip
	localparam bit LDLINE = 1'b1;
	wire         mm_z = tm_cnt == 24'd0;
	wire  [27:0] mm_nw = mm_z ? (LDLINE ? (tm_src[4:0] == 5'd0 ? 28'd32 : 28'd4) : 28'd0)
		: tm_src[1:0] == 2'd0 ? 28'(tm_cnt) : mm_kn <= 25'd4 ? 28'd4 : 28'({mm_kn1[24:2], 2'b00});
	wire  [31:0] ms_pv = ms_arm ? ms_raw : ms_prev;
	// LdMode 1 (MMDMA) with the Compressed bit, n = TxtCount >= 32: a raw copy from the source, the first 32-byte line always fetched,
	// then one more line per N counts, N = the texel count of the final control of the last LdMode-0 compressed load (kept across
	// programs and TE resets: lcn_n, no reset). Rule LCN: m = n - 32; G = max(1, ceil(m / N)); r = m - N (G - 1); e = ceil((r - 2N) /
	// 4) mod 8, 0 read as 8; T = 32 G + 4 e; copied bytes T - p (p = source mod 32). FZ-35S settle7-settle11, 1,286 cells: rule LD-LCN.
	// Bulldog ASIC Specification (1995) 6.8.2.8.1 (the bit used only with LdMode 0) refuted. OPEN, so as before (n bytes): n 17 .. 31, N 34 and up, n = N
	// (the chip ran away), a source not word aligned. N's power-on value is NOT measured: 32 is a GUESS (chosen as
	// the measured cases give a plain copy there). Every build with
	// the compressed loader (TE_COMPRESSED)
	localparam bit LDLCN = TXCOMP;
	// (held as N ^ 32, so the power-on 0 of a register without reset reads N = 32: the guess above)
	logic [6:0]  lcn_x;
	wire  [6:0]  lcn_n = lcn_x ^ 7'd32;
	// The circuit: the count is ms_left, the fetch's own down-counter, loaded with n + p as for every load and reduced as each
	// 32-byte line is asked for: by 33 + p at the first line (it then holds c - 1, c = the count less 32), then by N at each further
	// line while c > N (ml_dn not negative). The line asked for when c <= N is the last; it ends at the 3-bit word position
	// e = ceil((c - 2N) / 4) mod 8, 0 read as 8, from c - 1's low 5 bits. The bytes each line gives (32 - p, 32, 4e at the last)
	// go onto mm_n as the line is asked for. No divider, no multiplier, no second count (lc_on: this load is one, lc_f: its first
	// line asked for)
	logic        lc_on, lc_f;
	wire  [6:0]  lc_op = !lc_f ? {2'b01, tm_src[4:2], 2'b01} : lcn_n;           // (33 + p: the source word aligned)
	wire [28:0]  ml_dn = ms_left - (LDLCN && lc_on ? 29'(lc_op) : 29'd32);
	wire  [3:0]  lc_x = ms_left[4:1] - lcn_n[3:0] + 4'd2;                        // (((c - 1) - 2N + 4) mod 32) / 2
	wire  [3:0]  lc_w = !lc_f ? 4'd8 - {1'b0, tm_src[4:2]} : !ml_dn[28] ? 4'd8 : {lc_x[3:1] == 3'd0, lc_x[3:1]};   // (words)
	wire         lc_ev = LDLCN && lc_on && ms_rd && !m_busy;
`ifdef VERILATOR
	always_ff @(posedge clk) if (!(LDLCN && lc_on) && ms_more != (!ms_left[28] && ms_left != 29'd0)) $display("TE ms_more wrong");
`endif
	// (mm_n's one adder: a word or two written, and the bytes of a line asked for in an LCN load; the builds without LCN keep
	// the plain count)
	wire         ms_wr = ms_take && ms_skip == 2'd0 && !(ms_arm && !mm_one) && !(mm_cmp || mm_unc);
	wire  [4:0]  mm_ow = (lc_ev ? {1'b0, lc_w} : 5'd0) - (ms_wr || !lc_ev ? (ms_two ? 5'd2 : 5'd1) : 5'd0);
	wire [27:0]  mm_nx = !LDLCN ? (ms_two ? mm_n - 28'd8 : mm_n < 28'd4 ? 28'd0 : mm_n - 28'd4)
		: ms_wr && !ms_two && !lc_ev && mm_n < 28'd4 ? 28'd0 : mm_n + {{21{mm_ow[4]}}, mm_ow, 2'b00};
	wire         cx_word = ms_take && ms_skip == 2'd0 && !ms_arm && (mm_cmp || mm_unc);      // a word for the decoder this clock
	always_comb
		case (mm_src[1:0])
			2'd1: ms_w = {ms_raw[7:0], ms_pv[31:8]};
			2'd2: ms_w = {ms_raw[15:0], ms_pv[31:16]};
			2'd3: ms_w = {ms_raw[23:0], ms_pv[31:24]};
			default: ms_w = ms_raw;
		endcase

	assign m_other = lb_rd || lb_wait || st == T_MM;
	// (the list goes before the caches' write-backs, between their lines)
	assign lb_go = !lb_rd && !lb_wait && !m_owned && !lb_inv && ((f_want && !f_ok) || (pf_need && pf_st));
	assign m_rd = lb_rd || cm_rd || ms_rd;
	assign m_we = cm_we;
	assign m_a = ms_rd ? {ms_a, 2'b00} : lb_rd ? {lb_a, 2'b00} : cm_a;
	assign m_wd = cm_wd;
	assign m_be = cm_be;

	always_ff @(posedge clk)
		if (rst) begin lb_ok <= 2'b00; lb_rd <= 1'b0; lb_wait <= 1'b0; lb_dead <= 1'b0; pf_need <= 1'b0; end
		else
		begin
			f_nx <= f_a[31:5] + 27'd1;
			pf_need <= !lb_rd && !lb_wait && f_ok && f_nx[5] != f_a[5] && !(lb_ok[f_nx[5]] && lb_tag[f_nx[5]] == f_nx);
			if (lb_inv)
			begin
				lb_ok <= 2'b00;
				lb_dead <= lb_rd || lb_wait;
			end
			else if (lb_go)
			begin
				if (f_want && !f_ok) begin lb_rd <= 1'b1; lb_ok[f_a[5]] <= 1'b0; lb_a <= f_a[31:5]; lb_dead <= 1'b0; end
				else begin lb_rd <= 1'b1; lb_ok[f_nx[5]] <= 1'b0; lb_a <= f_nx; lb_dead <= 1'b0; end
			end
			if (lb_rd && !m_busy) begin lb_rd <= 1'b0; lb_wait <= 1'b1; lb_n <= 2'd0; lb_tag[lb_a[5]] <= lb_a; end
			if (lb_wait && m_ready)
			begin
				lb_n <= lb_n + 2'd1;
				if (lb_n == 2'd3) begin lb_wait <= 1'b0; if (!lb_dead && !lb_inv) lb_ok[lb_a[5]] <= 1'b1; end
			end
		end

	// ---- floats ------------------------------------------------------------------------------------------------------------
	logic [31:0] fa, fb, fadd_r, fmul_r;
	logic [31:0] fa2, fb2;              // (the adder's own operands: S_JOB asks the adder and the multiplier in the same clock)
	logic        fsub;
	te_fadd fadd (.clk, .a(fa2), .b(fb2), .sub(fsub), .r(fadd_r));
	te_fmul fmul (.clk, .a(fa), .b(fb), .r(fmul_r));

	function automatic logic [31:0] ftrunc(input logic [31:0] f);
		// toward zero, to a whole number
		logic [7:0] e;
		logic [31:0] m;
		e = f[30:23];
		if (e < 8'd127) return 32'h0;
		if (e >= 8'd150) return f;
		m = 32'hffffffff << (8'd150 - e);
		return f & m;
	endfunction
	// The set-up's x, y: TRUNC toward 0, nothing cut: the sort, the deltas, the area, the scan direction and the x steps work on
	// the true values, to +-16384 and past it (16 bits; |v| >= 32768 gives 0 as before, OPEN), Bulldog ASIC Specification (1995) 6.9.5.1-6.9.5.7
	// pp203-205; FZ-35S holes neg3 / far / far2, holes9 (set-up cuts lost 81 / 88 cells), holes18 fb / fb2 / fx / fy / fd: rule
	// SU-S1. Table 6.9.7's "11.13" read as a cut is refuted. Before: 14 bits, 0 from 8192 on
	function automatic logic signed [15:0] ftoi(input logic [31:0] f);
		logic [7:0] e;
		logic [23:0] m;
		logic [15:0] v;
		e = f[30:23];
		m = {1'b1, f[22:0]};
		if (e < 8'd127 || e >= 8'd142) return 16'sh0;
		v = 16'(m >> (8'd150 - e));
		return f[31] ? -$signed(v) : $signed(v);
	endfunction
	function automatic logic [31:0] utof(input logic neg, input logic [33:0] u);
		// a sign and magnitude's (not 0); exact below 2^24, then to nearest, ties to even
		logic [33:0] s;
		logic [5:0] n;
		logic [24:0] m;
		logic [7:0] e;
		logic rnd;
		n = 6'd0;
		for (int b = 0; b < 34; b++) if (u[b]) n = 6'(b);
		s = u << (6'd33 - n);
		rnd = s[9] && (s[10] || s[8:0] != 9'd0);
		m = {1'b0, s[33:10]} + 25'(rnd);
		e = 8'd127 + 8'(n);
		if (m[24]) begin e = e + 8'd1; m = m >> 1; end
		return {neg, e, m[22:0]};
	endfunction

	// ---- vertices: 3 of 16: 2-5 r g b a (scaled, whole), 6 w, 7 uw, 8 vw. X, Y and W's exponent are registers --------------
	logic        vw_e;
	logic [5:0]  vw_a, vr_a;
	logic [31:0] vw_d, vr_q;
	ppc_ram_s #(.W(32), .AW(6)) vram (.clk, .we(vw_e), .wa(vw_a), .wd(vw_d), .ra(vr_a), .rd(vr_q));
	// (CPURD: the slots as the CPU reads them, each word as vram's in TE floating point: IEEE bit 29 dropped (the internal float already
	// holds exponent bit 6 as its inverse there, rule SU-F0), the leading 1 shown in bit 23 unless the value is 0)
	te_ram #(.W(32), .AW(6)) sv_ram (.clk, .we(vw_e), .wa(vw_a), .wd({vw_d[31:30], vw_d[28:23], vw_d[30:23] != 8'd0, vw_d[22:0]}),
		.re(1'b1), .ra(pre_a[7:2]), .rd(sv_q));
	logic signed [15:0] xi [0:2];
	logic signed [15:0] yi [0:2];
	logic [7:0]  wexp [0:2];

	logic [15:0] vn;
	logic [2:0]  tsort;
	logic [1:0]  vcnt, vslot;
	assign       cpu_vs = {vcnt, tsort};     // (Vertex State, 0x42100: VCNT 4:3, TSORT 2:0; privprobe 2c 0x19)
	logic [31:0] fw_q;
	logic        vf_v;
	logic        vf_s;                  // (the field goes in from its slot, vr_q: a colour without SHAD, rule SU-M255)
	logic [3:0]  vf_d;
	logic [3:0]  vm_v, vm_c;
	logic [5:0]  vm_a [0:3];

	// ---- the triangle ------------------------------------------------------------------------------------------------------
	// The setup works out the next triangle while this one's walked: what it hands the walk is copied when the walk starts (E_START), the
	// setup's own in e_s, dx_s, sl_s and the rest, the walk's in e_v, ddx, slope and wk_*
	val_t        e_s [0:6];             // the edge's, as set up
	val_t        dx_s [0:6];
	val_t        sl_s [0:6];
	val_t        e_v [0:6];             // the edge's, walked
	val_t        ddx [0:6];
	val_t        slope [0:6];
	val_t        s_v [0:6];             // the pixel's
	logic signed [15:0] x1, x2, x3, y1, y2, y3;
	logic [1:0]  v_top, v_mid, v_bot;
	logic [1:0]  wrange;
	logic signed [34:0] aria;
	logic [33:0] ar_u;                      // |aria|, and its sign, for its float a clock later
	logic        ar_n;
	logic        scan_lr;
	logic        w_on;                  // a triangle's being walked
	logic signed [13:0] wk_x2, wk_xst1, wk_xstl, wk_xys1, wk_xysl, wk_dy1, wk_dyl;
	logic [10:0] wk_y2, wk_y3;          // (|y2|, |y3| mod 2048: the row counter's compares, rule EW-W3)
	logic        wk_lr, wk_flat, wk_still;
	logic        wk_side;               // (the short side is the second: a flat top, or past the switch; it switches once)
	logic        wk_skip;               // (the next span is a pointed top's apex row: not sent, rule EW-W5)
	logic [1:0]  wk_wr;
`ifdef Z_SDRAM
	assign       z_fwd = wk_lr;
`endif
	logic [31:0] fa_aria;
	logic signed [16:0] fc_c;
	logic signed [16:0] xstep0, xstep1, xstepl;
	logic signed [13:0] dy0, dy1, dyl;
	logic signed [13:0] xys0, xys1, xysl;
	logic [2:0]  fc_i;
	wire signed [16:0] x12 = 17'(x1) - 17'(x2), x23 = 17'(x2) - 17'(x3), x31 = 17'(x3) - 17'(x1);
	wire signed [16:0] y12 = 17'(y1) - 17'(y2), y23 = 17'(y2) - 17'(y3), y31 = 17'(y3) - 17'(y1);
	// The walker's integer fields are sign and magnitude: xystep and dy reach it as sign + (|v| mod 2048) (Bulldog ASIC Specification (1995) table 6.9.8:
	// s12.0, bit 8 always 0; FZ-35S holes far / far2, holes9: rule SU-S3); its row counter and x starts take |v| (6.2.4: rules
	// EW-W3, EW-W4)
	// (-(|v| mod 2048) for a negative v is (v mod 2048) - 2048, or 0: no adder)
	function automatic logic signed [13:0] sm11(input logic signed [17:0] v);
		if (v >= 0) return $signed({3'b000, v[10:0]});
		return v[10:0] == 11'd0 ? 14'sd0 : $signed({3'b111, v[10:0]});
	endfunction
	function automatic logic [10:0] mag11(input logic signed [15:0] v);
		return v < 0 ? 11'(-v) : 11'(v);
	endfunction
	// (the walker's x accumulators keep 14 bits: only the span ends' 11 are used)
	function automatic logic signed [13:0] mag14(input logic signed [15:0] v);
		return v < 0 ? 14'(-v) : 14'(v);
	endfunction

	// a multiplier for the setup's products, one for the walk's rows': two clocks
	logic signed [17:0] mx_a, mx_b, mw_a, mw_b;
	logic signed [35:0] mx_r, mw_r;
	always_ff @(posedge clk) begin mx_r <= mx_a * mx_b; mw_r <= mw_a * mw_b; end
	logic [3:0]  ss, wss;

	// whole-number divide
	logic [15:0] dv_n, dv_d, dv_q;
	logic [16:0] dv_r;
	logic [3:0]  dv_i;
	logic [1:0]  div_i;
	logic signed [16:0] dv_nm, dv_dn;
	logic        dv_flr;
	wire  [15:0] dv_nabs = dv_nm < 0 ? 16'(-dv_nm) : 16'(dv_nm);
	always_comb
		case (div_i)
			2'd0: begin dv_nm = -x12; dv_dn = y12; dv_flr = !scan_lr; end
			2'd1: begin dv_nm = -x23; dv_dn = y23; dv_flr = !scan_lr; end
			default: begin dv_nm = x31; dv_dn = y31; dv_flr = scan_lr; end
		endcase

	// 1 / aria
	logic [26:0] fd_q;
	logic [25:0] fd_r;
	logic [4:0]  fd_i;
	logic        fd_run;
	wire  [25:0] fd_m = {2'b01, fa_aria[22:0], 1'b0} >> 1;
	wire         fd_ge = fd_r >= fd_m;
	// (it runs on beside the rest of the set-up, and its float goes into the memory in a clock no one else writes it: fd_pend
	// till then. S_JOB reads it first in its third round)
	logic        fd_pend;
	logic [31:0] fd_res;
	always_comb
	begin
		logic [7:0] e;
		logic [24:0] mt;
		if (fd_q[26])
		begin
			e = 8'd254 - fa_aria[30:23];
			mt = 25'h0800000;
		end
		else
		begin
			e = 8'd253 - fa_aria[30:23];
			mt = {1'b0, fd_q[25:2]} + 25'(fd_q[1] && (fd_q[2] || fd_q[0] || fd_r != 26'd0));
			if (mt[24]) begin e = e + 8'd1; mt = 25'h0800000; end
		end
		fd_res = {fa_aria[31], e, mt[22:0]};
	end
	// (fc0-5 are converted during the divides, fc_run; fc6, xstepl, in S_XYS)
	logic        fc_run;
	// One integer-to-float converter for both: 1/area's input {ar_n, ar_u} while st == S_AR (fa_aria's only clock), else fc_c's sign
	// and magnitude. fc_f is used only with fc_run (set in S_AR's last clock, 7 clocks long, over by the next S_AR) and in S_XYS,
	// never in S_AR; a choice on fc_run would be wrong in S_XYS. fc_c = 0 gives 0 (utof of 0 would give 1.0; the area is never 0 here)
	wire         cv_ar = st == S_AR;
	wire  [16:0] fc_m = fc_c < 0 ? 17'(-fc_c) : 17'(fc_c);
	wire  [31:0] cv_f = utof(cv_ar ? ar_n : fc_c < 0, cv_ar ? ar_u : 34'(fc_m));
	wire  [31:0] fc_f = fc_c == 17'sd0 ? 32'h0 : cv_f;

	// an attribute. The scan runs by itself from S_AR on, beside the divides, S_XYS and fc0-6 (it uses none of theirs: the
	// vertices' memory, the float-to-fixed path, at_*), and S_ATTR waits for it: SC_ATTR with at_i 7 is done
	localparam logic [2:0] SC_ATTR = 3'd0, SC_Q1 = 3'd1, SC_Q2 = 3'd2, SC_Q3 = 3'd3, SC_Q4 = 3'd4, SC_OP = 3'd5, SC_FX1 = 3'd6, SC_IDLE = 3'd7;
	logic [2:0]  sc;
	logic [3:0]  fz;                    // (a shaded flat colour's zero slopes, noted before the area test: SC_OP)
	logic [2:0]  at_i;
	logic [31:0] q1f, q2f, q3f;
	function automatic logic [3:0] af(input logic [2:0] i);
		case (i)
			3'd0: return 4'd2;
			3'd1: return 4'd3;
			3'd2: return 4'd4;
			3'd3: return 4'd5;
			3'd4: return 4'd7;
			3'd5: return 4'd8;
			default: return 4'd6;
		endcase
	endfunction
	// (U/W and V/W from the vertices' slots even when the vertices don't bring them, lookup on or off: see V_FIELD; W the same:
	// a vertex without PRSP keeps its slot's W, and the divide, the range and Z use the kept W (FZ-35S holes4 wtex / wtexg / wz,
	// holes6 wz6, settle2 SW: rule SU-WSLOT). A colour is read from the slots too: without SHAD for its start only (SC_OP).
	// (W's set-up is skipped, as before, where nothing can use it: no PRSP, PERSPECTIVEOFF, no Z test or write)
	wire         at_have = at_i != 3'd6 || f_prsp || !es_cntl[2] || db_user[10] || db_user[9];
	// (Quartus 17 dies elaborating a case inside a function inside a cast, so no case here)
	wire signed [5:0] af_w = wrange == 2'd0 ? 6'sd0 : wrange == 2'd1 ? -6'sd3 : wrange == 2'd2 ? -6'sd6 : -6'sd9;
	function automatic logic signed [5:0] af_bits(input logic [2:0] i);
		return i < 3'd4 ? 6'sd8 : i < 3'd6 ? af_w + 6'sd10 : af_w;
	endfunction

	// The slopes (calculate_slope), in C's order wherever the order shows:
	//   P1 = q1 * fc0   P2 = q2 * fc1   S1 = P1 + P2   P3 = q3 * fc2   detx = S1 + P3
	//   P4 = q1 * fc3   P5 = q2 * fc4   S2 = P4 + P5   P6 = q3 * fc5   dety = S2 + P6
	//   P7 = fc6 * detx   S3 = P7 - dety   slope = S3 * iaria   ddx = detx * iaria
	// The multiplier and the adder are pipelines with their own operands, asked in the same clock as the chip's set-up engine asks
	// its FLP ADD and FLP MULT (Bulldog ASIC Specification (1995) 6.9, 6.9.6): an attribute starts every 10 clocks, three under way (j_a[0..2], a round
	// each), a schedule that repeats (setup-scope sched3.py). A product's in fmul_r 4 clocks after it's asked for, a sum in fadd_r
	// 5. The adder's operands come straight from those (fa2, fb2 taken the clock a result shows, held till the sum's asked); the
	// multiplier's from the vertices' memory, the memory of fc0-6 and iaria (rf_b), detx (rf_a: the one value written, read 3
	// clocks after its result) and fadd_r. Each value is the same op on the same operands as before: only when it comes moves.
	//   t (from the attribute's start)  0 P1  1 P2  2 P4  3 P5  6 P3  7 P6  5 S1  7 S2  10 detx  13 dety  15 P7  18 ddx  19 S3  24 slope
	logic [3:0]  j_m;
	logic [2:0]  j_v;
	logic [2:0]  j_a [0:2];
	logic [6:0]  at_mask;
	logic        rf_we;
	logic [6:0]  rf_wa, ra_a, ra_b;
	logic [31:0] rf_wd, rfa_q, rfb_q;
	function automatic logic [6:0] rf_ad(input logic [2:0] i, input logic [4:0] t);
		return t[4] ? {3'd7, t[3:0]} : {i, t[3:0]};
	endfunction
	ppc_ram #(.W(32), .AW(7)) rf_a (.clk, .we(rf_we), .wa(rf_wa), .wd(rf_wd), .ra(ra_a), .rd(rfa_q));
	ppc_ram #(.W(32), .AW(7)) rf_b (.clk, .we(rf_we), .wa(rf_wa), .wd(rf_wd), .ra(ra_b), .rd(rfb_q));
	always_comb
	begin
		ra_a = 7'd0; ra_b = 7'd0;
		// (a read the clock before the op: fc0-6 and iaria are the triangle's, slot 7; detx the attribute's own, slot 9)
		case (j_m)
			4'd9: ra_b = rf_ad(3'd0, 5'd16);                 // fc0 for P1
			4'd0: ra_b = rf_ad(3'd0, 5'd17);                 // fc1 for P2
			4'd1: ra_b = rf_ad(3'd0, 5'd19);                 // fc3 for P4
			4'd2: ra_b = rf_ad(3'd0, 5'd20);                 // fc4 for P5
			4'd3: ra_b = rf_ad(3'd0, 5'd23);                 // iaria for slope
			4'd4: ra_b = rf_ad(3'd0, 5'd22);                 // fc6 for P7
			4'd5: ra_b = rf_ad(3'd0, 5'd18);                 // fc2 for P3
			4'd6: ra_b = rf_ad(3'd0, 5'd21);                 // fc5 for P6
			4'd7: begin ra_a = rf_ad(j_a[1], 5'd9); ra_b = rf_ad(3'd0, 5'd23); end   // detx, iaria for ddx
			default: ;
		endcase
	end
	logic [2:0]  j_nx;
	always_comb
	begin
		j_nx = 3'd6;
		for (int i = 5; i >= 0; i--) if (at_mask[i]) j_nx = 3'(i);
	end

	// ieee754_to_tefix: |f| * 2^(23 - bits), to nearest, modulo 2^24, with f's sign; a colour then >> 4
	logic [31:0] fx_f;
	logic signed [10:0] fx_sh;
	logic [1:0]  fx_to;                 // the value after this one's fx_o: 0 a slope, 1 ddx, 2 the edge's, 3 none
	logic [2:0]  fx_at;
	val_t        fx_o;
	always_comb
	begin
		logic [47:0] v;
		logic [24:0] r;
		logic signed [26:0] s;
		v = 48'd0;
		r = 25'd0;
		// (u/w and v/w to 2^25, 4096 texels: the chip's windows at 2048 and 3072, FZ-35S RESULTS_05.md section 1; the rest to 2^24)
		if (fx_f[30:23] != 8'd0 && fx_sh < (fx_at == 3'(A_UW) || fx_at == 3'(A_VW) ? 11'sd25 : 11'sd24) && fx_sh >= -11'sd25)
		begin
			if (fx_sh >= 0)
			begin
				v = 48'({1'b1, fx_f[22:0]}) << fx_sh[4:0];
				r = v[24:0];
			end
			else
			begin
				v = {1'b1, fx_f[22:0], 24'h0} >> 5'(-fx_sh);
				r = 25'(v[47:24]) + 25'(v[23] && (v[24] || v[22:0] != 23'h0));
			end
		end
		// 1/w's fields are s1.23 in sign and magnitude: a 24-bit magnitude, |f| modulo 2.0, so a slope or d/dx of 2.0 or more a row /
		// pixel loses its 2.0 bit (Bulldog ASIC Specification (1995) table 6.9.8; FZ-35S, algs x4z1 / x4t, algs2 w2z1, algs4 sdz1 /
		// sdz2 / sdt: rows EW-WS, SW-SD, SU-F1; before, r kept bit 24 here and the edge register stepped by the wrong multiple of 2.0)
		if (fx_at == 3'(A_W)) r[24] = 1'b0;
		// a colour field is s9.11 in sign and magnitude (Bulldog ASIC Specification 6.9.7.2, table 6.9.8: the four bits below the
		// field dropped; 6.6.5.5 figure 6.6.9: the edge walker's 2's-complement block negates the magnitude): cut, then negated,
		// so toward zero (FZ-35S: blindhw SPEC_FORMATS_01.md, gtri16 / gtri32 / gstep every pixel). The field's magnitude is 9.11, so a colour is taken modulo 512 (r's bit 24, 512, dropped, as the M2
		// emulator's ieee754_to_tefix): with the wrapping accumulator a sliver's slope past 512 shows it (gtri: 11 pixels)
		// A vertex colour's start value (the edge's, fx_to 2) is the magnitude modulo 256, 8.11, its sign dropped; the slopes keep the true
		// values (FZ-35S, colb gv=m8: 161 cells, colb2: alternatives refuted in 193-255; the set-up's 8-bit
		// start register, the sign not wired)
		if (fx_at < 3'd4) r = fx_to == 2'd2 ? 25'(r[22:4]) : 25'(r[23:4]);
		s = (fx_f[31] && !(fx_at < 3'd4 && fx_to == 2'd2)) ? -$signed({2'b00, r}) : $signed({2'b00, r});
		fx_o = 27'(s);
	end

	// ---- the walk --------------------------------------------------------------------------------------------------------
	logic signed [13:0] y, xs, xe, cf_short, cf_long, xystep, xstep, dy;
	logic signed [13:0] px, pxe;
`ifdef Z_SDRAM
	// (the span goes on past the Z line of its pixel: so the Z cache fetches the next)
	wire  signed [13:0] z_rem = wk_lr ? pxe - px : px - pxe;
	wire  signed [13:0] z_left = $signed({9'd0, wk_lr ? 5'd16 - 5'(z_ra_full[4:1]) : 5'(z_ra_full[4:1]) + 5'd1});
	assign       z_more = z_rem > z_left;
	assign       z_more2 = z_rem > z_left + 14'sd16;
`endif
	logic        omit_right, step_back;
	// the next line's worked out while this one's pixels run, and taken up as soon as they're out
	typedef enum logic [2:0] { NX_N1, NX_N2, NX_A1, NX_A2, NX_LINE, NX_ROW, NX_DONE } nx_t;
	nx_t         nx;
	logic        nx_last;
	logic        nx_y3;                 // (the line about to start is the triangle's last: DSPOff's row y3, or rule EW-W3B's first)
	logic signed [13:0] y_n;
	logic signed [27:0] row_dn, row_zn, row_sn;
	wire         dsp_off = es_cntl[0];
	wire         du_scan = es_cntl[1];
	wire         persp_off = es_cntl[2];

	function automatic val_t clamp19(input val_t v);
		if (v < 0) return '0;
		if (v > 27'sh007ffff) return 27'sh007ffff;
		return v;
	endfunction
	function automatic val_t clamp23(input val_t v);
		if (v < 0) return '0;
		if (v > 27'sh07fffff) return 27'sh07fffff;
		return v;
	endfunction
	// u/w and v/w past 1024 texels (FZ-35S, serialhw RESULTS_02.md section 2, RESULTS_05-09): one saturating
	// register a coordinate, relative to the 1024-texel window (in the set-up's units, u/w x 8^r: 1024 / 8^r of u/w, RESULTS_09) of the
	// triangle's first vertex (v1 after the sort: the top one; with a flat top the top vertex the edge down to the bottom one starts
	// from, as the chip's, all six orders), which feeds the level path, the texel's address and the divide's numerator alike (RESULTS_06:
	// the affine address clamps too). So the walk starts from v1's u/w, v/w less their window (their low 23 bits: wst, at E_START), and
	// each step down the edges and along the span saturates at 0 and 2^23 - 1 as it always did. A vertex below 0 starts at its
	// magnitude and steps by the true slope: the vertex values come in sign and magnitude, the sign dropped (FZ-35S RESULTS_11.md,
	// xn_01: 1,528 / 1,529; the signed start 862). (Battle Tryst's tryst75 and trystsel44 have such triangles: v/w at v1 below 0 at
	// r 1.)
	function automatic val_t wst(input val_t v);
		val_t mg;
		mg = v < 0 ? -v : v;
		return val_t'({4'b0000, mg[22:0]});
	endfunction
	function automatic val_t clampe(input int i, input val_t v);
		return i < 4 ? clamp19(v) : clamp23(v);
	endfunction
	// The edge walker's colour and u/w, v/w accumulators are the set-up's s9.11 and s11.13 registers, two's complement, and they
	// wrap; the clamp sits between them and the span walker, on the output only (Bulldog ASIC Specification 6.6.5.5 figure 6.6.9:
	// the output to the span walker is clamped; 6.6.5.6: the UVW path the same; table 6.6.1). FZ-35S: blindhw
	// SPEC_FORMATS_01.md (gtri, gstep: slivers' colours wrap and come back; ptri, uvw, uvw2: long edges past the window).
	function automatic val_t stepe(input int i, input val_t v, input logic mid);
		if (i < 4) return val_t'($signed(v[20:0]));
		if (i == A_UW || i == A_VW) return val_t'($signed(v[24:0]));
		// (1/w the same: s1.23, 25-bit two's complement, wrapping; the clamp on its output only (FZ-35S, blindhw
		// algs X4, algs2 60 / 60 cells, algs3 v8z / v8t / rise: rule EW-WS)
		if (i == A_W) return val_t'($signed(v[24:0]));
		return mid ? v : clampe(i, v);
	endfunction
	// (a colour field is s9.11, 21 bits: so it's taken as that, its higher bits copies of its sign, and the walk's registers and adders
	// for colours are that wide)
	function automatic val_t nare(input int i, input val_t v);
		if (i < 4) return val_t'($signed(v[20:0]));
		return v;
	endfunction
	// (what the edge hands the span walker: its value clamped)
	function automatic val_t oute(input int i, input val_t v);
		if (i < 4) return clamp19(v);
		if (i == A_UW || i == A_VW) return clamp23(v);
		if (i == A_W) return clamp23(v);
		return v;
	endfunction
	// (a line's first colour: the edge's output clamped, or for an omit-right right-to-left span that less d/dx, clamped as the span
	// walker clamps every step: one clamp after the choice. That span is only a triangle's first line, whose e_v is r1 as set up, in
	// 0 .. 255.999 unless a vertex colour is past 1.0 or below 0; only then would clamp(clamp(r1) - ddx) differ. Before, e_v
	// was clamped and the right-to-left start not)
	function automatic val_t spane(input int i, input val_t v);
		if (i < 4) return clamp19(v);
		return v;
	endfunction
	// x + y, or x - y: one adder (y's bits inverted and the 1 coming in below the lowest bit)
	function automatic val_t addsub(input val_t as_x, input val_t as_y, input logic sub);
		logic [27:0] t;
		t = {as_x, 1'b1} + {as_y ^ {27{sub}}, sub};
		return val_t'(t[27:1]);
	endfunction
	// the edge's values step on one adder each: NX_A1 adds the slope, NX_A2 the step along the span (taken off going right to left);
	// in NX_DONE it gives a line's start its first pixel's values (e_v - ddx, where that's used: right to left; 1/w without the edge's
	// integer bit, as the start takes it)
	// (from the edge's own value: right to left that start is only used on a triangle's first line, whose u/w and v/w are the window
	// vertex's magnitudes below 2^23 (wst), so clamping them first would change nothing; a colour see spane)
	val_t        ev_sum [0:6];
	val_t        ev_out [0:6];
	// The span walker's colour d/dx is s8.11 in sign and magnitude: the set-up's s9.11 with the magnitude's 9th integer bit dropped, so
	// 1.0 a pixel and more wraps (FZ-35S, colb gddx=w8: 7 cells, colb2 15); the edge's step back keeps the
	// s9.11. In two's complement: the low 19 bits, and above them the sign where those aren't all 0 (dxs_n, set as the walk starts)
	// The span walker's u/w, v/w d/dx is s10.13 and its 1/w d/dx s0.23, both sign and magnitude: the set-up's value with the
	// magnitude's top bit dropped (FZ-35S, algs4 uvt: rule SW-UP; algs4 sdz1 / sdz2 / sdt, algs3 ap4:
	// SW-SD; Bulldog ASIC Specification (1995) table 6.7.1). The same form: the low 23 bits, the sign above them where those aren't all 0. The edge's step
	// back keeps the s11.13 / s1.23 values
	logic [6:0]  dxs_n;
	val_t        ddx_sp [0:6];
	always_comb
	begin
		for (int i = 0; i < 4; i++) ddx_sp[i] = val_t'({{8{dxs_n[i]}}, ddx[i][18:0]});
		for (int i = 4; i < 7; i++) ddx_sp[i] = val_t'({{4{dxs_n[i]}}, ddx[i][22:0]});
	end
	always_comb
		for (int i = 0; i < 7; i++)
		begin
			ev_out[i] = oute(i, e_v[i]);
			// (NX_DONE: a right-to-left line's start, less the span walker's d/dx, then clamped as each pixel is: colb gfst=c. Only a
			// triangle's first line starts so, where a colour's edge value is the set-up's start, 0 to 255.999 (gv=m8): its clamp is itself)
			ev_sum[i] = addsub(i == A_W && nx == NX_DONE ? ev_out[i] : e_v[i],
				nx == NX_A1 ? slope[i] : nx == NX_DONE ? ddx_sp[i] : ddx[i], nx == NX_A1 ? 1'b0 : !wk_lr);
		end

	// (the characteristic-function registers are 13-bit two's complement: every add wraps mod 8192 and the tests read the
	// wrapped value, FZ-35S holes7, holes9: rule EW-W1. The registers' bit 13 is left unread)
	wire signed [13:0] cfl = 14'($signed(cf_long[12:0])), cfs = 14'($signed(cf_short[12:0]));
	wire         ins_long = wk_lr ? cfl <= 0 : cfl >= 0;
	wire         ins_short = wk_lr ? cfs <= 0 : cfs >= 0;
	wire         ein_long = wk_lr ? cfl < 0 : cfl > 0;
	wire         ein_short = wk_lr ? cfs < 0 : cfs > 0;

	// A line's span: its ends XL, XR reach the span walker modulo 2048 (11 bits; a negative walker value as two's complement:
	// Bulldog ASIC Specification (1995) table 6.6.3: X coordinates 11.0, rule SW-P1); OmitRight decrements XR in those 11 bits first, then the span is
	// invalid (nothing drawn) when XR < XL as unsigned numbers (6.7.6.1 p110, 6.7.7 FIRSTPIX's invalid span test: rule SW-P2;
	// FZ-35S settle1 X1, holes9 bx1, holes12, holes15, settle6c). Else pixels XL .. XR, clipped. A pointed top's apex row is not
	// sent at all (wk_skip, rule EW-W5: without it XR would wrap to 2047 at x 0 / 2048 / 4096). px walks from the first pixel
	// to pxe, one past the last in walk order
	wire  [10:0] ls_xl = wk_lr ? xs[10:0] : xe[10:0];
	wire  [10:0] ls_xr = (wk_lr ? xe[10:0] : xs[10:0]) - 11'(omit_right);
	wire         ls_inv = wk_skip || ls_xr < ls_xl;
	wire signed [13:0] ls_px = $signed({3'b000, wk_lr ? ls_xl : ls_xr});
	wire signed [13:0] ls_pxe = ls_inv ? ls_px : wk_lr ? $signed({3'b000, ls_xr}) + 14'sd1 : $signed({3'b000, ls_xl}) - 14'sd1;

	// the rows' products, for the addresses
	logic signed [27:0] row_d, row_z, row_s;
	wire signed [14:0] z_xo = 15'($signed(db_zoff[27:16])) + 15'(px);
	wire signed [14:0] z_yo = 15'($signed(db_zoff[11:0])) + 15'(y);
	wire signed [14:0] z_yn = 15'($signed(db_zoff[11:0])) + 15'(y_n);
	wire signed [14:0] s_xo = 15'($signed(db_soff[27:16])) + 15'(px);
	wire signed [14:0] s_yo = 15'($signed(db_soff[11:0])) + 15'(y);
	wire signed [14:0] s_yn = 15'($signed(db_soff[11:0])) + 15'(y_n);

	// what's clipped
	wire         fbclipdis = px < 0 || y < 0 || px >= $signed({3'b000, db_fbclip[26:16]}) || y >= $signed({3'b000, db_fbclip[10:0]});
	wire         win_in = px >= $signed({3'b000, db_xwin[26:16]}) && px < $signed({3'b000, db_xwin[10:0]})
		&& y >= $signed({3'b000, db_ywin[26:16]}) && y < $signed({3'b000, db_ywin[10:0]});
	wire         winclipdis = (db_user[8] && win_in) || (db_user[7] && !win_in);
	wire         zon = !m_dzbuf && db_user[10];
	// Status ZFuncStat takes every Z test's answer, so where the pixel's result can't depend on it (DBZCNTL's answers alike: the Z
	// cache's no-read, below) the Z buffer is still read until ZFuncStat's three bits are set, as the chip always reads (FZ-35S privprobe
	// 2f1-2f3, DBZCNTL 0x3f: >, <, then > and =). It costs clocks in such lists (screen clears).
	// Builds without Z_SDRAM always read
`ifdef Z_SDRAM
	// The Z test's answer can't depend on the value read when DBZCNTL's three pairs (greater, equal, less) are alike, as in Mercury's screen
	// clear (CLT_ClearFrameBuffer: 0x3f, or 0x2a for Z only): the Z cache then needn't read the SDRAM for those pixels' lines (te_zc, nrd).
	// (A list's register writes wait till no pixel is in the pipeline, so this holds from a pixel's Z read to its answer)
	wire         zconst = db_zctl[1:0] == db_zctl[3:2] && db_zctl[3:2] == db_zctl[5:4];
	assign       z_nrd = zconst && zon && db_stat[3:1] == 3'b111;
	// (the Z address the next span starts at, once the walker has it, while this span's drawn: so the Z cache fetches its line)
	wire signed [13:0] z_npx = ls_px;
	wire signed [27:0] z_noff = row_zn + 28'(15'($signed(db_zoff[27:16])) + 15'(z_npx));
	assign       z_naddr = db_zbase + {3'(z_noff[27] ? 3'b111 : 3'b000), z_noff, 1'b0};
	assign       z_nv = w_on && nx == NX_DONE && !nx_last && zon;
`endif
	wire         zwout = z_xo < 0 || z_yo < 0 || z_xo >= $signed({4'b0000, db_zclip[26:16]}) || z_yo >= $signed({4'b0000, db_zclip[10:0]});
	wire         zclip = zon && zwout;
	wire         zclipdis = zclip && db_discard[3];
	// Status ZClip (bit 13) is set by the Z window's compare itself, whether or not Z buffering is on: with the ZClip register at its
	// reset 0 every pixel walked sets it. FZ-35S privprobe UNIT_RESULTS.md section 4 item 5: set in every Status
	// read after the first text page (no Z buffer, ZClip 0), never cleared by the OS. The gating is INFERRED (the cheapest circuit
	// that fits that run; no unit test has yet drawn with a Z buffer whose window holds every pixel and read ZClip): ZCLIP_ON_ZBUF = 1
	// would set it only with Z buffering on (zclip)
	localparam bit ZCLIP_ON_ZBUF = 1'b0;
	wire         st_zclip = ZCLIP_ON_ZBUF ? zclip : zwout;
	wire signed [27:0] z_off = row_z + 28'(z_xo);
	wire signed [27:0] d_off = row_d + 28'(px);
	wire signed [27:0] s_off = row_s + 28'(s_xo);
	wire  [31:0] z_addr = db_zbase + {3'(z_off[27] ? 3'b111 : 3'b000), z_off, 1'b0};
	wire  [31:0] d_addr = db_dbase + (db_dctl[0] ? {2'(d_off[27] ? 2'b11 : 2'b00), d_off, 2'b00} : {3'(d_off[27] ? 3'b111 : 3'b000), d_off, 1'b0});
	wire  [31:0] s_addr = db_sbase + (db_sctl[0] ? {2'(s_off[27] ? 2'b11 : 2'b00), s_off, 2'b00} : {3'(s_off[27] ? 3'b111 : 3'b000), s_off, 1'b0});

	// The Z a pixel stores, as an FZ-35S does (serialhw RESULTS_01.md section 1: zmap 4,032 / 4,032): the
	// triangle's 1/w range r in the top two bits, then the top 14 bits of the 0.23 1/w as the set-up shifted it for that range (0 / 3 / 6 / 9
	// bits left, Bulldog ASIC Specification 1.1 table 6.9.5), never shifted back; 1/w's integer bits are gone. W = 0 stores c000, W = 1 0000.
	wire [15:0]  w16 = {wk_wr, s_v[A_W][22:9]};

	// Pixels the frame buffer clip or a window clipping what's outside it would throw away aren't walked: in a row outside them, or past their
	// far side, the span ends (past the far side after one such pixel, so the last kept one still has its neighbor for the minify step);
	// before their near side the walk jumps to it where nothing changes along the span: every value the same over the triangle (wk_still),
	// not only its colour (wk_flat), or a textured one's U and V and its W would skip their steps. Either takes a clock with no pixel.
	wire         k_wout = db_user[7];
	wire signed [13:0] k_fbw = $signed({3'b000, db_fbclip[26:16]});
	wire signed [13:0] k_wlo = $signed({3'b000, db_xwin[26:16]}), k_whi = $signed({3'b000, db_xwin[10:0]});
	wire signed [13:0] k_lo = (k_wout && k_wlo > 14'sd0) ? k_wlo : 14'sd0;
	wire signed [13:0] k_hi = (k_wout && k_whi < k_fbw) ? k_whi : k_fbw;
	wire         k_yout = y < 0 || y >= $signed({3'b000, db_fbclip[10:0]})
		|| (k_wout && (y < $signed({3'b000, db_ywin[26:16]}) || y >= $signed({3'b000, db_ywin[10:0]})));
	wire         k_after = wk_lr ? px >= k_hi : px < k_lo;
	wire         k_before = wk_lr ? px < k_lo : px >= k_hi;
	wire signed [13:0] k_to = wk_lr ? (k_lo < pxe ? k_lo : pxe) : (k_hi - 14'sd1 > pxe ? k_hi - 14'sd1 : pxe);
	logic        k_prev;                // the last pixel walked in this span was outside them
	logic        hg_stop;               // (rule DB-HANG, below: the source interlock has stopped the walk)
	wire         v0_try = w_on && px != pxe && pu && !(serial && p_any) && !sp_wait && !hg_stop;
	// (A mip-mapped triangle is walked whole, as the chip walks every triangle: its vertical step comes from U and V at one pixel of each
	// line, which a clip may hide. And every textured one: each walked pixel fetches its texels, clipped, off the frame buffer or Z-rejected
	// too, which the held words show (rule R', dsb3); those pixels go down the pipeline without a write, v1_k low)
	wire         vl_mip = tm_addr[13] && !m_dtext;
	wire         k_end = v0_try && !vl_mip && (k_yout || (k_prev && k_after));
	wire         k_jump = v0_try && !vl_mip && wk_still && k_before && !k_end;
	wire         v0_go = v0_try && !k_end && !k_jump;
	wire         v0_ok = v0_go && !(fbclipdis || winclipdis || zclipdis);
	// The list that clears the Z buffer, drawing into the Z buffer itself, wanting nothing but its one colour in 16 bits: where four pixels make a word of memory, they go as one. Only
	// there: on the board other flat triangles drawn this way lost pixels at the picture's lower left, which the bench doesn't show
	logic        tri_flat, tri_still, v1_four;   // the colour the same over the triangle; every value (colour, U, V, W)
	// (the colour slopes the set-up holds are all 0: the last shaded triangle walked was flat. Reset 0, "not known flat", which only
	// keeps the four-pixel path and the clip jump from triangles without SHAD until then)
	logic        col_flat;
	// (a window that clips what's outside it, as Battle Tryst's clear has, takes four only where all four are inside it)
	// Dithering may be on when the color going into the dither is 0 in all three channels (f4_zero). The dither adds -8 to 7 and clamps at
	// 0, and only the top 5 bits are written, so every channel written is still 0, as without dithering. Battle Tryst's clear asks for dithering
	// (DitherEn), and lost this path when the blender began to dither as the FZ-35S does. With no blend and no texture that color
	// is the iterated one (TxtTABCntl c_oSel 0) or 0 (c_oSel 1, the texture's, or 3); the blend's (2) is left out.
	// (without a lookup the pixel's colour is the held texel's with c_oSel 1 (2: the blend of it), so the four would differ by their
	// lanes; its SSB, the written DSB here (no blend), may differ too, but the two lanes' are known at once: the four pixels of a
	// word are lanes L, !L, L, !L, the walked pixel's port gives L's texel and the other port !L's (d3_o), whose SSB goes beside the
	// pixel's to the write (dsbo8: c_wd[16], placed by te_cache in the word's other two pixels). No lane register changes in a
	// span without lookups but the unpacker's, which a four pixel loads for both lanes. Battle Tryst's clear (trystsel44) is such
	// a triangle: with the four-pixel write refused, its list took 161,504 clocks against 78,518)
	wire         f4_held = !t_held || (tm_tab[10:9] != 2'd1 && tm_tab[10:9] != 2'd2);
	wire         f4_zero = (tm_tab[10:9] == 2'd1 && !t_held) || tm_tab[10:9] == 2'd3
		|| (tm_tab[10:9] == 2'd0 && !m_dshade && s_v[A_R][18:11] == 8'd0 && s_v[A_G][18:11] == 8'd0 && s_v[A_B][18:11] == 8'd0);
	wire         f4_on = wk_flat && db_dbase == db_zbase && !db_dctl[0] && db_user[10:8] == 3'd0 && db_user[6:5] == 2'd0 && (!dith_on || f4_zero) && db_user[3:0] == 4'hf && db_discard[2:0] == 3'd0 && !t_tex && f4_held && db_dbase[2:1] == 2'd0 && row_d[1:0] == 2'd0;
	wire         win4 = !db_user[7] || ($signed({px[13:2], 2'b00}) >= $signed({3'b000, db_xwin[26:16]}) && $signed(px[13:2]) < $signed({3'b000, db_xwin[10:2]}));
	wire         v0_four = f4_on && win4 && px[1:0] == (wk_lr ? 2'd0 : 2'd3) && px[13:2] != pxe[13:2] && $signed(px[13:2]) < $signed({3'b000, db_fbclip[26:18]});
	assign       z_rn = v0_ok && zon && !zclip;
	assign       z_ra_full = z_addr;

	// ---- the texture's coordinates ---------------------------------------------------------------------------------------
	function automatic logic [7:0] nr_rom(input logic [6:0] i);
		case (i)
			7'd0: return 8'd127; 7'd1: return 8'd125; 7'd2: return 8'd123; 7'd3: return 8'd121; 7'd4: return 8'd119; 7'd5: return 8'd118;
			7'd6: return 8'd116; 7'd7: return 8'd114; 7'd8: return 8'd112; 7'd9: return 8'd110; 7'd10: return 8'd109; 7'd11: return 8'd107;
			7'd12: return 8'd105; 7'd13: return 8'd104; 7'd14: return 8'd102; 7'd15: return 8'd100; 7'd16: return 8'd99; 7'd17: return 8'd97;
			7'd18: return 8'd96; 7'd19: return 8'd94; 7'd20: return 8'd93; 7'd21: return 8'd91; 7'd22: return 8'd90; 7'd23: return 8'd88;
			7'd24: return 8'd87; 7'd25: return 8'd86; 7'd26: return 8'd84; 7'd27: return 8'd83; 7'd28: return 8'd81; 7'd29: return 8'd80;
			7'd30: return 8'd79; 7'd31: return 8'd78; 7'd32: return 8'd76; 7'd33: return 8'd75; 7'd34: return 8'd74; 7'd35: return 8'd73;
			7'd36: return 8'd71; 7'd37: return 8'd70; 7'd38: return 8'd69; 7'd39: return 8'd68; 7'd40: return 8'd67; 7'd41: return 8'd65;
			7'd42: return 8'd64; 7'd43: return 8'd63; 7'd44: return 8'd62; 7'd45: return 8'd61; 7'd46: return 8'd60; 7'd47: return 8'd59;
			7'd48: return 8'd58; 7'd49: return 8'd57; 7'd50: return 8'd56; 7'd51: return 8'd55; 7'd52: return 8'd54; 7'd53: return 8'd53;
			7'd54: return 8'd52; 7'd55: return 8'd51; 7'd56: return 8'd50; 7'd57: return 8'd49; 7'd58: return 8'd48; 7'd59: return 8'd47;
			7'd60: return 8'd46; 7'd61: return 8'd45; 7'd62: return 8'd44; 7'd63: return 8'd43; 7'd64: return 8'd42; 7'd65: return 8'd41;
			7'd66: return 8'd40; 7'd67: return 8'd40; 7'd68: return 8'd39; 7'd69: return 8'd38; 7'd70: return 8'd37; 7'd71: return 8'd36;
			7'd72: return 8'd35; 7'd73: return 8'd35; 7'd74: return 8'd34; 7'd75: return 8'd33; 7'd76: return 8'd32; 7'd77: return 8'd31;
			7'd78: return 8'd31; 7'd79: return 8'd30; 7'd80: return 8'd29; 7'd81: return 8'd28; 7'd82: return 8'd28; 7'd83: return 8'd27;
			7'd84: return 8'd26; 7'd85: return 8'd25; 7'd86: return 8'd25; 7'd87: return 8'd24; 7'd88: return 8'd23; 7'd89: return 8'd23;
			7'd90: return 8'd22; 7'd91: return 8'd21; 7'd92: return 8'd21; 7'd93: return 8'd20; 7'd94: return 8'd19; 7'd95: return 8'd19;
			7'd96: return 8'd18; 7'd97: return 8'd17; 7'd98: return 8'd17; 7'd99: return 8'd16; 7'd100: return 8'd15; 7'd101: return 8'd15;
			7'd102: return 8'd14; 7'd103: return 8'd13; 7'd104: return 8'd13; 7'd105: return 8'd12; 7'd106: return 8'd12; 7'd107: return 8'd11;
			7'd108: return 8'd11; 7'd109: return 8'd10; 7'd110: return 8'd9; 7'd111: return 8'd9; 7'd112: return 8'd8; 7'd113: return 8'd8;
			7'd114: return 8'd7; 7'd115: return 8'd7; 7'd116: return 8'd6; 7'd117: return 8'd5; 7'd118: return 8'd5; 7'd119: return 8'd4;
			7'd120: return 8'd4; 7'd121: return 8'd3; 7'd122: return 8'd3; 7'd123: return 8'd2; 7'd124: return 8'd2; 7'd125: return 8'd1;
			7'd126: return 8'd1; default: return 8'd0;
		endcase
	endfunction
	function automatic logic [2:0] nsh(input logic [22:0] v);
		for (int b = 0; b < 7; b++) if (v[22 - b]) return 3'(b);
		return 3'd7;
	endfunction

	// ---- the pixel pipeline: the walker hands in a pixel a clock, two for one that needs four texels (two a clock), each stage a clock behind
	// the last, everything waiting when a cache does:
	//
	//   V0 the walker (P_RUN)  V1 Z's read, compared; V1-V6 1/W, U, V  V7 T: two texels' sums, twice over  ...the texels' stages...
	//   E1-E4 bilinear, two channels a clock  E4 T1, T2 the texture blend  T2 the source's address, T3 its value  T4 the blend's operands  T5 products
	//   T6 ALU, dither  T7 discards; the writes' addresses  T8 the writes
	//
	// Only one triangle's pixels are ever in it, and those at different places: they can't see each other's writes. What a pixel would see of
	// the one before is taken care of by serial: one in the pipeline at a time.
	logic [23:0] w_shf;
	logic [8:0]  w_fg, w_fg2, w_fg3;
	logic [15:0] w_sh1;
	logic        w_z1, w_z2, w_z3;
	logic [23:0] w_m1;
`ifdef TE_RCP_ONECUT
	logic [24:0] w_m2x;                 // (2 - m x0 whole)
`else
	logic [20:0] w_m2;                  // (2 - m x0 cut to 20 fraction bits)
`endif
	logic [20:0] w_inv;
	logic [15:0] u_c [0:5];
	logic [15:0] v_c [0:5];
	logic [2:0]  us_c [0:5];
	logic [2:0]  vs_c [0:5];
	logic [4:0]  ws_c [0:5];
	logic [36:0] u_r, v_r;
	logic [13:0] tu, tv;                // 10.4

	wire  [22:0] w_in = s_v[A_W] < 0 ? 23'd0 : s_v[A_W][22:0];
	wire  [22:0] uw_in = s_v[A_UW] < 0 ? 23'd0 : s_v[A_UW][22:0];
	wire  [22:0] vw_in = s_v[A_VW] < 0 ? 23'd0 : s_v[A_VW][22:0];
	logic [4:0]  w_lz;
	always_comb
	begin
		w_lz = 5'd0;
		for (int b = 0; b < 23; b++) if (w_in[b]) w_lz = 5'(23 - b);
	end
	wire  [2:0]  u_ns = nsh(uw_in), v_ns = nsh(vw_in);
	wire  [22:0] u_nv = uw_in << u_ns, v_nv = vw_in << v_ns;
	logic [4:0]  np_sh;
	always_comb
		case (wk_wr)
			2'd0: np_sh = 5'd9;
			2'd1: np_sh = 5'd12;
			2'd2: np_sh = 5'd15;
			default: np_sh = 5'd18;
		endcase
	// (ur shifted by w's normalising less uw's, kept to the bits that matter: 7 up, so as not to shift right)
	wire  [5:0]  u_ls = 6'd7 + 6'(ws_c[5]) - 6'(us_c[5]), v_ls = 6'd7 + 6'(ws_c[5]) - 6'(vs_c[5]);
	wire  [66:0] u_sh = 67'(u_r) << u_ls, v_sh = 67'(v_r) << v_ls;
	// (the divide's output kept to 10.6, modulo 1024 texels: the bits above dropped, FZ-35S texa R2 / texa2 OVF2; the UVMAX clamp acts
	// on that, at the texels' T)
	wire  [15:0] t0n_u = persp_off ? u_c[5] : u_sh[42:27], t0n_v = persp_off ? v_c[5] : v_sh[42:27];

	wire  [9:0]  umask = tm_uvmask[25:16], vmask = tm_uvmask[9:0];
	// LOD 0's size, less 1 (the largest U and V): UVMAX is the coarsest level's (LODMAX's), each finer one twice it, and no more than UVMASK
	// (the M2 emulator's addr_calc)
	// Mip-maps only with TE_MIPMAP (the console's build): no Konami M2 game has a texture with LODMAX above 0, and without them the levels'
	// logic goes (the level always LOD 0). LOD 0's size comes from LODMAX in every build (lod_max).
	wire  [1:0]  lod_max = tm_addr[3:0] > 4'd3 ? 2'd3 : tm_addr[1:0];
`ifdef TE_MIPMAP
	wire  [1:0]  lodmax = lod_max;
`else
	wire  [1:0]  lodmax = 2'd0;
`endif
	wire  [13:0] u_full = 14'({1'b0, tm_uvmax[25:16]} + 11'd1) << lod_max, v_full = 14'({1'b0, tm_uvmax[9:0]} + 11'd1) << lod_max;
	wire  [9:0]  umax = u_full > 14'({1'b0, umask} + 11'd1) ? umask : 10'(u_full - 14'd1);
	wire  [9:0]  vmax = v_full > 14'({1'b0, vmask} + 11'd1) ? vmask : 10'(v_full - 14'd1);
	// The filter: the magnify one, or with more than a texel between this pixel and the next, the minify one (the BDA spec's; MAME 0.289 only ever
	// read the magnify filter). The level of detail: log2 of that step in texels, no more than LODMAX (the M2 emulator's lod_calc); a level's
	// size is LOD 0's halved for each (UVMAX's doubling and UVMASK's halving both make it so), u and v in its texels are LOD 0's shifted down.
	// The field by region (FZ-35S, qtrihw v2 pages 15-18; Bulldog ASIC Specification 6.8.3.4.4-5, table 6.8.11):
	// magnified (a step under one texel) the mag field; a step of one texel or more the min field, or with levels above this one (LOD <
	// LODMAX) the inter field alone (t_inr). One texel exactly is not magnified (qtrihw v2: LODMAX 0 b0 200 / 002, LODMAX 3 page 18).
	// A field's bit 1 samples bilinear, its bit 0 blends two levels (t_lin; a magnified pixel by the step's fraction).
	logic        t_min, t_inr;
	logic [1:0]  t_lod;
	// (a pixel with no next one in its span keeps the last pixel's step, which can be another texture's: no more than this one's LODMAX)
	wire  [1:0]  t_lodc = t_lod > lodmax ? lodmax : t_lod;
	wire  [2:0]  t_fld = t_inr ? tm_addr[9:7] : t_min ? tm_addr[12:10] : tm_addr[6:4];
	wire         t_bil = t_fld[1] && !t_held;
`ifdef TE_MIPMAP
	// Two levels blended by blend = (RO >> LOD) - 1 in six bits: A, this pixel's level, and B, the next. Between levels the region's field
	// says (bit 0 blends, bit 1 bilinear at the nearer level: quasi-trilinear). Past the coarsest level (t_pc: every pixel at LODMAX 0,
	// magnified ones too) the min field's bit 0 blends A toward B = X: the normal sample path again for level (LODMAX + 1) mod 4,
	// through its own base, at u, v >> that level, its rows 8 x the coarsest level's width apart, with no clamp of its own (LODMAX 3:
	// level 0, its own wrap), and the region's own filter for both (minified the min field's, magnified the mag field's; bilinear with
	// no offset, rounded as the main sample) (FZ-35S RESULTS_11.md section 2, the 32 lodc captures: point 1,328 / 1,344, bilinear 1,248 /
	// 1,248; qtrihw v7, v8 B; RESULTS_01.md 2a). The same sample and blend stage as between levels, run again: two point samples the
	// linear pixel (two clocks), one bilinear and one point the quasi-trilinear one (four; past the coarsest level too, TM-P1).
	logic [5:0]  t_bl;
	logic        t_pc;
	wire         t_nf = !t_bl[5];        // (the nearer level is the finer)
	// Past the coarsest level too, a quasi-trilinear blend filters only the nearer sample: w < 0x20 level LODMAX bilinear and X point,
	// else the reverse (FZ-35S settle2 L3, settle6a P1 175 / 175, P1F, P1X: rule TM-P1; Bulldog ASIC Specification (1995) 6.8.6.4.4 p172 refuted); and a
	// magnified pixel at LODMAX 0 blends by the MAG field's bit 0 (settle6a b P4 146 / 146: rule TM-P4, lv_x: level 1 through the
	// X path as before). Before: both samples bilinear past the coarsest level, and the min field's bit 0 for every pixel at LODMAX 0.
	// (Console builds: TE_MIPMAP; the arcade builds have no level path)
	wire         t_two = t_bl != 6'd0 && t_fld[0] && !t_held;
	wire         t_ba = t_bil && t_nf, t_bb_ = t_bil && !t_nf;   // (A bilinear, B bilinear)
	wire         t_lin = t_two && !t_ba && !t_bb_;
`ifdef TE_QTRI
	// Quasi-trilinear (a field 3 with a blend): a bilinear sample at the nearer level (the finer while w < 32), rounded to 8 bits, blended
	// with the floor texel of the other level (FZ-35S, qtrihw v2: 14,538 / 14,538 values; Bulldog ASIC Specification
	// table 6.8.2, 6.8.6.4.4's feedback path). The bilinear stage does both, as the chip's does: four texels in two clocks, the other
	// level's texel the fourth clock (tk 3; tk 2 asks for nothing that's used), the bilinear result fed back into the stage's U inputs as
	// a linear blend's finer or coarser operand (bk_fb, bk_sw). Four clocks a pixel (the chip: three, BDA table 6.8.2's 0.33 a tick).
	wire         t_qt = t_two && (t_ba ^ t_bb_);
	wire         t_qa = t_ba;            // (the quasi-trilinear pixel's bilinear sample is A's)
`else
	wire         t_qt = 1'b0;
`endif
`else
	assign       t_inr = 1'b0;
	wire  [5:0]  t_bl = 6'd0;
	wire         t_lin = 1'b0;
	wire         t_qt = 1'b0;
`endif
	// Rule R' (FZ-35S, dsb, dsb2, dsb3): a pixel without a lookup runs the same texture path as one with,
	// on its own U, V (the vertex slots' u/w, v/w, which an untextured vertex leaves), with the TRAM read replaced by its lane's held
	// word (hw0, hw1: below): t_tex a real lookup, t_held none, t_look the texture path runs. Point sampled, one clock (t_bil, t_two
	// off: the filter with no lookup is not measured). Disable Texture holds the texture mapper in reset: colour, alpha, SSB 0.
	wire         t_tex = tm_addr[13] && !m_dtext;
	wire         t_held = !tm_addr[13] && !m_dtext;
	wire         t_look = t_tex || t_held;
	wire         blen = db_user[6] && !m_dblend;
	wire         sren = db_user[5] && blen;
	// The color cache hears of a pixel's source line as the walker hands the pixel in, some twenty stages before the read (T2): once for each
	// line a triangle's pixels come to. (The real chip asks memory for each block its addresses enter, from the span walker: Bulldog ASIC
	// Specifications Rev 1.1, section 6.10.1.1.)
	logic [27:5] cs_last;
	logic        cs_v;
	assign       cs_n = v0_ok && sren && !(cs_v && s_addr[27:5] == cs_last);
	assign       cs_na = s_addr[27:5];
	always_ff @(posedge clk)
		if (rst || !w_on) cs_v <= 1'b0;
		else if (cs_n) begin cs_v <= 1'b1; cs_last <= s_addr[27:5]; end
	// The source interlock (rule DB-HANG): when a pixel's source address enters a new 32-byte block (not at its span's first pixel),
	// bits 24:5 of that block are compared with the previous pixel's destination block, the open write buffer. On a match the TE
	// stops, unless that pixel filled the buffer's last slot in the walk direction (a full buffer goes out by itself): the pixel
	// and the rest are not drawn and the list never ends; the OS driver's timeout resets the TE. Only with BlendEn and SrcInEn
	// (sren: every pixel then asks for its source); discards, Z, masks and dither don't matter (cs_n: every pixel the clips keep).
	// FZ-35S colb4 RESULTS.md sections 2 and 9 item 3 (HAf by prediction); Bulldog ASIC Specification (1995) p285 (the block address
	// check can hang the engine), 6.10.4.3.2 (25-bit addresses). Not modeled: the chip also loses the open block's earlier pixels
	// of the span. In every build: the arcade boards have the same chip
	localparam bit DBHANG = 1'b1;
	logic [24:1] hg_pd;                 // the previous kept pixel's destination address (no reset: hg_pv says when it's this span's)
	logic        hg_pv;                 // a kept pixel before this one in its span
	wire         hg_last = db_dctl[0] ? hg_pd[4:2] == (wk_lr ? 3'd7 : 3'd0) : hg_pd[4:1] == (wk_lr ? 4'hf : 4'h0);
	wire         hg_hit = DBHANG && cs_n && hg_pv && !wk_first && s_addr[24:5] == hg_pd[24:5] && !hg_last;
	// and of the line it will write (if it's drawn: the Z test and the discards come later), so the line in its place can go back to memory first
	logic [27:5] cd_last;
	logic        cd_v;
	assign       cd_n = v0_ok && db_super[0] && !(cd_v && d_addr[27:5] == cd_last);
	assign       cd_na = d_addr[27:5];
	always_ff @(posedge clk)
		if (rst || !w_on) cd_v <= 1'b0;
		else if (cd_n) begin cd_v <= 1'b1; cd_last <= d_addr[27:5]; end
	wire  [3:0]  d_mask = db_user[3:0];

	// the walker's pixel
	logic        v1_v, v2_v, v3_v, v4_v, v5_v, v6_v, v7_v, v8_v, v9_v;
	logic        vx_v;                  // (the stage between v8 and v9: t2, where the level is decided)
	logic [9:1]  wk;                    // these stages hold a pixel the walker stepped to, kept or not: in a row, the next pixel along the span
	logic [9:1]  wf;                    // and it's its span's first: a stall as a span starts leaves no gap between it and the last span's, and
	                                    // that span may be two rows up, past a row with none (a thin triangle's), so a row's low bit can't tell
	logic        wk_first;              // (the walker's next pixel is its span's first; not TE_WATCH's w_first)
	assign       sp_wait = serial_sp && wk_first && p_any;   // (a span's first pixel waits for the last span's writes: coh=sp, below)
	// The level and weight (and min or mag) by the chip's rule (texa / texa2, below): U and V cut to 1/16 texel; the pixels in
	// pairs from the span's first pixel in walk order, both taking the pair's D; a lone last pixel the previous pair's D,
	// a one-pixel span 1.0 (BDA 6.8.3.4.1: the last texel takes the LOD of the one before it). wp: the pixel is its
	// pair's second (k_par: the walker's, from the span's first pixel; a jump keeps the count).
	logic        k_par;
	logic [9:1]  wp;
	logic        t_wp, t_last, t_ph;    // (rule R') the pixel at T: its pair's second (lane 1); its span's last; a phantom (below)
	logic        t_fst;                 // (rule UP-U5) and its span's first
	logic [9:1]  wph;                   // (beside wk: a phantom, a lone last pixel's partner that only fetches)
	logic [9:1]  w4;                    // (beside wk: a four-pixel step)
	logic        t_f4;
	logic        v0_ph, ph_done;
	// (rule R') a textured span that walked an odd number of pixels: its lone last pixel's partner fetches one step on (lane 1), a pixel
	// that only goes through the texture path, after the span's last and before the next line
	wire         ph_need = t_tex && k_par && !ph_done;
	assign       v0_ph = w_on && px == pxe && pu && ph_need && !(serial && p_any);
	logic [14:0] pd;                    // the last pair's D (1/16 texel)
	logic [15:0] t0_u, t0_v, t1_u, t1_v;    // 10.6 (the texels are looked up with 10.4)
	// The level path, the same in every build (FZ-35S, texa, texa2: 759 / 759 cells, texalib.py FIT'; at
	// LODMAX 0 it decides min or mag, so the builds without mip-maps have it too). The coordinates as SHOWN, the pair's second already
	// the mean of its neighbours (the pair divide, below at t1), cut to 1/16 texel:
	//   D: the pair's own step, |S(second) - S(first)|, max over u and v, not halved (texa R4, BDA 6.8.3.4.1: LOD0 from (U0[i], U1[i]));
	//     a lone last pixel the pair before's, a one-pixel span 1.0 (never magnified, texa2 R9': no zero detect without an RO)
	//   the row term: a line latches the shown U and V at X = (xs + xe) >> 1 of the edge walker's raw ends (texa R5, R7; qtrihw v5
	//     clause 5); the next line compares there, RO_Y = the larger difference, from the pixel pair holding that X on (R6); before it
	//     the old RO_Y; a triangle starts with 0
	//   RO = max(D, RO_Y) at every LODMAX (R8): the level, the weight, and min or mag
	// All of it at t2 (ts2), the stage before the texels' T: the pair's first there, its second at t1.
	logic        vl_cv, vl_any, vl_tri;
	logic signed [13:0] vl_cx, vl_xc;   // the X this line compares at (the last line's latch), the X it latches at
	wire         v0_lat = px == vl_xc;
	wire         v0_c0 = vl_cv && px == vl_cx;                  // the pixel itself
	logic [9:1]  wl, wc0, wt;           // (beside wk: latch here, compare here, the triangle's first)
	logic [13:0] ro_cu, ro_cv, ro_pu, ro_pv;    // U and V latched on this line, on the last (1/16 texel); RO_Y
	logic [14:0] ro_y;
	function automatic logic [14:0] adif(input logic [13:0] da, input logic [13:0] db);
		return da > db ? 15'(da - db) : 15'(db - da);
	endfunction
	logic [15:0] ts2_u, ts2_v;          // (the stage called t2 above; t2_v is another stage's)
	wire         m_in = wk[8] && !wf[8];                        // the pixel at t1 is the next in the span of the one at t2
	wire  [14:0] m_du = adif(ts2_u[15:2], t1_u[15:2]), m_dv = adif(ts2_v[15:2], t1_v[15:2]);
	wire  [14:0] m_pd = wp[9] ? pd : m_in ? (m_du > m_dv ? m_du : m_dv) : wf[9] ? 15'd16 : pd;
	// (RO_Y: the compare pixel is the pair's first, at t2, or its second, at t1; the previous line's latch, the current one's on its first pixel)
	wire  [13:0] m_pu = wf[9] ? ro_cu : ro_pu, m_pv = wf[9] ? ro_cv : ro_pv;
	wire  [13:0] m_cu = wc0[9] ? ts2_u[15:2] : t1_u[15:2], m_cv = wc0[9] ? ts2_v[15:2] : t1_v[15:2];
	wire  [14:0] m_su = adif(m_cu, m_pu), m_sv = adif(m_cv, m_pv);
	wire         m_c = !wp[9] && (wc0[9] || (wc0[8] && m_in));
	wire  [14:0] m_roy = m_c ? (m_su > m_sv ? m_su : m_sv) : wt[9] ? 15'd0 : ro_y;
	wire  [14:0] m_ro = m_pd > m_roy ? m_pd : m_roy;   // D = max(pair D, RO_Y); LOD = log2 D - 4, at most 3
	// (the level and "D >= 16" from the OR of the same operands: floor(log2(max(a, b))) = floor(log2(a | b)) and max >= 16 iff
	// (a | b) >= 16, so no compare stands before them; the values kept, pd, RO_Y and t_bl's data bits, still take the true max)
	wire  [14:0] m_po = wp[9] ? pd : m_in ? (m_du | m_dv) : wf[9] ? 15'd16 : pd;
	wire  [14:0] m_ryo = m_c ? (m_su | m_sv) : wt[9] ? 15'd0 : ro_y;
	wire  [14:0] m_rob = m_po | m_ryo;
`ifdef TE_MIPMAP
	wire         m_ge16 = m_rob[14:4] != 11'd0;
`endif
	wire  [1:0]  m_lod = m_rob[14:7] != 8'd0 ? 2'd3 : m_rob[6] ? 2'd2 : m_rob[5] ? 2'd1 : 2'd0;
`ifndef TE_MIPMAP
	// (without mip-maps the level path decides min or mag alone: D and RO_Y count only as "a texel or more", one bit each, from one
	// subtractor a coordinate: |a - b| >= 16 at 1/16 texel)
	function automatic logic ge16(input logic [13:0] da, input logic [13:0] db);
		logic [14:0] d;
		d = {1'b0, da} - {1'b0, db};
		return d[14] ? !(d[13:4] == 10'h3ff && d[3:0] != 4'h0) : d[13:4] != 10'h0;
	endfunction
	logic        pd_g, ro_g;
	wire         m_pg = wp[9] ? pd_g : m_in ? ge16(ts2_u[15:2], t1_u[15:2]) || ge16(ts2_v[15:2], t1_v[15:2]) : wf[9] || pd_g;
	wire         m_rg = m_c ? ge16(m_cu, m_pu) || ge16(m_cv, m_pv) : !wt[9] && ro_g;
`endif
	logic        v1_zc, v1_k, v1_e2;
	logic [15:0] v1_w16;
	logic [22:0] v1_wd;                 // (its decoded value, zdec)
	logic [27:0] v1_z, v1_d, v1_s;
	logic [31:0] v1_c;
	logic [3:0]  v1_dx;

	// Z's answer, on the decoded values, not the words (FZ-35S, serialhw RESULTS_01.md section 1: zcmp, 48 / 48
	// discriminating pairs): a word's 14 bits shifted right by 3r, here kept as 23 bits (shifted left by 9 - 3r). (MAME's comparison: its
	// names for the bits are the other way round)
	function automatic logic [22:0] zdec(input logic [15:0] z);
		case (z[15:14])
			2'd0: return {z[13:0], 9'd0};
			2'd1: return {3'd0, z[13:0], 6'd0};
			2'd2: return {6'd0, z[13:0], 3'd0};
			default: return {9'd0, z[13:0]};
		endcase
	endfunction
	wire  [22:0] zq_d = zdec(z_q);
	logic        zp, zb;
	always_comb
		if (!v1_k) begin zp = 1'b0; zb = 1'b0; end
		else if (!v1_zc) begin zp = 1'b1; zb = 1'b0; end
		else if (v1_wd > zq_d) begin zp = db_zctl[0]; zb = db_zctl[1]; end
		else if (v1_wd == zq_d) begin zp = db_zctl[2]; zb = db_zctl[3]; end
		else begin zp = db_zctl[4]; zb = db_zctl[5]; end
	// (a textured pixel goes on whatever the Z test says: its texels are fetched; it writes nothing unless zp, zb. Only a span's last two
	// pixels (and the phantom) can leave their words in the lanes: every earlier one's are replaced within its span, the lanes
	// alternating pixel by pixel and a bilinear pixel loading both. So a clipped or Z-rejected textured pixel before them needn't go
	// on: the same held words, without the clocks)
	// Status ZFuncStat and ALUStat (CPUST, below): a pixel the Z test rejects sets ZFuncStat and, blended, ALUStat, unless another discard
	// takes it (FZ-35S privprobe 2d: Z-discarded pixels set both, 2e: alpha-0 discarded ones nothing). The chip sends every pixel down the
	// blender; here a rejected one goes on only where its answer can still matter: blending or one of the three discards on (st_flow).
	// Otherwise its Z answer goes into Status here (st_zf1) and it is dropped as before. zf_v: its answer, > = < (bits 1, 2, 3)
	wire         st_flow = blen || db_discard[2:0] != 3'd0;
	wire  [2:0]  zf_v = (v1_k && v1_zc) ? {v1_wd < zq_d, v1_wd == zq_d, v1_wd > zq_d} : 3'd0;
	wire  [2:0]  st_zf1 = (v1_v && pu && !st_flow) ? zf_v : 3'd0;    // (pu: the clock the pixel moves on, its Z read's word here)
	wire         v1_ok = v1_v && (zp || zb || (t_tex && v1_e2) || (st_flow && v1_k));

	// what later stages want of the walker's, in order: the iterated colour; the source's address and the dither's place; the rest
	logic [4:0]  fw, fa_r, fb_r, fc_r;
	wire         f_push = v1_ok && pu;
	logic [31:0] fa_q, fb_q;
	logic [77:0] fc_q;
	te_ram #(.W(32), .AW(5)) fifo_a (.clk, .we(f_push), .wa(fw), .wd(v1_c), .re(pe), .ra(fa_r), .rd(fa_q));
	te_ram #(.W(32), .AW(5)) fifo_b (.clk, .we(f_push), .wa(fw), .wd({v1_dx, v1_s}), .re(pe), .ra(fb_r), .rd(fb_q));
	te_ram #(.W(78), .AW(5)) fifo_c (.clk, .we(f_push), .wa(fw), .wd({zf_v, v1_four, zp, zb, v1_w16, v1_d, v1_z}), .re(pe), .ra(fc_r), .rd(fc_q));

	always_ff @(posedge clk)
		if (pu)
		begin
			v1_zc <= zon && !zclip;
			v1_k <= v0_ok && !hg_hit;   // (a pixel the clips keep: one that only fetches writes nothing; nor the one the interlock stops at)
			v1_e2 <= wk_lr ? px + 14'sd2 >= pxe : px - 14'sd2 <= pxe;   // (its span's last two, or the phantom: pxe is one past the last)
			v1_four <= v0_four;
			v1_w16 <= w16;
			v1_wd <= zdec(w16);
			v1_z <= z_addr[27:0]; v1_d <= d_addr[27:0]; v1_s <= s_addr[27:0];
			v1_c <= {m_dshade ? 8'hff : s_v[A_R][18:11], m_dshade ? 8'hff : s_v[A_G][18:11], m_dshade ? 8'hff : s_v[A_B][18:11], m_dshade ? 8'hff : s_v[A_A][18:11]};
			v1_dx <= {y[1:0], px[1:0]};

			w_shf <= 24'(w_in) << w_lz;
			// The reciprocal (FZ-35S, serialhw RESULTS_09.md sections 3-5, 639 / 639 cells): m, 1/w's mantissa
			// in [1, 2); x0 = T[j] / 256 from its top 7 fraction bits (nr_rom + 128: prtable.py's table, its six entries off the rounding
			// included, 128..255); m15 = m truncated to 1.15; y = 2 - m15 x0 (exact, 2^-23) cut to 20 fraction bits; x1 = floor(x0 y 2^20)
			// / 2^20 (FZ-35S RESULTS_17.md section 1: the perspective rows 40,789 / 40,792 outside the readout's texel seam, against 40,416
			// with y whole; the constant-1/w captures pr / pr2 / pd set 5 can't tell the two apart).
			// TE_RCP_ONECUT: y whole, only x1 cut (the form tried first)
			w_fg <= 9'(nr_rom(w_shf[22:16])) + 9'd128;
			w_z1 <= w_shf == 24'd0;
			w_sh1 <= w_shf[23:8];                                        // (m15, 1.15)
			w_m1 <= 24'(w_fg[7:0]) * 24'(w_sh1);                         // m15 x0 exact, 2^-23 (x0 = w_fg / 256)
			w_fg2 <= w_fg; w_z2 <= w_z1;
			w_fg3 <= w_fg2; w_z3 <= w_z2;
`ifdef TE_RCP_ONECUT
			w_m2x <= 25'h1000000 - 25'(w_m1);                            // 2 - m x0, 2^-23, whole
			w_inv <= w_z3 ? 21'd0 : 21'((33'(w_fg3[7:0]) * 33'(w_m2x)) >> 11);  // x1, cut to 2^-20
`else
			w_m2 <= 21'((25'h1000000 - 25'(w_m1)) >> 3);                // y = 2 - m15 x0, floor to 2^-20
			w_inv <= w_z3 ? 21'd0 : 21'((29'(w_fg3[7:0]) * 29'(w_m2)) >> 8);   // x1 = floor(x0 y 2^20), 2^-20
`endif
			u_r <= 37'(u_c[4]) * 37'(w_inv);
			v_r <= 37'(v_c[4]) * 37'(w_inv);
			// (one coordinate a pixel at 1/64 texel, perspective or not)
			t0_u <= t0n_u; t0_v <= t0n_v;
			// The divide once a pixel pair (FZ-35S RESULTS_11.md, pg_01): pairs from the span's first pixel, the pair's first pixel divided
			// at its left edge, held to 1/64 texel; its second = floor((U64(first) + U64(the next pair's first)) / 2), a span's last pair's
			// second its own. With perspective off too (FZ-35S texa R3: one coordinate evaluator a pair; xa_01). Formed as the second
			// moves from t0 to t1: its first at t1, the next pair's first going into t0, so t1 and t2 hold the coordinates as shown
			if (wp[7] && wk[7] && !wf[7] && wk[8] && wk[6] && !wf[6])
			begin
				t1_u <= 16'((17'(t1_u) + 17'(t0n_u)) >> 1);
				t1_v <= 16'((17'(t1_v) + 17'(t0n_v)) >> 1);
			end
			else begin t1_u <= t0_u; t1_v <= t0_v; end
			ts2_u <= t1_u; ts2_v <= t1_v;
			tu <= ts2_u[15:2]; tv <= ts2_v[15:2];
			wl <= {wl[8:1], v0_go && v0_lat};
			// (pairs from the span's first pixel in scan order, as the divide's: FZ-35S RESULTS_11.md section 7, xwo_01, all 120 rows)
			wp <= {wp[8:1], k_par};
			wc0 <= {wc0[8:1], v0_go && v0_c0};
			wt <= {wt[8:1], v0_go && vl_tri};
			// the pixel at t2 (every pixel: RO_Y can change at any). The weight w = ((4 D >> LOD) - 64) & 0x3E, five bits (FZ35S_v5 clause 8).
			if (wk[9])
			begin
				if (wf[9]) begin ro_pu <= ro_cu; ro_pv <= ro_cv; end
				if (wl[9]) begin ro_cu <= ts2_u[15:2]; ro_cv <= ts2_v[15:2]; end
				ro_y <= m_roy;
				pd <= m_pd;
`ifdef TE_MIPMAP
				t_min <= m_ge16;
				t_lod <= m_lod;
				t_inr <= lodmax != 2'd0 && m_ge16 && m_lod < lodmax;
				// Past the coarsest level (t_two: when the min field's bit 0 is set) the weight is w = ((4 D >> LODMAX) - 64) & 0x3E, the low bits
				// only, so it wraps past the next power of two (FZ-35S, qtrihw v7 section 3, v8 parts B and C: LODMAX 1-3); at LODMAX 0 from the
				// pair's D alone, magnified pixels included (serialhw RESULTS_01.md 2a)
				t_pc <= m_lod >= lodmax;
				t_bl <= m_lod < lodmax ? 6'({m_ro, 2'b00} >> m_lod) & 6'h3e : 6'({lodmax == 2'd0 ? m_pd : m_ro, 2'b00} >> lodmax) & 6'h3e;
`else
				ro_g <= m_rg;
				pd_g <= m_pg;
				t_min <= m_pg || m_rg;
				t_lod <= 2'd0;
`endif
			end
			wk <= {wk[8:1], v0_go};
			wf <= {wf[8:1], v0_go && wk_first};
			wph <= {wph[8:1], v0_ph};
			w4 <= {w4[8:1], v0_four};
			t_f4 <= w4[9];
			t_wp <= wp[9]; t_last <= !(wk[8] && !wf[8]); t_ph <= wph[9]; t_fst <= wf[9];

			u_c[0] <= persp_off ? 16'(uw_in >> (np_sh - 5'd2)) : u_nv[22:7];
			v_c[0] <= persp_off ? 16'(vw_in >> (np_sh - 5'd2)) : v_nv[22:7];
			us_c[0] <= u_ns; vs_c[0] <= v_ns; ws_c[0] <= w_lz;
			for (int i = 1; i < 6; i++)
			begin
				u_c[i] <= u_c[i - 1]; v_c[i] <= v_c[i - 1];
				us_c[i] <= us_c[i - 1]; vs_c[i] <= vs_c[i - 1]; ws_c[i] <= ws_c[i - 1];
			end
		end

	// ---- texels: four asked for in T, a stage a clock from there -----------------------------------------------------------
	logic        tk_i;
`ifdef TE_QTRI
	logic [2:0]  tk;                    // (the pixel's clock at T: 0, 1, a quasi-trilinear one's 2, 3)
	assign       tk_i = tk == 3'd1;
	wire         tk_last = t_qt ? tk == 3'd3 : tk[0];
	// (the level of this clock's bilinear sample, and of a quasi-trilinear pixel's point sample: A's or B's)
	wire  [1:0]  t_lvn = t_lodc + 2'(t_qt && !t_qa), t_lvo = t_lodc + 2'(t_qt && t_qa);
`else
	wire         tk_last = tk_i;
	wire  [1:0]  t_lvn = t_lodc;
`endif
	// (a sample with no fractions, or a point sample, is its one texel: much of what's drawn is copied, one to one)
	wire  [13:0] tu_l = tu >> t_lvn, tv_l = tv >> t_lvn;   // (for the fractions)
	// (a span's last pixel, bilinear, takes its two clocks even with no fraction: its second row is the lanes' words)
	wire         t_one = !t_lin && !t_qt && (!t_bil || (tu_l[3:0] == 4'd0 && tv_l[3:0] == 4'd0 && !(t_last && t_tex)));
`ifdef TE_QTRI
	wire  [1:0]  p_lod = t_qt ? (tk[1] ? t_lvo : t_lvn) : t_lodc + 2'(t_lin && tk_i);
	// (this clock's texels are a bilinear sample's, and its second row)
	wire         t_bp = t_qt ? !tk[1] : t_bil;
	wire         t_r2 = t_bp && tk[0];
`else
	wire  [1:0]  p_lod = t_lodc + 2'(t_lin && tk_i);    // (the level of this clock's texels: a blended pixel's second is the next level's)
`endif
	assign       t_hold = v9_v && t_look && !t_one && !tk_last;
	logic        a1_o, a2_o, a3_o, a4_o, a5_o, d0_o, d1_o, d2_o, e1_o, e2_o, e3_o;
	logic        a1_v, a2_v, a3_v, a4_v, a5_v, d0_v, d1_v, d2_v;
	logic        a1_e, a2_e, a3_e, a4_e, a5_e, d0_e, d1_e, d2_e;    // the pixel's last, or a pixel without any
`ifdef TE_QTRI
	logic        a1_l, a2_l, a3_l, a4_l, a5_l, d0_l, d1_l, d2_l;    // the four texels' registers load (a quasi-trilinear pixel: twice)
	logic [14:0] a1_f, a2_f, a3_f, a4_f, a5_f, d0_f, d1_f, d2_f;    // the first pass again; fed back, swapped; two levels' blend; U's
	                                                                // fraction; the weight of 64
`else
	wire         d2_l = d2_e && !d2_o;
	logic [11:0] a1_f, a2_f, a3_f, a4_f, a5_f, d0_f, d1_f, d2_f;    // two levels' blend; U's fraction; the second pair's weight of 64
`endif
	logic [9:0]  a2_v0;
	logic [20:0] a3_vo;
	logic [1:0]  a2_lod, a3_lod;
	logic [23:0] a4_base;               // the level's place in TRAM, beside a4_off
	wire  [10:0] uw_l = (11'(umax) + 11'd1) >> p_lod, vw_l = (11'(vmax) + 11'd1) >> p_lod;   // the level's size
	logic        a2_x;                  // (the sample is X: its rows 8 x the coarsest level's width apart, RESULTS_11.md section 2)
	wire  [10:0] uw_a2n = 11'(umax) + 11'd1;                       // (the texture's width, 11 bits)
	wire  [13:0] uw_a2 = a2_x ? 14'({uw_a2n, 3'b000} >> lodmax) : {3'b000, uw_a2n >> a2_lod};
`ifdef TE_MIPMAP
	// (X past the coarsest level has no clamp of its own at LODMAX 0-2: its column runs on into the rows and textures after it; at
	// LODMAX 3 it is level 0 with level 0's own: FZ-35S RESULTS_11.md section 2)
	wire         t_xs = t_pc && p_lod != t_lodc && lodmax != 2'd3;
`else
	wire         t_xs = 1'b0;
`endif
	// The texel's coordinate at its level, and the bilinear sample's next (+1 at the level), clamped to the level's size from UVMAX first,
	// (UVMAX + 1) << (LODMAX - LOD) texels, then masked (FZ-35S, texa R1, texa2 CLMP: 50 separating cells; against
	// the text of BDA 6.8.3.4.3, mask then clamp). In LOD 0's whole texels, 11 bits so the +1 past 1023 doesn't wrap: a coordinate at or past
	// u_full takes u_full - 1, which is the level's last texel at any level up to LODMAX. X past the coarsest level at LODMAX 0-2 has none
	// (t_xs, as before). The level's own clamp after the mask stays (te_fetch, a2_v0)
	wire  [10:0] t_st = 11'd1 << t_lvn;     // the next texel, in LOD 0's
`ifdef TE_QTRI
	wire         t_nv = t_r2;
`else
	wire         t_nv = tk_i && !t_lin;
`endif
	wire  [10:0] kc_u0 = {1'b0, tu[13:4]}, kc_u1 = kc_u0 + t_st, kc_v0 = {1'b0, tv[13:4]} + (t_nv ? t_st : 11'd0);
	function automatic logic [9:0] kclamp(input logic [10:0] k, input logic [13:0] full, input logic [9:0] m, input logic [1:0] l, input logic nc);
		logic [13:0] c;
		c = (!nc && 14'(k) >= full) ? full - 14'd1 : 14'(k);
		return (10'(c) & m) >> l;
	endfunction
	wire  [9:0]  k_u0 = kclamp(kc_u0, u_full, umask, p_lod, t_xs), k_u1 = kclamp(kc_u1, u_full, umask, p_lod, t_xs),
	             k_v0 = kclamp(kc_v0, v_full, vmask, p_lod, t_xs);
	wire  [9:0]  umax_l = t_xs ? 10'h3ff : 10'(uw_l - 11'd1), vmax_l = t_xs ? 10'h3ff : 10'(vw_l - 11'd1);
	logic [32:0] d3_a, d3_b;
	// The two lanes' held words (rule R'): the TRAM word of each lane's last real read. Point sampled: a pixel's lane by its place from its
	// span's first pixel (t_wp), from fetch_a; a span's lone last pixel's partner (the phantom, t_ph) fetches one step on into lane 1.
	// Bilinear: lane 0 T[u, v+1] (fetch_a, the second row's clock), lane 1 T[u+1, v+1] (fetch_b); a quasi-trilinear pixel's bilinear
	// sample, two bilinear samples' second, the same. Two levels point sampled: lane 0 LODn, lane 1 LODn+1 (fetch_a, both clocks). Loaded
	// beside d1 (the word read is there, w_q), cleared by a reset and by Disable Texture. A pixel without a lookup takes its texel from
	// its lane's word (h_sel, fetch_a only: such a pixel is point sampled, fetch_b's texel unused).
	logic [31:0] hw0, hw1;
	logic [31:0] hv0, hv1;              // (rule UP-U5, WINP: the word after each lane's held word, and whether its depth is a power of
	logic        hp0, hp1;              // two: then its window's second word is the held word again, below)
	logic [31:0] wq_a, wq_b, wq2_a, wq2_b;
	logic        wp_a, wp_b;
	logic        a1_l0, a2_l0, a3_l0, a4_l0, a5_l0, a1_l1, a2_l1, a3_l1, a4_l1, a5_l1;
	logic        a1_ph, a2_ph, a3_ph, a4_ph, a5_ph;     // (a phantom's read: it loads the held word, not the lane's last word address)
	wire         t_pv = v9_v && t_tex;
`ifdef TE_QTRI
	wire         t_lpt = t_pv && !t_bil && !t_lin && !t_qt;
	wire         t_lb2 = t_pv && !t_ph && ((t_bil && !t_one && !t_lin && !t_qt && tk == 3'd1) || (t_qt && tk == 3'd1));
	wire         t_ll0 = t_pv && !t_ph && t_lin && tk == 3'd0, t_ll1 = t_pv && !t_ph && t_lin && tk == 3'd1;
`else
	wire         t_lpt = t_pv && !t_bil && !t_lin;
	wire         t_lb2 = t_pv && !t_ph && t_bil && !t_one && !t_lin && tk_i;
	wire         t_ll0 = t_pv && !t_ph && t_lin && !tk_i, t_ll1 = t_pv && !t_ph && t_lin && tk_i;
`endif
	// The two units are the chip's two TRAM ports (Bulldog ASIC Specification (1995) 6.8.4 figure 6.8.19: one dual-port TRAM, Adr0 / DO0 and Adr1 / DO1,
	// one unpacker giving TDta0 and TDta1; the PIP's two lookups for two pixels a clock): fetch_a is port 0, fetch_b port 1,
	// in every clock. A lane is a port: point sampled the pair's first pixel is port 0's, its second port 1's; bilinear T[u] and
	// T[u+1]; two levels LODn and LODn+1. Each lane's held words, window and last word address are its port's
	// alone. t_pair: this clock's two texels are a bilinear sample's (port 1 at u + 1); otherwise port 1 reads the pixel's own
	// texel and t_sb says the pixel is port 1's (its lane: a linear pixel's second clock, else the pair's second). The core draws
	// one pixel a clock, so such a clock's texel is taken from its port (d3_t, below)
`ifdef TE_QTRI
	wire         t_pair = t_bp && !t_one;
`else
	wire         t_pair = t_bil && !t_one;
`endif
	wire         t_sb = !t_pair && (t_lin ? tk_i : t_wp);
	logic        a1_sb, a2_sb, a3_sb, a4_sb, a5_sb, d0_sb, d1_sb, d2_sb;
	wire  [20:0] lt_a;
	// (the lanes' unpacker output registers of rule UP-U4 / U4r are not built: they reach a picture only for a format outside the
	// spec's table, Bulldog ASIC Specification (1995) Table 6.8.1)
	// Rule UP-U5, WINP (FITTED after FZ-35S holes27; holes5 E6 / E7, holes8 Ut2, holes11 0 px): each lane keeps a two-word window from
	// its last real read, the texel's word (hw0, hw1) and, for a depth that is not a power of two, the next word, else that word again
	// (hv0, hv1). A lookup-off pixel drives its address, texel u0 + 2 of the last textured span (u0 its left texel: lt_*), and the right
	// pixel of a pair one word further when the two lanes' last reads were in different words (U5b: hwa0 / hwa1 the lanes' last read
	// word addresses; "right": the pair's second left to right, its first right to left); the TRAM is not read (holes27: no rewrite
	// after the last real read is seen): the texel comes out of the lane's window, the address's word against the window's first by
	// its parity (a 6-bit select round the 64 bits). Its DSB is that texel's SSB (colour
	// and alpha stay iterated). OPEN: I8 S texels that cross the word boundary (holes27 main 13 px). The reading from the TRAM
	// (U5 as first written) is refuted by holes27
	logic [11:0] hwa0, hwa1, wa_a, wa_b;
	logic        a1_ho, a2_ho, a1_lt, a2_lt;
	// (U5b by port: the right pixel of a pair is lane 1 left to right, lane 0 right to left, so each unit knows its own)
	logic        a1_32a, a2_32a, a3_32a, a1_32b, a2_32b, a3_32b;
	wire         u5_on = 1'b1;
	te_fetch fetch_a (.clk, .pe, .ld_tram, .ld_two, .ld_ta, .ld_pip, .ld_pa, .ld_d, .ld_d2, .r_pip, .r_a(r_reg[7:0]), .r_d,
		.u(k_u0), .umax(umax_l), .vo(a3_vo), .lod0(a4_base), .exp(tm_exp), .pip_c(tm_pip), .c0(tm_c0), .c1(tm_c1), .o(d3_a),
		.w_q(wq_a), .w_q2(wq2_a), .h_sel(t_held), .h_w(hw0), .h_w2(hv0), .h_p2(hp0), .w_p2(wp_a), .h_a0(hwa0[0]),
		.lt_ld(a2_lt), .lt_o(lt_a), .lt_use(a2_ho), .lt_i(lt_a), .lt_32(a3_32a),
		.c_on(cpu_ton), .c_ra(pre_a[13:3]), .c_odd(pre_a[2]),
		.w_ad(wa_a));
	// verilator lint_off PINCONNECTEMPTY
	te_fetch fetch_b (.clk, .pe, .ld_tram, .ld_two, .ld_ta, .ld_pip, .ld_pa, .ld_d, .ld_d2, .r_pip, .r_a(r_reg[7:0]), .r_d,
		.u(t_pair ? k_u1 : k_u0), .umax(umax_l), .vo(a3_vo), .lod0(a4_base), .exp(tm_exp), .pip_c(tm_pip), .c0(tm_c0), .c1(tm_c1), .o(d3_b),
		.w_q(wq_b), .w_q2(wq2_b), .h_sel(t_held), .h_w(hw1), .h_w2(hv1), .h_p2(hp1), .w_p2(wp_b), .h_a0(hwa1[0]),
		.lt_ld(1'b0), .lt_o(), .lt_use(a2_ho), .lt_i(lt_a), .lt_32(a3_32b),
		.c_on(1'b0), .c_ra(11'd0), .c_odd(1'b0),
		.w_ad(wa_b));
	// verilator lint_on PINCONNECTEMPTY
	// (the texel of a clock with one: its port's; and the other port's, for a four pixel's other lane)
	wire  [32:0] d3_t = d2_sb ? d3_b : d3_a;
	wire         d3_os = d2_sb ? d3_a[32] : d3_b[32];
	// (rule CPU-TRAM: fetch_a's TRAM port for a CPU read of the TRAM's addresses when the TE is stopped and nothing is in its pipeline;
	// the word big-endian, as the CPU reads memory: TRAM keeps memory's bytes in the lanes' order, the first in bits 7:0)
	assign       cpu_ton = st == I_STOP && !p_any && pre_a[19];
	assign       cpu_tq = {wq_a[7:0], wq_a[15:8], wq_a[23:16], wq_a[31:24]};

	always_ff @(posedge clk)
		if (rst || m_dtext) begin hw0 <= 32'h0; hw1 <= 32'h0; hv0 <= 32'h0; hv1 <= 32'h0; hp0 <= 1'b0; hp1 <= 1'b0; end
		else if (pe)
		begin
			if (a5_l0) begin hw0 <= wq_a; hv0 <= wq2_a; hp0 <= wp_a; end
			if (a5_l1) begin hw1 <= wq_b; hv1 <= wq2_b; hp1 <= wp_b; end
		end
	always_ff @(posedge clk)
		if (rst)
		begin
			hwa0 <= 12'h0; hwa1 <= 12'h0;
			a1_ho <= 1'b0; a2_ho <= 1'b0; a1_lt <= 1'b0; a2_lt <= 1'b0;
			a1_32a <= 1'b0; a2_32a <= 1'b0; a3_32a <= 1'b0; a1_32b <= 1'b0; a2_32b <= 1'b0; a3_32b <= 1'b0;
		end
		else if (pe)
		begin
			a1_ho <= u5_on && v9_v && t_held; a2_ho <= a1_ho;
			a1_lt <= u5_on && t_lpt && !t_ph && (wk_lr ? t_fst : 1'b1); a2_lt <= a1_lt;
			a1_32a <= u5_on && v9_v && t_held && !wk_lr && hwa0 != hwa1; a2_32a <= a1_32a; a3_32a <= a2_32a;
			a1_32b <= u5_on && v9_v && t_held && wk_lr && hwa0 != hwa1; a2_32b <= a1_32b; a3_32b <= a2_32b;
			if (a5_l0) hwa0 <= wa_a;
			if (a5_l1 && !a5_ph) hwa1 <= wa_b;
		end

	// the first two, then all four for the channels to work through while the next pixel's arrive
	logic [32:0] tx [0:1];
	logic [32:0] bk [0:3];              // s a r g b
	logic [3:0]  bk_uf;
	logic [6:0]  bk_wv;                 // (V's fraction times 4, or the blend of two levels)
	logic        bk_lin;
`ifdef TE_QTRI
	logic        bk_fb, bk_sw;          // (the bilinear result fed back; it is the coarser operand)
	logic        bk_hd, ts_pa;          // (A is the first pass's result, from bl_h2; the last pass's floor texel's SsB)
`endif

	always_ff @(posedge clk)
		if (pe)
		begin
			// (each valid is a clock behind the data it's named beside)
`ifdef TE_QTRI
			// (the pass that blends: a quasi-trilinear pixel's second, its bilinear result fed back as A or B (swapped: B); two bilinear
			// samples' third, the first's result as A, the second's fed back as B)
			a1_f <= t_qt && tk[1] ? {2'b01, !t_qa, 1'b0, 4'h0, 1'b0, t_bl}
				: t_lin ? {4'b0001, 4'h0, 1'b0, t_bl} : t_bp ? {4'b0000, tu_l[3:0], 1'b0, tv_l[3:0], 2'b00} : 15'h0;
`else
			a1_f <= t_lin ? {1'b1, 4'h0, 1'b0, t_bl} : t_bil ? {1'b0, tu_l[3:0], 1'b0, tv_l[3:0], 2'b00} : 12'h000;
`endif
			a2_v0 <= k_v0 < vmax_l ? k_v0 : vmax_l;
			a2_lod <= p_lod;
			a2_f <= a1_f;
			a3_vo <= 21'(24'(a2_v0) * 24'(uw_a2));     // (TRAM's addresses wrap well inside 21 bits)
`ifdef TE_MIPMAP
			a2_x <= t_pc && p_lod != t_lodc;
`else
			a2_x <= 1'b0;
`endif
			a3_lod <= a2_lod;
			// (LODBASE's low two bits aren't wired: a texture starts on a word, FZ-35S dsb3's B2 cells)
			a4_base <= {a3_lod == 2'd0 ? tm_lod0[23:2] : a3_lod == 2'd1 ? tm_lod1[23:2] : a3_lod == 2'd2 ? tm_lod2[23:2] : tm_lod3[23:2], 2'b00};
			a3_f <= a2_f;
			a4_f <= a3_f;
			a5_f <= a4_f;
			d0_f <= a5_f;
			d1_f <= d0_f;
			d2_f <= d1_f;
			if (d2_v && !d2_l) begin tx[0] <= d3_t; tx[1] <= d3_b; end
			if (d2_l)
			begin
				// (a quasi-trilinear pixel's second load keeps bk[0], the bilinear's floor texel: its SsB)
`ifdef TE_QTRI
				if (!d2_f[13]) begin bk[0] <= tx[0]; ts_pa <= bk[0][32]; end
				bk_fb <= d2_f[13]; bk_sw <= d2_f[12]; bk_hd <= d2_f[14];
`else
				bk[0] <= tx[0];
`endif
				bk[1] <= tx[1]; bk[2] <= d3_t; bk[3] <= d3_b;
				bk_lin <= d2_f[11];
				bk_uf <= d2_f[10:7];
				bk_wv <= d2_f[6:0];
			end
		end

	// ---- bilinear: two channels a clock, r and g first; with a point sample the fractions are 0 ------------------------------
	logic        bl_c;
	logic [19:0] bl_oa, bl_ob;
	wire  [7:0]  bk_0a = bl_c ? bk[0][7:0] : bk[0][23:16], bl_1a = bl_c ? bk[1][7:0] : bk[1][23:16], bk_2a = bl_c ? bk[2][7:0] : bk[2][23:16], bl_3a = bl_c ? bk[3][7:0] : bk[3][23:16];
	wire  [7:0]  bk_0b = bl_c ? bk[0][31:24] : bk[0][15:8], bl_1b = bl_c ? bk[1][31:24] : bk[1][15:8], bk_2b = bl_c ? bk[2][31:24] : bk[2][15:8], bl_3b = bl_c ? bk[3][31:24] : bk[3][15:8];
`ifdef TE_QTRI
	// (fed back: the bilinear result of the pixel's first pass, as it leaves the V stage, r g then b a, beside the other level's texel)
	wire  [7:0]  bl_fa = bl_oa[17:10], bl_fb = bl_ob[17:10];
	// (and two clocks on, as a pass two later reads it: bl_h2, the first of two bilinear samples beside the second, fed back)
	logic [15:0] bl_h1, bl_h2;
	wire  [7:0]  bl_0a = bk_fb ? (bk_sw ? (bk_hd ? bl_h2[15:8] : bk_2a) : bl_fa) : bk_0a, bl_2a = bk_fb ? (bk_sw ? bl_fa : bk_2a) : bk_2a;
	wire  [7:0]  bl_0b = bk_fb ? (bk_sw ? (bk_hd ? bl_h2[7:0] : bk_2b) : bl_fb) : bk_0b, bl_2b = bk_fb ? (bk_sw ? bl_fb : bk_2b) : bk_2b;
`else
	wire  [7:0]  bl_0a = bk_0a, bl_2a = bk_2a, bl_0b = bk_0b, bl_2b = bk_2b;
`endif
	wire  [4:0]  bl_uf = {1'b0, bk_uf};
	logic [12:0] bl_la, bl_ua, bl_lb, bl_ub;
	logic [6:0]  bl_wv;
	// (the second weight: of 64 with mip-maps, a level blend's six bits; without them V's fraction of 16 as it always was)
	// The bilinear sum rounds once, at the end: (sum of T wu wv + 128) >> 8, 4-bit U and V fractions (FZ-35S, qtrihw
	// v2: 9,692 / 9,692 values in U, 2,528 / 2,528 in V, 2,444 / 2,444 with both; Bulldog ASIC Specification 6.8.6.4.3, figure 6.8.25's
	// RND8). bl_rnd is half the output's last bit (with mip-maps the sum is 4 times the 16-weight one). A level blend, through the same
	// adders with U's fraction 0, rounds too: 16 (A (64 - w) + B w) + 0x200 = 16 (A (64 - w) + B w + 32), so (A (64 - w) + B w + 32) >> 6,
	// 64 - w in both of the spec's branches (6.8.6.4.2; FZ-35S, qtrihw v2: 36,864 values, the swapped branch 11,648 / 11,648).
`ifdef TE_MIPMAP
	localparam int BL_S = 10;
	wire  [19:0] bl_rnd = 20'h200;
`else
	localparam int BL_S = 8;
	wire  [3:0]  bl_vf = bl_wv[5:2];
	wire  [17:0] bl_rnd = 18'h80;
`endif
	logic [7:0]  bx_r, bx_g;
	logic [2:0]  ts_c;
	// a one-texel sample's way round all that, the same number of clocks; whichever pixels are near it, it's between what they use
	logic [2:0]  one_ra;
	wire  [2:0]  one_wa = one_ra + 3'd2;
	logic [33:0] one_q;
	logic        tso_c;
	te_ram #(.W(34), .AW(3)) one_d (.clk, .we(pe), .wa(one_wa), .wd({d3_os, d3_t}), .re(pe), .ra(one_ra), .rd(one_q));
	always_ff @(posedge clk)
		if (pe)
		begin
			bl_c <= d2_l ? 1'b0 : !bl_c;
`ifdef TE_QTRI
			bl_h1 <= {bl_fa, bl_fb}; bl_h2 <= bl_h1;
`endif
			bl_la <= 13'(bl_0a) * (13'd16 - 13'(bl_uf)) + 13'(bl_1a) * 13'(bl_uf);
			bl_ua <= 13'(bl_2a) * (13'd16 - 13'(bl_uf)) + 13'(bl_3a) * 13'(bl_uf);
			bl_lb <= 13'(bl_0b) * (13'd16 - 13'(bl_uf)) + 13'(bl_1b) * 13'(bl_uf);
			bl_ub <= 13'(bl_2b) * (13'd16 - 13'(bl_uf)) + 13'(bl_3b) * 13'(bl_uf);
			bl_wv <= bk_wv;
`ifdef TE_MIPMAP
			bl_oa <= e3_o ? {2'b00, one_q[7:0], 10'h0} : 20'(bl_la) * (20'd64 - 20'(bl_wv)) + 20'(bl_ua) * 20'(bl_wv) + bl_rnd;
			bl_ob <= e3_o ? {2'b00, one_q[31:24], 10'h0} : 20'(bl_lb) * (20'd64 - 20'(bl_wv)) + 20'(bl_ub) * 20'(bl_wv) + bl_rnd;
`else
			bl_oa <= 20'(e3_o ? {2'b00, one_q[7:0], 8'h0} : 18'(18'(bl_la) * (18'd16 - 18'(bl_vf)) + 18'(bl_ua) * 18'(bl_vf) + bl_rnd));
			bl_ob <= 20'(e3_o ? {2'b00, one_q[31:24], 8'h0} : 18'(18'(bl_lb) * (18'd16 - 18'(bl_vf)) + 18'(bl_ub) * 18'(bl_vf) + bl_rnd));
`endif
			bx_r <= e3_o ? one_q[23:16] : bl_oa[BL_S +: 8];
			bx_g <= e3_o ? one_q[15:8] : bl_ob[BL_S +: 8];
			// (the SsB isn't filtered: a bilinear sample's is the floor(u, v) texel's, bk[0], as a point sample's is (FZ-35S,
			// bdahw v3: a 16x16 box under a 16x magnify, n 256); two levels: the nearer one's bit)
`ifdef TE_QTRI
			ts_c <= {ts_c[1:0], bk_hd ? (bk_wv[5] ? bk[0][32] : ts_pa) : bk_fb ? (bk_wv[5] == bk_sw ? bk[0][32] : bk[2][32])
				: bk_lin ? (bk_wv[5] ? bk[2][32] : bk[0][32]) : bk[0][32]};
`else
			ts_c <= {ts_c[1:0], bk_lin ? (bk_wv[5] ? bk[2][32] : bk[0][32]) : bk[0][32]};
`endif
			if (e3_o) begin ts_c[2] <= one_q[32]; tso_c <= one_q[33]; end
			one_ra <= one_ra + 3'd1;
		end
`ifdef TE_LODDEBUG
	// (the bench only: texels in the colour of the level they came from, as the M2 emulator's "Mip-map levels" debug setting: LOD 0 red,
	// 1 green, 2 blue, 3 yellow; the level carried from a3_lod to where rt.. are, e4)
	logic [1:0]  ldbg [1:10];
	always_ff @(posedge clk)
		if (pe)
		begin
			ldbg[1] <= a3_lod;
			for (int i = 2; i <= 10; i++) ldbg[i] <= ldbg[i - 1];
		end
	wire  [23:0] ldbg_c = ldbg[10] == 2'd0 ? 24'hff2020 : ldbg[10] == 2'd1 ? 24'h20ff20 : ldbg[10] == 2'd2 ? 24'h2040ff : 24'hffff20;
	wire  [7:0]  rt = t_look ? ldbg_c[23:16] : 8'h0;
	wire  [7:0]  gt = t_look ? ldbg_c[15:8] : 8'h0;
	wire  [7:0]  bt = t_look ? ldbg_c[7:0] : 8'h0;
`else
	wire  [7:0]  rt = t_look ? bx_r : 8'h0;
	wire  [7:0]  gt = t_look ? bx_g : 8'h0;
	wire  [7:0]  bt = t_look ? bl_oa[BL_S +: 8] : 8'h0;
`endif
	wire  [7:0]  at = t_look ? bl_ob[BL_S +: 8] : 8'h0;
	// (no lookup: the PIP stage's SSB for the held texel; Disable Texture: 0, the mapper in reset)
	wire         ts = t_look && ts_c[2];
	wire         tso = t_look && tso_c;     // (the other lane's, for a four pixel: tso .. dsbo8)

	// ---- the texture blend: T1, T2 ------------------------------------------------------------------------------------------
	logic        e1_v, e2_v, e3_v, e4_v, t2_v, t3_v, t4_v, t5_v, t6_v, t7_v, t8_v;
	wire  [7:0]  ri = fa_q[31:24], gi = fa_q[23:16], bi = fa_q[15:8], ai = fa_q[7:0];
	wire  [31:0] tcst = ts ? tm_c3 : tm_c2;
	wire  [7:0]  tcst_a = {tcst[30:24], tcst[30]};
	logic [23:0] tb_a, tb_b, tb_t;
	function automatic logic [23:0] tsel(input logic [2:0] s, input logic [23:0] i, input logic [7:0] aiv, input logic [23:0] t, input logic [7:0] atv,
		input logic [23:0] c, input logic [7:0] ca);
		case (s)
			3'd0: return {3{aiv}};
			3'd1: return i;
			3'd2: return {3{atv}};
			3'd3: return t;
			3'd4: return {3{ca}};
			3'd5: return c;
			default: return {3{aiv}};       // (reserved 6, 7: input 0, FZ-35S settle2 TB, settle6a c: rule TM-P3)
		endcase
	endfunction
	function automatic logic [7:0] asel(input logic [1:0] s, input logic [7:0] aiv, input logic [7:0] atv, input logic [7:0] ca);
		case (s)
			2'd0: return aiv;
			2'd1: return atv;
			2'd2: return ca;
			default: return aiv;            // (reserved 3: input 0, rule TM-P3)
		endcase
	endfunction
	assign tb_a = tsel(tm_tab[2:0], {ri, gi, bi}, ai, {rt, gt, bt}, at, tcst[23:0], tcst_a);
	assign tb_b = tsel(tm_tab[5:3], {ri, gi, bi}, ai, {rt, gt, bt}, at, tcst[23:0], tcst_a);
	assign tb_t = tsel(tm_tab[8:6], {ri, gi, bi}, ai, {rt, gt, bt}, at, tcst[23:0], tcst_a);
	wire  [7:0]  ta_a = asel(tm_tab[12:11], ai, at, tcst_a), ta_b = asel(tm_tab[14:13], ai, at, tcst_a);
	wire         t_mul = tm_tab[17];
	// lerp: ((255 - t) * a + t * b) >> 8, one adder array (FZ-35S, bdahw v3: a ff b 01 t 81 reads 7e, not
	// two truncations' 7d), t 255 b, t 0 a; the sum is at most 255 * 255, so 16 bits hold it. Multiply: a * b >> 8, either 255 the other
	logic [15:0] tp1_r, tp1_g, tp1_b, tp1_a, tp2_r, tp2_g, tp2_b;
	logic [23:0] tq_a, tq_b, tq_t;
	logic [7:0]  tq_aa, tq_ab;
	function automatic logic [7:0] tbl(input logic mul, input logic [7:0] x, input logic [7:0] z, input logic [7:0] t, input logic [15:0] p1, input logic [15:0] p2);
		logic [15:0] s;
		s = p1 + p2;
		if (mul) return z == 8'd255 ? x : x == 8'd255 ? z : p2[15:8];
		return t == 8'd255 ? z : t == 8'd0 ? x : s[15:8];
	endfunction
	wire  [7:0]  tbl_r = tbl(t_mul, tq_a[23:16], tq_b[23:16], tq_t[23:16], tp1_r, tp2_r);
	wire  [7:0]  tbl_g = tbl(t_mul, tq_a[15:8], tq_b[15:8], tq_t[15:8], tp1_g, tp2_g);
	wire  [7:0]  tbl_b = tbl(t_mul, tq_a[7:0], tq_b[7:0], tq_t[7:0], tp1_b, tp2_b);
	wire  [7:0]  tbl_a = tq_ab == 8'd255 ? tq_aa : tq_aa == 8'd255 ? tq_ab : tp1_a[15:8];
	logic [31:0] i_d, t_d;              // ri.. and rt.., for T2
	logic [7:0]  ti_r, ti_g, ti_b, ti_a;
	logic [7:0]  td_r, td_g, td_b, td_a;// a clock on
	logic        ts2, ts3, ts4, ts5, ts6, ts7;
	logic        tso2, tso3, tso4, dsbo5, dsbo6, dsbo7, dsbo8;

	// ---- the destination ------------------------------------------------------------------------------------------------
	logic [7:0]  sr, sg, sb, sa;        // the source pixel
	logic        dsb_s;                 // its destination bit
	logic        taz5, taz6, taz7, tcz5, tcz6, tcz7;    // the texture unit's alpha (after the clamp controls), its colour: zero, for the discards

	logic [7:0]  tp_an;
	always_comb
	begin
		logic [1:0] cn;
		// AClampCntl: [5:4] for alpha 0xff, [1:0] for alpha 0 (BDA spec 6.10.2.6.8.1; measured on an FZ-35S); a field of
		// 3 (reserved in the spec) forces 0 as 2 does (measured too)
		if (td_a == 8'd0) cn = db_sa[1:0];
		else if (td_a == 8'd255) cn = db_sa[5:4];
		else cn = db_sa[3:2];
		case (cn)
			2'd0: tp_an = td_a;
			2'd1: tp_an = 8'd255;
			default: tp_an = 8'd0;
		endcase
	end

	function automatic logic [7:0] tin(input logic [1:0] s, input logic [7:0] ti, input logic [7:0] cst, input logic [7:0] src, input logic [7:0] tia, input logic rj);
		logic [7:0] v;
		case (s)
			2'd0: v = ti;
			2'd1: v = cst;
			2'd2: v = ~src;
			default: v = tia;
		endcase
		return rj ? v >> 3 : v;
	endfunction
	// (SrcInSel 3: the texture's alpha after the clamp, as TexInSel 3, the register text 6.10.2.6.7.5, not the source's alpha of the C
	// model: FZ-35S, colb sin3=t, 4 cells, colb2 16)
	function automatic logic [7:0] sin(input logic [1:0] s, input logic [7:0] src, input logic [7:0] cst, input logic [7:0] ti, input logic [7:0] tia, input logic rj);
		logic [7:0] v;
		case (s)
			2'd0: v = src;
			2'd1: v = cst;
			2'd2: v = ~ti;
			default: v = tia;
		endcase
		return rj ? v >> 3 : v;
	endfunction
	function automatic logic [7:0] coef(input logic [1:0] s, input logic [7:0] tpa, input logic [7:0] sra, input logic [7:0] c, input logic [7:0] o, input logic cmp);
		logic [7:0] v;
		case (s)
			2'd0: v = tpa;
			2'd1: v = sra;
			2'd2: v = c;
			default: v = o;
		endcase
		return cmp ? ~v : v;
	endfunction

	// the alpha's constant and the destination bit
	wire         da_sel = db_da[3:2] == 2'd0 ? ts4 : db_da[3:2] == 2'd1 ? dsb_s : 1'b0;
	wire  [7:0]  da_const = da_sel ? db_dac[7:0] : db_dac[23:16];
	logic        dsb_n;
	always_comb
		if (blen)
			case (db_ssb[1:0])
				2'd0: dsb_n = ts4;
				2'd1: dsb_n = db_ssb[2];
				2'd2: dsb_n = dsb_s;
				default: dsb_n = 1'b0;      // (DSBSel 3, reserved: 0 on the FZ-35S, dsb)
			endcase
		else dsb_n = ts4;
	// (the colour coefficients' constants go by the source pixel's destination bit, not the one to be written: BDA spec)
	wire         tcs = db_tmul[3:2] == 2'd0 ? ts4 : db_tmul[3:2] == 2'd1 ? dsb_s : 1'b0;
	wire         scs = db_smul[3:2] == 2'd0 ? ts4 : db_smul[3:2] == 2'd1 ? dsb_s : 1'b0;
	wire  [31:0] tcc = tcs ? db_tc1 : db_tc0;
	wire  [31:0] scc = scs ? db_sc1 : db_sc0;

	// operands (without the blend, the colour by 255), then their products
	logic [7:0]  o_tr, o_tg, o_tb, o_sr, o_sg, o_sb, o_cr, o_cg, o_cb, o_dr, o_dg, o_db;
	logic [7:0]  b_tr, b_tg, b_tb, b_sr, b_sg, b_sb;
	function automatic logic [7:0] pick(input logic [7:0] c, input logic [7:0] v, input logic [15:0] p);
		return c == 8'd255 ? v : v == 8'd255 ? c : p[15:8];
	endfunction
	// ALUSel cn (ALUCntl[7:3], 5 bits): [4] Boolean, its output for A,B = 11 10 01 00 in [3:0]; else [3] subtract, [2] B - A, [1] no clamp,
	// [0] unused. FinalDivide fd (ALUCntl[2:0]): the shift, then the clamp. The BDA spec's C model (C_ALU); all 32 codes and FinalDivide 1, 2,
	// 7 measured on an FZ-35S (a test disc's lists, 2026-11-16)
	function automatic logic [7:0] alu(input logic [7:0] x, input logic [7:0] z, input logic [4:0] cn, input logic [2:0] fd);
		logic [8:0] r9;
		logic [11:0] bo;
		logic borrow;
		logic [3:0] bsel;
		borrow = 1'b0;
		bsel = cn[3:0];
		if (cn[4]) begin r9[8] = 1'b0; for (int i = 0; i < 8; i++) r9[i] = bsel[{x[i], z[i]}]; end
		else if (!cn[3]) r9 = 9'(x) + 9'(z);
		else if (cn[2]) begin r9 = 9'(z) - 9'(x); borrow = z < x; end
		else begin r9 = 9'(x) - 9'(z); borrow = x < z; end
		case (fd)
			3'd1: bo = 12'(r9) << 1;
			3'd2: bo = 12'(r9) << 2;
			3'd3: bo = 12'(r9) << 3;
			3'd7: bo = 12'(r9) >> 1;
			3'd6: bo = 12'(r9) >> 2;
			3'd5: bo = 12'(r9) >> 3;
			default: bo = 12'(r9);
		endcase
		if (!cn[4] && !cn[1])
		begin
			if (bo > 12'd255) bo = 12'd255;
			if (borrow) bo = 12'd0;
		end
		return bo[7:0];
	endfunction
	wire  [7:0]  bl_ro = blen ? alu(b_tr, b_sr, db_alu[7:3], db_alu[2:0]) : b_tr;
	wire  [7:0]  bl_go = blen ? alu(b_tg, b_sg, db_alu[7:3], db_alu[2:0]) : b_tg;
	wire  [7:0]  bl_bo = blen ? alu(b_tb, b_sb, db_alu[7:3], db_alu[2:0]) : b_tb;
	// Status ALUStat (CPUST): each channel's ALU result before the final divide and the clamp, < 0 (a subtract's borrow), = 0 (its 9 bits),
	// > 0: {<, =, >}. FZ-35S privprobe 2b (A - B clamped: red < 0, green = 0, blue > 0 reads 0x1110), 2d, 2j; the other operations and
	// FinalDivide are not measured: the same three answers taken from the same sum
	function automatic logic [2:0] alst(input logic [7:0] x, input logic [7:0] z, input logic [4:0] cn);
		logic [8:0] r9;
		logic [3:0] bsel;
		logic lt;
		lt = 1'b0;
		bsel = cn[3:0];
		if (cn[4]) begin r9[8] = 1'b0; for (int i = 0; i < 8; i++) r9[i] = bsel[{x[i], z[i]}]; end
		else if (!cn[3]) r9 = 9'(x) + 9'(z);
		else if (cn[2]) begin r9 = 9'(z) - 9'(x); lt = z < x; end
		else begin r9 = 9'(x) - 9'(z); lt = x < z; end
		return {lt, r9 == 9'd0, !lt && r9 != 9'd0};
	endfunction
	logic [8:0]  al7;                  // (the pixel in T7's: red, green, blue, each <, =, >)

	logic [3:0]  dx3, dx4, dx5, dx6;    // y, x
	wire  [31:0] dith_m = dx6[3] ? db_dmb : db_dma;
	wire  [2:0]  dith_i = 3'd7 ^ dx6[2:0];
	wire  [3:0]  dith_v = dith_m[{dith_i, 2'b00} +: 4];
	function automatic logic [7:0] dith(input logic [7:0] c, input logic [3:0] d);
		logic signed [9:0] r;
		r = $signed({2'b00, c}) + 10'($signed(d));
		if (r > 10'sd255) return 8'd255;
		if (r < 10'sd0) return 8'd0;
		return r[7:0];
	endfunction

	logic [7:0]  ds_r, ds_g, ds_b, ds8_r, ds8_g, ds8_b;
	logic [7:0]  da5, da6, da7, da8;
	logic        dsb5, dsb6, dsb7, dsb8;
	logic [15:0] w16_8;
	logic        old8;

	wire         c_zp = fc_q[73], c_zb = fc_q[72];
	wire         ssbdis = db_discard[2] && !ts7;
	// (the texture unit's output, not the blend's: BDA spec)
	wire         adis = db_discard[0] && taz7;
	wire         rgbdis = db_discard[1] && tcz7;
	wire         dis = ssbdis || adis || rgbdis;
	wire         c_wr = t7_v && !dis && c_zp && db_super[0];
	// (Status: FBClip, WinClip, ZClip from the walk; ALUStat and ZFuncStat from a pixel no other discard takes, T7 (ZFuncStat at the Z
	// test's own stage when nothing can discard it later: st_zf1); AnyRend from a write)
	wire         st_t7 = t7_v && !dis;
	assign       st_ev = {v0_try && fbclipdis, v0_try && winclipdis, v0_try && st_zclip, st_t7 ? al7 : 9'd0,
		(st_t7 ? fc_q[77:75] : 3'd0) | st_zf1, c_wr};
	// At 16 bits a pixel DESTOUTMASK is the byte enables of the 32-bit word of two pixels (8, 4: the high, low byte of the pixel at
	// the lower address; 2, 1 the other's: FZ-35S, dsb cells 122-127, dsb2 part a 520 / 520 cells; Z is written whatever the mask), applied
	// in te_cache: the old pixel isn't read
	wire         old7 = 1'b0;

	assign z_wn = t7_v && !dis && c_zb && db_user[9];
	assign z_wa = fc_q[27:0];
	assign c_wn = c_wr;
	assign c_wa = fc_q[55:28];
	assign c_rn = (t2_v && sren) || old7;
	assign c_ra = old7 ? fc_q[55:28] : fb_q[27:0];
	assign c_rs32 = !old7 && db_sctl[0];
	assign z_wd = w16_8;
	// (16 bits: bit 16 the other lane's DSB, for a four-pixel word, te_cache)
	assign c_wd = db_dctl[0] ? {dsb8, da8[7:1], ds8_r, ds8_g, ds8_b} : {15'h0, dsbo8, dsb8, ds8_r[7:3], ds8_g[7:3], ds8_b[7:3]};
	assign c_wbe = d_mask;
	assign c_wwait = old8;

	// a source other than the place written (unless the two can't meet: below), or something handed from pixel to pixel later than it's
	// taken, or both of the colour RAM's reads: a pixel at a time
	//
	// Where they can't meet: a pixel is only written inside the frame buffer clip (fbclipdis), so at destination offsets 0 up to
	// (yclip - 1) * dstride + xclip pixels; the source is read at (yoff + y) * sstride + xoff + x for the same x and y. If those two byte
	// ranges are apart, no pixel can read what another writes, and the source is read in the pipeline as the destination would be (Battle
	// Tryst blends its stages' backdrops in from a picture elsewhere, most of a frame's pixels). A read for a pixel the clip then discards
	// doesn't matter. Worked out over two clocks from the registers: a triangle's set-up takes longer.
	logic signed [33:0] ov_dn, ov_sn0, ov_sn1;     // pixels: the destination's end; the source's first row's and last row's start
	logic        ov_apart;
	always_ff @(posedge clk)
	begin
		logic signed [33:0] dlo, dhi, slo, shi;
		logic signed [13:0] yc, xc, yo, xo;
		yc = 14'(db_fbclip[10:0]); xc = 14'(db_fbclip[26:16]);
		yo = 14'($signed(db_soff[11:0])); xo = 14'($signed(db_soff[27:16]));
		ov_dn <= 34'(yc - 14'sd1) * 34'(db_dstride[10:0]) + 34'(xc);
		ov_sn0 <= 34'(yo) * 34'(db_sstride[10:0]) + 34'(xo);
		ov_sn1 <= (34'(yo) + 34'(yc) - 34'sd1) * 34'(db_sstride[10:0]) + 34'(xo) + 34'(xc);
		dlo = 34'(db_dbase);
		dhi = 34'(db_dbase) + (db_dctl[0] ? ov_dn <<< 2 : ov_dn <<< 1);
		slo = 34'(db_sbase) + (db_sctl[0] ? ov_sn0 <<< 2 : ov_sn0 <<< 1);
		shi = 34'(db_sbase) + (db_sctl[0] ? ov_sn1 <<< 2 : ov_sn1 <<< 1);
		// (apart, and neither past the address space's ends, where the core's sums would wrap)
		ov_apart <= (shi <= dlo || slo >= dhi) && slo >= 34'sd0 && shi <= 34'sh100000000 && dhi <= 34'sh100000000 && yc > 14'sd0 && xc > 14'sd0;
	end
	// A source read sees what earlier spans and triangles wrote, but not a pixel written earlier in the same span: its old value (FZ-35S,
	// colb coh=sp, colb2: offsets -1, -2, 408 deciding pixels). So where source and destination can meet, the
	// pipeline empties before each span, not before each pixel (serial_sp): inside the span the reads run ahead of the writes, at T2
	// against T8. (Past six pixels back in the same span the core's read would see the write; the chip's is not measured there: parked)
	assign       serial_sp = (sren && !ov_apart && (db_sbase != db_dbase || db_soff[27:16] != 12'd0 || db_soff[11:0] != 12'd0 || db_sstride != db_dstride
		|| db_sctl[0] != db_dctl[0])) || (sren && !db_dctl[0] && d_mask != 4'hf);
	assign       serial = blen && db_da[1:0] == 2'd3;

	// valids
	assign       p_any = v1_v || v2_v || v3_v || v4_v || v5_v || v6_v || v7_v || v8_v || vx_v || v9_v || a1_e || a2_e || a3_e || a4_e || a5_e || d0_e || d1_e || d2_e
		|| e1_v || e2_v || e3_v || e4_v || t2_v || t3_v || t4_v || t5_v || t6_v || t7_v || t8_v;

	always_ff @(posedge clk)
		if (rst)
		begin
			v1_v <= 1'b0; v2_v <= 1'b0; v3_v <= 1'b0; v4_v <= 1'b0; v5_v <= 1'b0; v6_v <= 1'b0; v7_v <= 1'b0; v8_v <= 1'b0; v9_v <= 1'b0;
			vx_v <= 1'b0;
			a1_v <= 1'b0; a2_v <= 1'b0; a3_v <= 1'b0; a4_v <= 1'b0; a5_v <= 1'b0; d0_v <= 1'b0; d1_v <= 1'b0; d2_v <= 1'b0;
			a1_e <= 1'b0; a2_e <= 1'b0; a3_e <= 1'b0; a4_e <= 1'b0; a5_e <= 1'b0; d0_e <= 1'b0; d1_e <= 1'b0; d2_e <= 1'b0;
`ifdef TE_QTRI
			a1_l <= 1'b0; a2_l <= 1'b0; a3_l <= 1'b0; a4_l <= 1'b0; a5_l <= 1'b0; d0_l <= 1'b0; d1_l <= 1'b0; d2_l <= 1'b0;
`endif
			e1_v <= 1'b0; e2_v <= 1'b0; e3_v <= 1'b0; e4_v <= 1'b0;
			t2_v <= 1'b0; t3_v <= 1'b0; t4_v <= 1'b0; t5_v <= 1'b0; t6_v <= 1'b0; t7_v <= 1'b0; t8_v <= 1'b0;
`ifdef TE_QTRI
			tk <= 3'd0;
`else
			tk_i <= 1'b0;
`endif
			a1_o <= 1'b0; a2_o <= 1'b0; a3_o <= 1'b0; a4_o <= 1'b0; a5_o <= 1'b0; d0_o <= 1'b0; d1_o <= 1'b0; d2_o <= 1'b0;
			e1_o <= 1'b0; e2_o <= 1'b0; e3_o <= 1'b0;
			a1_l0 <= 1'b0; a2_l0 <= 1'b0; a3_l0 <= 1'b0; a4_l0 <= 1'b0; a5_l0 <= 1'b0;
			a1_l1 <= 1'b0; a2_l1 <= 1'b0; a3_l1 <= 1'b0; a4_l1 <= 1'b0; a5_l1 <= 1'b0;
			a1_sb <= 1'b0; a2_sb <= 1'b0; a3_sb <= 1'b0; a4_sb <= 1'b0; a5_sb <= 1'b0; d0_sb <= 1'b0; d1_sb <= 1'b0; d2_sb <= 1'b0;
			fw <= 5'd0; fa_r <= 5'd0; fb_r <= 5'd0; fc_r <= 5'd0;
		end
		else
		begin
			if (pu)
			begin
				v1_v <= v0_ok || (v0_go && t_tex && (wk_lr ? px + 14'sd2 >= pxe : px - 14'sd2 <= pxe)) || v0_ph; v2_v <= v1_ok; v3_v <= v2_v; v4_v <= v3_v; v5_v <= v4_v; v6_v <= v5_v; v7_v <= v6_v; v8_v <= v7_v;
				vx_v <= v8_v; v9_v <= vx_v;
				if (f_push) fw <= fw + 5'd1;
			end
			if (pe)
			begin
				a1_v <= v9_v && t_look;
				a1_e <= v9_v && (!t_look || t_one || tk_last);
				a1_o <= v9_v && t_look && t_one;
`ifdef TE_QTRI
				a1_l <= v9_v && (!t_look || (!t_one && (tk_last || (t_qt && tk == 3'd1))));   // (as d2_e && !d2_o, with the earlier loads)
				a2_l <= a1_l; a3_l <= a2_l; a4_l <= a3_l; a5_l <= a4_l; d0_l <= a5_l; d1_l <= d0_l; d2_l <= d1_l;
				if (v9_v && t_look && !t_one) tk <= tk_last ? 3'd0 : tk + 3'd1;
`else
				if (v9_v && t_look && !t_one) tk_i <= !tk_i;
`endif
				a2_o <= a1_o; a3_o <= a2_o; a4_o <= a3_o; a5_o <= a4_o; d0_o <= a5_o; d1_o <= d0_o; d2_o <= d1_o;
				a1_l0 <= (t_lpt && !t_wp) || t_lb2 || t_ll0; a1_l1 <= (t_lpt && t_wp) || t_ll1 || t_lb2;
				a2_l0 <= a1_l0; a3_l0 <= a2_l0; a4_l0 <= a3_l0; a5_l0 <= a4_l0;
				a2_l1 <= a1_l1; a3_l1 <= a2_l1; a4_l1 <= a3_l1; a5_l1 <= a4_l1;
				a1_sb <= t_sb; a2_sb <= a1_sb; a3_sb <= a2_sb; a4_sb <= a3_sb; a5_sb <= a4_sb; d0_sb <= a5_sb; d1_sb <= d0_sb; d2_sb <= d1_sb;
				a1_ph <= t_ph; a2_ph <= a1_ph; a3_ph <= a2_ph; a4_ph <= a3_ph; a5_ph <= a4_ph;
				e1_o <= d2_o; e2_o <= e1_o; e3_o <= e2_o;
				a2_v <= a1_v; a3_v <= a2_v; a4_v <= a3_v; a5_v <= a4_v; d0_v <= a5_v; d1_v <= d0_v; d2_v <= d1_v;
				a2_e <= a1_e; a3_e <= a2_e; a4_e <= a3_e; a5_e <= a4_e; d0_e <= a5_e; d1_e <= d0_e; d2_e <= d1_e;
				e1_v <= d2_e; e2_v <= e1_v; e3_v <= e2_v; e4_v <= e3_v;
				t2_v <= e4_v; t3_v <= t2_v; t4_v <= t3_v; t5_v <= t4_v; t6_v <= t5_v; t7_v <= t6_v; t8_v <= t7_v;
				if (e3_v) fa_r <= fa_r + 5'd1;
				if (e4_v) fb_r <= fb_r + 5'd1;
				if (t6_v) fc_r <= fc_r + 5'd1;
			end
		end

	always_ff @(posedge clk)
		if (pe)
		begin
			// E6: T1 (255 - t: a cast would widen t before the ~, so the 8 bits are taken first)
			tp1_r <= {8'h00, ~tb_t[23:16]} * 16'(tb_a[23:16]);
			tp1_g <= {8'h00, ~tb_t[15:8]} * 16'(tb_a[15:8]);
			tp1_b <= {8'h00, ~tb_t[7:0]} * 16'(tb_a[7:0]);
			tp2_r <= 16'(t_mul ? tb_a[23:16] : tb_t[23:16]) * 16'(tb_b[23:16]);
			tp2_g <= 16'(t_mul ? tb_a[15:8] : tb_t[15:8]) * 16'(tb_b[15:8]);
			tp2_b <= 16'(t_mul ? tb_a[7:0] : tb_t[7:0]) * 16'(tb_b[7:0]);
			tp1_a <= ta_a * ta_b;
			tq_a <= tb_a; tq_b <= tb_b; tq_t <= tb_t; tq_aa <= ta_a; tq_ab <= ta_b;
			i_d <= {ri, gi, bi, ai};
			t_d <= {rt, gt, bt, at};
			ts2 <= ts; tso2 <= tso;
			// T2
			case (tm_tab[10:9])
				2'd0: begin ti_r <= i_d[31:24]; ti_g <= i_d[23:16]; ti_b <= i_d[15:8]; end
				2'd1: begin ti_r <= t_d[31:24]; ti_g <= t_d[23:16]; ti_b <= t_d[15:8]; end
				2'd2: begin ti_r <= tbl_r; ti_g <= tbl_g; ti_b <= tbl_b; end
				default: begin ti_r <= 8'h0; ti_g <= 8'h0; ti_b <= 8'h0; end
			endcase
			case (tm_tab[16:15])
				2'd0: ti_a <= i_d[7:0];
				2'd1: ti_a <= t_d[7:0];
				2'd2: ti_a <= tbl_a;     // (its own multiplier, whichever the colours' function)
				default: ti_a <= 8'h0;
			endcase
			ts3 <= ts2; tso3 <= tso2;
			dx3 <= fb_q[31:28];
			// T3: the source
			td_r <= ti_r; td_g <= ti_g; td_b <= ti_b; td_a <= ti_a;
			ts4 <= ts3; tso4 <= tso3;
			dx4 <= dx3;
			if (!sren) begin sr <= 8'h0; sg <= 8'h0; sb <= 8'h0; sa <= 8'h0; dsb_s <= 1'b0; end
			else if (db_sctl[0])
			begin
				sr <= c_q[23:16]; sg <= c_q[15:8]; sb <= c_q[7:0];
				// (the 7-bit alpha's MSB is always copied to its LSB: SrcMSBRep has no effect at 32 bpp, FZ-35S,
				// bdahw v3: source alpha 40 reads 81 either way)
				sa <= {c_q[30:24], c_q[30]};
				dsb_s <= c_q[31];
			end
			else
			begin
				sr <= {c_q[14:10], db_sctl[1] ? c_q[14:12] : 3'b000};
				sg <= {c_q[9:5], db_sctl[1] ? c_q[9:7] : 3'b000};
				sb <= {c_q[4:0], db_sctl[1] ? c_q[4:2] : 3'b000};
				sa <= 8'h0;
				dsb_s <= c_q[15];
			end
			// T4: the operands
			if (blen)
				case (db_da[1:0])
					2'd0: da5 <= tp_an;
					2'd1: da5 <= da_const;
					2'd2: da5 <= sa;
					default: da5 <= 8'h0;   // (this pixel's red ALU, T6)
				endcase
			else da5 <= tp_an;
			dsb5 <= dsb_n; dsbo5 <= tso4;
			taz5 <= tp_an == 8'd0;
			tcz5 <= td_r == 8'd0 && td_g == 8'd0 && td_b == 8'd0;
			ts5 <= ts4;
			dx5 <= dx4;
			o_tr <= blen ? tin(db_tmul[7:6], td_r, db_constin[23:16], sr, tp_an, db_tmul[0]) : td_r;
			o_tg <= blen ? tin(db_tmul[7:6], td_g, db_constin[15:8], sg, tp_an, db_tmul[0]) : td_g;
			o_tb <= blen ? tin(db_tmul[7:6], td_b, db_constin[7:0], sb, tp_an, db_tmul[0]) : td_b;
			o_sr <= sin(db_smul[7:6], sr, db_constin[23:16], td_r, tp_an, db_smul[0]);
			o_sg <= sin(db_smul[7:6], sg, db_constin[15:8], td_g, tp_an, db_smul[0]);
			o_sb <= sin(db_smul[7:6], sb, db_constin[7:0], td_b, tp_an, db_smul[0]);
			o_cr <= blen ? coef(db_tmul[5:4], tp_an, sa, tcc[23:16], sr, db_tmul[1]) : 8'd255;
			o_cg <= blen ? coef(db_tmul[5:4], tp_an, sa, tcc[15:8], sg, db_tmul[1]) : 8'd255;
			o_cb <= blen ? coef(db_tmul[5:4], tp_an, sa, tcc[7:0], sb, db_tmul[1]) : 8'd255;
			o_dr <= coef(db_smul[5:4], tp_an, sa, scc[23:16], td_r, db_smul[1]);
			o_dg <= coef(db_smul[5:4], tp_an, sa, scc[15:8], td_g, db_smul[1]);
			o_db <= coef(db_smul[5:4], tp_an, sa, scc[7:0], td_b, db_smul[1]);
			// T5: the products
			b_tr <= pick(o_cr, o_tr, o_cr * o_tr);
			b_tg <= pick(o_cg, o_tg, o_cg * o_tg);
			b_tb <= pick(o_cb, o_tb, o_cb * o_tb);
			b_sr <= pick(o_dr, o_sr, o_dr * o_sr);
			b_sg <= pick(o_dg, o_sg, o_dg * o_sg);
			b_sb <= pick(o_db, o_sb, o_db * o_sb);
			da6 <= da5; dsb6 <= dsb5; dsbo6 <= dsbo5; ts6 <= ts5; dx6 <= dx5;
			taz6 <= taz5; tcz6 <= tcz5;
			// T6: the ALU, the dither
			ds_r <= dith_on ? dith(bl_ro, dith_v) : bl_ro;
			ds_g <= dith_on ? dith(bl_go, dith_v) : bl_go;
			ds_b <= dith_on ? dith(bl_bo, dith_v) : bl_bo;
			al7 <= blen ? {alst(b_tr, b_sr, db_alu[7:3]), alst(b_tg, b_sg, db_alu[7:3]), alst(b_tb, b_sb, db_alu[7:3])} : 9'd0;
			da7 <= blen && db_da[1:0] == 2'd3 ? bl_ro : da6; dsb7 <= dsb6; dsbo7 <= dsbo6; ts7 <= ts6;
			taz7 <= taz6; tcz7 <= tcz6;
			// T7: on to the writes
			ds8_r <= ds_r; ds8_g <= ds_g; ds8_b <= ds_b;
			da8 <= da7; dsb8 <= dsb7; dsbo8 <= dsbo7;
			w16_8 <= fc_q[71:56];
			old8 <= old7;
		end

	// ---- the machine ---------------------------------------------------------------------------------------------------
	logic [7:0]  rcnt;
	logic [15:0] roffs;
	logic [31:0] end_set, ist_set;
	logic        df_cp;                 // (ist_set carries a DfInstrIntVect: it replaces bits 7:0)
	localparam bit GCARC = 1'b1;        // (GC-UI, GC-INT: every build)
	logic        run_stop, start_p;
	// Low-latency lists (Mercury's, IMSA's): the TE is started on a list still being written and IWP moves on as it is. The TE takes
	// the list word by word and waits wherever IRP has caught up with IWP, also inside an instruction (IRP then reads as IWP; a triangle
	// is drawn once its vertices are in); a write of IWP past IRP goes on with the list. Such a wait is a suspend, not a stop: no
	// immediate interrupt (Bulldog ASIC Specification 6.3.3; FZ-35S, tehw v6, v7). A stop is a pause
	// by an instruction, STPL at IRP = IWP, STPI / STEP, or an instruction the TE doesn't have: those want STRT / RSTRT
	logic        l_end;                 // suspended at the list's end between two instructions, IWP's write resumes it
	logic        l_mid, l_ret;          // suspended inside an instruction (I_WAIT once the caches are flushed); it goes on in V_FIELD (1) or I_REGS
	wire  [29:0] l_room = gc_iwp[29:0] - gc_irp[29:0];   // the list's bytes written beyond IRP
	wire         l_wait = l_room == 30'd0;
	// (not only at IWP: IMSA's clearing list ends at a pause instruction, and the caches took another 1,162 clocks in the bench)
	assign       irp_early = st != I_STOP && st != I_WAIT;
	wire         fl_done = st == I_FLUSH && !c_flush && c_fdone && z_fdone;   // the caches' flush ends in this clock
`ifdef TE_WATCH
	wire  [127:0] w_now = {7'(st), l_end, l_mid, l_ret, start_p, run_stop, w_on, p_any, gc_icntl, vf_i, rcnt, gc_ist[15:0],
	                       2'b00, gc_irp[29:0], 2'b00, gc_iwp[29:0], vn};
	wire  [31:0] w_mm = md(gc_master, r_d, r_mode);
	wire         w_hit = r_we && r_unit == 3'd0 && r_reg == 9'd0 && w_mm[0] && !gc_master[0];
	wire         w_act = st != I_STOP || l_end;      // (not idle: the resets at boot and between programs find it idle)
	always_ff @(posedge clk)
		if (rst) begin w_n <= 16'd0; w_first <= 128'd0; w_last <= 128'd0; end
		else if (w_hit)
		begin
			if (w_n != 16'hffff) w_n <= w_n + 16'd1;
			if (w_act && w_first == 128'd0) w_first <= w_now;
			if (w_act) w_last <= w_now;
		end

	logic        w_open;
	logic [31:0] wr_open, wr_susp, wr_wait, wr_busy;      // the runs going on
	logic [31:0] wm_open, wm_susp, wm_wait, wm_busy;      // the period's longest
	logic [6:0]  wm_st;
	logic [23:0] wc_bad;
	logic [7:0]  wc_ill;
	logic [15:0] wc_end, wc_int;
	wire         w_start = r_we && r_unit == 3'd0 && r_reg == 9'd3 && (ic_new[5] || ic_new[4]);
	wire         w_susp = w_open && st == I_STOP && l_end;
	wire         w_wait = st == I_WAIT;
	wire         w_busy = w_open && st != I_STOP && st != I_WAIT;
	function automatic logic [31:0] w_inc(input logic [31:0] v);
		return v == 32'hffffffff ? v : v + 32'd1;
	endfunction
	always_ff @(posedge clk)
		if (rst)
		begin
			w_open <= 1'b0; w2 <= 200'd0;
			wr_open <= 32'd0; wr_susp <= 32'd0; wr_wait <= 32'd0; wr_busy <= 32'd0;
			wm_open <= 32'd0; wm_susp <= 32'd0; wm_wait <= 32'd0; wm_busy <= 32'd0; wm_st <= 7'd0;
			wc_bad <= 24'd0; wc_ill <= 8'd0; wc_end <= 16'd0; wc_int <= 16'd0;
		end
		else
		begin
			if (w_start) w_open <= 1'b1;
			else if (ist_set[9]) w_open <= 1'b0;
			wr_open <= w_open ? w_inc(wr_open) : 32'd0;
			wr_susp <= w_susp ? w_inc(wr_susp) : 32'd0;
			wr_wait <= w_wait ? w_inc(wr_wait) : 32'd0;
			wr_busy <= w_busy ? w_inc(wr_busy) : 32'd0;
			if (w_tick)
			begin
				w2 <= {wm_open, wm_susp, wm_wait, wm_busy, wm_st, 1'b0, wc_bad, wc_ill, wc_end, wc_int};
				// (a run going on over the tick counts on into the next period)
				wm_open <= wr_open; wm_susp <= wr_susp; wm_wait <= wr_wait; wm_busy <= wr_busy; wm_st <= 7'(st);
				wc_bad <= 24'd0; wc_ill <= 8'd0; wc_end <= 16'd0; wc_int <= 16'd0;
			end
			else
			begin
				if (wr_open > wm_open) wm_open <= wr_open;
				if (wr_susp > wm_susp) wm_susp <= wr_susp;
				if (wr_wait > wm_wait) wm_wait <= wr_wait;
				if (wr_busy > wm_busy) begin wm_busy <= wr_busy; wm_st <= 7'(st); end
				if (w_open && !ist_set[9] && st == I_STOP && !l_end && wc_bad != 24'hffffff) wc_bad <= wc_bad + 24'd1;
				if (ist_set[13] && wc_ill != 8'hff) wc_ill <= wc_ill + 8'd1;
				if (ist_set[10] && wc_end != 16'hffff) wc_end <= wc_end + 16'd1;
				if (ist_set[9] && wc_int != 16'hffff) wc_int <= wc_int + 16'd1;
			end
		end
`endif
	wire  [31:0] iwp_new = md(gc_iwp, r_d, r_mode);
	logic [13:0] mm_dst;
	logic        mm_pip;
	// (TEDCntl keeps no bits: a write's set / clear acts on 0, FZ-35S settle6d td / tda, settle7 td7: rule GC-TEDCLR)
	wire  [31:0] dc_new = md(32'h0, ls_d, ls_a[12:11]);
	wire         regs_end = rcnt == 8'hff;  // (once it's been counted down past the last)

	always_ff @(posedge clk)
	begin
		ls_we <= ls_hold;
		ld_tram <= 1'b0;
		ld_pip <= 1'b0;
		vw_e <= 1'b0;
		lb_inv <= 1'b0;
		c_flush <= 1'b0;
		c_fdone <= !c_flush && (c_fdone || cc_flushed);
		z_fdone <= !c_flush && (z_fdone || zc_flushed);
		ist_set <= 32'h0;
		df_cp <= 1'b0;
		rf_we <= 1'b0;
		// the fixed-point value of the last clock's float
		fx_to <= 2'd3;
		case (fx_to)
			2'd0: sl_s[fx_at] <= fx_o;
			2'd1: dx_s[fx_at] <= fx_o;
			2'd2: e_s[fx_at] <= fx_o;
			default: ;
		endcase

		if (rst)
		begin
			st <= I_STOP;
			gc_master <= 32'h0; gc_idata <= 32'h0; gc_ddata <= 32'h0; gc_dcntl <= 32'h0; gc_iwp <= 32'h0; gc_irp <= 32'h0; gc_ien <= 32'h0; gc_ist <= 32'h0;
			gc_icntl <= 6'h0;
			fd_run <= 1'b0; fd_pend <= 1'b0; fc_run <= 1'b0; sc <= SC_IDLE; vf_v <= 1'b0; vm_v <= 4'd0; w_on <= 1'b0;
			es_cntl <= 3'd0; vcnt <= 2'd0; tsort <= 3'd0; run_stop <= 1'b0; start_p <= 1'b0; end_set <= 32'h0;
			l_end <= 1'b0; l_mid <= 1'b0;
			mm_unc <= 1'b0; ux_seek <= 1'b0; ux_end <= 1'b0;
			hg_stop <= 1'b0; hg_pv <= 1'b0; hg_fl <= 1'b0; hg_fs <= 1'b0;
			db_super <= 32'h0; db_user <= 32'h0; db_discard <= 32'h0; tm_cntl <= 32'h0; tm_addr <= 32'h0;
			// (every TM and DB register reads 0 after a cold boot: FZ-35S privprobe s3.5, rule SU-POWER. The spec names only a few
			// as cleared at reset; a model that clears them all matches. The colour slope registers' power-on set is not known
			// (holes10 s4: not 0, not decodable from the probe): they keep no reset)
			tm_ldcntl <= 32'h0; tm_pip <= 32'h0; tm_tab <= 32'h0; tm_lod0 <= 32'h0; tm_lod1 <= 32'h0; tm_lod2 <= 32'h0; tm_lod3 <= 32'h0;
			tm_src <= 32'h0; tm_count <= 32'h0; tm_uvmax <= 32'h0; tm_uvmask <= 32'h0; tm_st01 <= 32'h0; tm_st23 <= 32'h0; tm_exp <= 32'h0;
			tm_c0 <= 32'h0; tm_c1 <= 32'h0; tm_c2 <= 32'h0; tm_c3 <= 32'h0;
			db_fbclip <= 32'h0; db_xwin <= 32'h0; db_ywin <= 32'h0; db_dctl <= 32'h0; db_dbase <= 32'h0; db_dstride <= 32'h0;
			db_sctl <= 32'h0; db_sbase <= 32'h0; db_sstride <= 32'h0; db_soff <= 32'h0; db_zctl <= 32'h0; db_zbase <= 32'h0;
			db_zoff <= 32'h0; db_zclip <= 32'h0; db_ssb <= 32'h0; db_constin <= 32'h0; db_tmul <= 32'h0; db_tc0 <= 32'h0;
			db_tc1 <= 32'h0; db_smul <= 32'h0; db_sc0 <= 32'h0; db_sc1 <= 32'h0; db_alu <= 32'h0; db_sa <= 32'h0; db_da <= 32'h0;
			db_dac <= 32'h0; db_dma <= 32'h0; db_dmb <= 32'h0;
			db_stat <= 16'h0;
			col_flat <= 1'b0;
			lc_on <= 1'b0;
		end
		else
		begin
			// ---- the state machine ----
			if (!ls_hold)
			case (st)
				// (suspended at the list's end: on with it as soon as IWP is past IRP, whenever it was written. Looked at every clock:
				// a write of IWP in the very clock the flush ended used to be missed, and the list then sat until the next write,
				// or for good after a frame's last one: the OS's one-second timeout)
				I_STOP:
					if (l_end && !l_wait)
					begin
						st <= I_FETCH; l_end <= 1'b0; w_on <= 1'b0;
					end
				I_FLUSH:
					if (fl_done)
					begin
						ist_set <= end_set;
						end_set <= 32'h0;
						lb_inv <= 1'b1;
						run_stop <= 1'b0;
						// (TEDCntl reads 0 after every list, TEICntl after a list that stops: FZ-35S privprobe s2 / s9, rule CPU-AFTER)
						gc_dcntl <= 32'h0;
						if (!start_p && !l_mid && !l_end) gc_icntl <= 6'h0;
						st <= start_p ? I_FETCH : l_mid ? I_WAIT : I_STOP;
						start_p <= 1'b0;
					end
				// (inside an instruction, the caches flushed: on with it once IWP has moved)
				I_WAIT:
					if (!l_wait)
					begin
						l_mid <= 1'b0;
						st <= l_ret ? V_FIELD : I_REGS;
					end

				// ---- the list ----
				I_FETCH:
					// (more vertices are set up while the last triangle's walked; anything else waits till its pixels are all out)
					if (l_wait)
					begin
						// nothing before IWP: the list is suspended there (stopped with STPL), as at its end
						if (!w_on && !p_any)
						begin
							end_set <= end_set | 32'h00000400 | (32'(gc_icntl[0] && gc_icntl[2]) << 9);
							l_end <= !gc_icntl[2];
							c_flush <= 1'b1;
							st <= I_FLUSH;
						end
					end
					else if (f_ok && (f_w[31:28] == 4'h2 || f_w[31:28] == 4'h4) && f_w[27:24] == 4'h0)
					begin
						gc_irp <= gc_irp + 32'd4;
						vn <= f_w[15:0];
						v_fl <= f_w[20:16];
						v_pt <= f_w[31:28] == 4'h4;
						st <= V_NEXT;
					end
					else if (f_ok && !w_on && !p_any)
					begin
						gc_irp <= gc_irp + 32'd4;
						// (a Write Register with a non-zero version field is an illegal instruction: UiInstr, and the TE stops, as for
						// an unknown ID (FZ-35S settle5 s9, settle6d il0 / il5 / ilf / v1w / v1v: rule GC-UI, fitted).
						// Every build)
						if (f_w[31:28] == 4'h1 && (!GCARC || f_w[27:24] == 4'h0))
						begin
							roffs <= f_w[15:0]; rcnt <= f_w[23:16];
							st <= I_REGS;
						end
						else
						begin
							// (a long-format vertex instruction, ID 3, raises SpInstr, not UiInstr: FZ-35S settle5 s8, rule GC-LONG)
							end_set <= end_set | (f_w[31:28] == 4'h3 ? 32'h00001000 : 32'h00002000) | (32'(gc_icntl[0]) << 9);
							c_flush <= 1'b1;
							st <= I_FLUSH;
						end
					end
				I_REGS:
					if (l_wait)
					begin
						// the register write's next word isn't before IWP yet: what is drawn goes to memory, and the write goes on when
						// IWP has moved (with STPL the list stops here)
						if (!w_on && !p_any)
						begin
							end_set <= end_set | 32'h00000400 | (32'(gc_icntl[0] && gc_icntl[2]) << 9);
							l_mid <= !gc_icntl[2]; l_ret <= 1'b0;
							c_flush <= 1'b1;
							st <= I_FLUSH;
						end
					end
					else if (f_ok)
					begin
						gc_irp <= gc_irp + 32'd4;
						ls_we <= 1'b1;
						ls_a <= roffs[15:2];
						ls_d <= f_w;
						st <= I_REGW;
					end
				I_REGW:
				begin
					// the write lands in this clock
					rcnt <= rcnt - 8'd1;
					roffs <= roffs + 16'd4;
					st <= rcnt == 8'd0 ? I_AFTER : I_REGS;
					if (ls_a[15:13] == 3'd0 && ls_a[10:2] == 9'd5)
					begin
						// (each bit acts; PSE is ignored with SYNC, JR or JA; JR then JA, so JA's target wins; TLD with SYNC starts the
						// load: FZ-35S settle5 s4, settle6d td / tda, settle7 td7 / tdjj7, holes4 / holes6: rules GC-TEDMULTI, GC-JRJA,
						// GC-TLDSYNC. JR's offset without its low 2 bits: settle5 s10, rule GC-LOW2)
						if (dc_new[4] && !dc_new[5] && !dc_new[2] && !dc_new[1]) begin run_stop <= 1'b1; st <= I_AFTER; end
						// (INT raises DfInstrInt, bit 23 / value 0x100, which goes to the BDA directly, not through IntEn, with TEDCntlData's
						// low 8 bits copied into DfInstrIntVect (Bulldog ASIC Specification (1995) 6.3.6.1 table 6.3.12; FZ-35S settle6d tdi / tdjj: rule GC-INT,
						// fitted). Every build)
						if (dc_new[3])
						begin
							if (GCARC) begin ist_set <= {24'h000001, gc_ddata[7:0]}; df_cp <= 1'b1; end
							else ist_set <= 32'h00080000;
						end
						if (dc_new[1]) gc_irp <= gc_ddata;
						else if (dc_new[2]) gc_irp <= gc_irp + {gc_ddata[31:2], 2'b00};
						if (dc_new[0]) st <= T_LOAD;
					end
				end
				T_LOAD:
				if (!lb_rd && !lb_wait)
				begin
					st <= regs_end ? I_AFTER : I_REGS;
					lc_on <= 1'b0;
					mm_src <= tm_src; mm_dst <= tm_lod0[13:0]; mm_n <= mm_nw;
					mm_one <= tm_src[1:0] != 2'd0 && mm_kn <= 25'd4 && (!mm_z || LDLINE);
					if (LDLINE && mm_z && tm_src[4:0] == 5'd0) begin ms_left <= 29'd32; ms_more <= 1'b1; end
					else begin ms_left <= ml_ld; ms_more <= !ml_ld[28] && ml_ld != 29'd0; end
					ms_a <= tm_src[31:5]; ms_skip <= tm_src[4:3];
					ms_req <= 5'd0; ms_wp <= 5'd0; ms_wpd <= 5'd0; ms_rp <= 5'd0;
					ms_arm <= tm_src[1:0] != 2'd0;
					mm_cmp <= 1'b0;
					mm_unc <= 1'b0;
					// (an uncompressed load of 0 rows never ends and writes nothing: the OS driver's timeout resets the TE. FZ-35S
					// settle3 z0u, settle6b onehang: rule LD-Z1: the chip's behavior, hang included)
					if (TXUNC && tm_ldcntl[9:8] == 2'd0 && !tm_ldcntl[10] && tm_cnt == 24'd0) st <= T_LOAD;
					else if (TXUNC && tm_ldcntl[9:8] == 2'd0 && !tm_ldcntl[10] && tm_uvmax[31:16] != 16'd0)
					begin
						// uncompressed: from the word that holds the first source bit (tm_src's line and beats as any load's), asked for until
						// the rows are done
						mm_unc <= 1'b1;
						mm_pip <= 1'b0;
						mm_one <= 1'b0;
						mm_n <= 28'd1;
						mm_src <= {tm_src[31:2], 2'b00};
						ms_arm <= 1'b0;
						ms_left <= 29'h00ffffff; ms_more <= 1'b1;
						ux_sb <= {tm_src, tm_ldcntl[2:0]} + 35'(ux_adv);
						ux_rows <= 28'(tm_cnt) - 28'd1;
						ux_rem <= tm_uvmax[31:16];
						ux_drop <= {tm_src[1:0], tm_ldcntl[2:0]};
						ux_dp <= 1'b1; ux_seek <= 1'b0; ux_end <= 1'b0;
						if (!TXCOMP) cx_acc <= 64'd0;
						cx_n <= 7'd0; cx_out <= 64'd0; cx_on <= 7'd0; cx_grp <= 1'b0; cx_pe <= 1'b0; cx_e <= 1'b0;
						st <= T_MM;
					end
					else if (TXCOMP && tm_ldcntl[9:8] == 2'd0 && tm_ldcntl[10] && cx_dbits != 6'd0)
					begin
						// compressed: as many source bytes as it takes (asked for until the texels are done), from bit 0 of the first, read
						// from the word that holds it (the bytes before it dropped)
						mm_cmp <= 1'b1;
						mm_pip <= 1'b0;
						mm_one <= 1'b0;
						mm_n <= 28'd1;
						mm_src <= {tm_src[31:2], 2'b00};
						ms_arm <= 1'b0;
						ms_left <= 29'h00ffffff; ms_more <= 1'b1;
						ux_drop <= {tm_src[1:0], 3'd0}; ux_dp <= 1'b1;
						cx_n <= 7'd0; cx_out <= 64'd0; cx_on <= 7'd0; cx_grp <= 1'b0; cx_pe <= 1'b0; cx_e <= 1'b0;
						cx_left <= tm_cnt;
						st <= T_MM;
					end
					else if (tm_ldcntl[9:8] == 2'd1)
					begin
						mm_pip <= !tm_cntl[2];
						if (tm_cntl[3:2] != 2'd0) st <= T_MM;
						// (with the Compressed bit, a count of 32 or more from a word-aligned source, N 33 or less, not n = N: rule LD-LCN)
						if (LDLCN && tm_ldcntl[10] && tm_cntl[3:2] != 2'd0 && tm_cnt >= 24'd32 && tm_src[1:0] == 2'd0 && lcn_n <= 7'd33
							&& tm_cnt != 24'(lcn_n))
						begin
							// (the length is made as the lines are asked for: lc_ev in T_MM)
							lc_on <= 1'b1; lc_f <= 1'b0; mm_n <= 28'd0;
						end
					end
					else if (tm_ldcntl[9:8] == 2'd2)
					begin
						mm_pip <= 1'b1;
						st <= T_MM;
					end
				end
				T_MM:
				begin
					ms_wpd <= ms_wp;
					ms_rp <= ms_rn;
					if (ms_in) ms_wp <= ms_wp + 5'd1;
					if (ms_rd && !m_busy)
					begin
						ms_a <= ms_a + 27'd1;
						ms_left <= ml_dn; ms_more <= !ml_dn[28] && ml_dn != 29'd0;
						ms_req <= ms_req + 5'd4;
						if (lc_ev)
						begin
							// (rule LD-LCN: the line asked for when the count less 32 is N or less is the last)
							mm_n <= mm_nx;
							lc_f <= 1'b1;
							if (lc_f && ml_dn[28]) begin ms_left <= 29'd0; ms_more <= 1'b0; end
							else ms_more <= 1'b1;
						end
					end
					if (mm_n == 28'd0 && !ms_more && ms_req == ms_wp) st <= regs_end ? I_AFTER : I_REGS;
					else if (ms_take)
					begin
						if (ms_skip != 2'd0) ms_skip <= ms_skip - 2'd1;
						else if (ms_arm && !mm_one)
						begin
							ms_arm <= 1'b0;
							ms_prev <= ms_raw;
							mm_src <= mm_src + 32'd4;
						end
						else if (mm_cmp || mm_unc)
						begin
							ms_prev <= ms_raw;
							mm_src <= mm_src + 32'd4;
						end
						else
						begin
							ms_arm <= 1'b0;
							ms_prev <= ms_raw;
							ld_d <= mm_pip ? {ms_w[7:0], ms_w[15:8], ms_w[23:16], ms_w[31:24]} : ms_w;
							ld_d2 <= ms_q[63:32];
							ld_two <= ms_two;
							ld_ta <= mm_dst[13:2];
							ld_pa <= mm_dst[9:2];
							ld_tram <= !mm_pip;
							ld_pip <= mm_pip;
							mm_src <= mm_src + (ms_two ? 32'd8 : 32'd4);
							mm_dst <= mm_dst + (ms_two ? 14'd8 : 14'd4);
							mm_n <= mm_nx;
						end
					end
					if ((mm_cmp || mm_unc) && mm_n != 28'd0)
					begin : cx
						logic [63:0] oacc, acc;
						logic [6:0]  n, nw, on, k, kp, kv, kv2, kt, kx, sh, cn;
						logic [1:0]  fk;
						logic [31:0] x, w;
						logic [7:0]  cntl;
						logic [15:0] ty;
						logic        emit, last, gend, cv;
						logic [31:0] xr, xb2;
						logic        two, run_rep, run_two, run_last, ctl, r2;
						oacc = cx_out; on = cx_on;
						emit = 1'b0; last = 1'b0; r2 = 1'b0; ctl = 1'b0; gend = 1'b0; cv = 1'b0;
						// the source window: the shift register, the older word on top, a word taken in at the foot this clock (without
						// the compressed loader as it comes through the shifter)
						acc = cx_acc;
						if (!TXCOMP && cx_word) acc = {acc[31:0], ms_w[7:0], ms_w[15:8], ms_w[23:16], ms_w[31:24]};
						if (TXCOMP && cx_word) acc = {acc[31:0], ms_raw[7:0], ms_raw[15:8], ms_raw[23:16], ms_raw[31:24]};
						// (with a word: 32 bits more, less, at an uncompressed row's or a compressed load's first word, the bits before the
						// first, which aren't the load's)
						nw = cx_n + 7'd32 - (ux_dp ? 7'(ux_drop) : 7'd0);
						n = cx_word ? nw : cx_n;
						if (ux_dp && cx_word) ux_dp <= 1'b0;
						// a run's texel again (or a string's that reads no bits, all the same texel): two a clock, of up to 16 bits each
						run_rep = cx_grp && cx_have && (!cx_str || (cx_cbits == 6'd0 && cx_ab == 4'd0 && !cx_ssb));
						run_two = cx_dbits <= 6'd16 && cx_cnt >= 7'd2;
						run_last = run_rep && (cx_cnt == 7'd1 || (cx_cnt == 7'd2 && run_two));
						// the next field's bits from the source, one extractor for all: a control byte, or a texel's ssb, alpha or colour (fk 0, 1, 2).
						// A run's last texels read none, so the next control byte comes with them
						// (an uncompressed load: the row's next bits, up to 32)
						if (mm_unc) begin k = ux_k; fk = 2'd2; end
						else if (!cx_grp || run_last) begin k = 7'd8; fk = 2'd2; end
						else if (cx_fs == 2'd0 && cx_ssb) begin k = 7'd1; fk = 2'd0; end
						else if (cx_fs != 2'd2 && cx_ab != 4'd0) begin k = 7'(cx_ab); fk = 2'd1; end
						else begin k = 7'(cx_cbits); fk = 2'd2; end
						// (the bits the extractor hands on: the field's k)
						kv = k;
						// A transparent type's texel (Trans in its TxtLdSrcForm): read field by field like any type's, from the bits right after
						// the control byte, but none taken (Bulldog ASIC Specification (1995) 6.8.8.1.1: no source texels follow, the count 6 bits). So a field's last bit
						// is the earlier fields' bits further on (kp), and the decoder's place (n) stays. The channel muxes follow the type's
						// flags as for every type: a flagged channel shows the stream bits, an unflagged one the constant (FZ-35S,
						// fmtc22 UNIT_RESULTS.md item 2: 400 of 400 fitted, 40 of 40 mixed loads and textures not fitted on)
						kp = k;
						if (cx_tr && cx_grp && !run_last && !mm_unc)
							kp = k + 7'(fk != 2'd0 && cx_ssb) + (fk == 2'd2 ? 7'(cx_ab) : 7'd0);
						// (a string of texels with only a colour each: two a clock when the bits are here, the second from the bits after the first's:
						// the extractor then hands on both, k + kv bits, the first texel's field at their top and the second's at their foot)
						// (then k is cx_cbits and kv kv2, from the control alone: timing only, the field mux isn't in front of the shift. An
						// uncompressed load is never in a group)
						kv2 = 7'(cx_cbits);
						kt = 7'(cx_cbits) + kv2;
						two = cx_grp && !mm_unc && cx_str && !cx_tr && cx_fs == 2'd0 && cx_ab == 4'd0 && !cx_ssb && cx_cbits != 6'd0
							&& cx_cbits <= 6'd16 && cx_dbits <= 6'd16 && cx_cnt >= 7'd2
							&& (cx_word ? nw >= {cx_cbits, 1'b0} : cx_n >= {cx_cbits, 1'b0});
						kx = two ? kt : kv;
						// (the field's last bit from the foot of the shift register's n bits)
						sh = two ? n - kt : n - kp;
						xr = kx == 7'd0 ? 32'd0 : 32'(acc >> sh) & 32'((33'd1 << kx) - 33'd1);
						xb2 = xr & 32'((33'd1 << kv) - 33'd1);
						x = two ? 32'(16'(xr >> cx_cbits)) & 32'((33'd1 << kv2) - 33'd1) : xr;
						if (!TXCOMP)
						begin
							x = kv == 7'd0 ? 32'd0 : 32'(acc >> (n - kv)) & 32'((33'd1 << kv) - 33'd1);
							xb2 = 32'(acc >> (n - k - kv)) & 32'((33'd1 << kv) - 33'd1);
						end
						if (mm_unc)
						begin
							// an uncompressed load's bits to the packer, as many a clock as the row has left, up to 32, when they're all in
							if (!ux_end && !ux_seek && !(ux_dp && !cx_word) && n >= k)
							begin
								n = n - k;
								emit = 1'b1;
								if (ux_rem == 16'(k))
								begin
									if (ux_rows == 28'd0)
									begin
										// the load's last bit: it's in the newer word if fewer than 32 bits are left after it, else the older
										ux_end <= 1'b1;
										ux_aw <= n < 7'd32 ? acc[31:0] : acc[63:32];
									end
									else
									begin
										ux_rows <= ux_rows - 28'd1;
										ux_rem <= tm_uvmax[31:16];
										// (rows not end to end in the source: the reader starts again at the next row's first bit, below)
										if (tm_uvmax[15:0] != tm_uvmax[31:16]) begin ux_seek <= 1'b1; ms_left <= 29'd0; ms_more <= 1'b0; end
									end
								end
								else ux_rem <= ux_rem - 16'(k);
							end
							last = ux_end;
						end
						else if (!TXCOMP) begin end
						else if (!cx_grp)
						begin
							if (cx_left == 24'd0) last = 1'b1;
							else if (n >= 7'd8) ctl = 1'b1;
						end
						else
						begin
							// a texel: read (for each of a string, or once for a run), then written
							if (run_rep)
							begin
								// (the load's count is only looked at between groups, as before)
								r2 = run_two;
								emit = 1'b1;
								if (run_last && cx_left != 24'd0 && n >= 7'd8) ctl = 1'b1;
							end
							else if (n >= kp)
							begin
								if (!cx_tr) n = n - k;
								// (an SSB, alpha or control byte is never one of two a clock: xr is the field)
								if (fk == 2'd0) begin cx_tssb <= xr[0]; cx_fs <= 2'd1; end
								else if (fk == 2'd1) begin cx_talpha <= xr[14:0]; cx_fs <= 2'd2; end
								else
								begin
									// (the colour: its value is made from x (and xb2) in the packer's first clock, below)
									cv = 1'b1;
									cx_have <= 1'b1;
									cx_fs <= 2'd0;
									emit = 1'b1;
									if (two)
									begin
										n = n - k;
										r2 = 1'b1;
									end
								end
							end
							if (emit || r2)
							begin
								if (cx_ph == 2'd3 || (r2 && cx_ph == 2'd2)) cx_g1 <= 1'b1;
								cx_cnt <= cx_cnt - (r2 ? 7'd2 : 7'd1);
								if (cx_cnt == (r2 ? 7'd2 : 7'd1)) cx_grp <= 1'b0;
							end
							if (gend) cx_grp <= 1'b0;
						end
						if (TXCOMP && ctl)
						begin
							// a control byte: the type (which source format and constant), a count, a string or a run
							cntl = xr[7:0];
							n = n - 7'd8;
							cx_fs <= 2'd0;
							ty = cntl[7] ? (cntl[6] ? tm_st23[31:16] : tm_st23[15:0]) : (cntl[6] ? tm_st01[31:16] : tm_st01[15:0]);
							cx_cnst <= cntl[7] ? (cntl[6] ? tm_c3 : tm_c2) : (cntl[6] ? tm_c1 : tm_c0);
							cx_tr <= ty[8];
							cx_ssb <= ty[9];
							cx_cbits <= cx_cbt[cntl[7:6]];
							cx_ab <= ty[11] ? ty[7:4] : 4'd0;
							// (the count goes down by the control's N when it's taken: rule LD-1)
							cn = ty[8] ? {1'b0, cntl[5:0]} + 7'd1 : {2'b00, cntl[4:0]} + 7'd1;
							cx_cnt <= cn;
							cx_left <= cx_left - 24'(cn);
							cx_n0 <= cntl[1:0] + 2'd1; cx_g1 <= 1'b0;
							// (the control byte's lane: its first bit's place in its source word)
							cx_cl <= 2'(5'(7'd0 - (n + 7'd8)) >> 3);
							cx_tk <= cx_tkt[cntl[7:6]];
							if (LDLCN) lcn_x <= cn ^ 7'd32;
							cx_str <= !ty[8] && cntl[5];
							cx_have <= 1'b0;
							cx_grp <= 1'b1;
						end
						// the packer, two clocks behind the decoder: the texel or the two (cx_v1, cx_v2); then their bits at the top of cx_pv;
						// then put in after the cx_on bits at the top of cx_out. A word's the top 32 when there are 32 (and what's left at the
						// end, padded with zeros, as MAME's; an uncompressed load's with the rest of ux_aw, as the chip's). An uncompressed load's
						// pieces are cx_k1 bits (1 to 32) each
						cx_e <= emit; cx_r2 <= r2; cx_k1 <= 6'(k);
						cx_v1 <= x; cx_v2 <= xb2; cx_cv <= cv;
						cx_t1 <= cx_tick(cx_ph, cx_g1, cx_cnt);
						cx_t2 <= cx_tick(cx_ph + 2'd1, cx_g1 || cx_ph == 2'd3, cx_cnt - 7'd1);
						cx_tq <= cx_cnst[3:0];
						cx_pe <= cx_e; cx_p2 <= cx_r2; cx_k2 <= cx_k1;
						begin : cxv
							// the texel's value from its colour field (and a second texel's, two a clock), or a run's again (cx_val), or an
							// uncompressed piece as it is. The decoder's context (the control's type and constant, alpha, SSB) is as it was
							// when the field was read
							logic [31:0] c1, c2, alpha, ssb, v1, v2;
							// (hc: the form has colour bits of its own)
							c1 = cx_map(cx_v1, cx_cbits != 6'd0);
							c2 = cx_map(cx_v2, cx_cbits != 6'd0);
							alpha = 32'(cx_cnst[30:24]);
							ssb = 32'(cx_cnst[31]);
							// (a transparent type's too: its flagged channels were read from the stream, not taken, above)
							if (cx_ab != 4'd0) alpha = cx_ab == 4'd4 ? 32'({cx_talpha[3:0], cx_talpha[3:1]}) : 32'(cx_talpha);
							if (cx_ssb) ssb = 32'(cx_tssb);
							// (alpha as 7 bits: a 4-bit source's (a << 3) | (a >> 1), BDA 6.8.8.1.4; into a 4-bit field its top 4 bits, a
							// constant's too: FZ-35S, fmtc2, fmtc3 ca47=rep, ca74=top, cconst=top)
							if (cx_dab == 4'd4) alpha = alpha >> 3;
							v1 = (c1 & 32'((33'd1 << cx_dcb) - 33'd1)) | ((alpha & 32'((33'd1 << cx_dab) - 33'd1)) << cx_dcb)
								| ((ssb & 32'(cx_dsb)) << (cx_dcb + 6'(cx_dab)));
							v2 = (c2 & 32'((33'd1 << cx_dcb) - 33'd1)) | ((alpha & 32'((33'd1 << cx_dab) - 33'd1)) << cx_dcb)
								| ((ssb & 32'(cx_dsb)) << (cx_dcb + 6'(cx_dab)));
							if (!cx_cv) begin v1 = mm_unc ? cx_v1 : cx_val; v2 = cx_val; end
							else if (!cx_r2) v2 = v1;
							if (cx_cv) cx_val <= v2;
							cx_pv <= (cx_tv(v1, cx_t1, cx_tq) << (6'd32 - (mm_unc ? cx_k1 : cx_dbits)))
								| (cx_r2 ? cx_tv(v2, cx_t2, cx_tq) << (7'd32 - (7'(cx_dbits) << 1)) : 32'h0);
						end
						if (cx_pe)
						begin
							oacc = oacc | ({cx_pv, 32'h0} >> on);
							on = on + (mm_unc ? 7'(cx_k2) : cx_p2 ? 7'(cx_dbits) << 1 : 7'(cx_dbits));
						end
						if (on >= 7'd32 || (last && on != 7'd0 && !cx_pe && !cx_e))
						begin
							w = oacc[63:32];
							if (mm_unc && on < 7'd32) w = w | (ux_aw & (32'hffffffff >> on));
							oacc = {oacc[31:0], 32'h0};
							on = on >= 7'd32 ? on - 7'd32 : 7'd0;
							// (the texture memory's words have the first byte in bits 7:0)
							ld_d <= {w[7:0], w[15:8], w[23:16], w[31:24]};
							ld_two <= 1'b0;
							ld_ta <= mm_dst[13:2];
							ld_tram <= 1'b1;
							mm_dst <= mm_dst + 14'd4;
						end
						cx_n <= n; cx_out <= oacc; cx_on <= on;
						cx_acc <= acc;
						if (last && on == 7'd0 && !cx_pe && !cx_e)
						begin
							mm_n <= 28'd0;
							ms_left <= 29'd0; ms_more <= 1'b0;
						end
					end
					// an uncompressed load's next row from elsewhere in the source: once the lines asked for are all in, the reader starts
					// again at the word that holds the row's first bit
					if (TXUNC && mm_unc && ux_seek && ms_req == ms_wp)
					begin
						ms_a <= ux_sb[34:8]; ms_skip <= ux_sb[7:6]; mm_src <= {ux_sb[34:5], 2'b00};
						ms_req <= 5'd0; ms_wp <= 5'd0; ms_wpd <= 5'd0; ms_rp <= 5'd0;
						ms_left <= 29'h00ffffff; ms_more <= 1'b1;
						ux_drop <= ux_sb[4:0]; ux_dp <= 1'b1; ux_seek <= 1'b0;
						ux_sb <= ux_sb + 35'(ux_adv);
						if (!TXCOMP) cx_acc <= 64'd0;
						cx_n <= 7'd0;
					end
				end
				I_AFTER:
					// (a list's end, or a stop, waits for the last triangle's pixels)
					if (l_room == 30'd0)
					begin
						if (!w_on && !p_any)
						begin
							// (IWP resumes it unless an instruction paused it or STPL stops it: only those are a stop, with its interrupt)
							// (a list that stops at a PAUSE as its last instruction sets no ListEnd: FZ-35S privprobe s4 item 8, rule
							// CPU-LISTEND, fitted)
							end_set <= end_set | (run_stop ? 32'h0 : 32'h00000400) | (32'(gc_icntl[0] && (run_stop || gc_icntl[2])) << 9);
							l_end <= !run_stop && !gc_icntl[2];
							c_flush <= 1'b1;
							st <= I_FLUSH;
						end
					end
					else if (run_stop || gc_icntl[3] || gc_icntl[1])
					begin
						if (!w_on && !p_any)
						begin
							end_set <= end_set | (32'(gc_icntl[0]) << 9);
							c_flush <= 1'b1;
							st <= I_FLUSH;
						end
					end
					else st <= I_FETCH;

				// ---- a vertex ----
				V_NEXT:
				begin
					// where it goes (add_vertex)
					vf_i <= 4'd0;
					st <= V_FIELD;
					if (v_pt) ;
					else if (f_new || vcnt != 2'd3)
					begin
						vslot <= f_new ? 2'd0 : vcnt;
						vcnt <= f_new ? 2'd1 : vcnt + 2'd1;
						tsort <= (!f_new && vcnt == 2'd2) ? 3'd1 : f_new ? 3'd0 : tsort;
					end
					else if (f_rm)
						case (tsort)
							3'd1: begin vslot <= 2'd1; tsort <= 3'd3; end
							3'd2: begin vslot <= 2'd0; tsort <= 3'd6; end
							3'd3: begin vslot <= 2'd2; tsort <= 3'd1; end
							3'd4: begin vslot <= 2'd2; tsort <= 3'd5; end
							3'd5: begin vslot <= 2'd0; tsort <= 3'd4; end
							default: begin vslot <= 2'd1; tsort <= 3'd2; end
						endcase
					else
						case (tsort)
							3'd1: begin vslot <= 2'd0; tsort <= 3'd4; end
							3'd2: begin vslot <= 2'd2; tsort <= 3'd1; end
							3'd3: begin vslot <= 2'd0; tsort <= 3'd6; end
							3'd4: begin vslot <= 2'd1; tsort <= 3'd2; end
							3'd5: begin vslot <= 2'd1; tsort <= 3'd3; end
							default: begin vslot <= 2'd2; tsort <= 3'd5; end
						endcase
				end
				V_FIELD:
				begin
					// a field a clock; it goes on through the multiplier by itself (below)
					vf_v <= 1'b0;
					vf_s <= 1'b0;
					if (vf_i == 4'd9) st <= V_DONE;
					// (a vertex without U/W, V/W leaves its slot's as they were: FZ-35S, dsb cells 81-84; without
					// PRSP its W likewise, rule SU-WSLOT. Without SHAD each colour slot is multiplied by 255 on the multiplier and written
					// back: the slot read a field ahead (vr_a), so vr_q holds it when the field goes in. FZ-35S holes6 u1, holes10 chains
					// 78 / 78, fractional 14 / 14, mix strips 12 / 12: rule SU-M255)
					else if (!v_have) begin fw_q <= 32'h0; vf_d <= vf_i; vf_v <= vf_i < 4'd6; vf_s <= 1'b1; vf_i <= vf_i + 4'd1; end
					else if (l_wait)
					begin
						// the vertex's next word isn't before IWP yet: the triangles that are whole are drawn and go to memory, and the
						// vertex goes on when IWP has moved (with STPL the list stops here)
						if (!w_on && !p_any)
						begin
							end_set <= end_set | 32'h00000400 | (32'(gc_icntl[0] && gc_icntl[2]) << 9);
							l_mid <= !gc_icntl[2]; l_ret <= 1'b1;
							c_flush <= 1'b1;
							st <= I_FLUSH;
						end
					end
					else if (f_ok)
					begin
						// (the internal float drops IEEE exponent bit 6: {e7, e5:0}, so 2^70 is 2^6 and no input hangs the TE (Inf, NaN,
						// huge values); a zero stays zero. BDA p215: the exponent's top bit dropped; FZ-35S settle1 group f: 14 colour
						// cells and x = +-2^70: rule SU-F0)
						fw_q <= f_w[30:23] == 8'd0 ? f_w : {f_w[31:30], !f_w[30], f_w[28:0]};
						vf_d <= vf_i;
						vf_v <= 1'b1;
						vf_i <= vf_i + 4'd1;
						gc_irp <= gc_irp + 32'd4;
					end
					vr_a <= {vslot, vf_i + 4'd1};
					if (v_pt) vf_v <= 1'b0;
				end
				V_DONE:
				begin
					v_fl[3] <= 1'b0;
					st <= vcnt == 2'd3 && !v_pt ? S_SORT : E_NEXT;
				end

				// ---- setup ----
				S_SORT:
				begin
					logic [1:0] t1, t2, t3;
					logic [7:0] wm;
					logic [1:0] oa, ob, oc;
					st <= S_AR;
					ss <= 4'd0;
					aria <= 35'sh0;
					t1 = 2'd0; t2 = 2'd0; t3 = 2'd0;
					// The sort reads the slots in time order, OLD, MED, NEW by tSort (Bulldog ASIC Specification (1995) 6.9.3.1 p194: the Time Sort state
					// sets the order of the reads after it, table 6.9.9), so a tie in y goes by time order (FZ-35S holes10
					// fan_32, holes6 fans, algs3 sfz / sft, algs4 tiez / tiet: rule SU-TSORT). tSort names each slot's age, slot 0 first
					case (tsort)
						3'd2: begin oa = 2'd2; ob = 2'd0; oc = 2'd1; end     // MNO
						3'd3: begin oa = 2'd0; ob = 2'd2; oc = 2'd1; end     // ONM
						3'd4: begin oa = 2'd1; ob = 2'd2; oc = 2'd0; end     // NOM
						3'd5: begin oa = 2'd1; ob = 2'd0; oc = 2'd2; end     // MON
						3'd6: begin oa = 2'd2; ob = 2'd1; oc = 2'd0; end     // NMO
						default: begin oa = 2'd0; ob = 2'd1; oc = 2'd2; end  // OMN
					endcase
					case ({yi[oa] < yi[ob], yi[ob] < yi[oc], yi[oc] < yi[oa]})
						3'd1: begin t1 = oc; t2 = ob; t3 = oa; end
						3'd2: begin t1 = ob; t2 = oa; t3 = oc; end
						3'd3: begin t1 = ob; t2 = oc; t3 = oa; end
						3'd4: begin t1 = oa; t2 = oc; t3 = ob; end
						3'd5: begin t1 = oc; t2 = oa; t3 = ob; end
						3'd6: begin t1 = oa; t2 = ob; t3 = oc; end
						default: st <= E_NEXT;
					endcase
					v_top <= t1; v_mid <= t2; v_bot <= t3;
					x1 <= xi[t1]; x2 <= xi[t2]; x3 <= xi[t3];
					y1 <= yi[t1]; y2 <= yi[t2]; y3 <= yi[t3];
					wm = wexp[0];
					if (wexp[1] > wm) wm = wexp[1];
					if (wexp[2] > wm) wm = wexp[2];
					// (ESCNTL PERSPECTIVEOFF: range 0, for Z too: Z stored as (0 << 14) | trunc14(W), no 0 / 3 / 6 / 9 shift; FZ-35S,
					// colb zpo=r0: 27 cells, colb2 30. The set-up's one range for all of 1/w, u/w, v/w)
					// (without PRSP from the kept W too: rule SU-WSLOT)
					if (persp_off || wm >= 8'd124) wrange <= 2'd0;
					else if (wm >= 8'd121) wrange <= 2'd1;
					else if (wm >= 8'd118) wrange <= 2'd2;
					else wrange <= 2'd3;
				end
				S_AR:
				begin
					// x1 * y23 + x2 * y31 + x3 * y12
					ss <= ss + 4'd1;
					case (ss)
						4'd0: begin mx_a <= 18'(x1); mx_b <= 18'(y23); end
						4'd1: begin mx_a <= 18'(x2); mx_b <= 18'(y31); end
						4'd2: begin mx_a <= 18'(x3); mx_b <= 18'(y12); aria <= 35'(mx_r); end
						4'd3, 4'd4: aria <= aria + 35'(mx_r);
						4'd5:
						begin
							// (the magnitude a clock before the float: the negation was much of a long path)
							ar_u <= aria < 0 ? 34'(-aria) : 34'(aria);
							ar_n <= aria < 0;
							scan_lr <= aria > 0;
							if (aria == 35'sh0) st <= E_NEXT;
						end
						default:
							// (the last triangle's 1/area, should it have had no jobs, finishes first: a net, it's long done)
							// (the area test has passed: a flat colour's zero slopes the scan found before it, fz, go in now)
							begin
							for (int i = 0; i < 4; i++) if (fz[i]) begin sl_s[i] <= '0; dx_s[i] <= '0; end
							if (fd_run || fd_pend) ss <= ss;
							else
							begin
								fa_aria <= cv_f;
								fd_i <= 5'd0;
								fd_r <= 26'h0800000;
								fd_q <= 27'd0;
								fd_run <= 1'b1;
								fd_pend <= 1'b1;
								fc_i <= 3'd0;
								fc_run <= 1'b1;
								div_i <= 2'd0;
								st <= S_DIV0;
							end
						end
					endcase
				end
				S_DIV0:
				begin
					dv_n <= dv_nabs;
					dv_d <= dv_dn < 0 ? 16'(-dv_dn) : 16'(dv_dn);
					dv_q <= 16'd0; dv_r <= 17'd0;
					dv_i <= 4'd0;
					for (int b = 1; b < 16; b++) if (dv_nabs[b]) dv_i <= 4'(b);
					st <= S_DIV1;
				end
				S_DIV1:
				begin
					logic [16:0] t;
					t = {dv_r[15:0], dv_n[dv_i]};
					if (t >= 17'(dv_d)) begin dv_r <= t - 17'(dv_d); dv_q[dv_i] <= 1'b1; end
					else dv_r <= t;
					dv_i <= dv_i - 4'd1;
					if (dv_i == 4'd0) st <= S_DIV2;
				end
				S_DIV2:
				begin
					// (the divide is by |y|, so the sign's the numerator's)
					logic signed [16:0] res;
					if (dv_dn == 0) res = 17'sd0;
					else if (dv_nm < 0) res = (dv_flr && dv_r != 17'd0) ? -$signed({1'b0, dv_q}) - 17'sd1 : -$signed({1'b0, dv_q});
					else res = (!dv_flr && dv_r != 17'd0) ? $signed({1'b0, dv_q}) + 17'sd1 : $signed({1'b0, dv_q});
					case (div_i)
						2'd0: xstep0 <= res;
						2'd1: xstep1 <= res;
						default: xstepl <= res;
					endcase
					div_i <= div_i + 2'd1;
					ss <= 4'd0;
					st <= div_i == 2'd2 ? S_XYS : S_DIV0;
				end
				S_XYS:
				begin
					// x12 - xstep0 * y12, and so on
					ss <= ss + 4'd1;
					case (ss)
						4'd0: begin mx_a <= 18'(xstep0); mx_b <= 18'(y12); fc_c <= xstepl; end
						4'd1: begin mx_a <= 18'(xstep1); mx_b <= 18'(y23); rf_we <= 1'b1; rf_wa <= rf_ad(3'd0, 5'd22); rf_wd <= fc_f; end
						// (in 18 bits: |x12 - xstep0 y12| < |y12|, so the low bits of the product are enough)
						4'd2: begin mx_a <= 18'(xstepl); mx_b <= 18'(y31); xys0 <= sm11(18'(x12) - 18'(mx_r)); end
						4'd3: xys1 <= sm11(18'(x23) - 18'(mx_r));
						default:
						begin
							xysl <= sm11(18'(x31) - 18'(mx_r));
							dy0 <= sm11(18'(-y12)); dy1 <= sm11(18'(-y23)); dyl <= sm11(18'(-y31));
							st <= S_ATTR;
						end
					endcase
				end
				S_ATTR:
					// the scan's done (and 1/area well under way: a net, S_JOB reads it 42 clocks on)
					if (sc == SC_ATTR && at_i == 3'd7 && !(fd_run && fd_i < 5'd14))
					begin
						if (at_mask == 7'd0) st <= E_START;
						else begin j_m <= 4'd8; j_v <= 3'd0; st <= S_JOB; end
					end
				S_JOB:
				begin
					// (a round of 10: the first attribute's start (j_a[0], t 0-9), the second round of the one before (j_a[1], t 10-19), the
					// third of the one before that (j_a[2], t 20-29). 8 and 9 read the next one's q1, q2 ahead)
					j_m <= j_m == 4'd9 ? 4'd0 : j_m + 4'd1;
					case (j_m)
						4'd0: begin  // P1 (q1 x fc0); detx = S1 + P3 (t 10); the edge's start, q1
							fa <= vr_q; fb <= rfb_q; vr_a <= {v_top, af(j_a[0])};
							fa2 <= fadd_r; fb2 <= fmul_r; fsub <= 1'b0;
							fx_f <= vr_q; fx_sh <= 11'(vr_q[30:23]) - 11'sd127 - 11'(af_bits(j_a[0])); fx_at <= j_a[0]; fx_to <= j_v[0] ? 2'd2 : 2'd3;
						end
						4'd1: begin fa <= vr_q; fb <= rfb_q; vr_a <= {v_mid, af(j_a[0])}; fb2 <= fmul_r; end    // P2 (q2 x fc1); P6 for dety
						4'd2: begin  // P4 (q1 x fc3); S2 for dety; ddx (t 22) to fixed point
							fa <= vr_q; fb <= rfb_q; fa2 <= fadd_r;
							fx_f <= fmul_r; fx_sh <= 11'(fmul_r[30:23]) - 11'sd127 - 11'(af_bits(j_a[2])); fx_at <= j_a[2]; fx_to <= j_v[2] ? 2'd1 : 2'd3;
						end
						4'd3: begin fa <= vr_q; fb <= rfb_q; fsub <= 1'b0; end                                  // P5 (q2 x fc4); dety asked (t 13)
						4'd4: begin fa <= fadd_r; fb <= rfb_q; vr_a <= {v_bot, af(j_a[0])}; fa2 <= fmul_r; end  // slope = S3 x iaria (t 24); P1 for S1
						4'd5: begin  // P7 = fc6 x detx (t 15), detx kept; P2 for S1, S1 asked
							fa <= rfb_q; fb <= fadd_r; fb2 <= fmul_r; fsub <= 1'b0;
							rf_we <= j_v[1]; rf_wa <= rf_ad(j_a[1], 5'd9); rf_wd <= fadd_r;
						end
						4'd6: begin fa <= vr_q; fb <= rfb_q; fa2 <= fmul_r; end                                 // P3 (q3 x fc2); P4 for S2
						4'd7: begin fa <= vr_q; fb <= rfb_q; fb2 <= fmul_r; fsub <= 1'b0; end                  // P6 (q3 x fc5); P5 for S2, S2 asked
						4'd8: begin  // ddx = detx x iaria (t 18); dety for S3; slope (t 28) to fixed point; the next attribute's q1
							fa <= rfa_q; fb <= rfb_q; fb2 <= fadd_r; vr_a <= {v_top, af(j_nx)};
							fx_f <= fmul_r; fx_sh <= 11'(fmul_r[30:23]) - 11'sd127 - 11'(af_bits(j_a[2])); fx_at <= j_a[2]; fx_to <= j_v[2] ? 2'd0 : 2'd3;
						end
						4'd9: begin fa2 <= fmul_r; fsub <= 1'b1; vr_a <= {v_mid, af(j_nx)}; end              // S3 = P7 - dety asked (t 19); the next one's q2
						default: ;
					endcase
					if (j_m == 4'd9)
					begin
						j_v <= {j_v[1:0], at_mask != 7'd0};
						j_a[0] <= j_nx; j_a[1] <= j_a[0]; j_a[2] <= j_a[1];
						if (at_mask != 7'd0) at_mask[j_nx] <= 1'b0;
						// (the last attribute's slope went to fixed point at 8, into sl_s at 9)
						else if (j_v[1:0] == 2'd0) st <= E_START;
					end
				end

				// ---- the walk ----
				E_START:
				if (!p_any && !w_on)
				begin
					for (int i = 0; i < 7; i++) begin e_v[i] <= nare(i, e_s[i]); ddx[i] <= nare(i, dx_s[i]); slope[i] <= nare(i, sl_s[i]); end
					for (int i = 0; i < 4; i++) dxs_n[i] <= dx_s[i][20] && dx_s[i][18:0] != 19'd0;
					for (int i = 4; i < 7; i++) dxs_n[i] <= dx_s[i] < 0 && dx_s[i][22:0] != 23'd0;
					e_v[A_UW] <= wst(e_s[A_UW]); e_v[A_VW] <= wst(e_s[A_VW]);
					// (the set-up's 1/w start field has no integer bit: W1 & 0x7FFFFF, rule SU-W1START, with EW-WS:
					// qtrihw v8 part A, algs3 v8z / v8t / rise)
					e_v[A_W] <= val_t'({4'b0000, e_s[A_W][22:0]});
					// The walker's row counter is 11 bits: it starts at |y1| mod 2048, steps +1 (DUScan -1) modulo 2048, and the flat-top
					// test, the side switch and the end compare it for equality with |y2|, |y3| mod 2048; its x starts are |x1|, |x2|, the
					// sign dropped, its x accumulators wider (only the span ends are cut: ls_*). Bulldog ASIC Specification (1995) 6.6.5.3 p90, table 6.6.3: Y 11.0,
					// 6.2.4 p16; FZ-35S holes neg1 / neg2 / neg4, holes9, holes18 fy, holes dus1-dus6, algs dus1-4: rules EW-W3, EW-W4, EW-W7
					wk_x2 <= mag14(x2); wk_y2 <= mag11(y2); wk_y3 <= mag11(y3);
					wk_xst1 <= 14'(xstep1); wk_xstl <= 14'(xstepl); wk_xys1 <= xys1; wk_xysl <= xysl; wk_dy1 <= dy1; wk_dyl <= dyl;
					wk_lr <= scan_lr; wk_wr <= wrange; wk_flat <= tri_flat; wk_still <= tri_still;
					if (f_shad) col_flat <= tri_flat;
					w_on <= 1'b1;
					y <= $signed({3'b000, mag11(y1)});
					cf_short <= 14'sd0; cf_long <= 14'sd0;
					// DSPOff draws the top point and omits no right end (Bulldog ASIC Specification (1995) 6.6.4.2 p87, 6.6.5.7 p96, Fig 6.6.10 XYTOPL; FZ-35S holes
					// dsp, holes18 fe / fe2: rule EW-W6); without it a pointed top's apex row (y1, xs = xe) is not sent: CFNORM -> XYNORM
					// steps first (Fig 6.6.10; holes12, holes15: rule EW-W5); a flat top sends row y1 with OmitRight
					omit_right <= !dsp_off;
					wk_skip <= !dsp_off && mag11(y1) != mag11(y2);
					wk_side <= mag11(y1) == mag11(y2);
					// (XYNORM's exit compare sees the counter before its own step: a triangle whose 11-bit top row is its bottom row
					// ends after its first line, Fig 6.6.10 p95; FZ-35S holes18 fb2, holes23 104 cells: rule EW-W3B)
					nx_y3 <= mag11(y1) == mag11(y3);
					vl_cv <= 1'b0; vl_any <= 1'b0; vl_tri <= 1'b1;
					xs <= mag14(x1);
					if (mag11(y1) == mag11(y2))
					begin
						xystep <= xys1; xstep <= 14'(xstep1); dy <= dy1;
						xe <= mag14(x2);
					end
					else
					begin
						xystep <= xys0; xstep <= 14'(xstep0); dy <= dy0;
						xe <= mag14(x1);
					end
					y_n <= $signed({3'b000, mag11(y1)});
					nx_last <= 1'b0;
					px <= 14'sd0; pxe <= 14'sd0;
					wss <= 4'd0;
					nx <= NX_ROW;
					st <= E_NEXT;
				end

				// ---- the triangle's done (or being walked), or there wasn't one: the next vertex, or the list (I_FETCH, I_AFTER wait for the pixels) ----
				E_NEXT:
				begin
					vn <= vn - 16'd1;
					st <= vn == 16'd0 ? I_AFTER : V_NEXT;
				end
				default: st <= I_STOP;
			endcase

			// ---- beside the set-up's states: the attribute scan, fc0-5, 1/area's float ----
			if (!ls_hold)
			begin
				if (st == S_SORT)
				begin
					// (without SHAD the colour is flat only if the kept slopes are: col_flat)
					at_i <= 3'd0; at_mask <= 7'd0; tri_flat <= f_shad || col_flat; tri_still <= f_shad || col_flat;
					fz <= 4'd0;
					sc <= SC_ATTR;
				end
				else if (st == E_NEXT) sc <= SC_IDLE;   // (or none: culled)
				else
				case (sc)
					SC_ATTR:
						if (at_i != 3'd7)
						begin
							if (!at_have)
							begin
								e_s[at_i] <= '0; dx_s[at_i] <= '0; sl_s[at_i] <= '0;
								at_i <= at_i + 3'd1;
							end
							else if (at_i[2])
							begin
								at_mask[at_i] <= 1'b1;
								tri_still <= 1'b0;          // (U, V and W always step: never flat)
								at_i <= at_i + 3'd1;
							end
							else
							begin
								vr_a <= {v_top, af(at_i)};
								sc <= SC_Q1;
							end
						end
					SC_Q1: begin vr_a <= {v_mid, af(at_i)}; sc <= SC_Q2; end
					SC_Q2: begin q1f <= vr_q; vr_a <= {v_bot, af(at_i)}; sc <= SC_Q3; end
					SC_Q3: begin q2f <= vr_q; sc <= SC_Q4; end
					SC_Q4: begin q3f <= vr_q; sc <= SC_OP; end
					SC_OP:
						// (a colour the same at all three corners: whole numbers up to 255, so nothing rounds, and the slopes come to nothing)
						// A triangle without SHAD computes no colour slopes: the walker's d/dx and row-step registers keep what the last
						// non-degenerate shaded set-up left (FZ-35S holes4 U1(c), holes6 s2.1, holes10 s3 item 3: rule SU-STALE); its start
						// is the top vertex's slot as an integer mod 256, as a shaded one's (rule SU-M255). A shaded flat colour's zero
						// slopes are written once the area test has passed (fz, S_AR), so a zero-area triangle leaves the registers as they are
						if (!f_shad || (q1f == q2f && q1f == q3f))
						begin
							if (f_shad && st == S_AR && ss <= 4'd5) fz[at_i[1:0]] <= 1'b1;
							else if (f_shad) begin sl_s[at_i] <= '0; dx_s[at_i] <= '0; end
							fx_f <= q1f; fx_sh <= 11'(q1f[30:23]) - 11'sd127 - 11'(af_bits(at_i)); fx_at <= at_i; fx_to <= 2'd2;
							sc <= SC_FX1;
						end
						else
						begin
							at_mask[at_i] <= 1'b1;
							tri_flat <= 1'b0; tri_still <= 1'b0;
							at_i <= at_i + 3'd1;
							sc <= SC_ATTR;
						end
					SC_FX1:
					begin
						at_i <= at_i + 3'd1;
						sc <= SC_ATTR;
					end
					default: ;
				endcase

				// fc0-5 during the divides: the value a clock, its conversion the next
				if (fc_run)
				begin
					case (fc_i)
						3'd0: fc_c <= y23;
						3'd1: fc_c <= y31;
						3'd2: fc_c <= y12;
						3'd3: fc_c <= x23;
						3'd4: fc_c <= x31;
						default: fc_c <= x12;
					endcase
					if (fc_i != 3'd0)
					begin
						rf_we <= 1'b1; rf_wa <= rf_ad(3'd0, 5'd16 + 5'(fc_i - 3'd1)); rf_wd <= fc_f;
					end
					fc_i <= fc_i + 3'd1;
					if (fc_i == 3'd6) fc_run <= 1'b0;
				end
				// 1/area's float once the divider's done, in a clock no one writes the memory (S_JOB writes only at 5)
				else if (fd_pend && !fd_run && !(st == S_XYS && ss == 4'd1) && !(st == S_JOB && j_m == 4'd5))
				begin
					rf_we <= 1'b1; rf_wa <= rf_ad(3'd0, 5'd23); rf_wd <= fd_res;
					fd_pend <= 1'b0;
				end
			end

			// (after RSET ended a stopped walk: once the pixels are out the caches go back to memory, as the blocks the chip closed
			// before the stop are; busy till they have, whatever the list control does meanwhile: rule DB-HANG)
			if (DBHANG && hg_fl)
			begin
				if (!hg_fs && !p_any) begin c_flush <= 1'b1; hg_fs <= 1'b1; end
				else if (hg_fs && !c_flush && c_fdone && z_fdone) begin hg_fl <= 1'b0; hg_fs <= 1'b0; end
			end
			// ---- a pixel ----
			if (w_on)
			begin
				// (rule DB-HANG's registers: the span's kept pixels, the interlock's stop)
				if (DBHANG)
				begin
					if (v0_go) hg_pv <= v0_ok || (hg_pv && !wk_first);
					if (v0_ok) hg_pd <= d_addr[24:1];
					if (hg_hit) hg_stop <= 1'b1;
				end
				if (px == pxe)
				begin
					if (v0_ph) ph_done <= 1'b1;
					else if (nx == NX_DONE && !ph_need)
					begin
						if (nx_last) w_on <= 1'b0;
						else
						begin
							// a line's start (walk_span's copies of the edge's)
							y <= y_n;
							row_d <= row_dn; row_z <= row_zn; row_s <= row_sn;
							k_prev <= 1'b0;
							wk_first <= 1'b1;
							// (a line that drew pixels latched at its X; this one compares there)
							if (vl_any) begin vl_cx <= vl_xc; vl_cv <= 1'b1; end
							// c = (xs + xe) >> 1 of the edge walker's raw ends, whichever end is drawn (FZ-35S texa R5, texa2: 67 cells, serialhw
							// xr 9,216 / 9,216; qtrihw v5 clause 5); it is always one of the line's pixels when it has any
							vl_xc <= 14'(($signed({xs[13], xs}) + $signed({xe[13], xe})) >>> 1);
							vl_any <= 1'b0;
							k_par <= 1'b0;
							ph_done <= 1'b0;
							// (e_v - ddx on the edge's adder: ev_sum)
							for (int i = 0; i < 6; i++) s_v[i] <= spane(i, (omit_right && !wk_lr) ? ev_sum[i] : i < 4 ? e_v[i] : ev_out[i]);
							// (1/w without the edge's integer bit: clampe)
							// (a right-to-left omit-right start's 1/w clamped as every pixel's: FZ-35S algs3 c2a / c2b, rule SW-C2W)
							s_v[A_W] <= (omit_right && !wk_lr) ? clamp23(ev_sum[A_W]) : ev_out[A_W];
							px <= ls_px;
							pxe <= ls_pxe;
							wk_skip <= 1'b0;
							// (the triangle's last line: no next one is worked out)
							if (nx_y3) begin nx_last <= 1'b1; nx <= NX_DONE; end
							else nx <= NX_N1;
						end
					end
				end
				else if (k_end) px <= pxe;
				else if (k_jump) begin px <= k_to; k_par <= k_par ^ k_to[0] ^ px[0]; end
				else if (v0_go)
				begin
					k_prev <= fbclipdis || (k_wout && !win_in);
					wk_first <= 1'b0;
					vl_any <= 1'b1; vl_tri <= 1'b0;
					if (!v0_four) k_par <= !k_par;
					for (int i = 0; i < 4; i++) s_v[i] <= clamp19(addsub(s_v[i], ddx_sp[i], !wk_lr));
					for (int i = 4; i < 7; i++) s_v[i] <= clamp23(addsub(s_v[i], ddx_sp[i], !wk_lr));
					px <= wk_lr ? px + (v0_four ? 14'sd4 : 14'sd1) : px - (v0_four ? 14'sd4 : 14'sd1);
				end
			end

			// 1.0 / the mantissa, a bit a clock: 27, the first being whether it's 1 exactly
			if (fd_run)
			begin
				fd_q <= {fd_q[25:0], fd_ge};
				fd_r <= (fd_ge ? fd_r - fd_m : fd_r) << 1;
				fd_i <= fd_i + 5'd1;
				if (fd_i == 5'd26) fd_run <= 1'b0;
			end

			// a vertex's field, from the list: X, Y and W's exponent are registers; the colours are scaled and made whole; all but X and Y go to the vertices' memory
			// (by 1, the rest: the same number), when the multiplier's done. S_SORT reads none till long after
			// (CPURD: X and Y go through by 1 too, for sv_ram's slots; vram's words 0 and 1 are read by no one)
			vm_v <= {vm_v[2:0], vf_v};
			vm_c <= {vm_c[2:0], vf_d < 4'd6 && vf_d >= 4'd2};
			vm_a[0] <= {vslot, vf_d};
			vm_a[1] <= vm_a[0]; vm_a[2] <= vm_a[1]; vm_a[3] <= vm_a[2];
			if (vm_v[3])
			begin
				vw_e <= 1'b1;
				vw_a <= vm_a[3];
				vw_d <= vm_c[3] ? ftrunc(fmul_r) : fmul_r;
			end
			if (vf_v && st != V_DONE)
			begin
				if (vf_d == 4'd0) xi[vslot] <= ftoi(fw_q);
				if (vf_d == 4'd1) yi[vslot] <= ftoi(fw_q);
				if (vf_d == 4'd6) wexp[vslot] <= fw_q[30:23];
			end
			if (vf_v)
			begin
				fa <= vf_s ? vr_q : fw_q;
				fb <= (vf_d < 4'd6 && vf_d >= 4'd2) ? 32'h437f0000 : 32'h3f800000;     // 255, 1
			end

			// ---- the next line ----
			if (w_on)
			case (nx)
				NX_N1:
				begin
					omit_right <= 1'b0;
					cf_short <= cf_short + xystep;
					cf_long <= cf_long + wk_xysl;
					xs <= xs + wk_xstl;
					xe <= xe + xstep;
					nx <= NX_N2;
				end
				NX_N2:
				begin
					step_back <= 1'b0;
					if (wk_lr)
					begin
						if (!ins_long) begin step_back <= 1'b1; cf_long <= cf_long + wk_dyl; xs <= xs + 14'sd1; end
						if (dsp_off ? !ins_short : !ein_short) begin cf_short <= cf_short - dy; xe <= xe - 14'sd1; end
					end
					else
					begin
						if (!ins_short) begin cf_short <= cf_short + dy; xe <= xe + 14'sd1; end
						if (dsp_off ? !ins_long : !ein_long) begin step_back <= 1'b1; cf_long <= cf_long - wk_dyl; xs <= xs - 14'sd1; end
					end
					nx <= NX_A1;
				end
				NX_A1, NX_A2:
				begin
					// slope (NX_A1), then, if it stepped back, ddx (NX_A2); the colours and u/w, v/w wrap (stepe), 1/w is clamped at the
					// end of that. 1/w always steps: with perspective
					// off too, Z (1/w) steps down the triangle (FZ-35S, bdahw v3); only U and V's divide is off then.
					// (one adder a value for both: ev_sum)
					for (int i = 0; i < 7; i++)
						// (u/w, v/w step down the edges whatever DUScan says: FZ-35S algs dus3 / dus4, rule EW-X3)
						if ((i < 4 && !m_dshade) || i >= 4)
							e_v[i] <= stepe(i, ev_sum[i], nx == NX_A1 && step_back);
					nx <= (nx == NX_A1 && step_back) ? NX_A2 : NX_LINE;
				end
				NX_LINE:
				begin
					// (the 11-bit row counter, rules EW-W3 / EW-W7: it wraps at 2048 both ways)
					logic [10:0] ny;
					ny = du_scan ? y_n[10:0] - 11'd1 : y_n[10:0] + 11'd1;
					if (!wk_side && ny == wk_y2)
					begin
						wk_side <= 1'b1;
						cf_short <= 14'sd0;
						xystep <= wk_xys1; xstep <= wk_xst1; dy <= wk_dy1;
						xe <= wk_x2;
						// (no omit-right at the knee with DSPOff: rule EW-W6)
						if (wk_lr && !dsp_off) omit_right <= 1'b1;
					end
					y_n <= $signed({3'b000, ny});
					wss <= 4'd0;
					// (the rows' products, a line on from the last's; where the counter wraps, worked out again from the row: NX_ROW)
					row_dn <= du_scan ? row_dn - 28'(db_dstride[10:0]) : row_dn + 28'(db_dstride[10:0]);
					// (the Z buffer's rows are ZXClip apart, its own width, not the destination's stride: FZ-35S settle1 z, rule DB-ZS)
					row_zn <= du_scan ? row_zn - 28'(db_zclip[26:16]) : row_zn + 28'(db_zclip[26:16]);
					row_sn <= du_scan ? row_sn - 28'(db_sstride[10:0]) : row_sn + 28'(db_sstride[10:0]);
					// (the source row is (y + SrcYOffset) & 0x7FF, FZ-35S colb3, colb4 n1 / n2: rule DB-SRCROW; it wraps there too)
					nx <= (du_scan ? y_n[10:0] == 11'd0 || s_yn[10:0] == 11'd0 : y_n[10:0] == 11'h7ff || s_yn[10:0] == 11'h7ff) ? NX_ROW : NX_DONE;
					// (the row y3 is drawn with DSPOff only: Bulldog ASIC Specification (1995) 6.6.5.7 p96: the lowest point only with DSPOff)
					if (ny == wk_y3)
					begin
						if (dsp_off) nx_y3 <= 1'b1;
						else nx_last <= 1'b1;
					end
				end
				NX_ROW:
				begin
					// the rows' products, three, one after another
					wss <= wss + 4'd1;
					case (wss)
						4'd0: begin mw_a <= 18'(y_n); mw_b <= 18'({1'b0, db_dstride[10:0]}); end
						4'd1: begin mw_a <= 18'(z_yn); mw_b <= 18'({1'b0, db_zclip[26:16]}); end
						4'd2: begin mw_a <= 18'(s_yn[10:0]); mw_b <= 18'({1'b0, db_sstride[10:0]}); row_dn <= mw_r[27:0]; end
						4'd3: row_zn <= mw_r[27:0];
						default: begin row_sn <= mw_r[27:0]; nx <= NX_DONE; end
					endcase
				end
				default: ;
			endcase

			// ---- the register writes, last: a start wins ----
			if (r_we && !r_sup)
				case (r_unit)
					3'd0:
						case (r_reg)
							9'd0:
							begin
								gc_master <= mm_new;
								// RSET (bit 0; Bulldog ASIC Specification 6.3.3, "Reset TE"): the list control stops where it is, with
								// no interrupt. The OS's InitTE sets it (twice) when its driver starts and after a timeout or an
								// instruction the TE doesn't have, and then writes IWP = 0: an engine left suspended by the program
								// before would take that for more list and run on from its old IRP. (What is being drawn is left
								// to finish; the caches keep what they hold until the next flush.)
								if (mm_new[0])
								begin
									st <= I_STOP; l_end <= 1'b0; l_mid <= 1'b0; start_p <= 1'b0; run_stop <= 1'b0; end_set <= 32'h0;
									// (a walk the source interlock holds ends without drawing the rest: on the chip the reset ends
									// it, colb4's hung modes; every other walk is left to finish, as before. FZ-35S settle5 s1v
									// suggests the chip's reset ends a running walk too: not modeled)
									if (DBHANG && hg_stop) begin w_on <= 1'b0; hg_stop <= 1'b0; hg_fl <= 1'b1; end
								end
							end
							9'd2: gc_idata <= md(gc_idata, r_d, r_mode);
							9'd3:
							begin
								// (its own register: STRT|INT doesn't set the master mode's DDith and RSET; measured on an FZ-35S, a list
								// started so dithers, 2026-11-16. List ends and so on test it here)
								gc_icntl <= 6'(md(32'(gc_icntl), r_d, r_mode));
								if (ic_new[5] || ic_new[4])
								begin
									if (ic_new[5]) gc_irp <= gc_idata;
									lb_inv <= 1'b1;
									run_stop <= 1'b0;
									l_end <= 1'b0; l_mid <= 1'b0;
									// (a start while the caches are flushed waits for the flush; one in the clock the flush ends goes
									// ahead here: start_p set then would be left over, the TE stopped and the list never run)
									if (st == I_FLUSH && !fl_done) start_p <= 1'b1;
									else begin st <= I_FETCH; w_on <= 1'b0; end
								end
							end
							9'd4: gc_ddata <= md(gc_ddata, r_d, r_mode);
							9'd5: gc_dcntl <= md(32'h0, r_d, r_mode);
							9'd6:
							begin
								gc_iwp <= {iwp_new[31:2], 2'b00};   // (its low 2 bits ignored: rule GC-LOW2)
								// (what the TE has of the list past the old IWP may have been read before the CPU wrote it)
								lb_inv <= 1'b1;
							end
							9'd7: gc_irp <= md(gc_irp, r_d, r_mode);
							9'd8: gc_ien <= md(gc_ien, r_d, r_mode);
							default: ;
						endcase
					3'd2: if (r_reg == 9'd0) es_cntl <= 3'(md(32'(es_cntl), r_d, r_mode));
					3'd3:
						if (r_reg[8])
							case (r_reg[7:0])
								8'd0: tm_cntl <= md(tm_cntl, r_d, tm_m);
								8'd1: tm_ldcntl <= md(tm_ldcntl, r_d, tm_m);
								8'd2: tm_addr <= md(tm_addr, r_d, tm_m);
								8'd3: tm_pip <= md(tm_pip, r_d, tm_m);
								8'd4: tm_tab <= md(tm_tab, r_d, tm_m);
								8'd5: tm_lod0 <= r_d;
								8'd6: tm_lod1 <= r_d;
								8'd7: tm_lod2 <= r_d;
								8'd8: tm_lod3 <= r_d;
								8'd9: tm_src <= r_d;
								8'd10: tm_count <= r_d;
								8'd11: tm_uvmax <= r_d;
								8'd12: tm_uvmask <= r_d;
								8'd13: tm_st01 <= md(tm_st01, r_d, tm_m);
								8'd14: tm_st23 <= md(tm_st23, r_d, tm_m);
								8'd15: tm_exp <= md(tm_exp, r_d, tm_m);
								8'd16: tm_c0 <= r_d;
								8'd17: tm_c1 <= r_d;
								8'd18: tm_c2 <= r_d;
								8'd19: tm_c3 <= r_d;
								default: ;
							endcase
					3'd4:
						case (r_reg)
							9'd1: db_super <= md(db_super, r_d, r_mode);
							9'd2: db_user <= md(db_user, r_d, r_mode) & `TE_M_USER;
							9'd3: db_discard <= md(db_discard, r_d, r_mode) & `TE_M_DISCARD;
							9'd6: db_fbclip <= md(db_fbclip, r_d, r_mode);
							9'd7: db_xwin <= md(db_xwin, r_d, r_mode);
							9'd8: db_ywin <= md(db_ywin, r_d, r_mode);
							9'd9: db_dctl <= md(db_dctl, r_d, r_mode) & `TE_M_FB32;
							9'd10: db_dbase <= md(db_dbase, r_d, r_mode);
							9'd11: db_dstride <= md(db_dstride, r_d, r_mode);
							9'd12: db_sctl <= md(db_sctl, r_d, r_mode) & `TE_M_FB32;
							9'd13: db_sbase <= md(db_sbase, r_d, r_mode);
							9'd14: db_sstride <= md(db_sstride, r_d, r_mode);
							9'd15: db_soff <= md(db_soff, r_d, r_mode);
							9'd16: db_zctl <= md(db_zctl, r_d, r_mode);
							9'd17: db_zbase <= md(db_zbase, r_d, r_mode);
							9'd18: db_zoff <= md(db_zoff, r_d, r_mode);
							9'd19: db_zclip <= md(db_zclip, r_d, r_mode);
							9'd20: db_ssb <= md(db_ssb, r_d, r_mode);
							9'd21: db_constin <= md(db_constin, r_d, r_mode);
							9'd22: db_tmul <= md(db_tmul, r_d, r_mode);
							9'd23: db_tc0 <= md(db_tc0, r_d, r_mode);
							9'd24: db_tc1 <= md(db_tc1, r_d, r_mode);
							9'd25: db_smul <= md(db_smul, r_d, r_mode);
							9'd26: db_sc0 <= md(db_sc0, r_d, r_mode);
							9'd27: db_sc1 <= md(db_sc1, r_d, r_mode);
							9'd28: db_alu <= md(db_alu, r_d, r_mode);
							9'd29: db_sa <= md(db_sa, r_d, r_mode) & `TE_M_ALPHA;
							9'd30: db_da <= md(db_da, r_d, r_mode) & `TE_M_ALPHA;
							9'd31: db_dac <= md(db_dac, r_d, r_mode);
							9'd32: db_dma <= md(db_dma, r_d, r_mode);
							9'd33: db_dmb <= md(db_dmb, r_d, r_mode);
							default: ;
						endcase
					default: ;
				endcase
			begin : stat
				logic [15:0] sn, su;
				// (Status: a list's or the CPU's write, then the drawing's events; the bits it sets latch their interrupts)
				sn = (r_we && !r_sup && r_unit == 3'd4 && r_reg == 9'd4) ? 16'(md(32'(db_stat), r_d, r_mode)) : db_stat;
				su = (sn & ~db_stat) | st_ev;
				if (CPUST) db_stat <= sn | st_ev;
				gc_ist <= (((r_we && !r_sup && r_unit == 3'd0 && r_reg == 9'd9) ? md(gc_ist, r_d, r_mode) : gc_ist) & ~(df_cp ? 32'h000000ff : 32'h0))
					| ist_set | (r_sup ? 32'h00004000 : 32'h0) | (r_x450 ? 32'h00002000 : 32'h0)
					| (CPUST ? {13'd0, su[15], 2'd0, su[0], 3'd0, su[14], 11'd0} : 32'h0);
			end
		end
	end
	// verilator lint_on UNUSEDSIGNAL
endmodule

// The colours' write-back cache, direct mapped, 128 lines of 32 bytes. One read and one write a clock, the answer or a stall in the clock
// after the address (in *_n); a stalled port's address stays. A write allocates without reading: each byte has a bit for whether it's
// been written, and a line goes back as those alone; a read of a line that's only been written sends them, then fills it. A write goes as
// soon as it hits, in case the read waiting for the same line index would take it away; it's done with then.
// The walker says which lines the pixels it hands in will read and write (s_n, d_n), some twenty stages before they do. A line to be read
// is fetched then, up to two on their way from memory at once, and only the places they are to fill wait meanwhile; the line in the
// place of one to be written goes back to memory before the writes come. (The real chip has no cache: it asks memory for each 32-byte
// block the span walker's addresses enter, through FIFOs ahead of the blend: Bulldog ASIC Specifications Rev 1.1, section 6.10.1.1.) What the cache holds and
// answers is the same whenever a line is fetched or written back: only the clocks change.
module te_cache (
	input  logic        clk,
	input  logic        rst,

	input  logic        sink_in,        // the line in hand needn't go to memory
	output logic        m_sink,         // it isn't: its word's on m_wd for the copy
	input  logic        sink_wait,      // (which isn't taken this clock)

	input  logic        r_n,
	input  logic [27:1] r_na,
	input  logic        r_ns32,         // 32 bits, else 16
	input  logic        r_adv,
	output logic [31:0] q,
	output logic        r_stall,

	input  logic        w_n,
	input  logic [27:1] w_na,
	input  logic        w_ns32,
	input  logic        w_nfour,        // the whole 64
	input  logic        w_adv,
	input  logic        w_wait,         // what it writes needs the read's answer
	input  logic [31:0] wd,             // in the clock after the address
	input  logic [3:0]  be,             // of the 32: bit 3 the byte first in memory
	output logic        w_stall,

	input  logic        flush,
	output logic        flushed,

	input  logic        s_n,            // a line the pixels handed in will read, as the walker has it: wanted here before they come
	input  logic [27:5] s_na,
	input  logic        d_n,            // and a line they will write: what's in its place, if dirty, goes back to memory before they come
	input  logic [27:5] d_na,

	output logic        m_req,          // it wants the memory port until this falls
	input  logic        m_gnt,
	output logic        m_rd,
	output logic        m_we,
	output logic [31:3] m_a,
	output logic [63:0] m_wd,
	output logic [7:0]  m_be,
	input  logic        m_busy,
	input  logic        m_ready,
	input  logic [63:0] m_dout
);
	typedef enum logic [3:0] { C_INIT, C_IDLE, C_EVW, C_FILL, C_REARM, C_FWALK, C_FLOOK, C_FEND } cst_t;
	cst_t        st;
	logic [6:0]  walk;
	logic        walking;               // the eviction's the flush's
	logic        fill;                  // what comes after the eviction: a fill, or the line just cleared
	logic [22:0] l_a;                   // [27:5]

	logic        r_v, w_v, w_done, r_s32, w_s32, w_go, w_four;
	logic [27:1] r_a, w_a;
	always_ff @(posedge clk)
		if (rst) begin r_v <= 1'b0; w_v <= 1'b0; w_done <= 1'b0; end
		else
		begin
			if (r_adv) begin r_v <= r_n; r_a <= r_na; r_s32 <= r_ns32; end
			if (w_adv) begin w_v <= w_n; w_a <= w_na; w_s32 <= w_ns32; w_four <= w_nfour; w_done <= 1'b0; end
			else if (w_go) w_done <= 1'b1;
		end

	// the tags, a RAM for each port and one for the write-back: the bytes written, valid, filled, dirty, tag; a read of what's being written gets what's written
	logic        t_we;
	logic [6:0]  t_wa, t1_ra, t2_ra, t3_ra;
	logic [50:0] t_wd, t1_m, t2_m, t3_m, t_wr;
	logic        t1_f, t2_f, t3_f;
	ppc_ram #(.W(51), .AW(7)) tags1 (.clk, .we(t_we), .wa(t_wa), .wd(t_wd), .ra(t1_ra), .rd(t1_m));
	ppc_ram #(.W(51), .AW(7)) tags2 (.clk, .we(t_we), .wa(t_wa), .wd(t_wd), .ra(t2_ra), .rd(t2_m));
	ppc_ram #(.W(51), .AW(7)) tags3 (.clk, .we(t_we), .wa(t_wa), .wd(t_wd), .ra(t3_ra), .rd(t3_m));
	always_ff @(posedge clk)
	begin
		t1_f <= t_we && t_wa == t1_ra;
		t2_f <= t_we && t_wa == t2_ra;
		t3_f <= t_we && t_wa == t3_ra;
		t_wr <= t_wd;
	end
	// A line that has gone back to memory since its tag was written is clean, with no bytes written: the write-back marks it so (cln) in
	// place of writing its tag (the tags' one write port is a pixel's write's every clock one goes). Each look at the tags sees a marked
	// line that way (c*_q: the mark as the tags were read, with what was marked and unmarked that clock); any write of a tag unmarks it
	logic [127:0] cln;
	logic        c1_q, c2_q, c3_q, c4_q;
	function automatic logic [50:0] t_cl(input logic c, input logic [50:0] t);
		return c ? {32'h0, t[18:17], 1'b0, t[15:0]} : t;
	endfunction
	// verilator lint_off UNUSEDSIGNAL
	// (the filled bit matters to the hits, which take it from the RAMs' words, and to a write's and a wanted line's look)
	wire  [50:0] t1_q = t_cl(c1_q, t1_f ? t_wr : t1_m);
	wire  [50:0] t3_q = t_cl(c3_q, t3_f ? t_wr : t3_m);
	// verilator lint_on UNUSEDSIGNAL
	wire  [50:0] t2_q = t_cl(c2_q, t2_f ? t_wr : t2_m);
	// The lines wanted ahead (s_n: the walker's, about twenty stages before their pixels' reads), four waiting; one more is dropped, and its
	// pixel then misses as it would have. The first's tag is looked up in a copy of the tags of its own; a flush forgets them
	logic [22:0] sw [0:3];
	logic [1:0]  sw_wp, sw_rp;
	logic [2:0]  sw_cnt;
	logic        sw_pop, t4_ok, t4_f;
	logic [50:0] t4_m;
	wire         sw_push = s_n && !sw_cnt[2];
	wire  [22:0] sw_h = sw[sw_rp];
	wire  [1:0]  sw_rn = sw_rp + 2'(sw_pop);
	wire  [6:0]  t4_ra = sw[sw_rn][6:0];
	ppc_ram #(.W(51), .AW(7)) tags4 (.clk, .we(t_we), .wa(t_wa), .wd(t_wd), .ra(t4_ra), .rd(t4_m));
	always_ff @(posedge clk)
		if (rst || flush) begin sw_wp <= 2'd0; sw_rp <= 2'd0; sw_cnt <= 3'd0; t4_ok <= 1'b0; t4_f <= 1'b0; end
		else
		begin
			if (sw_push) begin sw[sw_wp] <= s_na; sw_wp <= sw_wp + 2'd1; end
			sw_rp <= sw_rn;
			sw_cnt <= sw_cnt + 3'(sw_push) - 3'(sw_pop);
			t4_ok <= sw_cnt != 3'(sw_pop);          // (the line the tags are read for was there this clock: one just put in waits a clock)
			t4_f <= t_we && t_wa == t4_ra;
		end
	wire  [50:0] t4_q = t_cl(c4_q, t4_f ? t_wr : t4_m);
	wire  [6:0]  s_i = sw_h[6:0];
	wire  [15:0] s_t = sw_h[22:7];
	// the lines the pixels will write (d_n), likewise four waiting: for the write-back
	logic [22:0] dw [0:3];
	logic [1:0]  dw_wp, dw_rp;
	logic [2:0]  dw_cnt;
	logic        dw_pop;
	wire         dw_push = d_n && !dw_cnt[2];
	wire  [22:0] dw_h = dw[dw_rp];
	wire  [6:0]  d_i = dw_h[6:0];
	always_ff @(posedge clk)
		if (rst || flush) begin dw_wp <= 2'd0; dw_rp <= 2'd0; dw_cnt <= 3'd0; end
		else
		begin
			if (dw_push) begin dw[dw_wp] <= d_na; dw_wp <= dw_wp + 2'd1; end
			if (dw_pop) dw_rp <= dw_rp + 2'd1;
			dw_cnt <= dw_cnt + 3'(dw_push) - 3'(dw_pop);
		end
	wire  [15:0] r_t = r_a[27:12], w_t = w_a[27:12];
	// (each port's compares on the RAM's word and on the word just written, the choice after them: the RAM's word is late,
	// and its hit goes on to the stalls and everything they hold)
	wire         r_hit = t1_f ? t_wr[18] && t_wr[17] && t_wr[15:0] == r_t : t1_m[18] && t1_m[17] && t1_m[15:0] == r_t;
	wire         w_hit = t2_f ? t_wr[18] && t_wr[15:0] == w_t : t2_m[18] && t2_m[15:0] == w_t;
	wire         idle = st == C_IDLE;

	// the write-back: a dirty line goes to memory from its own read of the data while the pixels go on. It's the line in the place of one
	// the pixels will write (the walker's, d_n: so their writes find the place clean), unless that's the line itself; or what a miss, a
	// wanted line's fetch or a flush asks for, which then waits
	typedef enum logic [2:0] { B_IDLE, B_LOOK, B_RD, B_WR, B_TAG } bst_t;
	bst_t        b_st;
	logic [6:0]  b_i;
	logic        b_inv;                 // a flush's: the line's to be no line at all after
	logic [15:0] b_t, b_wt;
	logic [31:0] b_mask;
	logic [1:0]  b_n;
	wire         b_busy = b_st != B_IDLE;
	logic        fb_v;                  // (a fill's word is being written: below)
	wire         b_tw = b_st == B_TAG && !fb_v;     // (a flush's line's tag written: after a fill's, should one be under way)
	wire         b_go = b_st == B_WR;
	// (its last word gone to the queue, the line's marked clean: but a flush's line, which is to be no line at all, has its tag written)
	wire         b_cl = b_go && b_n == 2'd3 && !b_inv;
	always_ff @(posedge clk)
	begin
		if (rst) cln <= 128'h0;
		else
		begin
			if (b_cl) cln[b_i] <= 1'b1;
			if (t_we) cln[t_wa] <= 1'b0;
		end
		c1_q <= (cln[t1_ra] || (b_cl && b_i == t1_ra)) && !(t_we && t_wa == t1_ra);
		c2_q <= (cln[t2_ra] || (b_cl && b_i == t2_ra)) && !(t_we && t_wa == t2_ra);
		c3_q <= (cln[t3_ra] || (b_cl && b_i == t3_ra)) && !(t_we && t_wa == t3_ra);
		c4_q <= (cln[t4_ra] || (b_cl && b_i == t4_ra)) && !(t_we && t_wa == t4_ra);
	end
	// a queue of such lines, 16 of them, so that memory being busy holds up no pixel (a fill's read waits for its own line in it: below)
	typedef enum logic [1:0] { Q_IDLE, Q_LOOK, Q_WR } qst_t;
	qst_t        q_st;
	logic [3:0]  q_wp, q_rp;
	logic [4:0]  q_cnt;
	logic [1:0]  q_n;
	logic [54:0] q_m;
	logic [63:0] q_d;
	wire         q_e = q_cnt == 5'd0;
	wire         q_room = !q_cnt[4];
	wire  [15:0] q_t = q_m[54:39];
	wire  [6:0]  q_i = q_m[38:32];
	wire  [31:0] q_mask = q_m[31:0];
	wire  [7:0]  q_be = q_n == 2'd0 ? q_mask[7:0] : q_n == 2'd1 ? q_mask[15:8] : q_n == 2'd2 ? q_mask[23:16] : q_mask[31:24];
	logic        q_sink;
	// A fill's read waits only while its own line is in the queue (what it reads may be in it), not for the queue to empty: each waiting
	// line's address is kept beside the queue, compared with the fill's a clock before its read may go (no line of the fill's address can
	// be put in meanwhile: it isn't in the cache). The read goes before the queue's next word
	// (QB bits of each address are enough: a line that only looks like the fill's makes it wait a little, as its own would)
	localparam int QB = 10;
	logic [QB-1:0] qa [0:15];
	logic [15:0] qv;
	logic        q_hit, fl2, f_rd;
	logic [15:0] q_eq;
	always_comb for (int k = 0; k < 16; k++) q_eq[k] = qv[k] && qa[k] == l_a[QB-1:0];
	always_ff @(posedge clk) begin q_hit <= |q_eq; fl2 <= st == C_FILL; end
	// (a line for the Z buffer's place goes to memory as any other, and each word to the Z buffer's copy in the clock memory takes it)
	wire         q_mem = q_be == 8'h0 || (m_gnt && !m_busy && !f_rd);
	wire         q_go = q_st == Q_WR && q_mem && !(q_sink && sink_wait);
	wire         q_end = q_go && q_n == 2'd3;
	wire         q_push = b_go && b_n == 2'd3;
	te_ram #(.W(64), .AW(6)) q_data (.clk, .we(b_go), .wa({q_wp, b_n}), .wd(d2_q), .re(1'b1), .ra({q_rp, q_n + 2'(q_go)}), .rd(q_d));
	te_ram #(.W(55), .AW(4)) q_meta (.clk, .we(q_push), .wa(q_wp), .wd({b_t, b_i, b_mask}), .re(1'b1), .ra(q_rp), .rd(q_m));
	// (a write takes a line that nothing needs at once: a clean one's just replaced)
	wire         w_clean = (t2_f ? !(t_wr[18] && t_wr[16]) : !(t2_m[18] && t2_m[16])) || c2_q;
	// A fetch stops only the line it's for: the others' reads and writes go on. A flush's walk and the reset's stop them all (the walk has
	// the read port's tags). Up to three places are a fetch's at once: the one being got ready (the line in it going out, its read
	// waiting to go: x_i), and two whose reads have gone (p_i: until the clock after their last word and their tag are written). So a
	// line's read doesn't wait for the line before it to come from memory
	wire         x_v = (st == C_EVW && !walking) || st == C_FILL || st == C_REARM;
	logic [6:0]  x_i;                   // (set as the fetch starts)
	logic [1:0]  p_v, p_r;              // a place whose line's read has gone; its last word's written (it's free the clock after)
	logic [6:0]  p_i [0:1];
	function automatic logic influx(input logic [6:0] i);
		return (x_v && i == x_i) || (p_v[0] && i == p_i[0]) || (p_v[1] && i == p_i[1]);
	endfunction
	wire         walkst = st == C_INIT || st == C_FWALK || st == C_FLOOK || st == C_FEND || (st == C_EVW && walking);
	// The reads that have gone, in their order (two at most): memory's words are the first's until it has its four. A line's words are
	// kept as they come (fbuf) and written all at once with its tag the clock after the fourth (fb_v: so what holds a pixel's write is
	// a register, not memory's ready): the write ports are the fill's for that one clock
	logic [22:0] iq [0:1];
	logic [1:0]  iq_cnt, rn;
	logic [22:0] fb_a;
	logic [63:0] fbuf [0:3];
	wire         rx = m_ready && m_gnt && iq_cnt != 2'd0;
	wire         iq_pop = rx && rn == 2'd3;
	wire         iq_push = f_rd && !m_busy;
	always_ff @(posedge clk)
		if (rst) begin fb_v <= 1'b0; iq_cnt <= 2'd0; rn <= 2'd0; p_v <= 2'b00; p_r <= 2'b00; end
		else
		begin
			fb_v <= iq_pop;
			if (rx) begin fbuf[rn] <= m_dout; fb_a <= iq[0]; rn <= rn + 2'd1; end
			if (iq_pop) iq[0] <= iq[1];
			if (iq_push) iq[iq_cnt[0] ^ iq_pop] <= l_a;      // (after the first if it stays, in its place if it goes)
			iq_cnt <= iq_cnt + 2'(iq_push) - 2'(iq_pop);
			for (int k = 0; k < 2; k++)
				if (p_r[k]) begin p_v[k] <= 1'b0; p_r[k] <= 1'b0; end
				else if (p_v[k] && fb_v && fb_a[6:0] == p_i[k]) p_r[k] <= 1'b1;
			if (iq_push)
			begin
				if (!p_v[0]) begin p_v[0] <= 1'b1; p_i[0] <= l_a[6:0]; end
				else begin p_v[1] <= 1'b1; p_i[1] <= l_a[6:0]; end
			end
		end
	wire         w_ok = (w_hit || w_clean) && !w_wait && !b_tw && !(b_busy && w_a[11:5] == b_i) && !walkst && !influx(w_a[11:5]) && !fb_v;
	assign r_stall = r_v && !(r_hit && !walkst && !influx(r_a[11:5]));
	assign       w_stall = w_v && !w_done && !w_ok;
	assign       w_go = w_v && !w_done && w_ok;

	// The data: a line is one word of RAM, its 32 bytes enabled one by one, in two copies (the pixels' reads, the write-back's). So a
	// fill's four words are one write, and the write port is the pixels' again the clock after. A read gets a byte's old value in the
	// clock it's written (te_lram8): a pixel reads its bytes of a line in the clock another pixel writes its own
	logic        d_we, d_line;
	logic [7:0]  d_be;
	logic [8:0]  d_wa;                  // (the line, the word in it)
	logic [6:0]  d_ra;
	logic [63:0] d_wd, d_q, d2_q;
	logic [255:0] dl_q, dl2_q;
	wire  [31:0] dl_be = !d_we ? 32'h0 : d_line ? 32'hffff_ffff : 32'(d_be) << {d_wa[1:0], 3'b000};
	wire  [255:0] dl_wd = d_line ? {fbuf[3], fbuf[2], fbuf[1], fbuf[0]} : {4{d_wd}};
	te_lram8 b (.clk, .be(dl_be), .wa(d_wa[8:2]), .wd(dl_wd), .ra(d_ra), .rd(dl_q));
	te_lram8 b2 (.clk, .be(dl_be), .wa(d_wa[8:2]), .wd(dl_wd), .ra(b_i), .rd(dl2_q));
	assign d_q = dl_q[64 * r_a[4:3] +: 64];
	assign d2_q = dl2_q[64 * b_n +: 64];

	// the answer to a read, from the 64
	wire  [31:0] q32 = r_a[2] ? d_q[63:32] : d_q[31:0];
	wire  [31:0] q32be = {q32[7:0], q32[15:8], q32[23:16], q32[31:24]};
	assign q = r_s32 ? q32be : {16'h0, r_a[1] ? q32be[15:0] : q32be[31:16]};

	// a write's bytes in the 64
	logic [31:0] w32;
	logic [3:0]  wbe;
	always_comb
		if (w_s32)
		begin
			w32 = {wd[7:0], wd[15:8], wd[23:16], wd[31:24]};
			wbe = {be[0], be[1], be[2], be[3]};
		end
		else
		begin
			// (a four-pixel word: the walked pixel's lane at its own address parity (w_a[1]), the other lane's DSB, wd[16], at the other)
			w32 = !w_four ? {2{wd[7:0], wd[15:8]}}
				: {wd[7:0], w_a[1] ? wd[15] : wd[16], wd[14:8], wd[7:0], w_a[1] ? wd[16] : wd[15], wd[14:8]};
			// (the mask's byte enables: 8, 4 the pixel at the lower address, high byte first; 2, 1 the other's)
			wbe = w_a[1] ? {be[0], be[1], 2'b00} : {2'b00, be[2], be[3]};
		end
	wire  [7:0]  w_be = w_four ? 8'hff : w_a[2] ? {wbe, 4'h0} : {4'h0, wbe};

	assign m_req = st == C_FILL || iq_cnt != 2'd0 || q_st != Q_IDLE;
	assign f_rd = st == C_FILL && fl2 && !q_hit && m_gnt && !(p_v[0] && p_v[1]);
	assign m_rd = f_rd;
	assign m_we = q_st == Q_WR && m_gnt && q_be != 8'h0 && !(q_sink && sink_wait) && !f_rd;
	assign m_sink = q_st == Q_WR && q_sink && q_mem;
	assign m_a = q_st != Q_IDLE && !f_rd ? {4'h4, q_t, q_i, q_n} : {4'h4, l_a, 2'b00};
	assign m_wd = q_d;
	assign m_be = q_be;

	always_comb
	begin
		// reads
		t1_ra = r_adv ? r_na[11:5] : r_a[11:5];
		t2_ra = w_adv ? w_na[11:5] : w_a[11:5];
		t3_ra = b_st == B_IDLE ? d_i : b_i;
		d_ra = r_adv ? r_na[11:5] : r_a[11:5];
		case (st)
			C_FWALK, C_FLOOK: t1_ra = walk;
			default: ;
		endcase
		// writes
		t_we = 1'b0; t_wa = fb_a[6:0]; t_wd = {32'h0, 1'b1, 1'b1, 1'b0, fb_a[22:7]};
		d_we = 1'b0; d_line = 1'b0; d_be = 8'hff; d_wa = {fb_a[6:0], 2'b00}; d_wd = 64'h0;
		if (st == C_INIT) begin t_we = 1'b1; t_wa = walk; t_wd = 51'h0; end
		else if (fb_v) begin d_we = 1'b1; d_line = 1'b1; t_we = 1'b1; end
		else if (st == C_FLOOK)
		begin
			if (!(t1_q[18] && t1_q[16])) begin t_we = 1'b1; t_wa = walk; t_wd = 51'h0; end
		end
		else if (w_go)
		begin
			d_we = 1'b1;
			d_wa = w_a[11:3];
			d_wd = {2{w32}};
			d_be = w_be;
			t_we = 1'b1; t_wa = w_a[11:5]; t_wd = {(w_hit ? t2_q[50:19] : 32'h0) | (32'(w_be) << {w_a[4:3], 3'b000}), 1'b1, w_hit && t2_q[17], 1'b1, w_t};
		end
		if (b_tw) begin t_we = 1'b1; t_wa = b_i; t_wd = 51'h0; end     // (a flush's line: no line any more)
	end

	wire         w_miss = w_v && !w_done && !w_hit && !w_clean;
	wire         r_miss = r_v && !r_hit;

	logic        flush_p;
	// A fetch starts from the idle state: for a write's miss (the line in its place goes out, no more), a read's miss, or the first wanted
	// line when no miss waits to start and no write goes to its place this clock (the tag just read wouldn't have it). If the line in the
	// fetch's place is dirty it goes out first, and for that the write-back must be free; if not, the write-back need only not be at that
	// place. A place that's already a fetch's waits (a miss: its line may be the one coming) or is passed over (a wanted line: it's
	// coming, or the place is another's), as is a wanted line that's here, or whose place a waiting read or write is using for another
	// line (fetching it would take that line from under its pixels).
	wire         r_infl = influx(r_a[11:5]), w_infl = influx(w_a[11:5]), s_infl = influx(s_i);
	wire         r_wait = r_miss && !r_infl, w_wait_m = w_miss && !w_infl;       // a miss with a fetch (a line's going out) still to start
	wire         r_dirty = t1_q[18] && t1_q[16], s_dirty = t4_q[18] && t4_q[16];
	wire         r_can = r_dirty ? !b_busy : !(b_busy && b_i == r_a[11:5]);
	wire         s_can = s_dirty ? !b_busy : !(b_busy && b_i == s_i);
	wire         fl_w = flush || flush_p;
	wire         w_start = idle && !fl_w && w_wait_m && !b_busy;
	wire         r_start = idle && !fl_w && !w_wait_m && r_wait && !w_go && r_can;
	wire         s_have = t4_q[18] && t4_q[17] && t4_q[15:0] == s_t;
	wire         s_alias = (r_v && r_a[11:5] == s_i && r_t != s_t) || (w_v && !w_done && w_a[11:5] == s_i && w_t != s_t);
	wire         s_now = sw_cnt != 3'd0 && t4_ok && idle && !fl_w && !w_wait_m && !r_wait && !(w_go && w_a[11:5] == s_i)
		&& (s_have || s_alias || s_infl || s_can);
	wire         s_go = s_now && !s_have && !s_alias && !s_infl;
	assign       sw_pop = s_now;
	// The write-back's own starts, when no fetch has it (a fetch's line going out, a flush's walk) and none starts this clock:
	// - a write's miss while a fetch waits to send its read: the line in the write's place goes out meanwhile, not after;
	// - else the first line the pixels will write, if no miss waits to start (its fetch would then wait for this), while the cache is
	//   idle or a fetch waits to send its read. Not a fetch's place.
	wire         c_start = w_start || r_start || s_go;
	wire         b_free = b_st == B_IDLE && !fl_w && !c_start;
	wire         bw_now = b_free && st == C_FILL && w_wait_m;
	wire         d_now = b_free && (idle || st == C_FILL) && dw_cnt != 3'd0 && !w_wait_m && !r_wait && !influx(d_i);
	assign       dw_pop = d_now;

	always_ff @(posedge clk)
	begin
		flushed <= 1'b0;
		if (rst) begin st <= C_INIT; walk <= 7'd0; walking <= 1'b0; b_st <= B_IDLE; b_n <= 2'd0; flush_p <= 1'b0; q_st <= Q_IDLE; q_wp <= 4'd0; q_rp <= 4'd0; q_cnt <= 5'd0; q_n <= 2'd0; qv <= 16'h0; end
		else
		begin
			if (flush) flush_p <= 1'b1;     // (it's a clock long, and a write-back may be under way)
			case (b_st)
				B_IDLE:
					if (bw_now)
					begin
						b_i <= w_a[11:5]; b_t <= t2_q[15:0]; b_mask <= t2_q[50:19]; b_inv <= 1'b0; b_n <= 2'd0;
						b_st <= B_RD;
					end
					else if (d_now)
					begin
						b_i <= d_i; b_wt <= dw_h[22:7];
						b_st <= B_LOOK;
					end
				B_LOOK:
					if (t3_q[18] && t3_q[16] && t3_q[15:0] != b_wt)
					begin
						b_t <= t3_q[15:0]; b_mask <= t3_q[50:19]; b_inv <= 1'b0; b_n <= 2'd0;
						b_st <= B_RD;
					end
					else b_st <= B_IDLE;
				B_RD: if (q_room) b_st <= B_WR; // (a clock for the RAM)
				B_WR:
					if (b_go)
					begin
						b_n <= b_n + 2'd1;
						if (b_n == 2'd3)
						begin
							if (b_inv) b_st <= B_TAG;
							else begin b_st <= B_IDLE; b_n <= 2'd0; end
						end
					end
				B_TAG: if (!fb_v) begin b_st <= B_IDLE; b_n <= 2'd0; end
				default: b_st <= B_IDLE;
			endcase
			if (q_push) begin q_wp <= q_wp + 4'd1; qa[q_wp] <= QB'({b_t, b_i}); qv[q_wp] <= 1'b1; end
			if (q_end) qv[q_rp] <= 1'b0;
			q_cnt <= q_cnt + 5'(q_push) - 5'(q_end);
			case (q_st)
				Q_IDLE: if (!q_e) q_st <= Q_LOOK;
				Q_LOOK: begin q_sink <= sink_in; q_st <= Q_WR; end
				default:
					if (q_go)
					begin
						q_n <= q_n + 2'd1;
						if (q_n == 2'd3) begin q_rp <= q_rp + 4'd1; q_st <= Q_IDLE; end
					end
			endcase
			case (st)
				C_INIT:
				begin
					walk <= walk + 7'd1;
					if (walk == 7'h7f) st <= C_IDLE;
				end
				C_IDLE:
					if (fl_w)
					begin
						// (a flush waits for the write-back and for the lines still coming)
						if (!b_busy && iq_cnt == 2'd0 && p_v == 2'b00) begin flush_p <= 1'b0; walk <= 7'd0; walking <= 1'b1; st <= C_FWALK; end
					end
					else if (w_start)
					begin
						fill <= 1'b0; x_i <= w_a[11:5];
						b_i <= w_a[11:5]; b_t <= t2_q[15:0]; b_mask <= t2_q[50:19]; b_inv <= 1'b0; b_n <= 2'd0;
						b_st <= B_RD;
						st <= C_EVW;
					end
					else if (r_start)             // (not with a write this clock: it isn't in the bytes the tag has yet)
					begin
						l_a <= r_a[27:5]; fill <= 1'b1; x_i <= r_a[11:5];
						if (r_dirty)
						begin
							b_i <= r_a[11:5]; b_t <= t1_q[15:0]; b_mask <= t1_q[50:19]; b_inv <= 1'b0; b_n <= 2'd0;
							b_st <= B_RD;
							st <= C_EVW;
						end
						else st <= C_FILL;
					end
					else if (s_go)
					begin
						l_a <= sw_h; fill <= 1'b1; x_i <= s_i;
						if (s_dirty)
						begin
							b_i <= s_i; b_t <= t4_q[15:0]; b_mask <= t4_q[50:19]; b_inv <= 1'b0; b_n <= 2'd0;
							b_st <= B_RD;
							st <= C_EVW;
						end
						else st <= C_FILL;
					end
				C_EVW:
					if (!b_busy)
					begin
						if (walking)
						begin
							walk <= walk + 7'd1;
							st <= walk == 7'h7f ? C_FEND : C_FWALK;
						end
						else st <= fill ? C_FILL : C_REARM;
					end
				C_FILL:
					if (f_rd && !m_busy) st <= C_IDLE;      // (the read's gone: its words are taken as they come, while the next line's got ready)
				C_REARM: st <= C_IDLE;          // (after a line's gone out for a write: a clock for the RAMs, on the waiting ports' addresses)
				C_FWALK: st <= C_FLOOK;
				C_FLOOK:
					if (t1_q[18] && t1_q[16])
					begin
						b_i <= walk; b_t <= t1_q[15:0]; b_mask <= t1_q[50:19]; b_inv <= 1'b1; b_n <= 2'd0;
						b_st <= B_RD;
						st <= C_EVW;
					end
					else
					begin
						walk <= walk + 7'd1;
						st <= walk == 7'h7f ? C_FEND : C_FWALK;
					end
				C_FEND:
					if (q_e) begin flushed <= 1'b1; walking <= 1'b0; st <= C_IDLE; end
				default: st <= C_IDLE;
			endcase
		end
	end
endmodule

// the Z buffer's cache, for a Z buffer in the SDRAM (Z_SDRAM): 128 lines of 32 bytes (16 pixels), direct mapped, written back. A pixel's Z is
// read and written in a clock each when its line's here. The line after the one being read, the way the walker goes, is fetched while the
// pixels go on, so a span seldom waits; the line it replaces goes to the SDRAM's write queue (m2_zmem). A line in a byte's order in memory: the
// byte at line offset j in bits 8j+7:8j.
module te_zc #(
	parameter int IB = 7                // 2^IB lines
) (
	input  logic         clk,
	input  logic         rst,

	input  logic         r_n,
	input  logic [24:1]  r_na,
	input  logic         r_adv,
	output logic [15:0]  q,
	output logic         r_stall,

	input  logic         w_n,
	input  logic [24:1]  w_na,
	input  logic         w_adv,
	input  logic [15:0]  wd,             // in the clock after the address
	output logic         w_stall,

	input  logic         fwd,            // the walker's going left to right
	input  logic         more,           // with r_na: the span goes on into the next line
	input  logic         more2,          // and the one after
	input  logic         nr_v,           // the next span starts in this line
	input  logic [24:5]  nr_ln,
	input  logic         flush,          // (a clock long) every line to the queue, then none here
	output logic         flushed,
	input  logic         nrd,            // the pixels coming in don't need the value their Z read gives (their Z test's answer can't depend on it)

	output logic         l_rd,           // a line read: one at a time, taken when l_rbusy is low; l_ready with its data
	output logic [24:5]  l_ra,
	input  logic         l_rbusy,
	input  logic         l_ready,
	input  logic [255:0] l_rdata,
	output logic         l_we,           // a line written, taken unless the queue's full
	output logic [24:5]  l_wa,
	output logic [255:0] l_wdata,
	output logic [31:0]  l_wbe,          // its bytes to be written: those that hold a value (the others stay as the SDRAM has them)
	input  logic         l_wfull,

	output logic [24:5]  k_ln,           // the line to be fetched: is it the fast clear's value (k_hit, a clock later)?
	input  logic         k_hit,
	input  logic [15:0]  k_c
);
	localparam int N = 1 << IB, TW = 20 - IB;
	// the fetcher: one line at a time, what a pixel waits for first (a write before a read: the write's the older pixel, and one line may be
	// both's place), else the line ahead. The read's asked for first; the line it replaces goes to the queue while it comes.
	// A line is fetched without reading the SDRAM when nothing will look at what it holds before a pixel writes it: for a write that
	// misses (the cache allocates on a write), unless a read waiting on the same line wants its value; for a read, or a line ahead, while
	// the pixels don't need their Z read's value (nrd: Mercury's screen clears). Each of a line's 16 values has a valid bit beside it in
	// the data RAMs: such a line comes in with none valid, a pixel's write makes its value valid. A read that wants its value and finds it
	// not valid misses: the line is written out (F_EV2) and read back (F_RQ2: the SDRAM's controller takes a read after the writes of its
	// line queued before it), so it then holds the SDRAM's values merged with the pixels'. A line written out writes only its valid
	// values' bytes (l_wbe, the SDRAM's byte masks): the others are as the SDRAM had them, what a read would have brought
	typedef enum logic [3:0] { F_IDLE, F_EV0, F_EV1, F_EV2, F_REQ, F_WAIT, F_SET, F_WALK, F_WLOOK, F_END, F_RQ2 } fst_t;
	fst_t         f_st;
	logic         r_v, w_v, w_done, w_go;
	logic         r_nrd;                 // nrd with the read's pixel
	logic [24:1]  r_a, w_a;
	always_ff @(posedge clk)
		if (rst) begin r_v <= 1'b0; w_v <= 1'b0; w_done <= 1'b0; end
		else
		begin
			if (r_adv) begin r_v <= r_n; r_a <= r_na; r_nrd <= nrd; end
			else if (f_st == F_END) r_v <= 1'b0;    // (no pixel's left after a flush: nothing then to fetch)
			if (w_adv) begin w_v <= w_n; w_a <= w_na; w_done <= 1'b0; end
			else if (w_go) w_done <= 1'b1;
		end

	logic [IB-1:0] f_i;                   // the line's place
	logic [TW-1:0]  f_t;                   // its tag
	logic         f_walk;                // the flush's
	logic         f_init;                // (the walk after a reset: every line's valid bit cleared, none dirty; no flushed)
	logic         f_inv;                 // the line at f_i's being fetched: from the clock after F_REQ's first to F_SET's, as if not valid
	logic         f_pend;
	logic         v_d;
	logic [TW-1:0]  v_t;
	logic         f_got;                 // the read's come while the line it replaces went
	logic         f_kc;                  // the line's the fast clear's value, or comes without a read: no read
	logic         f_nr;                  // the fetch needs no read
	logic         f_nrv;                 // the line comes without a read: its values not valid
	logic         f_self;                // the line's here, with a value a read wants not valid: written out, then read back

	// the tags, a RAM for each look: the read's, the write's, the fetcher's, the fetcher's two lines ahead. A tag's stored with its line's
	// valid bit (block RAM, not a register per line: in Hell Night's 512 lines those and their five looks were most of this cache's logic).
	// A line's set valid with its tag; the line being fetched is hidden by f_inv meanwhile (the RAM has the line it replaces till then), and
	// a flush's walk (or the one after a reset) clears each line's bit as it passes, every look hidden till it's done
	logic         t_we, t_inv;
	logic [TW:0]  tr_q, tw_q, tp_q, t2_q;
	logic [IB-1:0] tp_ra;
	wire  [IB-1:0] r_ix = r_adv ? r_na[IB+4:5] : r_a[IB+4:5];
	wire  [IB-1:0] w_ix = w_adv ? w_na[IB+4:5] : w_a[IB+4:5];
	wire  [TW:0]  t_wd = {!t_inv, f_t};
	te_ram #(.W(TW + 1), .AW(IB)) tag_r (.clk, .we(t_we), .wa(f_i), .wd(t_wd), .re(1'b1), .ra(r_ix), .rd(tr_q));
	te_ram #(.W(TW + 1), .AW(IB)) tag_w (.clk, .we(t_we), .wa(f_i), .wd(t_wd), .re(1'b1), .ra(w_ix), .rd(tw_q));
	te_ram #(.W(TW + 1), .AW(IB)) tag_p (.clk, .we(t_we), .wa(f_i), .wd(t_wd), .re(1'b1), .ra(tp_ra), .rd(tp_q));
	function automatic logic t_has(input logic [TW:0] tq, input logic [24:5] ln);   // a look's line there, valid
		return tq == {1'b1, ln[24:IB+5]} && !f_walk && !(f_inv && ln[IB+4:5] == f_i);
	endfunction
	// (a read hits when its line's here and its value's valid, or its pixel doesn't need the value; a write when its line's here)
	logic [15:0]  dr_v, dv_v;
	wire          r_tag = t_has(tr_q, r_a[24:5]);
	wire          r_hit = r_tag && (r_nrd || dr_v[r_a[4:1]]);
	wire          w_hit = t_has(tw_q, w_a[24:5]);

	// the data, a copy for the pixels' reads and one for the lines put out. A pixel's write and a line's arrival share the write port, the line first
	wire          f_we = f_st == F_WAIT && (l_ready || f_got || f_kc);
	assign        w_go = w_v && !w_done && w_hit && !f_we;
	assign        w_stall = w_v && !w_done && !w_go;
	assign        r_stall = r_v && !r_hit;
	// each line's dirty bit, a RAM beside the data's (no register per line: at Z_CACHE_IB 11 those and their looks were 2,000+ ALMs),
	// written through the data's port: a pixel's write sets it, a line's arrival clears it. Read at f_i a clock later, as the data for
	// the queue is, and only with the line's valid bit (a walk leaves a line's bit as it was when it clears the line's valid one).
	// (The fast clear's line arrives clean too: the map still has it when it leaves unwritten. It used to arrive dirty, and was then
	// written to the SDRAM as the clear's value when it left: over what the color cache had put in that line meanwhile, when a list
	// tests Z and draws into the Z buffer's memory through the color path. IMSA's shadow volume does: 8 or 16 pixels of its marks lost)
	logic         dt_q, v_vld;
	te_ram #(.W(1), .AW(IB)) dirt (.clk, .we(f_we || w_go), .wa(f_we ? f_i : w_a[IB+4:5]), .wd(!f_we), .re(1'b1), .ra(f_i), .rd(dt_q));
	wire  [15:0]  d_le = f_we ? 16'hffff : w_go ? 16'(1) << w_a[4:1] : 16'h0000;
	wire  [255:0] d_wd = f_we ? (f_kc ? {16{k_c}} : l_rdata) : {16{wd[7:0], wd[15:8]}};
	wire  [IB-1:0] d_wa = f_we ? f_i : w_a[IB+4:5];
	wire          d_wv = !f_we || !f_nrv;  // (the values' valid bits: a pixel's value valid, a line's as it came)
	logic [255:0] dr_q, dv_q;
	te_lram #(.AW(IB)) d_r (.clk, .le(d_le), .wa(d_wa), .wd(d_wd), .wv(d_wv), .ra(r_ix), .rd(dr_q), .rv(dr_v));
	te_lram #(.AW(IB)) d_v (.clk, .le(d_le), .wa(d_wa), .wd(d_wd), .wv(d_wv), .ra(f_i), .rd(dv_q), .rv(dv_v));
	wire  [15:0]  q16 = dr_q[16 * r_a[4:1] +: 16];
	assign        q = {q16[7:0], q16[15:8]};
	always_comb for (int i = 0; i < 16; i++) l_wbe[2 * i +: 2] = {2{dv_v[i]}};

	// the lines ahead: the one after the line the reads will be on, then the one after that, looked for in the fetcher's tags a clock before
	wire  [24:5]  r_ln = r_adv ? r_na[24:5] : r_a[24:5];
	logic         r_more, r_more2;
	always_ff @(posedge clk) if (r_adv) begin r_more <= more; r_more2 <= more2; end
	wire  [24:5]  p_nx = fwd ? r_ln + 20'd1 : r_ln - 20'd1;
	wire  [24:5]  p_nx2 = fwd ? r_ln + 20'd2 : r_ln - 20'd2;
	te_ram #(.W(TW + 1), .AW(IB)) tag_2 (.clk, .we(t_we), .wa(f_i), .wd(t_wd), .re(1'b1), .ra(p_nx2[IB+4:5]), .rd(t2_q));
	logic [24:5]  p_ln, p_ln2;
	logic         p_look, p_look2;
	assign        tp_ra = f_st == F_IDLE ? p_nx[IB+4:5] : f_i;
	always_ff @(posedge clk)
	begin
		p_ln <= p_nx; p_ln2 <= p_nx2;
		p_look <= f_st == F_IDLE && (r_adv ? r_n && more : r_v && r_more);
		p_look2 <= f_st == F_IDLE && (r_adv ? r_n && more2 : r_v && r_more2);
	end
	wire          p_have = t_has(tp_q, p_ln);
	wire          p_want1 = p_look && !p_have && !(w_v && w_a[IB+4:5] == p_ln[IB+4:5]);
	wire          p_want2 = p_look2 && p_have && !t_has(t2_q, p_ln2) && !(w_v && w_a[IB+4:5] == p_ln2[IB+4:5]);
	// the line the next span starts in
	logic [TW:0]  tn_q;
	logic [24:5]  n_ln;
	logic         n_look;
	te_ram #(.W(TW + 1), .AW(IB)) tag_n (.clk, .we(t_we), .wa(f_i), .wd(t_wd), .re(1'b1), .ra(nr_ln[IB+4:5]), .rd(tn_q));
	always_ff @(posedge clk) begin n_ln <= nr_ln; n_look <= nr_v && f_st == F_IDLE; end
	wire          n_want = n_look && !t_has(tn_q, n_ln) && !(w_v && w_a[IB+4:5] == n_ln[IB+4:5])
		&& !(r_v && r_a[IB+4:5] == n_ln[IB+4:5]);
	wire          p_want = p_want1 || p_want2 || n_want;
	wire          r_miss = r_v && !r_hit;
	wire          w_miss = w_v && !w_done && !w_hit;

	assign l_rd = (f_st == F_REQ && !k_hit && !f_nr && !f_self) || f_st == F_RQ2;
	wire  [24:5]  f_nx = w_miss ? w_a[24:5] : r_miss ? r_a[24:5] : p_want1 ? p_ln : n_want ? n_ln : p_ln2;
	// (the fetch to come needs no read: a write's, unless the read waiting is on its line and wants its value; a read's when its pixel
	// doesn't want the value; a line ahead's when the pixels coming in don't)
	wire          f_nr_n = w_miss ? !(r_v && !r_nrd && r_a[24:5] == w_a[24:5]) : r_miss ? r_nrd : nrd;
	assign k_ln = f_st == F_IDLE ? f_nx : {f_t, f_i};
	assign l_ra = {f_t, f_i};
	// the line going out was dirty: its bit and its valid bit, both read at f_i (in F_EV2 the data's read of F_EV1's clock)
	assign v_d = dt_q && v_vld;
	assign l_we = f_st == F_EV2 && v_d;
	assign l_wa = {v_t, f_i};
	assign l_wdata = dv_q;
	// a walk: f_i's tag and dirty bit read in F_WALK, looked at in F_WLOOK (two clocks a line); its line not valid: a clean one in
	// F_WLOOK, a dirty one once its tag's been read for the queue (F_EV1). After a reset nothing's dirty (the RAM's as it powered up)
	wire          wk_dirty = dt_q && tp_q[TW] && !f_init;
	assign t_inv = f_walk && (f_st == F_WLOOK && !wk_dirty || f_st == F_EV1);
	assign t_we = f_we || t_inv;

	always_ff @(posedge clk)
	begin
		flushed <= 1'b0;
		if (rst)
		begin
			f_st <= F_WALK; f_walk <= 1'b1; f_init <= 1'b1; f_i <= '0; f_inv <= 1'b0;
			f_pend <= 1'b0; f_got <= 1'b0; f_kc <= 1'b0;
		end
		else
		begin
			if (flush) f_pend <= 1'b1;
			case (f_st)
				F_IDLE:
					if (f_pend || flush) begin f_pend <= 1'b0; f_walk <= 1'b1; f_i <= '0; f_st <= F_WALK; end
					else if (r_miss || w_miss || p_want)
					begin
						{f_t, f_i} <= f_nx;
						f_nr <= f_nr_n;
						f_self <= !w_miss && r_miss && r_tag;
						f_st <= F_REQ;
					end
				// (the line there goes: no pixel writes it from the next clock, and the one it may have this clock is in the RAM for the read
				// after; its tag's read meanwhile. A line read back after it's written out (f_self) is read in F_RQ2, not as the fast clear's)
				F_REQ:
				begin
					f_inv <= 1'b1;
					f_kc <= !f_self && (k_hit || f_nr);
					f_nrv <= !f_self && !k_hit && f_nr;
					if (f_self || k_hit || f_nr || !l_rbusy) f_st <= F_EV1;
				end
				F_RQ2: if (!l_rbusy) f_st <= F_WAIT;
				F_EV0: f_st <= F_EV1;
				F_EV1: begin v_vld <= tp_q[TW]; v_t <= tp_q[TW-1:0]; f_st <= F_EV2; if (l_ready) f_got <= 1'b1; end
				F_EV2:
				begin
					if (l_ready) f_got <= 1'b1;
					if (!v_d || !l_wfull)
					begin
						if (f_walk) f_st <= f_i == IB'(N - 1) ? F_END : F_WALK;
						else f_st <= f_self ? F_RQ2 : F_WAIT;
						if (f_walk) f_i <= f_i + 1'b1;
					end
				end
				F_WAIT: if (l_ready || f_got || f_kc) f_st <= F_SET;
				F_SET: begin f_inv <= 1'b0; f_got <= 1'b0; f_kc <= 1'b0; f_st <= F_IDLE; end   // (a clock after the RAMs, so a read sees what they now hold)
				F_WALK: f_st <= F_WLOOK;
				F_WLOOK:
					if (wk_dirty) f_st <= F_EV1;
					else if (f_i == IB'(N - 1)) f_st <= F_END;
					else begin f_i <= f_i + 1'b1; f_st <= F_WALK; end
				F_END: begin f_walk <= 1'b0; f_init <= 1'b0; flushed <= !f_init; f_st <= F_IDLE; end
				default: f_st <= F_IDLE;
			endcase
		end
	end
endmodule

// 128 lines of 256 bits, written by 16-bit lanes, read a clock after the address: the Z cache's data. A line read in the clock some of
// its lanes are written gives the old ones ("OLD_DATA", as the bench's model and te_lram8: with "DONT_CARE" the M10K may return anything
// for the whole line, the lanes not written too; a pixel's Z read beside an earlier pixel's write in the same 16-pixel line does that).
// Each lane's valid bit (te_zc) is written with it (wv) and read with it (rv): on the FPGA in each byte's spare bits, 10-bit bytes (the
// M10K's 40-bit words, four bytes of 10: as many blocks as 256 bits in 32-bit words)
module te_lram #(
	parameter int AW = 7
) (
	input  logic         clk,
	input  logic [15:0]  le,
	input  logic [AW-1:0] wa,
	input  logic [255:0] wd,
	input  logic         wv,
	input  logic [AW-1:0] ra,
	output logic [255:0] rd,
	output logic [15:0]  rv
);
`ifdef VERILATOR
	logic [255:0] mem [0:(1 << AW) - 1];
	logic [15:0]  vm [0:(1 << AW) - 1];
	always_ff @(posedge clk)
	begin
		for (int i = 0; i < 16; i++) if (le[i]) begin mem[wa][16 * i +: 16] <= wd[16 * i +: 16]; vm[wa][i] <= wv; end
		rd <= mem[ra];
		rv <= vm[ra];
	end
`else
	wire  [31:0] be;
	wire  [319:0] w10, r10;
	genvar i;
	generate for (i = 0; i < 16; i++)
	begin : g_be
		assign be[2 * i +: 2] = {2{le[i]}};
		assign w10[20 * i +: 20] = {1'b0, wv, wd[16 * i + 8 +: 8], 1'b0, wv, wd[16 * i +: 8]};
		assign rd[16 * i +: 16] = {r10[20 * i + 10 +: 8], r10[20 * i +: 8]};
		assign rv[i] = r10[20 * i + 8];
	end
	endgenerate
	altsyncram #(
		.operation_mode("DUAL_PORT"), .width_a(320), .widthad_a(AW), .numwords_a(1 << AW), .width_b(320), .widthad_b(AW), .numwords_b(1 << AW),
		.width_byteena_a(32), .byte_size(10), .address_reg_b("CLOCK0"), .outdata_reg_b("UNREGISTERED"), .ram_block_type("M10K"),
		.read_during_write_mode_mixed_ports("OLD_DATA"), .power_up_uninitialized("FALSE")
	) ram (.clock0(clk), .wren_a(|le), .byteena_a(be), .address_a(wa), .data_a(w10), .address_b(ra), .q_b(r10));
`endif
endmodule

// 128 lines of 256 bits, written by bytes, read a clock after the address: the colour cache's data. A line read in the clock some of its
// bytes are written gives the old ones ("OLD_DATA": the bytes that aren't written must be right, and with "DONT_CARE" nothing says so)
module te_lram8 #(
	parameter int AW = 7
) (
	input  logic         clk,
	input  logic [31:0]  be,
	input  logic [AW-1:0] wa,
	input  logic [255:0] wd,
	input  logic [AW-1:0] ra,
	output logic [255:0] rd
);
`ifdef VERILATOR
	logic [255:0] mem [0:(1 << AW) - 1];
	always_ff @(posedge clk)
	begin
		for (int i = 0; i < 32; i++) if (be[i]) mem[wa][8 * i +: 8] <= wd[8 * i +: 8];
		rd <= mem[ra];
	end
`else
	altsyncram #(
		.operation_mode("DUAL_PORT"), .width_a(256), .widthad_a(AW), .numwords_a(1 << AW), .width_b(256), .widthad_b(AW), .numwords_b(1 << AW),
		.width_byteena_a(32), .byte_size(8), .address_reg_b("CLOCK0"), .outdata_reg_b("UNREGISTERED"), .ram_block_type("M10K"),
		.read_during_write_mode_mixed_ports("OLD_DATA"), .power_up_uninitialized("FALSE")
	) ram (.clock0(clk), .wren_a(|be), .byteena_a(be), .address_a(wa), .data_a(wd), .address_b(ra), .q_b(rd));
`endif
endmodule

// the Z buffer: 8 KB blocks from the one it starts in, Z_BLOCKS of them, read and written a pixel a clock. (64 bits wide for what a clearing list sends, a word of four pixels a clock)
module te_z (
	input  logic        clk,
	input  logic        rst,
	input  logic [27:13] z_base,
	input  logic        x_v,
	input  logic [27:3] x_a,
	input  logic [63:0] x_wd,
	input  logic [7:0]  x_be,
	input  logic [27:1] r_na,
	input  logic        r_adv,
	output logic [15:0] q,
	input  logic        w_n,
	input  logic [27:1] w_na,
	input  logic        w_adv,
	input  logic [15:0] wd,             // in the clock after the address
	output logic        w_stall
);
	function automatic logic [5:0] blk(input logic [27:13] a);
		return a[18:13] - z_base[18:13];
	endfunction
	logic        w_v, w_done, w_win;
	logic [27:1] w_a;
	logic [2:1]  r_a;
	wire         w_go = w_v && !w_done && !x_v;
	assign w_stall = w_v && !w_done && x_v;
	always_ff @(posedge clk)
		if (rst) begin w_v <= 1'b0; w_done <= 1'b0; end
		else
		begin
			if (r_adv) r_a <= r_na[2:1];
			if (w_adv)
			begin
				w_v <= w_n; w_a <= w_na; w_done <= 1'b0;
				w_win <= 15'(w_na[27:13] - z_base) < 15'(`Z_BLOCKS);
			end
			else if (w_go) w_done <= 1'b1;
		end
	logic [15:0] ra_r;
	wire  [15:0] ra = r_adv ? {blk(r_na[27:13]), r_na[12:3]} : ra_r;
	always_ff @(posedge clk) ra_r <= ra;
	wire  [7:0]  wbe = {w_a[2] && w_a[1], w_a[2] && w_a[1], w_a[2] && !w_a[1], w_a[2] && !w_a[1], !w_a[2] && w_a[1], !w_a[2] && w_a[1], !w_a[2] && !w_a[1], !w_a[2] && !w_a[1]};
	wire  [15:0] wa = x_v ? {blk(x_a[27:13]), x_a[12:3]} : {blk(w_a[27:13]), w_a[12:3]};
	wire  [63:0] d = x_v ? x_wd : {4{wd[7:0], wd[15:8]}};
	wire  [7:0]  be = x_v ? x_be : (w_go && w_win) ? wbe : 8'h00;
	logic [63:0] m;
	genvar i;
	generate
	for (i = 0; i < 8; i++)
	begin : g_b
		te_sh s (.clk, .we(be[i]), .wa, .wd(d[8 * i +: 8]), .ra, .rd(m[8 * i +: 8]));
	end
	endgenerate
	wire  [31:0] m32 = r_a[2] ? m[63:32] : m[31:0];
	assign q = r_a[1] ? {m32[23:16], m32[31:24]} : {m32[7:0], m32[15:8]};
endmodule

// a lane of the Z buffer: the blocks it spans, not a power of two
module te_sh (
	input  logic        clk,
	input  logic        we,
	input  logic [15:0] wa,
	input  logic [7:0]  wd,
	input  logic [15:0] ra,
	output logic [7:0]  rd
);
`ifdef VERILATOR
	logic [7:0] mem [0:`Z_BLOCKS * 1024 - 1];
	always_ff @(posedge clk)
	begin
		if (we) mem[wa] <= wd;
		rd <= mem[ra];
	end
`else
	// (instantiated: Quartus turns what it infers past about 510 blocks into registers, and a big Z takes it there)
	localparam int AW = $clog2(`Z_BLOCKS * 1024);
	altsyncram #(
		.operation_mode("DUAL_PORT"), .width_a(8), .widthad_a(AW), .numwords_a(`Z_BLOCKS * 1024), .width_b(8), .widthad_b(AW), .numwords_b(`Z_BLOCKS * 1024),
		.address_reg_b("CLOCK0"), .outdata_reg_b("UNREGISTERED"), .ram_block_type("M10K"),
		.read_during_write_mode_mixed_ports("DONT_CARE"), .power_up_uninitialized("TRUE")
	) ram (.clock0(clk), .wren_a(we), .address_a(wa[AW-1:0]), .data_a(wd), .address_b(ra[AW-1:0]), .q_b(rd));
`endif
endmodule

// a texel from its U, the row's offset given (T+3): its own memories, so a pixel's four take two clocks
module te_fetch (
	input  logic        clk,
	input  logic        pe,
	input  logic        ld_tram,
	input  logic        ld_two,         // ld_d at ld_ta, even, and ld_d2 after it
	input  logic [11:0] ld_ta,
	input  logic        ld_pip,
	input  logic [7:0]  ld_pa,
	input  logic [31:0] ld_d,
	input  logic [31:0] ld_d2,
	input  logic        r_pip,
	input  logic [7:0]  r_a,
	input  logic [31:0] r_d,
	input  logic [9:0]  u,              // masked
	input  logic [9:0]  umax,
	input  logic [20:0] vo,
	input  logic [23:0] lod0,
	input  logic [31:0] exp,
	input  logic [31:0] pip_c,
	input  logic [31:0] c0,
	input  logic [31:0] c1,
	output logic [32:0] o,              // s a r g b
	// (the held words, rule R' / UP-U5 WINP: w_q the word this clock's texel is in, as read; with h_sel the texel comes out of
	// the lane's window instead, h_w and h_w2 (or h_w twice when h_p2), the address's word first: a pixel without a lookup)
	output logic [31:0] w_q,
	// (rule UP-U5, WINP: the next word, and whether the depth is a power of two: one word; h_a0 the window's first word's address,
	// its low bit)
	output logic [31:0] w_q2,
	output logic        w_p2,
	input  logic        h_sel,
	input  logic [31:0] h_w,
	input  logic [31:0] h_w2,
	input  logic        h_p2,
	input  logic        h_a0,
	// (rule UP-U5: lt_ld a textured span's left texel, latched, lt_o that texel + 2: the address generator's, one for both ports;
	// lt_use a lookup-off pixel reads lt_i, the port 0 unit's lt_o (both a clock before a4_off); lt_32 one word further (U5b, a
	// clock before t_ra); w_ad the word address of w_q)
	input  logic        lt_ld,
	output logic [20:0] lt_o,
	input  logic        lt_use,
	input  logic [20:0] lt_i,
	input  logic        lt_32,
	// (rule CPU-TRAM: the CPU's read of TRAM word {c_ra, c_odd} while c_on (the TE stopped, its pipeline empty); the
	// word comes out on w_q the clock after)
	input  logic        c_on,
	input  logic [10:0] c_ra,
	input  logic        c_odd,
	output logic [11:0] w_ad
);
	wire  [3:0]  texp_c = exp[3:0];
	wire  [3:0]  texp_a = exp[7:4];
	wire         texp_ssb = exp[9], texp_col = exp[10], texp_alp = exp[11], texp_lit = exp[12];
	// (a literal texel's colour is three components)
	// (the depth as its fields' places: the colour's bits, then the alpha's, then the SSB's; the unpacker cuts each field at its place)
	wire  [5:0]  tcolb = texp_col ? (texp_lit ? 6'(texp_c) * 6'd3 : 6'(texp_c)) : 6'd0;
	wire  [5:0]  talpb = tcolb + (texp_alp ? {2'b00, texp_a} : 6'd0);
	wire  [5:0]  tdepth = talpb + (texp_ssb ? 6'd1 : 6'd0);
	logic [11:0] t_ra;
	logic [10:0] t_ra0;                 // (the even half's word: t_ra's, or after an odd t_ra the next)
	logic [31:0] t_qa, t_qb;            // the texel's word and the next (a texel can run on into it: 6 bits, 24, ...)
	logic [7:0]  p_ra;
	logic [31:0] p_q;
	// (in halves, the even words and the odd, for ld_two; and so a word and the next are read together)
	logic [31:0] t_q0, t_q1;
	logic        t_sel;
	te_ram #(.W(32), .AW(11)) tram0 (.clk, .we(ld_tram && (ld_two || !ld_ta[0])), .wa(ld_ta[11:1]), .wd(ld_d), .re(pe || c_on), .ra(c_on ? c_ra : t_ra0), .rd(t_q0));
	te_ram #(.W(32), .AW(11)) tram1 (.clk, .we(ld_tram && (ld_two || ld_ta[0])), .wa(ld_ta[11:1]), .wd(ld_two ? ld_d2 : ld_d), .re(pe || c_on), .ra(c_on ? c_ra : t_ra[11:1]), .rd(t_q1));
	always_ff @(posedge clk) if (c_on) t_sel <= c_odd; else if (pe) t_sel <= t_ra[0];
	assign t_qa = t_sel ? t_q1 : t_q0;
	assign t_qb = t_sel ? t_q0 : t_q1;
	assign w_q = t_qa;
	wire         tpow2 = tdepth == 6'd1 || tdepth == 6'd2 || tdepth == 6'd4 || tdepth == 6'd8 || tdepth == 6'd16 || tdepth == 6'd32;
	assign w_q2 = t_qb;
	assign w_p2 = tpow2;
	te_ram #(.W(32), .AW(8)) pip (.clk, .we(r_pip || ld_pip), .wa(r_pip ? r_a : ld_pa), .wd(r_pip ? r_d : ld_d), .re(pe), .ra(p_ra), .rd(p_q));

	logic [9:0]  a2_u, a3_u;
	logic [20:0] a4_off;
	logic [4:0]  a5_bit, d1_bit;
	logic [7:0]  d2_r, d2_g, d2_b, d3_r, d3_g, d3_b;
	logic [7:0]  d2_at, d3_at;
	logic        d2_st, d3_st;
	wire  [20:0] a3_sum = 21'(vo) + 21'(a3_u);
	// (the texel address steps by the depth only for a legal total depth, 1 2 3 4 6 8 12 16 24 32; any other steps 1 bit a texel,
	// the field still tdepth wide: FZ-35S, fmtc, fmtc2, holes3, holes19 s3: rule UP-U1)
	wire         tlegal = tdepth == 6'd1 || tdepth == 6'd2 || tdepth == 6'd3 || tdepth == 6'd4 || tdepth == 6'd6 || tdepth == 6'd8
		|| tdepth == 6'd12 || tdepth == 6'd16 || tdepth == 6'd24 || tdepth == 6'd32;
	wire  [5:0]  tstep = tlegal ? tdepth : 6'd1;
	wire  [26:0] a4_ad = 27'({lod0, 3'b000}) + 27'(a4_off) * 27'(tstep);
	wire  [11:0] a4_x = a4_ad[16:5] + 12'(lt_32);
	logic [20:0] lt_off;
	assign lt_o = lt_off + 21'd2;
	logic [11:0] t_rq;
	assign w_ad = t_rq;
	// (a pixel without a lookup: its address's word in the lane's window, the other after it, round the 64 bits)
	wire         h_hi = t_rq[0] ^ h_a0;
	wire  [31:0] sh_a = h_sel ? ((h_hi && !h_p2) ? h_w2 : h_w) : t_qa, sh_b = h_sel ? ((h_hi || h_p2) ? h_w : h_w2) : t_qb;
	// The unpacker's output (the texel right-justified) from the window of the texel's word and the next; its fields are cut from
	// it by shift and mask. A format in the spec's table (Bulldog ASIC Specification (1995) 6.8.1.1, Table 6.8.1, the legal combinations) reads only
	// its own d bits. The FZ-35S's behavior for formats outside the table (rules UP-U2, U3a-c, U4, U4r, U6: taps, the lanes'
	// output registers, the bit-10 wrap) gets no logic (what the documents call illegal gets no core logic)
	wire  [31:0] u_sh = 32'({sh_a[7:0], sh_a[15:8], sh_a[23:16], sh_a[31:24], sh_b[7:0], sh_b[15:8], sh_b[23:16], sh_b[31:24]} >> (7'd64 - 7'(d1_bit) - 7'(tdepth)));

	logic [31:0] d1_sh;
	logic [7:0]  d1_rt, d1_gt, d1_bt;
	logic [7:0]  d1_idx;
	logic [7:0]  d1_at;
	logic        d1_st;
	// (each field one shift of d1_sh by its place, (x >> a) >> b = x >> (a + b): blue or the index at 0, green at c, red at 2c, the
	// alpha at the colour's bits (tcolb), the SSB at the colour's and the alpha's (talpb); a place past bit 31 reads 0 as before)
	always_comb
	begin
		logic [7:0] mk;
		mk = 8'((9'd1 << texp_c) - 9'd1);
		d1_rt = 8'h0; d1_gt = 8'h0; d1_bt = 8'h0;
		if (texp_lit && texp_col)
		begin
			d1_bt = 8'(d1_sh) & mk;
			d1_gt = 8'(d1_sh >> texp_c) & mk;
			d1_rt = 8'(d1_sh >> {texp_c, 1'b0}) & mk;
			// a 5,5,5 literal colour is expanded to 8,8,8: up three places, its top three bits below (BDA specification, Triangle
			// Engine, "16-Bit Expansion": Rexp = (Rtxt << 3) | (Rtxt >> 2)). Without it a 16-bit literal texture came out at an eighth
			// of its brightness: IMSA's screensaver, which loads pieces of a picture buffer as textures, was black
			if (texp_c == 4'd5)
			begin
				d1_bt = {d1_bt[4:0], d1_bt[4:2]};
				d1_gt = {d1_gt[4:0], d1_gt[4:2]};
				d1_rt = {d1_rt[4:0], d1_rt[4:2]};
			end
		end
		d1_idx = 8'h0;
		// (an index only in an indexed texel: the bit is "colour present" for a literal one, whose alpha and SSB follow its colour
		// at once: BDA specification, Triangle Engine, TxtExpForm; before, an index was skipped after a literal colour too and a
		// literal texel's alpha and SSB came out 0)
		if (texp_col && !texp_lit)
		begin
			d1_idx = 8'(d1_sh) & mk;
			// (colour select texture: the index itself on the blue channel, the offset not added, red and green 0: BDA 6.8.4.3.1; FZ-35S,
			// fmtc ctexidx=blue, fmtc2 and fmtc3 18 cells each)
			d1_bt = d1_idx;
		end
		d1_at = 8'h0;
		if (texp_alp)
		begin
			// (the field after the colour. Formats outside the spec's table (Bulldog ASIC Specification (1995) Table 6.8.1, the legal combinations; the
			// I5 / I6 alpha taps of rule UP-U2) get no logic of their own)
			d1_at = 8'(d1_sh >> tcolb) & 8'((9'd1 << texp_a) - 9'd1);
			if (texp_a == 4'd4) d1_at = {d1_at[4:0], 3'b000} | {1'b0, d1_at[7:1]};
		end
		// (the SSB: the field after the alpha, its own bit. The SSB taps by place of formats outside the spec's table, rules
		// UP-U3a, U3b, U3c, get no logic)
		d1_st = texp_ssb && !talpb[5] && d1_sh[talpb[4:0]];
		// (a literal texel through the PIP: its index is the blue component after the 5 -> 8 expansion, the low byte at 8,8,8; FZ-35S,
		// fmtc litpip=bexp, fmtc2 and fmtc3 6 cells each. It replaces dsbrules' {SSB, alpha7}, a choice that
		// fitted dsb cells 142, 143)
		if (texp_lit) d1_idx = d1_bt;
	end

	// a texel, the palette's entry to hand
	logic [7:0]  d3_or, d3_og, d3_ob, d3_oa;
	logic        d3_os;
	always_comb
	begin
		logic [31:0] c;
		logic [31:0] pv;
		logic [6:0] a7;
		logic cst;
		// (a texel with no index bits reads the PIP at IndexOffset: BDA 6.8.5.4; FZ-35S, fmtc noidx=pipoff,
		// fmtc2 and fmtc3 10 cells each)
		pv = p_q;
		// (colour select texture: an alpha or SSB select of the PIP gives the texel's own field, the PIP bypassed: fmtc pipbypass,
		// fmtc2 and fmtc3 10 cells each)
		cst = pip_c[10:8] == 3'd1;
		// (reserved selects 3-7 act as 0, the constant: FZ-35S settle2 PS, settle6a c 185 / 185, rule TM-P2)
		case (pip_c[16:14])
			3'd1: d3_os = d3_st;
			3'd2: d3_os = cst ? d3_st : pv[31];
			default: d3_os = d3_st ? c1[31] : c0[31];
		endcase
		c = d3_st ? c1 : c0;
		case (pip_c[10:8])
			3'd1: begin d3_or = d3_r; d3_og = d3_g; d3_ob = d3_b; end
			3'd2: begin d3_or = pv[23:16]; d3_og = pv[15:8]; d3_ob = pv[7:0]; end
			default: begin d3_or = c[23:16]; d3_og = c[15:8]; d3_ob = c[7:0]; end
		endcase
		case (pip_c[13:11])
			3'd1: a7 = d3_at[6:0];
			3'd2: a7 = cst ? d3_at[6:0] : pv[30:24];
			default: a7 = c[30:24];
		endcase
		d3_oa = {a7, a7[6]};
	end
	assign o = {d3_os, d3_oa, d3_or, d3_og, d3_ob};

	always_ff @(posedge clk)
		if (pe)
		begin
			a2_u <= u < umax ? u : umax;
			a3_u <= a2_u;
			if (lt_ld) lt_off <= a3_sum;
			a4_off <= lt_use ? lt_i : a3_sum;
			t_ra <= a4_x;
			t_ra0 <= 11'(a4_x[11:1]) + 11'(a4_x[0]);
			t_rq <= t_ra;
			a5_bit <= a4_ad[4:0];
			d1_bit <= a5_bit;
			// (the word's big-endian: a texel's bits run from its first bit down, whatever its size, and it ends in bit 0)
			// (one shifter: its input the held word and 0s for a pixel without a lookup. Synthesis, in one build's fit: with fetch_b's held
			// path gone this is 54 ALUTs less than two shift expressions; with it, 72 more)
			d1_sh <= u_sh;
			d2_r <= d1_rt; d2_g <= d1_gt; d2_b <= d1_bt; d2_at <= d1_at; d2_st <= d1_st;
			p_ra <= pip_c[7:0] + d1_idx;
			d3_r <= d2_r; d3_g <= d2_g; d3_b <= d2_b; d3_at <= d2_at; d3_st <= d2_st;
		end
endmodule

// a small memory in the logic's own (MLAB), read in the clock of its address
module te_mlab #(
	parameter int W = 64,
	parameter int AW = 3
) (
	input  logic          clk,
	input  logic          we,
	input  logic [AW-1:0] wa,
	input  logic [W-1:0]  wd,
	input  logic [AW-1:0] ra,
	output logic [W-1:0]  rd
);
	(* ramstyle = "MLAB, no_rw_check" *) logic [W-1:0] mem [0:(1 << AW) - 1];
	always_ff @(posedge clk) if (we) mem[wa] <= wd;
	assign rd = mem[ra];
endmodule

// a memory with a read enable: a stalled stage keeps what it read
module te_ram #(
	parameter int W = 32,
	parameter int AW = 8
) (
	input  logic          clk,
	input  logic          we,
	input  logic [AW-1:0] wa,
	input  logic [W-1:0]  wd,
	input  logic          re,
	input  logic [AW-1:0] ra,
	output logic [W-1:0]  rd
);
	(* ramstyle = "M10K, no_rw_check" *) logic [W-1:0] mem [0:(1 << AW) - 1];
	always_ff @(posedge clk)
	begin
		if (we) mem[wa] <= wd;
		if (re) rd <= mem[ra];
	end
endmodule

// single precision add: to nearest, ties to even; denormals are 0. r is 4 clocks after a, b, sub
module te_fadd (
	input  logic        clk,
	input  logic [31:0] a,
	input  logic [31:0] b,
	input  logic        sub,
	output logic [31:0] r
);
	wire         bs = b[31] ^ sub;
	wire         swap = b[30:0] > a[30:0];
	wire  [7:0]  el = swap ? b[30:23] : a[30:23];
	wire  [22:0] fl = swap ? b[22:0] : a[22:0];
	wire         sl = swap ? bs : a[31];
	wire         ss = swap ? a[31] : bs;
	// the smaller one aligned, with a sticky bit: which is shifted and by how much from the exponents alone (swap only
	// chooses when they're the same, unshifted), the sticky bit from the bits a mask says are shifted out (from swap
	// through the exponents' difference and two shifts was a long path)
	wire  [7:0]  ea = a[30:23], eb = b[30:23];
	wire         e_b = eb > ea;
	wire  [7:0]  d = e_b ? eb - ea : ea - eb;
	wire  [26:0] ma = ea == 8'd0 ? 27'd0 : {1'b1, a[22:0], 3'b000};
	wire  [26:0] mb = eb == 8'd0 ? 27'd0 : {1'b1, b[22:0], 3'b000};
	wire  [26:0] ms = e_b ? ma : mb;
	wire  [26:0] mst = ms >> d[4:0];
	logic [26:0] msk, msd;
	always_comb
	begin
		for (int i = 0; i < 27; i++) msk[i] = 5'(i) < d[4:0];
		if (ea == eb) msd = swap ? ma : mb;
		else if (d >= 8'd27) msd = 27'(ms != 27'd0);
		else msd = {mst[26:1], mst[0] | ((ms & msk) != 27'd0)};
	end

	logic [26:0] p1_l, p1_s;
	logic [7:0]  p1_e;
	logic        p1_sg, p1_sub, p1_lz;
	always_ff @(posedge clk)
	begin
		p1_l <= {1'b1, fl, 3'b000};
		p1_s <= msd;
		p1_e <= el;
		p1_sg <= sl;
		p1_sub <= sl != ss;
		p1_lz <= el == 8'd0;
	end
	logic [27:0] p2_v;
	logic [7:0]  p2_e;
	logic        p2_sg;
	always_ff @(posedge clk)
	begin
		p2_v <= p1_lz ? 28'd0 : p1_sub ? 28'(p1_l) - 28'(p1_s) : 28'(p1_l) + 28'(p1_s);
		p2_e <= p1_e;
		p2_sg <= p1_sg;
	end
	// normalise: the top bit to 27
	logic [4:0]  lz;
	always_comb
	begin
		lz = 5'd0;
		for (int i = 0; i < 28; i++) if (p2_v[i]) lz = 5'(27 - i);
	end
	logic [27:0] p3_v;
	logic [8:0]  p3_e;
	logic        p3_sg, p3_z;
	always_ff @(posedge clk)
	begin
		p3_v <= p2_v << lz;
		p3_e <= 9'(p2_e) + 9'd1 - 9'(lz);
		p3_sg <= p2_sg;
		p3_z <= p2_v == 28'd0;
	end
	wire         rnd = p3_v[3] && (p3_v[4] || p3_v[2:0] != 3'd0);
	wire  [24:0] mr = {1'b0, p3_v[27:4]} + 25'(rnd);
	// verilator lint_off UNUSEDSIGNAL
	wire  [8:0]  er = mr[24] ? p3_e + 9'd1 : p3_e;
	// verilator lint_on UNUSEDSIGNAL
	always_ff @(posedge clk)
		if (p3_z || p3_e[8] || p3_e == 9'd0) r <= 32'h0;
		else r <= {p3_sg, er[7:0], mr[24] ? mr[23:1] : mr[22:0]};
endmodule

// single precision multiply: to nearest, ties to even; denormals are 0. r is 3 clocks after a, b
module te_fmul (
	input  logic        clk,
	input  logic [31:0] a,
	input  logic [31:0] b,
	output logic [31:0] r
);
	logic [47:0] p1_m;
	logic [9:0]  p1_e;
	logic        p1_s, p1_z;
	wire  [23:0] ma = {1'b1, a[22:0]}, mb = {1'b1, b[22:0]};
	always_ff @(posedge clk)
	begin
		p1_m <= 48'(ma) * 48'(mb);
		p1_e <= 10'(a[30:23]) + 10'(b[30:23]) - 10'd127;
		p1_s <= a[31] ^ b[31];
		p1_z <= a[30:23] == 8'd0 || b[30:23] == 8'd0;
	end
	logic [23:0] p2_m;
	logic        p2_g, p2_t, p2_s, p2_z;
	logic [9:0]  p2_e;
	always_ff @(posedge clk)
	begin
		if (p1_m[47]) begin p2_m <= p1_m[47:24]; p2_g <= p1_m[23]; p2_t <= p1_m[22:0] != 23'd0; p2_e <= p1_e + 10'd1; end
		else begin p2_m <= p1_m[46:23]; p2_g <= p1_m[22]; p2_t <= p1_m[21:0] != 22'd0; p2_e <= p1_e; end
		p2_s <= p1_s;
		p2_z <= p1_z;
	end
	wire  [24:0] mr = {1'b0, p2_m} + 25'(p2_g && (p2_m[0] || p2_t));
	wire  [9:0]  er = mr[24] ? p2_e + 10'd1 : p2_e;
	always_ff @(posedge clk)
		if (p2_z || er[9] || er == 10'd0) r <= 32'h0;
		// (past the largest float: infinity, which stays so when multiplied again: a colour slot of a long chain of vertices without
		// SHAD, x 255 each, gives a start of 0, FZ-35S holes10 chains of 18: rule SU-M255. Before, the exponent wrapped)
		else if (er[8]) r <= {p2_s, 8'hff, 23'h0};
		else r <= {p2_s, er[7:0], mr[24] ? mr[23:1] : mr[22:0]};
endmodule
