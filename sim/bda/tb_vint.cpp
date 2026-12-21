// tb: rtl/m2_bda.sv's line interrupts. The raster's line steps every 4 clocks, 262 lines a field (416 with arc); vpos is it
// less the shown part's first line, in 9 bits, as rtl/m2_vtiming.sv makes it. VDU_VINT (0x30004) set to VLINE0 = v0,
// VLINE1 = v1; each field, the VLOC count (0x30000 >> 3) at each hit is noted, and the bit cleared (+0x400). Want: VLOC is the
// raster's line + 1 (Dec's a7cac1d), bit 14 (the field) 1 on a progressive raster; one hit a field per line, at count v (1 for 0:
// line 0 fires with line 1, as an FZ-35S's progressive rasters do).
// The console build (TB_CONSOLE, M2_CONSOLE: run.sh builds both): the TV raster's fields are 263 lines (field 0) and 262 (field 1),
// four of them run; VLOC's bit 14 is the field at every line; a VLINE of 0 hits with count 1 in each field, a
// VLINE of 263 in field 0 only.
#include "Vm2_bda.h"
#include <cstdio>
#include <vector>
static Vm2_bda *m;
static void tick() { m->clk = 0; m->eval(); m->clk = 1; m->eval(); }
static int bad = 0;
#ifdef TB_CONSOLE
static const bool console = true;
static void setfield(int f) { m->field = f; }
#else
static const bool console = false;
static void setfield(int) { }
#endif
static void run(bool arc, int v0, int v1) {
	const bool lace = console && !arc;
	const int vvis0 = arc ? 26 : lace ? 15 : 20, nf = lace ? 4 : 3;
	m->arc = arc; m->rst = 1; m->we = 0; m->vpos = 0; setfield(0); tick(); tick(); m->rst = 0;
	m->a = 0x30004 >> 2; m->wd = (v0 << 20) | (v1 << 4); m->we = 1; tick(); m->we = 0;
	std::vector<int> h0, h1, w0, w1;
	for (int f = 0; f < nf; f++) {
		const int fld = lace ? f & 1 : 0;
		const int lines = arc ? 416 : lace && !fld ? 263 : 262;
		const int a0 = v0 == 0 ? 1 : v0, a1 = v1 == 0 ? 1 : v1;
		if (a0 <= lines) w0.push_back(a0);
		if (a1 <= lines) w1.push_back(a1);
		for (int l = 0; l < lines; l++)
			for (int c = 0; c < 4; c++) {
				m->vpos = (l - vvis0) & 511; setfield(fld); m->a = 0x30004 >> 2; m->eval();
				unsigned vint = m->rd;
				if (c == 2) {
					m->a = 0x30000 >> 2; m->eval();
					if (int((m->rd >> 14) & 1) != (lace ? fld : 1) || (m->rd & 0xffff8007u)) { if (bad < 8) printf("VLOC %08x in field %d, line %d (arc %d)\n", m->rd, fld, l, arc); bad++; }
				}
				if (vint & 0x80000000u || vint & 0x8000u) {
					m->a = 0x30000 >> 2; m->eval(); int cnt = (m->rd >> 3) & 0x7ff; if (cnt != l + 1) { printf("VLOC %d on the raster's line %d (arc %d)\n", cnt, l, arc); bad++; }
					if (vint & 0x80000000u) h0.push_back(cnt);
					if (vint & 0x8000u) h1.push_back(cnt);
					m->a = (0x30004 | 0x400) >> 2; m->wd = vint & 0x80008000u; m->we = 1; tick(); m->we = 0; continue;
				}
				tick();
			}
	}
	auto check = [&](const char *n, int v, std::vector<int> &h, std::vector<int> &w) {
		bool ok = h == w;
		printf("%s arc %d VLINE %3d: %zu hits at", n, arc, v, h.size());
		for (int x : h) printf(" %d", x);
		printf("  %s\n", ok ? "ok" : "BAD");
		if (!ok) bad++;
	};
	check("VINT0", v0, h0, w0); check("VINT1", v1, h1, w1);
}
int main() {
	m = new Vm2_bda; m->mcfg0 = 0; m->lines = 0;
	run(false, 0, 1); run(false, 17, 0); run(false, 262, 130); run(false, 1, 261); run(false, 248, 21);
	if (console) { run(false, 263, 15); run(false, 255, 263); }
	run(true, 0, 1); run(true, 416, 200); run(true, 410, 27);
	printf(bad ? "FAIL %d (%s build)\n" : "PASS%.0d (%s build)\n", bad, console ? "console" : "arcade");
	return bad != 0;
}
