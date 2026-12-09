// tb_lccd.cpp: the CD drive (rtl/m2_lccd.sv) on the commands of a real boot, against what MAME's drive answered.
//
//   tb_lccd <log> [sectors]
//
// <log>: MAME's error.log with M2_LCCD_LOG lines ("LCCDLOG <time> cmd|sts <bytes>", e.g.
// of fptest's boot). The lines are taken in order: a command's bytes go to
// CD_CMD_WRT at its logged time (a byte every 8 clocks); a status line waits for the drive's packet (its interrupt), reads
// it from CD_STS_RD as the OS does, compares it byte for byte, and sends the "FIFO empty" handshake. [sectors]: the disc's
// size (fptest.iso: 12,298). No DMA is armed, so no sector is written; the frames still go by (and their Q reports).
#include "Vm2_lccd.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <string>
#include <vector>

static Vm2_lccd *t;
static uint64_t clk;
static void tick()
{
	t->clk = 1; t->eval(); t->clk = 0; t->eval();
	clk++;
}

struct line_t { double time; bool cmd; std::vector<uint8_t> b; };

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	if (argc < 2) { fprintf(stderr, "tb_lccd <log> [sectors]\n"); return 2; }
	const unsigned sectors = argc > 2 ? unsigned(atoi(argv[2])) : 12298;
	std::vector<line_t> lines;
	{
		FILE *f = fopen(argv[1], "r");
		if (!f) { perror(argv[1]); return 2; }
		char buf[512];
		while (fgets(buf, sizeof buf, f))
		{
			const char *p = strstr(buf, "LCCDLOG ");
			if (!p) continue;
			line_t l;
			char kind[8];
			int n = 0;
			if (sscanf(p + 8, "%lf %7s%n", &l.time, kind, &n) < 2) continue;
			l.cmd = !strcmp(kind, "cmd");
			const char *q = p + 8 + n;
			unsigned v;
			int k;
			while (sscanf(q, " %x%n", &v, &k) == 1) { l.b.push_back(uint8_t(v)); q += k; }
			lines.push_back(l);
		}
		fclose(f);
	}
	printf("%zu log lines\n", lines.size());

	t = new Vm2_lccd;
	t->rst = 1; t->disc = 0; t->nsect = 0;
	for (int i = 0; i < 4; i++) tick();
	t->rst = 0; t->disc = 1; t->nsect = sectors;
	t->sec_v = 1; t->sec_d = 0; t->bw_taken = 1;
	for (int i = 0; i < 400; i++) tick();         // (the lead-out's MSF is worked out first)

	const double CLK = 66666667.0;
	const double t0 = lines.empty() ? 0.0 : lines[0].time;
	uint64_t base = clk;
	int bad = 0, sts_n = 0, cmd_n = 0;
	bool pending = false;                        // a packet arrived and hasn't been read
	auto run = [&](uint64_t n) {
		for (uint64_t i = 0; i < n; i++)
		{
			tick();
			if (t->i_sts) pending = true;
		}
	};
	for (size_t li = 0; li < lines.size() && bad < 5; li++)
	{
		const line_t &l = lines[li];
		const uint64_t at = base + uint64_t((l.time - t0) * CLK);
		if (l.cmd)
		{
			if (clk < at) run(at - clk);
			for (uint8_t b : l.b)
			{
				t->cmd_we = 1; t->cmd_wd = b; tick(); t->cmd_we = 0;
				if (t->i_sts) pending = true;
				run(7);
			}
			cmd_n++;
		}
		else
		{
			// wait for the packet: at most 50 ms past its logged time
			uint64_t limit = std::max(at, clk) + uint64_t(0.05 * CLK);
			while (!pending && clk < limit) run(1);
			if (!pending)
			{
				printf("line %zu (%.6f s): no packet (expected", li, l.time);
				for (uint8_t b : l.b) printf(" %02x", b);
				printf(")\n");
				bad++;
				continue;
			}
			pending = false;
			std::vector<uint8_t> got;
			for (;;)
			{
				t->eval();
				const uint32_t v = t->sts_rd;
				if (!(v & 0x100)) break;
				got.push_back(uint8_t(v));
				t->sts_re = 1; tick(); t->sts_re = 0;
				if (got.size() > 16) break;
			}
			sts_n++;
			if (got != l.b)
			{
				printf("line %zu (%.6f s, packet %d): drive", li, l.time, sts_n);
				for (uint8_t b : got) printf(" %02x", b);
				printf(", MAME");
				for (uint8_t b : l.b) printf(" %02x", b);
				printf("\n");
				bad++;
			}
			// the OS: "FIFO empty"
			run(20);
			t->cmd_we = 1; t->cmd_wd = 0x100; tick(); t->cmd_we = 0;
		}
	}
	printf("%d commands sent, %d packets compared, %d differences (stopped at 5)\n", cmd_n, sts_n, bad);
	printf(bad ? "FAIL\n" : "PASS\n");
	return bad ? 1 : 0;
}
