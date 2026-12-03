// tb_budget.cpp: how many clocks the DSP needs per frame for a real program. The program's code (1K words) and data RAM
// (0x000-0x2FF) come from the M2 emulator mid-game (dumped by a Lua script in the emulator), one
// hex word per line. The DAC tick comes every clock, so the output FIFO always has room and the program never waits for
// it: the clocks between two frame writes (0x3D7) are its work. No DMA (no channel enabled: the input FIFOs read empty,
// which can shorten a sampler's path) and no host accesses while it runs.
//
//   tb_budget code.txt data.txt [frames]
//
// Prints per frame: clocks (mean, percentiles, largest), the clocks the decoder spent in S_OP (an instruction's first
// word; a fetch overlapped with the previous instruction's write isn't counted there), and clocks per S_OP.
#include "Vm2_dspp.h"
#include "Vm2_dspp___024root.h"
#include "verilated.h"
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <vector>

static Vm2_dspp *t;
#define R t->rootp
static uint64_t clocks;
static bool mreq;

static void tick()
{
	t->dac_tick = 1;
	t->m_busy = 0;
	t->m_ready = mreq;
	t->m_dout = 0;
	t->eval();
	mreq = t->m_rd;
	t->clk = 1; t->eval(); t->clk = 0; t->eval();
	clocks++;
}

static void hw(uint32_t off, uint32_t v)
{
	t->pre_a = off >> 2; t->a = off >> 2; t->we = 1; t->wd = v; tick(); t->we = 0; tick();
}

static std::vector<uint16_t> load(const char *path, size_t n)
{
	std::vector<uint16_t> w;
	FILE *f = fopen(path, "r");
	if (!f) { fprintf(stderr, "can't open %s\n", path); exit(1); }
	unsigned v;
	while (w.size() < n && fscanf(f, "%x", &v) == 1) w.push_back(uint16_t(v));
	fclose(f);
	if (w.size() != n) { fprintf(stderr, "%s: %zu words, want %zu\n", path, w.size(), n); exit(1); }
	return w;
}

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	if (argc < 3) { fprintf(stderr, "tb_budget code.txt data.txt [frames]\n"); return 1; }
	const std::vector<uint16_t> code = load(argv[1], 1024), data = load(argv[2], 0x300);
	const int want = argc > 3 ? atoi(argv[3]) : 2000;
	t = new Vm2_dspp;
	t->rst = 1; for (int i = 0; i < 8; i++) tick(); t->rst = 0; tick();
	for (int i = 0; i < 1024; i++) hw(i * 4, code[i]);
	for (int i = 0; i < 0x300; i++) hw(0x1000 + i * 4, data[i]);
	hw(0x6070, 1);                              // GWILLING: run

	const int warm = 50;
	std::vector<uint64_t> fc, fo;               // per frame: clocks, instructions taken
	uint64_t by_state[32] = {};                 // clocks in each decoder state (after the warm-up)
	uint64_t last = clocks, ops = 0;
	int frames = 0;
	while (frames < want + warm)
	{
		const bool frame = R->m2_dspp__DOT__w_frame;
		// an instruction taken this clock: m2_dspp.sv's "if (!hw && (s == S_OP || w_then_op))" with GWILLING
		if (!R->m2_dspp__DOT__hw && (R->m2_dspp__DOT__s == 0 || R->m2_dspp__DOT__w_then_op) && R->m2_dspp__DOT__gwilling) ops++;
		if (frames >= warm) by_state[R->m2_dspp__DOT__s & 31]++;
		tick();
		if (frame)
		{
			if (frames >= warm) { fc.push_back(clocks - last); fo.push_back(ops); }
			last = clocks; ops = 0; frames++;
		}
		if (clocks - last > 200000) { printf("no frame in 200,000 clocks (after %d frames): stuck\n", frames); return 1; }
	}
	std::vector<uint64_t> s = fc;
	std::sort(s.begin(), s.end());
	double mean = 0, mo = 0;
	for (size_t i = 0; i < fc.size(); i++) { mean += fc[i]; mo += fo[i]; }
	mean /= fc.size(); mo /= fo.size();
	auto pct = [&](double p) { return s[std::min(s.size() - 1, size_t(p * s.size()))]; };
	printf("frames %zu (after %d warm-up): clocks per frame mean %.1f p50 %llu p99 %llu max %llu (budget 1512)\n",
	       fc.size(), warm, mean, (unsigned long long)pct(.5), (unsigned long long)pct(.99), (unsigned long long)s.back());
	printf("instructions per frame mean %.1f; clocks per instruction %.2f\n", mo, mean / mo);
	// the names in m2_dspp.sv's st_t order
	static const char *const names[] = { "S_OP", "S_PW", "S_PA", "S_PR", "S_PRD", "S_X", "S_MI", "S_MR", "S_MW", "S_A0", "S_A1",
		"S_A2", "S_A3", "S_A4", "S_A5", "S_A6", "S_A7", "S_A8", "S_A9", "S_W", "S_RN", "S_R", "S_F", "S_O0", "S_O1" };
	uint64_t all = 0;
	for (int i = 0; i < 32; i++) all += by_state[i];
	printf("clocks by state (per frame, share):");
	for (int i = 0; i < 25; i++)
		if (by_state[i]) printf(" %s %.1f (%.0f%%)", names[i], double(by_state[i]) / fc.size(), 100.0 * by_state[i] / all);
	printf("\n");
	return 0;
}
