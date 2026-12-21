// tb_cport: rtl/m2_cport.sv against the M2 emulator's control port (mame 3dom2.cpp transfer_done): the chain's
// bytes for pad states, at CPIA .. CPIA + count - 1, the rest of memory untouched; the time from the start to done (start line,
// 16 lines, count x BYTE_CLK); CPCT bit 31, CPIS bit 0, the interrupt with CPIE. Built with BYTE_CLK 10 and a line every 40
// clocks (LINE). The DMA port takes a write every third clock. The FZ-35S (fz35): its keyboard and mouse interfaces ahead of
// the pads, two records 04 7B 08 00 00 00 00 00 00 (the M2 emulator's FZ-35S chain test: M2_CP_FZ35CHAIN=1).
#include "Vm2_cport.h"
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <map>
#include <vector>

static const int LINE = 40, BYTE_CLK = 10, VTOTAL = 260;
static Vm2_cport *m;
static uint64_t clk = 0;
static int vline = 1;                   // VLOC's count, 1 .. 260
static std::map<uint32_t, uint8_t> mem; // bytes written
static int bad = 0;

static void tick() {
	m->clk = 0; m->eval();
	if (m->m_we) {
		// the DMA port: a write is taken every third clock
		m->m_taken = (clk % 3) == 0;
	} else m->m_taken = 0;
	m->eval();
	if (m->m_we && m->m_taken)
		for (int j = 0; j < 8; j++)
			if (m->m_be >> j & 1) {
				uint32_t a = (uint32_t)(m->m_a << 3) + j;
				if (mem.count(a)) { printf("byte %08x written twice\n", a); bad++; }
				mem[a] = (uint8_t)(m->m_wd >> (8 * j));
			}
	m->clk = 1; m->eval();
	clk++;
	if (clk % LINE == 0) { vline = vline == VTOTAL ? 1 : vline + 1; m->vloc = vline; }
	m->we = 0;
}
static void wr(int reg, uint32_t d) { m->a = reg; m->wd = d; m->we = 1; tick(); }
static uint32_t rd(int reg) { m->a = reg; m->eval(); return m->rd; }

struct Pad { bool D, U, R, L, A, B, C, D2, E, F, S, X, Rs, Ls; int x, y, lt, rt; };
static uint16_t btn(const Pad &p) {
	return p.D << 13 | p.U << 12 | p.R << 11 | p.L << 10 | p.A << 9 | p.B << 8 | p.C << 7 | p.D2 << 6 | p.E << 5 | p.F << 4 |
	       p.S << 3 | p.X << 2 | p.Rs << 1 | p.Ls;
}
// the emulator's bytes (3dom2.cpp: PAD bits as konamim2.cpp's 3do_m2 ports: 0x1000 D, 0x0800 U, 0x0400 R, 0x0200 L, 0x0100 A,
// 0x0080 B, 0x0040 C, 0x0020 P, 0x0010 X, 0x0008 R, 0x0004 L; PADnEX 4 D, 2 E, 1 F)
static std::vector<uint8_t> emu(const Pad pads[2], bool m2pad, bool fz35) {
	std::vector<uint8_t> s;
	if (fz35)
		for (int k = 0; k < 2; k++) for (uint8_t b : { 0x04, 0x7b, 0x08, 0, 0, 0, 0, 0, 0 }) s.push_back(b);
	for (int p = 0; p < 2; p++) {
		const Pad &q = pads[p];
		uint16_t b = q.D << 12 | q.U << 11 | q.R << 10 | q.L << 9 | q.A << 8 | q.B << 7 | q.C << 6 | q.S << 5 | q.X << 4 | q.Rs << 3 | q.Ls << 2;
		uint8_t ex = q.D2 << 2 | q.E << 1 | q.F;
		if (!m2pad) { uint16_t d = 0x8000 | (b & 0x1ffc); s.push_back(d >> 8); s.push_back(d & 0xff); continue; }
		auto BIT = [](uint32_t v, int n) { return (v >> n) & 1u; };
		uint32_t w = (5u << 21) | (BIT(b, 12) << 20) | (BIT(b, 11) << 19) | (BIT(b, 10) << 18) | (BIT(b, 9) << 17)
			| (BIT(b, 8) << 16) | (BIT(b, 7) << 15) | (BIT(b, 6) << 14) | (BIT(ex, 2) << 13) | (BIT(ex, 1) << 12) | (BIT(ex, 0) << 11)
			| (BIT(b, 5) << 10) | (BIT(b, 4) << 9) | (BIT(b, 3) << 8) | (BIT(b, 2) << 7);
		s.push_back(w >> 16); s.push_back(w >> 8); s.push_back(w);
		s.push_back(q.x); s.push_back(q.y); s.push_back(((q.rt & 15) << 4) | (q.lt & 15)); s.push_back(0); s.push_back(0);
	}
	return s;
}

static void run(const char *name, const Pad pads[2], bool m2pad, uint32_t cpia, uint32_t count, uint32_t cpst, bool ie,
                bool fz35 = false) {
	mem.clear();
	m->m2pad = m2pad;
	m->fz35 = fz35;
	m->btn1 = btn(pads[0]); m->btn2 = btn(pads[1]);
	m->x1 = pads[0].x; m->y1 = pads[0].y; m->x2 = pads[1].x; m->y2 = pads[1].y;
	m->lt1 = pads[0].lt; m->rt1 = pads[0].rt; m->lt2 = pads[1].lt; m->rt2 = pads[1].rt;
	// the driver's order (ControlPort.c EnableControlPort): CPST, CPCT = size, CPIA, CPOA, CPCFG1, CPIE, CPCT = size | start
	wr(4, cpst); wr(7, count); wr(5, cpia); wr(6, 0x40001000); wr(2, 0x00070049); wr(1, ie ? 7 : 0);
	int startline = vline;
	uint64_t t0 = clk;
	wr(7, count | 0x80000000u);
	// done: CPIS bit 0
	uint64_t lim = t0 + (uint64_t)LINE * (VTOTAL * 3 + 20) + count * BYTE_CLK + 2000;
	while (!(rd(0) & 1) && clk < lim) tick();
	if (!(rd(0) & 1)) { printf("%s: never done\n", name); bad++; return; }
	uint64_t dt = clk - t0;
	// the least time: to the start line, 16 lines, the bytes
	int tl = ((int)cpst - startline + VTOTAL) % VTOTAL;
	if (cpst == 0 || cpst > VTOTAL) tl = 600;
	uint64_t least = (uint64_t)(tl - 1 + 16) * LINE + (uint64_t)count * BYTE_CLK;
	if (dt < least) { printf("%s: done after %llu clocks, before %llu\n", name, (unsigned long long)dt, (unsigned long long)least); bad++; }
	if (rd(7) & 0x80000000u) { printf("%s: CPCT bit 31 still set\n", name); bad++; }
	if ((bool)m->intr != ie) { printf("%s: intr %d, want %d\n", name, m->intr, ie); bad++; }
	// the bytes
	std::vector<uint8_t> s = emu(pads, m2pad, fz35);
	int wrong = 0;
	for (uint32_t i = 0; i < count; i++) {
		uint8_t want = i < s.size() ? s[i] : 0xff;
		auto f = mem.find(cpia + i);
		if (f == mem.end()) { if (wrong++ < 4) printf("%s: byte %u (%08x) not written\n", name, i, cpia + i); }
		else if (f->second != want) { if (wrong++ < 4) printf("%s: byte %u = %02x, want %02x\n", name, i, f->second, want); }
	}
	for (auto &e : mem) if (e.first < cpia || e.first >= cpia + count) { if (wrong++ < 4) printf("%s: wrote %08x outside\n", name, e.first); }
	bad += wrong;
	printf("%-34s %s  (%u bytes at %08x, %llu clocks)\n", name, wrong ? "BAD" : "ok", count, cpia, (unsigned long long)dt);
	// the driver's collection (ControlPortDone): CPIS = 0, CPIE = 0
	wr(0, 0); wr(1, 0);
	if (m->intr) { printf("%s: intr after CPIS = 0\n", name); bad++; }
}

int main() {
	m = new Vm2_cport;
	m->rst = 1; m->vloc = vline; m->we = 0; tick(); tick(); m->rst = 0;
	Pad idle[2] = {}; idle[0].x = idle[0].y = idle[1].x = idle[1].y = 128;
	Pad p[2] = {};
	p[0] = { true, false, false, true, true, false, true, false, true, false, true, false, false, true, 255, 0, 15, 3 };
	p[1] = { false, true, true, false, false, true, false, true, false, true, false, true, true, false, 7, 200, 0, 15 };
	Pad all[2]; for (int i = 0; i < 2; i++) all[i] = { 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 255, 255, 15, 15 };
	run("M2 pads idle, 192 at 40080000", idle, true, 0x40080000, 192, 20, true);
	run("M2 pads mixed, 192 at 40080005", p, true, 0x40080005, 192, 20, true);
	run("M2 pads all, 3 at 40080007", all, true, 0x40080007, 3, 100, false);
	run("M2 pads mixed, 17 at 400a0003", p, true, 0x400a0003, 17, 250, true);
	run("Opera pads mixed, 192 at 40080000", p, false, 0x40080000, 192, 20, true);
	run("Opera pads all, 5 at 40080006", all, false, 0x40080006, 5, 40, true);
	run("count 0", p, true, 0x40080000, 0, 20, true);
	run("CPST 0 (never shown)", p, true, 0x40080000, 192, 0, true);
	run("count 256 (the most)", p, true, 0x40080000, 256, 20, true);
	run("FZ-35S, Opera pads mixed, 192", p, false, 0x40080000, 192, 20, true, true);
	run("FZ-35S, Opera pads all, 23 at 40080003", all, false, 0x40080003, 23, 40, true, true);
	run("FZ-35S, M2 pads mixed, 192 at 40080005", p, true, 0x40080005, 192, 20, true, true);
	run("FZ-35S, M2 pads idle, 40", idle, true, 0x40080000, 40, 100, false, true);
	run("FZ-35S, count 9 (the keyboard's)", p, false, 0x40080000, 9, 20, true, true);
	run("FZ-35S, count 19 (into pad 1)", p, true, 0x40080001, 19, 20, true, true);
	run("FZ-35S, count 256", all, true, 0x40080000, 256, 20, true, true);
	run("FZ-35S, count 0", p, false, 0x40080000, 0, 20, true, true);
	// (the FZ-35S's first 24 bytes, Opera pads idle, as the bench expects them)
	{
		std::vector<uint8_t> s = emu(idle, false, true);
		printf("FZ-35S chain, Opera pads idle:");
		for (size_t i = 0; i < 24; i++) printf(" %02x", i < s.size() ? s[i] : 0xff);
		printf("\n");
	}
	printf(bad ? "FAIL %d\n" : "PASS\n", bad);
	return bad != 0;
}
