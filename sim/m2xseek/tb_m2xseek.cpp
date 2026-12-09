// tb_m2xseek.cpp: rtl/m2_m2x.sv with M2_FZ35_SEEK alone, Main's IDE drives modeled on the EXT_BUS (sim/m2boot/fz35_main.h),
// and a host that makes PACKET reads as a list says (file: "lba count [gap_clocks]" a line). Each read: device, features,
// byte count, command A0, the packet when DRQ comes, then the data phases. Printed for each read: the clock of the packet's
// last word, of the interrupt's rise, and of the first alternate status read with BSY clear (a poll every POLL clocks).
#include "Vm2_m2x.h"
#include "verilated.h"
#include "../m2boot/fz35_main.h"
#include <cstdio>
#include <cstdlib>
#include <vector>

static Vm2_m2x *top;
static fz35_main fm;
static uint64_t cyc = 0, irq_at = 0;
static bool irq_q = false;
static const int GAP = 4;    // (clocks between the host's accesses: the IDE core counts a data access at its strobe's end)

static void tick()
{
	fm.pre();
	top->clk = 0; top->eval();
	top->clk = 1; top->eval();
	fm.post();
	cyc++;
	if (top->intrq && !irq_q && !irq_at) irq_at = cyc;      // (a read's first interrupt)
	irq_q = top->intrq;
}
static void idle(uint64_t n);
static void wr(int reg, uint32_t v, int size)
{
	top->req = 1; top->we = 1; top->win = 0; top->a = reg * 2; top->size = size; top->wd = v;
	tick();
	top->req = 0; top->we = 0;
	idle(GAP);
}
static uint8_t rd8(int reg)
{
	top->pre = 1; top->pre_a = reg * 2;
	tick();
	top->pre = 0;
	top->req = 1; top->we = 0; top->win = 0; top->a = reg * 2; top->size = 1;
	tick();
	const uint8_t v = uint8_t(top->rd >> 24);
	top->req = 0;
	idle(GAP);
	return v;
}
static uint32_t rdwin()
{
	top->req = 1; top->we = 0; top->win = 1; top->a = 0; top->size = 4;
	tick();
	const uint32_t v = top->rd;
	top->req = 0; top->win = 0;
	idle(GAP);
	return v;
}

static void idle(uint64_t n) { for (uint64_t i = 0; i < n; i++) tick(); }

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	setvbuf(stdout, nullptr, _IOLBF, 0);
	if (argc < 2) { fprintf(stderr, "tb_m2xseek list.txt (DVD=image)\n"); return 1; }
	const int POLL = getenv("POLL") ? atoi(getenv("POLL")) : 16;
	top = new Vm2_m2x;
	fm.ext_ctl = &top->ext_ctl; fm.ext_in = &top->ext_in; fm.ext_oe = &top->ext_oe; fm.ext_out = &top->ext_out;
	fm.now = []() { return double(cyc) / 66666667.0; };
	if (const char *v = getenv("DVD")) fm.cd_path = v;
	if (!fm.open()) return 1;

	top->rst = 1; idle(16); top->rst = 0;
	// the drive's reset answer, then ready
	for (int i = 0; i < 100000 && (rd8(14) & 0xc0) != 0x40; i++) idle(POLL);
	if ((rd8(14) & 0xc0) != 0x40) { printf("FAIL: the drive never became ready\n"); return 1; }

	FILE *f = fopen(argv[1], "r");
	if (!f) { perror(argv[1]); return 1; }
	unsigned long lba, cnt;
	char line[256];
	int n = 0, fails = 0;
	while (fgets(line, sizeof line, f))
	{
		unsigned long long gap = 0;
		if (sscanf(line, "%lu %lu %llu", &lba, &cnt, &gap) < 2) continue;
		idle(gap);
		wr(6, 0xa0, 1); wr(1, 0, 1); wr(4, 0x00, 1); wr(5, 0x80, 1); wr(7, 0xa0, 1);
		uint8_t st = 0;
		for (int i = 0; i < 1000000; i++) { st = rd8(14); if (!(st & 0x80) && (st & 0x08)) break; idle(POLL); }
		if ((st & 0x88) != 0x08) { printf("FAIL: read %d: no DRQ for the packet (status %02x)\n", n, st); return 1; }
		rd8(7);     // (the status: clears an interrupt of the packet's DRQ)
		const uint8_t p[12] = { 0x28, 0, uint8_t(lba >> 24), uint8_t(lba >> 16), uint8_t(lba >> 8), uint8_t(lba), 0,
			uint8_t(cnt >> 8), uint8_t(cnt), 0, 0, 0 };
		for (int i = 0; i < 6; i++) wr(0, (p[2 * i] << 8) | p[2 * i + 1], 2);
		const uint64_t pk = cyc;
		irq_at = 0;
		idle(30);   // (the host's 400 ns before it reads the status, as ATA asks)
		uint64_t notbsy = 0, words = 0;
		int phases = 0;
		for (;;)
		{
			for (int i = 0; i < 100000000; i++) { st = rd8(14); if (!(st & 0x80)) break; idle(POLL); }
			if (st & 0x80) { printf("FAIL: read %d: BSY stays\n", n); return 1; }
			if (!notbsy) notbsy = cyc;
			const uint8_t s7 = rd8(7);
			if (!(s7 & 0x08)) { if (s7 & 0x01) { printf("FAIL: read %d: ERR (status %02x)\n", n, s7); fails++; } break; }
			const uint32_t bc = rd8(4) | (rd8(5) << 8);
			for (uint32_t i = 0; i < bc / 4; i++) rdwin();
			words += bc / 2;
			phases++;
		}
		printf("R %d lba %lu cnt %lu pk %llu irq %llu notbsy %llu words %llu phases %d\n", n, lba, cnt,
			(unsigned long long)pk, (unsigned long long)irq_at, (unsigned long long)notbsy, (unsigned long long)words, phases);
		if (words != cnt * 1024) { printf("FAIL: read %d: %llu words\n", n, (unsigned long long)words); fails++; }
		n++;
	}
	printf("%d reads, %d failures, %llu clocks\n", n, fails, (unsigned long long)cyc);
	top->final();
	delete top;
	return fails ? 1 : 0;
}
