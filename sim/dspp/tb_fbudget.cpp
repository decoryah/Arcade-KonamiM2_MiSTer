// tb_fbudget.cpp: tb_budget for the fast core (m2_dspp_fast.sv): how many clocks it needs per frame for a real program.
// The program's code (1K words) and data RAM come from the M2 emulator mid-game (dumped by a
// Lua script in the emulator), one hex word per line. The DAC tick comes every clock, so the output
// FIFO always has room: the clocks between two frame writes (0x3D7) are the program's work. No DMA; instead the FIFOs'
// depths can be held at a value (as a model of the DSP in Python does), so that samplers do their work on samples of
// whatever the FIFO RAM holds. Channels 16 and up don't exist in this shell yet: their samplers find nothing.
//
//   tb_fbudget code.txt data.txt [frames] [fifo depth, 0 = leave them empty]
#include "Vm2_dspp_fast.h"
#include "Vm2_dspp_fast___024root.h"
#include "verilated.h"
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <vector>

static Vm2_dspp_fast *t;
#define R t->rootp
#define S(x) R->m2_dspp_fast__DOT__##x
static uint64_t clocks;
static bool mreq;
static int hold;

static void tick()
{
	t->dac_tick = 1;
	t->m_busy = 0;
	t->m_ready = mreq;
	t->m_dout = 0;
	if (hold) for (int i = 0; i < 16; i++) S(depth)[i] = hold;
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
	if (argc < 3) { fprintf(stderr, "tb_fbudget code.txt data.txt [frames] [fifo depth]\n"); return 1; }
	const std::vector<uint16_t> code = load(argv[1], 1024), data = load(argv[2], 0x300);
	const int want = argc > 3 ? atoi(argv[3]) : 2000;
	hold = argc > 4 ? atoi(argv[4]) : 0;
	t = new Vm2_dspp_fast;
	const int h = hold; hold = 0;
	t->rst = 1; for (int i = 0; i < 8; i++) tick(); t->rst = 0; tick();
	for (int i = 0; i < 1024; i++) hw(i * 4, code[i]);
	for (int i = 0; i < 0x300; i++) hw(0x1000 + i * 4, data[i]);
	hold = h;
	hw(0x6070, 1);                              // GWILLING: run

	const int warm = 50;
	std::vector<uint64_t> fc, fo;               // per frame: clocks, instructions taken
	uint64_t last = clocks, ops = 0, words = 0;
	// where the front end's clocks go (after the warm-up)
	uint64_t c_word = 0, c_full = 0, c_branch = 0, c_ser = 0, c_ptr = 0, c_other = 0, c_all = 0;
	int frames = 0;
	while (frames < want + warm)
	{
		const bool frame = S(w_frame);
		const bool take = S(f_take), pw = S(fs) == 1;
		if (take) ops++;
		if (frames >= warm)
		{
			c_all++;
			if (take || pw) { c_word++; words++; }
			else if (S(fs) == 0 && S(f_ser)) c_ser++;
			else if (S(fs) == 0 && S(gwilling) && S(nset) >= uint32_t(S(NS)) ) c_full++;
			else if (S(fs) == 0 && S(gwilling)) c_branch++;
			else if (S(fs) == 3) c_ptr++;
			else c_other++;
		}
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
	printf("frames %zu (after %d warm-up), FIFO depths held at %d: clocks per frame mean %.1f p50 %llu p99 %llu max %llu (the chip's budget ~1496)\n",
	       fc.size(), warm, hold, mean, (unsigned long long)pct(.5), (unsigned long long)pct(.99), (unsigned long long)s.back());
	printf("instructions per frame mean %.1f; code words per frame %.1f; clocks per instruction %.2f, per word %.2f\n",
	       mo, double(words) / fc.size(), mean / mo, mean * fc.size() / words);
	const double f = double(fc.size());
	printf("the front end's clocks per frame: a word taken %.1f; waiting for a free set %.1f, for the sets to empty (a branch) %.1f, "
	       "for everything (PC, frame, AUDLOCK) %.1f, for a pointer %.1f, other %.1f\n",
	       c_word / f, c_full / f, c_branch / f, c_ser / f, c_ptr / f, c_other / f);
	return 0;
}
