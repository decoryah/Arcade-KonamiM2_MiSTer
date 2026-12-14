// tb_load: the display's line reads under load (sim/p480/load_top.sv): the bus with the VDU (480p on or off), the Triangle Engine running a
// list captured from the M2 emulator, and the bench's stand-ins for the CPUs' caches, the DMA port (the console's host link and sound
// DMA), the DSP's reads and the MPEG unit's port; DDR3 a model, its first word 12 clocks after a read is taken (as measured on a board),
// then a word a clock, busy a share of the clocks.
//
//   tb_load -d DIR -k K [-p480 0|1] [-shape ib|imsa] [-cpu GAP] [-movie] [-ddrbusy PCT] [-lat N] [-fields N] [-seed N]
//
// -d, -k: the TE capture (K_ram.bin, K_te.bin; sim/te's format); -k -1: no list (the TE idle; with -fields N the run lasts N fields).
// -shape: the display lists the VDU shows (written into the RAM image at 0x40ffe000): ib, 640 wide 32-bit, list lines 15-254 (IronBlood's
// fight); imsa, 576 wide 16-bit, lines 27-242 (IMSA's race and menus); both as an interlaced 480-line view, FV1A's list the even rows.
// -cpu GAP: each cache asks for a line (70 %) or writes a word every 0 to GAP clocks after its last is done (default 8: nearly back to
// back; 0: no CPU traffic). -movie: the MPEG unit's port busy as during a movie (a word written every 20 clocks, 4 words read every 60).
// Always: the DMA port writes a word every 40 clocks (the host link and the sound DMA), the DSP reads a word every 64.
// Prints: the TE list's clocks; per walker (A: FV1A's list, B: FV0A's) the most clocks from a raster line's start to its line's last word
// and the lines whose reads ran into the next line's start; the clocks between A's and B's reads of a block's buffer address on the same
// line (the swap window); and each stand-in's wait from asking to being taken (mean, most).
#include "Vload_top.h"
#include "Vload_top___024root.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <string>
#include <vector>
#include <deque>

static Vload_top *t;
static const uint32_t RAM_BASE = 0x40000000, RAM_SIZE = 0x1000000;
static std::vector<uint8_t> ram(RAM_SIZE);
static uint64_t clocks;
static uint32_t rnd = 12345;
static uint32_t rn() { rnd = rnd * 1103515245 + 12345; return rnd >> 16; }
static int ddr_busy_pct = 5, lat = 12;

// ---- the Z buffer's SDRAM: sim/te/tb_te.cpp's model (the commands' timing checked) --------------------------------------
static std::vector<uint8_t> zram(1u << 25);
static uint64_t mc, zerrs;
static const int ZCAP = 4;
struct ZBank { bool open; uint32_t row; int64_t t_act, t_pre; };
static ZBank zb[4] = { { false, 0, -100, -100 }, { false, 0, -100, -100 }, { false, 0, -100, -100 }, { false, 0, -100, -100 } };
static int64_t z_ref = -1, z_reft = -100;
static bool z_mode;
static uint16_t z_rd[64];
static bool z_rv[64];
static void zerr(const char *what) { if (zerrs++ < 20) printf("  SDRAM: %s at mem clock %llu\n", what, (unsigned long long)mc); }
static void chip_edge()
{
	int c = (t->sd_nras << 2) | (t->sd_ncas << 1) | t->sd_nwe;
	int64_t n = int64_t(mc);
	unsigned a = t->sd_a, ba = t->sd_ba;
	ZBank &k = zb[ba];
	switch (c)
	{
	case 7: break;
	case 3:
		if (!z_mode) zerr("ACTIVE before the mode's set");
		if (k.open) zerr("ACTIVE on an open bank");
		if (n - k.t_pre < 3) zerr("tRP");
		if (n - k.t_act < 8) zerr("tRC");
		if (n - z_reft < 9) zerr("tRFC");
		k.open = true; k.row = a; k.t_act = n;
		break;
	case 5: case 4:
	{
		if (!k.open) { zerr("READ or WRITE on a closed bank"); break; }
		if (n - k.t_act < 3) zerr("tRCD");
		uint32_t ad = (k.row << 12) | (ba << 10) | ((a & 0x1ff) << 1);
		if (c == 5) { z_rd[(n + ZCAP) & 63] = uint16_t(zram[ad] | (zram[ad + 1] << 8)); z_rv[(n + ZCAP) & 63] = true; }
		else
		{
			if (!t->sd_dq_oe) zerr("WRITE without DQ driven");
			if (!(t->sd_dqm & 1)) zram[ad] = uint8_t(t->sd_dq_o);
			if (!(t->sd_dqm & 2)) zram[ad + 1] = uint8_t(t->sd_dq_o >> 8);
		}
		if (a & 0x400) { k.open = false; k.t_pre = n + (c == 4 ? 3 : 1); if (k.t_pre - k.t_act < 6) zerr("tRAS"); }
		break;
	}
	case 2:
		for (int i = 0; i < 4; i++)
			if ((a & 0x400) || unsigned(i) == ba) { if (zb[i].open && n - zb[i].t_act < 6) zerr("tRAS"); zb[i].open = false; zb[i].t_pre = n; }
		break;
	case 1:
		for (int i = 0; i < 4; i++) { if (zb[i].open) zerr("REFRESH with a bank open"); if (n - zb[i].t_pre < 3) zerr("REFRESH: tRP"); }
		if (n - z_reft < 9) zerr("tRFC");
		if (z_mode && z_ref >= 0 && n - z_ref > 1040) zerr("refresh late");
		z_ref = z_reft = n;
		break;
	case 0:
		if (a != 0x030) zerr("mode not burst 1, CL3");
		z_mode = true;
		break;
	default: zerr("unknown command");
	}
}
static void mem_edge() { t->sd_dq_i = z_rv[(mc + 1) & 63] ? z_rd[(mc + 1) & 63] : 0xdead; z_rv[(mc + 1) & 63] = false; t->clk_mem = 1; }

// ---- DDR3 ------------------------------------------------------------------------------------------------------------
struct Rd { uint32_t a; int beats, beat; uint64_t at; };
static std::deque<Rd> rq;
static uint64_t ddr_reads, ddr_writes, ddr_beats;
static uint8_t *at_ram(uint32_t a) { uint32_t o = a - RAM_BASE; return o < RAM_SIZE ? &ram[o & ~7u] : nullptr; }
static uint64_t rd64(uint32_t a) { uint8_t *p = at_ram(a); uint64_t v = 0; if (p) for (int i = 0; i < 8; i++) v |= uint64_t(p[i]) << (8 * i); return v; }

// ---- the stand-ins ---------------------------------------------------------------------------------------------------
struct Wait { uint64_t n, sum, most; const char *name; void add(uint64_t w) { n++; sum += w; if (w > most) most = w; } };
static Wait w_c[2] = { { 0, 0, 0, "cache 1" }, { 0, 0, 0, "cache 2" } }, w_dma = { 0, 0, 0, "DMA (host link, sound)" },
	w_dsp = { 0, 0, 0, "DSP read" }, w_mw = { 0, 0, 0, "MPEG write" }, w_mr = { 0, 0, 0, "MPEG read" };
struct Cache { int st; uint64_t asked, next; int beats; bool rd; uint32_t a; };
static Cache cs[2];
static int cpu_gap = 8;
static bool movie;
static uint64_t dma_next, dsp_next, mw_next, mr_next, dma_ask, dsp_ask, mw_ask, mr_ask;
static bool dma_on, dsp_on, dsp_wait, mw_on, mr_on, mr_wait;
static int mr_beats;
static bool measuring, live;          // (live: the stand-ins ask, from after the reset)

static void drive()
{
	if (!live)
	{
		t->c_rd = 0; t->c_we = 0; t->dma_we = 0; t->dma_rd = 0; t->dsp_rd = 0; t->mpg_we = 0; t->mpg_rd = 0;
		return;
	}
	for (int g = 0; g < 2; g++)
	{
		Cache &c = cs[g];
		if (c.st == 0 && cpu_gap > 0 && clocks >= c.next)
		{
			c.rd = rn() % 10 < 7;
			c.a = 0x41000000u + (rn() % 32768) * 32;      // (outside the RAM image: the CPUs' traffic doesn't touch the TE's data)
			c.st = 1; c.asked = clocks;
		}
		t->c_rd = (t->c_rd & ~(1u << g)) | ((c.st == 1 && c.rd) << g);
		t->c_we = (t->c_we & ~(1u << g)) | ((c.st == 1 && !c.rd) << g);
		t->c_a[g] = c.a >> 3; t->c_burst[g] = c.rd ? 4 : 1; t->c_wd[g] = 0x1122334455667788ull; t->c_be[g] = 0xff;
	}
	if (!dma_on && clocks >= dma_next) { dma_on = true; dma_ask = clocks; }
	t->dma_we = dma_on; t->dma_rd = 0; t->dma_a = (0x41100000u + (clocks & 0xfff8)) >> 3; t->dma_wd = clocks; t->dma_be = 0xff;
	if (!dsp_on && !dsp_wait && clocks >= dsp_next) { dsp_on = true; dsp_ask = clocks; }
	t->dsp_rd = dsp_on; t->dsp_a = (0x41200000u + (clocks & 0xfff8)) >> 3;
	if (movie)
	{
		if (!mw_on && clocks >= mw_next) { mw_on = true; mw_ask = clocks; }
		if (!mr_on && !mr_wait && clocks >= mr_next) { mr_on = true; mr_ask = clocks; }
	}
	// (the MPEG unit never reads and writes in one clock: its write first)
	t->mpg_we = mw_on; t->mpg_rd = !mw_on && mr_on;
	t->mpg_a = (mw_on ? 0x41300000u + (clocks & 0xfff8) : 0x41400000u + (clocks & 0xffe0)) >> 3; t->mpg_wd = clocks; t->mpg_be = 0xff;
}
static void taken()
{
	// after the clock's eval with clk low: the bus's busy outputs say who's taken this clock
	for (int g = 0; g < 2; g++)
	{
		Cache &c = cs[g];
		if (c.st == 1 && !(t->c_busy >> g & 1))
		{
			if (measuring) w_c[g].add(clocks - c.asked);
			if (c.rd) { c.st = 2; c.beats = 0; } else { c.st = 0; c.next = clocks + 1 + (cpu_gap ? rn() % cpu_gap : 0); }
		}
	}
	if (dma_on && !t->dma_busy) { if (measuring) w_dma.add(clocks - dma_ask); dma_on = false; dma_next = dma_ask + 40; }
	if (dsp_on && !t->dsp_busy) { if (measuring) w_dsp.add(clocks - dsp_ask); dsp_on = false; dsp_wait = true; dsp_next = dsp_ask + 64; }
	if (mw_on && !t->mpg_busy) { if (measuring) w_mw.add(clocks - mw_ask); mw_on = false; mw_next = mw_ask + 20; }
	else if (!mw_on && mr_on && !t->mpg_busy) { if (measuring) w_mr.add(clocks - mr_ask); mr_on = false; mr_wait = true; mr_beats = 0; mr_next = mr_ask + 60; }
}
static void readies()
{
	for (int g = 0; g < 2; g++)
		if (cs[g].st == 2 && (t->c_ready >> g & 1) && ++cs[g].beats == 4) { cs[g].st = 0; cs[g].next = clocks + 1 + (cpu_gap ? rn() % cpu_gap : 0); }
	if (dsp_wait && t->dsp_ready) dsp_wait = false;
	if (mr_wait && t->mpg_ready && ++mr_beats == 4) mr_wait = false;
}

// ---- the VDU's walkers, watched ------------------------------------------------------------------------------------
enum { S_WAIT, S_NEW, S_WORD, S_WORDW, S_CMD, S_LINE, S_FETCH, S_FETCHW, S_DONE };
static int vpos_q = -1;
static uint64_t line_at;
static uint64_t fetch_most[2], ran_out[2], fetched_lines[2];
static int64_t hdr_at[2] = { -1, -1 };
static uint64_t win_n, win_most, win_sum;
static int st_q[2];
static void watch()
{
	auto *r = t->rootp;
	int st[2] = { int(r->load_top__DOT__vdu__DOT__st), 0 };
#ifdef P480
	st[1] = int(r->load_top__DOT__vdu__DOT__b_st);
	bool rdy[2] = { bool(r->load_top__DOT__vdu__DOT__a_ready), bool(r->load_top__DOT__vdu__DOT__b_ready) };
	bool hdr1[2] = { r->load_top__DOT__vdu__DOT__in_hdr && r->load_top__DOT__vdu__DOT__w_i == 1,
		r->load_top__DOT__vdu__DOT__b_in_hdr && r->load_top__DOT__vdu__DOT__b_w_i == 1 };
#else
	bool rdy[2] = { bool(t->rootp->load_top__DOT__vdu_ready), false };
	bool hdr1[2] = { r->load_top__DOT__vdu__DOT__in_hdr && r->load_top__DOT__vdu__DOT__w_i == 1, false };
#endif
	if (int(t->vpos) != vpos_q)
	{
		if (measuring)
		{
			for (int k = 0; k < 2; k++) if (st[k] == S_FETCH || st[k] == S_FETCHW) ran_out[k]++;
			if (hdr_at[0] >= 0 && hdr_at[1] >= 0)
			{
				uint64_t d = uint64_t(hdr_at[0] > hdr_at[1] ? hdr_at[0] - hdr_at[1] : hdr_at[1] - hdr_at[0]);
				win_n++; win_sum += d; if (d > win_most) win_most = d;
			}
		}
		hdr_at[0] = hdr_at[1] = -1;
		line_at = clocks; vpos_q = t->vpos;
	}
	for (int k = 0; k < 2; k++)
	{
		if (st[k] == S_WORDW && rdy[k] && hdr1[k]) hdr_at[k] = int64_t(clocks);
		if (st_q[k] == S_FETCHW && st[k] == S_DONE && measuring)
		{
			uint64_t d = clocks - line_at;
			if (d > fetch_most[k]) fetch_most[k] = d;
			fetched_lines[k]++;
		}
		st_q[k] = st[k];
	}
}

static void clock1()
{
	// DDR3's answer this clock
	t->ddr_dout_ready = 0;
	if (!rq.empty() && clocks >= rq.front().at)
	{
		Rd &d = rq.front();
		t->ddr_dout_ready = 1; t->ddr_dout = rd64(d.a + 8 * d.beat); ddr_beats++;
		if (++d.beat == d.beats) rq.pop_front();
	}
	bool busy = ddr_busy_pct && int(rn() % 100) < ddr_busy_pct;
	t->ddr_busy = busy;
	drive();
	t->clk_mem = 0;
	t->clk = 0; t->eval();
	chip_edge();
	taken();
	readies();      // (what the masters see before the clock's edge, as the RTL does)
	watch();
	if (!busy && t->g_rd)
	{
		uint64_t at = clocks + lat;
		if (!rq.empty()) { const Rd &b = rq.back(); uint64_t e = b.at + (b.beats - b.beat); if (at < e) at = e; }
		rq.push_back({ uint32_t(t->g_a) << 3, int(t->g_burst), 0, at }); ddr_reads++;
	}
	else if (!busy && t->g_we)
	{
		uint8_t *p = at_ram(uint32_t(t->g_a) << 3);
		if (p) for (int i = 0; i < 8; i++) if (t->g_be >> i & 1) p[i] = uint8_t(t->g_wd >> (8 * i));
		ddr_writes++;
	}
	mem_edge();
	t->clk = 1; t->eval();
	mc++;
	t->clk_mem = 0; t->eval();
	chip_edge();
	mem_edge(); t->eval();
	mc++;
	clocks++;
}
static void vdu_wr(uint32_t off, uint32_t d) { t->v_a = off >> 2; t->v_wd = d; t->v_we = 1; clock1(); t->v_we = 0; }
static void te_wr(uint32_t off, uint32_t d) { t->t_a = off >> 2; t->t_wd = d; t->t_we = 1; clock1(); t->t_we = 0; }
static void put32(uint32_t a, uint32_t v) { uint32_t o = a - RAM_BASE; ram[o] = v >> 24; ram[o + 1] = v >> 16; ram[o + 2] = v >> 8; ram[o + 3] = v; }
static uint32_t be32(const std::vector<uint8_t> &v, uint32_t o) { return (v[o] << 24) | (v[o + 1] << 16) | (v[o + 2] << 8) | v[o + 3]; }
static bool load(const std::string &fn, std::vector<uint8_t> &v, size_t n)
{
	FILE *f = fopen(fn.c_str(), "rb");
	if (!f) { printf("no %s\n", fn.c_str()); return false; }
	v.resize(n); size_t r = fread(v.data(), 1, n, f); fclose(f);
	if (r != n) printf("%s short\n", fn.c_str());
	return true;
}
// a list: blank to line first, then n shown lines of the buffer from fb, every other row (modulo two rows), then blank
static void make_list(uint32_t at, uint32_t fb, int first, int n, int hs, int hw, bool b32)
{
	const uint32_t row = hw * (b32 ? 4 : 2), next1 = at + 0x40, next2 = at + 0x80;
	put32(at, uint32_t(first) | 6u << 9); put32(at + 4, 0); put32(at + 8, 0); put32(at + 12, next1);
	put32(at + 16, 0xa0000000u | uint32_t(hs) << 18 | 1u << 17 | uint32_t(hw) << 6 | 1u << 5 | 1u << 2 | 1u << 1);
	put32(at + 20, 0xc0000000u | uint32_t(b32) << 23 | 1u << 12);
	put32(next1, uint32_t(n) | 4u << 9 | 1u << 21 | ((2 * row) >> 5) << 24); put32(next1 + 4, fb); put32(next1 + 8, 0); put32(next1 + 12, next2);
	put32(next2, 4u << 9); put32(next2 + 4, 0); put32(next2 + 8, 0); put32(next2 + 12, 0);
}

static void report(const char *what, uint64_t te_clocks)
{
	printf("%s\n", what);
	if (te_clocks) printf("  TE list: %llu clocks\n", (unsigned long long)te_clocks);
	for (int k = 0; k < 2; k++)
		printf("  walker %c: %llu lines read, the most %llu clocks from the line's start to its last word (a line is 4285: %lld to spare), lines run out %llu\n",
			k ? 'B' : 'A', (unsigned long long)fetched_lines[k], (unsigned long long)fetch_most[k], 4285ll - (long long)fetch_most[k], (unsigned long long)ran_out[k]);
	if (win_n) printf("  swap window: A's and B's reads of a block's buffer address %llu clocks apart at most, %.1f on average (%llu blocks)\n",
		(unsigned long long)win_most, double(win_sum) / win_n, (unsigned long long)win_n);
	for (Wait *w : { &w_c[0], &w_c[1], &w_dma, &w_dsp, &w_mw, &w_mr })
		if (w->n) printf("  %-24s %8llu asked, waited %.1f clocks on average, %llu at most\n", w->name, (unsigned long long)w->n, double(w->sum) / w->n, (unsigned long long)w->most);
	printf("  DDR3: %llu reads, %llu writes, %llu words read; SDRAM errors %llu\n", (unsigned long long)ddr_reads, (unsigned long long)ddr_writes,
		(unsigned long long)ddr_beats, (unsigned long long)zerrs);
}

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	std::string dir, shape = "ib";
	int k = 0, p480 = 1, nfields = 0;
	for (int i = 1; i < argc; i++)
	{
		std::string a = argv[i];
		if (a == "-d") dir = argv[++i];
		else if (a == "-k") k = atoi(argv[++i]);
		else if (a == "-p480") p480 = atoi(argv[++i]);
		else if (a == "-shape") shape = argv[++i];
		else if (a == "-cpu") cpu_gap = atoi(argv[++i]);
		else if (a == "-movie") movie = true;
		else if (a == "-ddrbusy") ddr_busy_pct = atoi(argv[++i]);
		else if (a == "-lat") lat = atoi(argv[++i]);
		else if (a == "-fields") nfields = atoi(argv[++i]);
		else if (a == "-seed") rnd = uint32_t(atoi(argv[++i]));
	}
	std::vector<uint8_t> te;
	if (k >= 0)
	{
		if (dir.empty()) { fprintf(stderr, "tb_load: -d DIR (the TE capture's folder) is needed unless -k -1\n"); return 2; }
		if (!load(dir + "/" + std::to_string(k) + "_ram.bin", ram, RAM_SIZE)) return 2;
		if (!load(dir + "/" + std::to_string(k) + "_te.bin", te, 0x10000)) return 2;
	}
	// the display lists, at the RAM's top
	const uint32_t LA = 0x40ffe000, LB = 0x40ffe400, FB = 0x40a00000;
	if (shape == "ib") { make_list(LA, FB, 15, 240, 112, 640, true); make_list(LB, FB + 2560, 15, 240, 112, 640, true); }
	else { make_list(LA, FB, 27, 216, 144, 576, false); make_list(LB, FB + 1152, 27, 216, 144, 576, false); }

	t = new Vload_top;
	t->rst = 1; t->p480 = p480; t->v_we = 0; t->t_we = 0; t->sd_late = 0;
	t->c_rd = t->c_we = 0;
	for (int i = 0; i < 10; i++) clock1();
	t->rst = 0;
	for (int i = 0; i < 300; i++) clock1();
	while (!t->sd_ready) clock1();
	vdu_wr(0x34, 0); vdu_wr(0x10, LB); vdu_wr(0x14, LA);
	live = true;
	dma_next = dsp_next = mw_next = mr_next = clocks;
	cs[0].next = cs[1].next = clocks;
	// two fields for the display to settle (the lists taken up)
	for (int f = 0; f < 2; f++) { while (t->vpos != 0) clock1(); while (t->vpos == 0) clock1(); }
	measuring = true;
	uint64_t c0 = clocks, te_clocks = 0;
	if (k >= 0)
	{
		for (uint32_t r : { 0u, 2u, 4u, 5u, 6u, 7u, 8u, 9u }) te_wr(r * 4, be32(te, r * 4));
		te_wr(0x4000, be32(te, 0x4000));
		for (uint32_t o = 0x6000; o < 0x6000 + 0x400 + 21 * 4; o += 4) te_wr(o, be32(te, o));
		for (uint32_t o = 0x8000; o < 0x8000 + 34 * 4; o += 4) te_wr(o, be32(te, o));
		c0 = clocks;
		te_wr(0x000c, 0x21);
		while (t->te_busy && clocks - c0 < 60000000ull) clock1();
		te_clocks = clocks - c0;
		if (t->te_busy) printf("the TE list still busy after %llu clocks\n", (unsigned long long)te_clocks);
	}
	for (int f = 0; f < nfields; f++) { while (t->vpos != 0) clock1(); while (t->vpos == 0) clock1(); }
	char what[300];
	snprintf(what, sizeof what, "%s k %d, shape %s, 480p %d, cpu gap %d%s, DDR3 latency %d busy %d%%: %llu clocks measured", dir.c_str(), k, shape.c_str(), p480,
		cpu_gap, movie ? ", movie" : "", lat, ddr_busy_pct, (unsigned long long)(clocks - c0));
	report(what, te_clocks);
	delete t;
	return 0;
}
