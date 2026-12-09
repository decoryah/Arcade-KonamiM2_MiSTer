// tb_vdu: which list the VDU follows each field, its field output, and the raster's two fields (rtl/m2_vdu.sv, rtl/m2_vtiming.sv).
// The memory reads as 0 everywhere (a list block with no lines), so only the list's first read of each frame is looked at:
// its address must be the list the field should take, and f1 the field.
// The console build (M2_CONSOLE): the raster is always interlaced, so the fields alternate in every case; field 0 (f1 = 0) takes
// FV1A's list when FV1A is set, else FV0A's; field 1 FV0A's. The raster: vertical sync to vertical sync is 262.5 lines (262 lines and
// 428 or 429 pixels of 857), the sync 3 lines long, the picture's first line (line 15) 13 lines after field 0's sync and 13.5 after
// field 1's (field 1 = the lower rows), and the list starts on the last line of the field before (f1 = the next field).
// Without M2_CONSOLE (an arcade build): FV0A every frame, f1 = 0, 262 lines sync to sync, the picture 18 lines after the sync.
#include "Vtb_top.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>

static Vtb_top *t;
static uint64_t clocks;
static bool pend;
static int rbad;
// the raster's record: the clock of the last sync's start, and checks at each sync and picture start
static uint64_t vs_at, vs_len_at;
static int vs_q, vp_q = -1, nsync, nshort, nlong, fld_at_sync;
#ifdef TB_CONSOLE
static const bool console = true;
#else
static const bool console = false;
#endif
static const uint64_t LINE = 857 * 5;
static void clock1()
{
	// the memory: never busy, a read's answer the clock after it, all zeros
	t->m_ready = pend; t->m_dout = 0;
	pend = t->m_rd;
	t->clk = 0; t->eval(); t->clk = 1; t->eval();
	clocks++;
	if (t->vsync && !vs_q)
	{
		if (nsync > 1)
		{
			const uint64_t d = clocks - vs_at;
			const uint64_t w0 = console ? 262 * LINE + 428 * 5 : 262 * LINE, w1 = console ? 262 * LINE + 429 * 5 : 262 * LINE;
			if (d == w0) nshort++; else if (d == w1) nlong++;
			else { rbad++; if (rbad < 6) printf("  sync to sync %llu clocks (%.3f lines)\n", (unsigned long long)d, double(d) / LINE); }
		}
		vs_at = clocks; nsync++; fld_at_sync = t->field;
	}
	if (!t->vsync && vs_q && nsync > 1 && clocks - vs_len_at != 3 * LINE)
		{ rbad++; if (rbad < 6) printf("  sync %llu clocks long\n", (unsigned long long)(clocks - vs_len_at)); }
	if (t->vsync && !vs_q) vs_len_at = clocks;
	// the picture's first line: vpos reaches 0
	if (t->vpos == 0 && vp_q != 0 && nsync > 1)
	{
		const uint64_t d = clocks - vs_at;
		const uint64_t pic = console ? 13 : 18;      // (the console: picture from line 15, the sync at line 2 / 1.5)
		const uint64_t want = t->field ? pic * LINE + 429 * 5 : pic * LINE;
		if (d != want || t->field != fld_at_sync)
			{ rbad++; if (rbad < 6) printf("  field %d (at its sync %d): picture %llu clocks after the sync (%.3f lines)\n", t->field, fld_at_sync, (unsigned long long)d, double(d) / LINE); }
	}
	vs_q = t->vsync; vp_q = t->vpos;
}
static void wr(uint32_t off, uint32_t d) { t->a = off >> 2; t->wd = d; t->we = 1; clock1(); t->we = 0; }

// runs n frames; returns how many took the wrong list or showed the wrong field
static int frames(int n, uint32_t fv0, uint32_t fv1, const char *name)
{
	int bad = 0, n0 = 0, n1 = 0, last_f1 = -1;
	for (int f = 0; f < n; f++)
	{
		while (!t->frame) clock1();
		clock1();
		const int f1 = t->f1;
		// the list starts on the last line of the field before: the raster is still in the other field
		if (console && f1 == t->field) { bad++; if (bad < 4) printf("  %s frame %d: f1 %d with the raster in field %d\n", name, f, f1, t->field); }
		while (!t->m_rd) clock1();
		const uint32_t a = uint32_t(t->m_a) << 3;
		const uint32_t want = console && !f1 && fv1 ? fv1 : fv0;
		if ((a ^ want) & ~7u) { bad++; if (bad < 4) printf("  %s frame %d: list read at %08x, wanted %08x (f1 %d)\n", name, f, a, want, f1); }
		if (!console && f1) { bad++; if (bad < 4) printf("  %s frame %d: f1 = 1 in an arcade build\n", name, f); }
		if (console && f1 == last_f1) { bad++; if (bad < 4) printf("  %s frame %d: the field did not change (f1 %d)\n", name, f, f1); }
		last_f1 = f1;
		(f1 ? n1 : n0)++;
	}
	printf("%s: %d frames, f1 = 0 in %d, 1 in %d: %s\n", name, n, n0, n1, bad ? "WRONG" : "ok");
	return bad;
}

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	t = new Vtb_top;
	t->rst = 1; t->we = 0; t->m_busy = 0;
	for (int i = 0; i < 10; i++) clock1();
	t->rst = 0;
	int bad = 0;
	wr(0x34, 0);
	wr(0x10, 0x40100000);
	bad += frames(6, 0x40100000, 0, "FV0A alone");
	wr(0x14, 0x40100000);
	bad += frames(6, 0x40100000, 0x40100000, "FV0A and FV1A the same");
	wr(0x14, 0x40200000);
	bad += frames(8, 0x40100000, 0x40200000, "two lists");
	wr(0x14, 0);
	bad += frames(6, 0x40100000, 0, "FV1A cleared");
	printf("raster: %d syncs, %d + %d intervals as wanted, %d wrong\n", nsync, nshort, nlong, rbad);
	if (console && (nshort == 0 || nlong == 0 || nshort - nlong > 1 || nlong - nshort > 1)) { printf("  the two intervals do not alternate\n"); rbad++; }
	bad += rbad;
	printf("%s (%s build)\n", bad ? "FAIL" : "PASS", console ? "console" : "arcade");
	return bad != 0;
}
