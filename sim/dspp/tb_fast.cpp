// tb_fast.cpp: the fast DSP core (m2_dspp_fast.sv) against MAME's logic. The model is tb_dspp.cpp's (struct M, taken from that file at
// build time by run_fast.sh, with a hook on its writes), so both benches share one model.
//
// The core runs instructions overlapped, so there is no clock at which "the last instruction is done": the comparison is by events.
//   - when the front end takes an instruction's first word (f_take): its PC, and the front end's own state (stack pointer, register bases,
//     write-back), against the model; then the model executes that instruction, and its writes and its result are queued;
//   - each write the core makes (p_w), in order, against the queue: address and value, the special places included;
//   - each arithmetic result (x_alu), in order: accumulator and flags;
//   - whenever an instruction starts with nothing left behind it (a branch, or after a frame's write): the whole state (FIFOs, oscillator,
//     output FIFO, interrupts, audio time), and there the DAC may take a pair;
//   - at a program's end: the data RAM through the host's port.
// Random programs as tb_dspp's, and every other one with its addresses in a small window, so that a read of a word just written, or
// about to be, is common; every fourth is well-formed code on 16 words with pointers in them (random words seldom make a pointer of a
// word the instruction before wrote). The host writes somewhere harmless meanwhile (the program's write waits a clock). Then tb_dspp's DMA and host
// cases, unchanged.
//
//   tb_fast [programs] [instructions each]        TR=program : print that program's events
#include "Vm2_dspp_fast.h"
#include "Vm2_dspp_fast___024root.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <cstring>
#include <deque>
#include <map>
#include <vector>
using std::vector;

static Vm2_dspp_fast *t;
static uint64_t clocks;
#ifndef TB_NCH
#define TB_NCH 32       // the DSP's channels: the chip's 32, as the core has them (-DTB_NCH=16: the old 16-channel model)
#endif
static uint32_t rnd = 12345;
static uint32_t rn() { rnd = rnd * 1103515245 + 12345; return rnd >> 8; }
// a channel for a generated push or oscillator write (16 channels: as before, 0-2; 32: some of 16 and up too)
static int rch() { if (TB_NCH == 32) { static const int cs[6] = {0, 1, 2, 16, 17, 30}; return cs[rn() % 6]; } return int(rn() % 3); }
#define R t->rootp
#define S(x) R->m2_dspp_fast__DOT__##x

// ---- memory for DMA (as tb_dspp)
static vector<uint8_t> ram;
static std::deque<std::pair<uint32_t, int>> mq;
static int lat_max = 1;
static void tick()
{
	t->m_busy = lat_max > 1 && rn() % 3 == 0;
	t->m_ready = 0;
	if (!mq.empty() && --mq.front().second <= 0)
	{
		uint32_t o = (mq.front().first << 3) & (uint32_t(ram.size()) - 1);
		uint64_t v = 0;
		for (int i = 0; i < 8; i++) v |= uint64_t(ram[o + i]) << (8 * i);
		t->m_dout = v; t->m_ready = 1;
		mq.pop_front();
	}
	t->eval();
	bool took = t->m_rd && !t->m_busy;
	uint32_t a = t->m_a;
	t->clk = 1; t->eval(); t->clk = 0; t->eval();
	if (took) mq.push_back({a, 1 + int(rn() % lat_max)});
	clocks++;
}
static void hw(uint32_t off, uint32_t v)
{
	t->pre_a = off >> 2; t->a = off >> 2; t->we = 1; t->wd = v; tick(); t->we = 0; tick();
}
static uint32_t hr(uint32_t off)
{
	t->pre_a = off >> 2; tick(); t->a = off >> 2; t->eval(); uint32_t v = t->rd; tick(); return v;
}
static void reset()
{
	t->rst = 1; for (int i = 0; i < 8; i++) tick(); t->rst = 0; tick();
}

// ---- MAME's: tb_dspp.cpp's struct M, with every write it makes queued
static int tr_a = -1, tr_p = -1; static bool tr_on;
struct Wr { uint32_t a; uint16_t q; long ins; uint16_t op; };
static std::deque<Wr> wq;
static long cur_ins;
static uint16_t cur_op;
#define WR_HOOK(a, q) wq.push_back({uint32_t(a) & 0x3ff, uint16_t(q), cur_ins, cur_op})
#include "tb_model.inc"
static M m;
struct Alu { uint32_t acc, fl; long ins; uint16_t op; };
static std::deque<Alu> aq;

static int errs;
static long c_ins, c_arith, c_mul, c_ctl, c_move, c_taken, c_frame, c_full, c_wr, c_dac, c_sleepstop, c_clocks, c_words;
static void fail(const char *w, uint32_t a, uint32_t b, int prog, long ins, uint16_t op)
{
	printf("FAIL %s: RTL %X MAME %X, program %d instruction %ld, op %04X (clock %llu)\n", w, a, b, prog, ins, op, (unsigned long long)clocks);
	if (++errs > 10) { printf("too many\n"); exit(1); }
}
static uint32_t rtl_flags() { return S(f_c) << 4 | S(f_z) << 3 | S(f_n) << 2 | S(f_v) << 1 | S(f_x); }
static uint32_t mame_flags() { return m.c << 4 | m.z << 3 | m.n << 2 | m.v << 1 | m.x; }

static void run_random(int prog, long n)
{
	const bool window = prog & 1;       // addresses in 0x010-0x01F: reads of words just written
	lat_max = 1;
	reset();
	memset(&m, 0, sizeof m);
	m.dev_reset();
	wq.clear(); aq.clear();
	for (int i = 0; i < 4; i++) m.stack[i] = S(stack)[i];           // (an RTS on nothing: a fatal error in MAME, its stack's top here)
	m.outs[0] = S(out0); m.outs[1] = S(out1);
	for (int i = 0; i < TB_NCH; i++)    // (a reset doesn't touch the FIFOs' words: nor MAME's)
	{
		for (int j = 0; j < 8; j++) m.ch[i].fifo[j] = S(fifo__DOT__mem)[i * 16 + j];
		m.ch[i].prev = S(fifo__DOT__mem)[i * 16 + 8];
	}
	if (prog % 4 == 3)
	{
		// well-formed code on 16 words (0x010-0x01F, the registers mapped there too): instruction after instruction reading and
		// writing the same few words, directly and through pointers kept in them
		vector<uint16_t> c;
		auto a16 = [] { return uint16_t(0x10 + rn() % 16); };
		auto opnd = [&]() -> uint16_t {
			switch (rn() % 6) {
				case 0: return 0xc000 | (rn() & 0x3fff);                                                    // a value
				case 1: return 0x8400 | a16() | (rn() % 8 == 0 ? 0x800 : 0);                                // indirect
				case 2: return 0xa000 | (rn() & 0x0f) | (rn() % 3 == 0 ? 0x10 : 0) | (rn() % 8 == 0 ? 0x800 : 0);   // a register, or through it
				default: return 0x8000 | a16() | (rn() % 6 == 0 ? 0x800 : 0);                               // an address
			}
		};
		c.push_back(0x9410);                                                                                // RBASE: R0 at 0x010
		while (c.size() < 1000)
		{
			const uint32_t k = rn() % 100;
			if (k < 60)
			{
				const uint32_t n = 1 + rn() % 3, bc = rn() % 16;
				c.push_back(uint16_t(n << 13 | (rn() & 1) << 12 | (rn() & 3) << 10 | (rn() & 3) << 8 | (rn() & 15) << 4 | bc));
				for (uint32_t i = 0; i < n + (bc == 8); i++) c.push_back(opnd());
			}
			else if (k < 80) { c.push_back(0x9800 | a16()); c.push_back(opnd()); }                         // MOVED
			else if (k < 88) { c.push_back(0x9c00 | a16()); c.push_back(opnd()); }                         // MOVEI
			else if (k < 95) { c.push_back(0x9000 | (rn() & 0x0f) | (rn() % 3 == 0 ? 0x10 : 0)); c.push_back(opnd()); }    // MOVEREG
			else c.push_back(uint16_t((rn() & 1 ? 0xa000 : 0xe000) | (rn() & 0x1c00) | (c.size() + 1)));     // a branch, to the next
		}
		while (c.size() < 1024) c.push_back(0x8400);                                                        // JUMP 0
		for (int i = 0; i < 1024; i++) { m.code[i] = c[i]; hw(i * 4, c[i]); }
	}
	else
	for (int i = 0; i < 1024; i++)
	{
		uint16_t w = rn();
		switch (rn() % 8) {
			case 0: w = 0x8000 | (window ? (rn() & 0x0c00) | (0x10 + rn() % 16) : (rn() & 0x3ff)); break;      // an address operand
			case 1: w = 0xc000 | (rn() & 0x3fff); break;                // a value
			case 2: w = rn() & 0x7fff; break;                           // arithmetic, or three registers
			case 3: w = 0xa000 | (rn() & 0x1fff); break;                // one or two registers
			case 4:
			{
				static const uint16_t a[] = {0x300, 0x301, 0x302, 0x303, 0x304, 0x305, 0x31a, 0x31c, 0x3df, 0x3de, 0x2e0, 0x2e1, 0x3d7, 0x3f6, 0x3e6, 0x3ee};
				static const uint16_t a32[] = {0x380, 0x381, 0x384, 0x385, 0x38a, 0x3a4, 0x3cd, 0x3f4, 0x3f5, 0x3ee, 0x3f7};
				w = 0x8000 | (TB_NCH == 32 && rn() % 2 ? a32[rn() % 11] : a[rn() % 16]);
				break;
			}
			case 5: w = 0x9800 | (window ? 0x10 + rn() % 16 : rn() & 0x3ff); break;         // MOVED
			default: break;
		}
		if ((w & 0xfc00) == 0x8000 && ((w >> 7) & 7) == 7) w ^= 0x80;   // no SLEEP: it would end the test
		if (i > 0 && rn() % 16 == 0) { m.code[i - 1] = 0x9bd7; hw((i - 1) * 4, 0x9bd7); w = 0xc001; }       // a frame
		if (i > 0 && rn() % 16 == 0) { uint16_t q = 0x9800 | (0x300 + rch() * 8 + 4); m.code[i - 1] = q; hw((i - 1) * 4, q); w = 0xc000 | (rn() & 0x3fff); }   // a push
		if (i > 0 && rn() % 32 == 0) { uint16_t q = 0x9800 | (0x300 + rch() * 8 + 2); m.code[i - 1] = q; hw((i - 1) * 4, q); w = 0xc000 | (rn() & 0x3fff); }   // the oscillator
		m.code[i] = w;
		hw(i * 4, w);
	}
	for (int i = 0; i < 0x2e0; i++)
	{
		uint16_t w = (rn() & 1) ? (rn() & 0xffff) : window ? 0x10 + rn() % 16 : (rn() & 0x3ff);
		m.data[i] = w;
		hw(0x1000 + i * 4, w);
	}
	hw(0x6040, 3); m.dur = 3;
	t->pre_a = t->a = 0x6070 >> 2; t->we = 1; t->wd = 1; tick(); t->we = 0;     // (it starts the clock after)
	tr_on = prog == tr_p;
	long ins = 0;
	int stop = 0;               // 1: stop it this clock; 2 and up: stopped, running out
	const uint64_t c0 = clocks;
	while (stop < 400)
	{
		bool poke = stop != 1 && rn() % 7 == 0;
		t->a = 0x400 + 0x3ef; t->pre_a = 0x400 + 0x3ef; t->wd = 0; t->we = poke;
		if (stop == 1) { t->pre_a = t->a = 0x6070 >> 2; t->we = 1; t->wd = 0; }
		if (stop) stop++;
		t->dac_tick = 0;
		t->eval();
		// a write
		if (S(p_w))
		{
			uint32_t a = S(wa), q = S(wv);
			if (tr_on) printf("  clock %llu: write %03X = %04X\n", (unsigned long long)clocks, a, q);
			if (wq.empty()) fail("a write MAME doesn't make, to", a, 0, prog, ins, 0);
			else
			{
				if (a != wq.front().a) fail("write's address", a, wq.front().a, prog, wq.front().ins, wq.front().op);
				else if (q != wq.front().q) fail("write's value", q, wq.front().q, prog, wq.front().ins, wq.front().op);
				wq.pop_front();
				c_wr++;
			}
		}
		const bool alu = S(x_alu);
		if (!stop) c_words += S(f_take) + (S(fs) == 1);     // a first word, an operand word
		bool want_dac = false; uint16_t dl = 0, dr = 0;
		if (S(f_take))
		{
			const uint32_t pc = S(pc);
			if (pc != m.pc) fail("pc", pc, m.pc, prog, ins, m.code[m.pc]);
			if (S(sp) != m.sp) fail("sp", S(sp), m.sp, prog, ins, m.code[m.pc]);
			for (int i = 0; i < 4; i++) if (S(rbase)[i] != m.rbase[i]) fail("rbase", S(rbase)[i], m.rbase[i], prog, ins, m.code[m.pc]);
			if (bool(S(wb_v)) != (m.wb >= 0)) fail("wb", S(wb_v), m.wb, prog, ins, m.code[m.pc]);
			if (m.wb >= 0 && S(wb_a) != uint32_t(m.wb)) fail("wb a", S(wb_a), m.wb, prog, ins, m.code[m.pc]);
			if (S(nset) == 0 && !S(e_v) && S(wst) == 0 && !S(rq_v) && !S(rf_v) && !alu)
			{
				// nothing behind it: everything
				c_full++;
				if (!wq.empty()) fail("writes not made", wq.size(), 0, prog, wq.front().ins, wq.front().op);
				if (!aq.empty()) fail("results not made", aq.size(), 0, prog, aq.front().ins, aq.front().op);
				if ((S(acc) & 0xfffff) != (uint32_t(m.acc) & 0xfffff)) fail("acc", S(acc) & 0xfffff, uint32_t(m.acc) & 0xfffff, prog, ins, m.code[m.pc]);
				if (rtl_flags() != mame_flags()) fail("flags", rtl_flags(), mame_flags(), prog, ins, m.code[m.pc]);
				if (uint32_t(S(o_count)) * 2 != m.ocount) fail("out count", S(o_count) * 2, m.ocount, prog, ins, m.code[m.pc]);
				if (S(partial_int) != m.partial) fail("int", S(partial_int), m.partial, prog, ins, m.code[m.pc]);
				if (S(up_time) != m.time) fail("time", S(up_time), m.time, prog, ins, m.code[m.pc]);
				if (S(osc_phase) != (m.phase & 0xffff)) fail("phase", S(osc_phase), m.phase, prog, ins, m.code[m.pc]);
				if (S(audlock) != m.audlock) fail("audlock", S(audlock), m.audlock, prog, ins, m.code[m.pc]);
				for (int i = 0; i < TB_NCH; i++)
				{
					if (S(depth)[i] != m.ch[i].depth) fail("depth", S(depth)[i], m.ch[i].depth, prog, ins, m.code[m.pc]);
					if (S(dspi)[i] != m.ch[i].dspi) fail("dspi", S(dspi)[i], m.ch[i].dspi, prog, ins, m.code[m.pc]);
				}
				// the DACs take a pair, here where the model and the core agree on what's in the output FIFO
				if (m.ocount && rn() % 3 == 0)
				{
					t->dac_tick = 1; want_dac = true;
					dl = m.ofifo[m.ostart]; dr = m.ofifo[(m.ostart + 1) & 7];
					m.ostart = (m.ostart + 2) & 7; m.ocount -= 2;
					m.dac();
					c_dac++;
				}
			}
			const uint32_t pc0 = m.pc, t0 = m.frames;
			const uint16_t w0 = m.code[m.pc];
			cur_ins = ins; cur_op = w0;
			const bool sleep = (w0 & 0xfc00) == 0x8000 && ((w0 >> 7) & 7) == 7;
			if (tr_on) printf("clock %llu: instruction %ld at %03X: %04X\n", (unsigned long long)clocks, ins, pc0, w0);
			m.step();
			if (!(w0 & 0x8000))
			{
				aq.push_back({uint32_t(m.acc) & 0xfffff, mame_flags(), ins, w0});
				c_arith++;
				if (((w0 >> 10) & 3) == 3 || ((w0 >> 8) & 3) == 3) c_mul++;
			}
			else if (((w0 >> 13) & 3) == 0 && ((w0 >> 10) & 7) >= 4 && ((w0 >> 10) & 7) != 5) c_move++;
			else { c_ctl++; if (m.pc != ((pc0 + 1) & 0x3ff)) c_taken++; }
			if (m.frames != t0) c_frame++;
			if (!sleep && !stop) { ins++; c_ins++; }
			if (sleep && !stop) { c_sleepstop++; stop = 1; }
			if (ins >= n && !stop) stop = 1;
		}
		tick();
		if (alu)
		{
			if (aq.empty()) fail("a result MAME doesn't make", S(acc), 0, prog, ins, 0);
			else
			{
				if ((S(acc) & 0xfffff) != aq.front().acc) fail("result", S(acc) & 0xfffff, aq.front().acc, prog, aq.front().ins, aq.front().op);
				if (rtl_flags() != aq.front().fl) fail("result's flags", rtl_flags(), aq.front().fl, prog, aq.front().ins, aq.front().op);
				if (tr_on) printf("  clock %llu: result %05X flags %02X (instruction %ld)\n", (unsigned long long)clocks, S(acc) & 0xfffff, rtl_flags(), aq.front().ins);
				aq.pop_front();
			}
		}
		t->dac_tick = 0;
		if (want_dac)
		{
			if (t->dac_l != dl) fail("dac l", t->dac_l, dl, prog, ins, 0);
			if (t->dac_r != dr) fail("dac r", t->dac_r, dr, prog, ins, 0);
		}
		if (stop == 2) c_clocks += clocks - c0;
		if (clocks - c0 > uint64_t(n) * 400 + 100000) { fail("stuck: instructions done", ins, n, prog, ins, 0); break; }
	}
	t->we = 0;
	if (!wq.empty()) fail("writes not made by the end", wq.size(), 0, prog, wq.front().ins, wq.front().op);
	if (!aq.empty()) fail("results not made by the end", aq.size(), 0, prog, aq.front().ins, aq.front().op);
	if ((S(acc) & 0xfffff) != (uint32_t(m.acc) & 0xfffff)) fail("acc at the end", S(acc) & 0xfffff, uint32_t(m.acc) & 0xfffff, prog, ins, 0);
	for (int i = 0; i < 0x2e0; i++)
	{
		uint32_t q = hr(0x1000 + i * 4);
		if (q != m.data[i]) fail("data", q, m.data[i], prog, i, 0);
	}
}

#include "tb_cases.inc"

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	t = new Vm2_dspp_fast;
	int progs = argc > 1 ? atoi(argv[1]) : 200;
	long n = argc > 2 ? atol(argv[2]) : 3000;
	if (getenv("TR")) tr_p = atoi(getenv("TR"));
	ram.resize(1 << 20);
	for (auto &b : ram) b = rn();
	host_case();
	for (int p = 0; p < progs; p++) run_random(p, n);
	printf("%d programs, %ld instructions, %d errors: %ld arithmetic (%ld multiplying), %ld moves, %ld control (%ld going), %ld writes, %ld frames, "
		"%ld full checks, %ld DAC pairs, %ld ended in SLEEP\n", progs, c_ins, errs, c_arith, c_mul, c_move, c_ctl, c_taken, c_wr, c_frame, c_full, c_dac, c_sleepstop);
	printf("clocks %ld for %ld code words: %.2f a word, %.2f an instruction (random code: many special places and branches)\n",
		c_clocks, c_words, c_words ? double(c_clocks) / c_words : 0.0, c_ins ? double(c_clocks) / c_ins : 0.0);
	dma_case(0, 0, false, 0x1000, 40, 0, 0, false);
	dma_case(1, 3, false, 0x2002, 13, 0x3006, 9, false);
	dma_case(2, 15, true, 0x4003, 41, 0x5005, 11, false);
	dma_case(3, 7, false, 0x6004, 3, 0x7000, 16, true);
	dma_case(4, 1, true, 0x8000, 1, 0x9007, 1, false);
	if (TB_NCH == 32)
	{
		dma_case(5, 16, false, 0xa000, 40, 0xb002, 9, false);
		dma_case(6, 23, true, 0xc001, 21, 0xd006, 7, true);
		dma_case(7, 31, false, 0xe002, 13, 0, 0, false);
		dma_case(8, 17, true, 0x10003, 57, 0x11000, 23, false, true);     // SQXD (tb_dspp.cpp's)
		dma_case(9, 4, true, 0x12001, 9, 0x13005, 30, true, true);
		dma_case(10, 30, true, 0x14000, 200, 0, 0, false, true);
		// DMA out of a FIFO: channel 16 (out from the reset), channel 5 (set out by the host); counts in 4s, as a
		// channel is served only with 4 samples in its FIFO (a remainder stays until the program pushes more)
		odma_case(0, 16, false, 0x20000, 8, 0x21006, 8);
		odma_case(1, 5, true, 0x22002, 4, 0x23004, 12);
	}
	printf(errs ? "FAIL %d errors\n" : "PASS\n", errs);
	return errs != 0;
}
