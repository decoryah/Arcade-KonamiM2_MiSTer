// tb: rtl/m2_bda.sv's line interrupts. The raster's line steps every 4 clocks, 262 lines a field (416 with arc); vpos is it
// less the shown part's first line, in 9 bits, as rtl/m2_vtiming.sv makes it. VDU_VINT (0x30004) set to VLINE0 = v0,
// VLINE1 = v1; each field, the VLOC count (0x30000 >> 3) at each hit is noted, and the bit cleared (+0x400). Want: VLOC is the
// raster's line + 1 (Dec's a7cac1d), with bit 14 (the field) 1; one hit a field per line, at count v (1 for 0: line 0 fires at the
// wrap with line 1, as an FZ-35S's progressive rasters do).
#include "Vm2_bda.h"
#include <cstdio>
#include <vector>
static Vm2_bda *m;
static void tick() { m->clk = 0; m->eval(); m->clk = 1; m->eval(); }
static int bad = 0;
static void run(bool arc, int v0, int v1) {
	const int lines = arc ? 416 : 262, vvis0 = arc ? 26 : 20;
	m->arc = arc; m->rst = 1; m->we = 0; m->vpos = 0; tick(); tick(); m->rst = 0;
	m->a = 0x30004 >> 2; m->wd = (v0 << 20) | (v1 << 4); m->we = 1; tick(); m->we = 0;
	std::vector<int> h0, h1;
	for (int f = 0; f < 3; f++)
		for (int l = 0; l < lines; l++)
			for (int c = 0; c < 4; c++) {
				m->vpos = (l - vvis0) & 511; m->a = 0x30004 >> 2; m->eval();
				unsigned vint = m->rd;
				if (vint & 0x80000000u || vint & 0x8000u) {
					m->a = 0x30000 >> 2; m->eval(); int cnt = (m->rd >> 3) & 0x7ff; if (cnt != l + 1 || !(m->rd & 0x4000)) { printf("VLOC %d (field bit %d) on the raster's line %d (arc %d)\n", cnt, int(m->rd >> 14) & 1, l, arc); bad++; }
					if (vint & 0x80000000u) h0.push_back(cnt);
					if (vint & 0x8000u) h1.push_back(cnt);
					m->a = (0x30004 | 0x400) >> 2; m->wd = vint & 0x80008000u; m->we = 1; tick(); m->we = 0; continue;
				}
				tick();
			}
	auto check = [&](const char *n, int v, std::vector<int> &h) {
		int want = v == 0 ? 1 : v;
		bool ok = h.size() == 3;
		for (int x : h) ok = ok && x == want;
		printf("%s arc %d VLINE %3d: %zu hits at", n, arc, v, h.size());
		for (int x : h) printf(" %d", x);
		printf("  %s\n", ok ? "ok" : "BAD");
		if (!ok) bad++;
	};
	check("VINT0", v0, h0); check("VINT1", v1, h1);
}
int main() {
	m = new Vm2_bda; m->mcfg0 = 0; m->lines = 0;
	run(false, 0, 1); run(false, 17, 0); run(false, 262, 130); run(false, 1, 261); run(false, 248, 21);
	run(true, 0, 1); run(true, 416, 200); run(true, 410, 27);
	printf(bad ? "FAIL %d\n" : "PASS\n", bad);
	return bad != 0;
}
