// tb_wtrace.cpp: every write a DSP core's program makes (address, value) and each frame's end, for a real program, to
// stdout: run on m2_dspp and on m2_dspp_fast (run_wtrace.sh), the two outputs must be the same. Both cores FROZEN (the
// clock counter and the noise stay put: they depend on how many clocks an instruction takes), the DAC tick every clock,
// the FIFOs' depths held (tb_fbudget's way), no DMA.
//
//   tb_wtrace code.txt data.txt [frames] [fifo depth]
#include "tb_wtrace_top.h"      // (run_wtrace.sh writes it: the core's headers, VTOP, SIG())
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <vector>

static VTOP *t;
#define R t->rootp
static uint64_t clocks;
static int hold;

static void tick()
{
	t->dac_tick = 1; t->m_busy = 0; t->m_ready = 0; t->m_dout = 0;
	if (hold) for (int i = 0; i < 16; i++) R->SIG(depth)[i] = hold;
	t->eval();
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
	if (argc < 3) { fprintf(stderr, "tb_wtrace code.txt data.txt [frames] [fifo depth]\n"); return 1; }
	const std::vector<uint16_t> code = load(argv[1], 1024), data = load(argv[2], 0x300);
	const int want = argc > 3 ? atoi(argv[3]) : 500;
	const int h = argc > 4 ? atoi(argv[4]) : 0;
	t = new VTOP;
	t->rst = 1; for (int i = 0; i < 8; i++) tick(); t->rst = 0; tick();
	for (int i = 0; i < 1024; i++) hw(i * 4, code[i]);
	for (int i = 0; i < 0x300; i++) hw(0x1000 + i * 4, data[i]);
	hold = h;
	hw(0x6070, 1);
	int frames = 0;
	uint64_t last = clocks;
	while (frames < want)
	{
		t->eval();
		if (R->SIG(p_w))
		{
			printf("%03X %04X\n", unsigned(R->SIG(wa)), unsigned(R->SIG(wv)));
			if (R->SIG(w_frame)) { printf("frame %d: left %04X right %04X\n", frames, unsigned(R->SIG(out0)), unsigned(R->SIG(out1))); frames++; last = clocks; }
		}
		tick();
		if (clocks - last > 200000) { printf("stuck\n"); return 1; }
	}
	return 0;
}
