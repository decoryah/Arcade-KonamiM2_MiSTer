// tb_m2xseek.cpp: rtl/m2_m2x.sv alone, its drive times (seek_on, the OSD's "DVD-ROM seek time") on unless SEEK=0,
// Main's IDE drives modeled on the EXT_BUS (sim/m2boot/fz35_main.h), and a host that makes PACKET reads as a list says (file: "lba count [gap_clocks [op [w32 [err [abort [opt]]]]]]" a line: op the
// opcode in hex, 28 / a8 / be; w32 1: the packet in 32-bit writes; err 1: Main is to answer with ERR; abort 1: 1.5 ms after
// the packet the host writes DEVICE RESET, and the read has no data; opt the option for this read: 0 off, 1 on, 2 on and
// turned off 1.5 ms after the packet; without it SEEK's). NOBE=1: Main without READ CD. Each read: device, features,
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
// (TB_NO_SEEK: a controller without the option's input, as before it, for a comparison with the option off)
#ifdef TB_NO_SEEK
static void set_seek(int) {}
#else
static void set_seek(int v) { top->seek_on = v != 0; }
#endif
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
	if (getenv("NOBE")) fm.opt_be = false;
	const int seek_env = getenv("SEEK") ? atoi(getenv("SEEK")) : 1;
	set_seek(seek_env);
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
		unsigned op = 0x28;
		int w32 = 0, err = 0, abort = 0, opt = -1;
		if (sscanf(line, "%lu %lu %llu %x %d %d %d %d", &lba, &cnt, &gap, &op, &w32, &err, &abort, &opt) < 2) continue;
		if (opt < 0) opt = seek_env != 0;
		idle(gap);
		set_seek(opt);
		wr(6, 0xa0, 1); wr(1, 0, 1); wr(4, 0x00, 1); wr(5, 0x80, 1); wr(7, 0xa0, 1);
		uint8_t st = 0;
		for (int i = 0; i < 1000000; i++) { st = rd8(14); if (!(st & 0x80) && (st & 0x08)) break; idle(POLL); }
		if ((st & 0x88) != 0x08) { printf("FAIL: read %d: no DRQ for the packet (status %02x)\n", n, st); return 1; }
		rd8(7);     // (the status: clears an interrupt of the packet's DRQ)
		uint8_t p[12] = { uint8_t(op), 0, uint8_t(lba >> 24), uint8_t(lba >> 16), uint8_t(lba >> 8), uint8_t(lba) };
		if (op == 0x28) { p[7] = uint8_t(cnt >> 8); p[8] = uint8_t(cnt); }
		else if (op == 0xa8) { p[6] = uint8_t(cnt >> 24); p[7] = uint8_t(cnt >> 16); p[8] = uint8_t(cnt >> 8); p[9] = uint8_t(cnt); }
		else { p[6] = uint8_t(cnt >> 16); p[7] = uint8_t(cnt >> 8); p[8] = uint8_t(cnt); p[9] = 0x10; }
		// (a 32-bit write: the first word at the lower address, each word's first byte in the high byte, as the 16-bit ones)
		if (w32) for (int i = 0; i < 3; i++) wr(0, (p[4 * i] << 24) | (p[4 * i + 1] << 16) | (p[4 * i + 2] << 8) | p[4 * i + 3], 4);
		else for (int i = 0; i < 6; i++) wr(0, (p[2 * i] << 8) | p[2 * i + 1], 2);
		const uint64_t pk = cyc;
		irq_at = 0;
		idle(30);   // (the host's 400 ns before it reads the status, as ATA asks)
		uint64_t notbsy = 0, words = 0;
		int phases = 0, got_err = 0;
		if (opt == 2) { idle(100000); set_seek(0); }
		if (abort)
		{
			idle(100000);
			wr(7, 0x08, 1);
			for (int i = 0; i < 100000000; i++) { st = rd8(14); if (!(st & 0x80)) break; idle(POLL); }
			if (st & 0x80) { printf("FAIL: read %d: BSY stays after DEVICE RESET\n", n); return 1; }
			notbsy = cyc;
			idle(2000000);      // (30 ms: no late interrupt, data or BSY from the dropped answer)
			st = rd8(14);
			if (st & 0x88) { printf("FAIL: read %d: status %02x after DEVICE RESET\n", n, st); fails++; }
		}
		else for (;;)
		{
			for (int i = 0; i < 100000000; i++) { st = rd8(14); if (!(st & 0x80)) break; idle(POLL); }
			if (st & 0x80) { printf("FAIL: read %d: BSY stays\n", n); return 1; }
			if (!notbsy) notbsy = cyc;
			const uint8_t s7 = rd8(7);
			if (!(s7 & 0x08)) { got_err = s7 & 0x01; break; }
			const uint32_t bc = rd8(4) | (rd8(5) << 8);
			for (uint32_t i = 0; i < bc / 4; i++) rdwin();
			words += bc / 2;
			phases++;
		}
		printf("R %d lba %lu cnt %lu pk %llu irq %llu notbsy %llu words %llu phases %d op %02x w32 %d err %d abort %d opt %d\n", n,
			lba, cnt, (unsigned long long)pk, (unsigned long long)irq_at, (unsigned long long)notbsy, (unsigned long long)words,
			phases, op, w32, got_err, abort, opt);
		if (got_err != err) { printf("FAIL: read %d: ERR %d, expected %d\n", n, got_err, err); fails++; }
		if (words != ((err || abort) ? 0 : cnt * 1024)) { printf("FAIL: read %d: %llu words\n", n, (unsigned long long)words); fails++; }
		n++;
	}
	printf("%d reads, %d failures, %llu clocks\n", n, fails, (unsigned long long)cyc);
	top->final();
	delete top;
	return fails ? 1 : 0;
}
