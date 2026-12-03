// tb_stubs: the register stubs' table (m2_stubs, in rtl/m2_boot.sv) against two models: the table as it is meant (256
// places, an address's fold picks one, the newer address takes a place over) and an exact one (every word kept).
//
//   tb_stubs [accesses a phase, default 300000] [seed]
//
// Accesses as the machine makes them: the address a clock early (na), then the access (req, pa, keep, size, wdata), with
// gaps of 0 (the next one's address in the clock of this one's access) to 3 clocks, bytes, halves and words, reads and
// kept writes and writes that aren't kept; resets in between (after one, no access until clr falls: everything reads 0).
// Phase 1: 40 addresses all over the 32 bits whose folds differ: the table must be exact. Phase 2: 3000 addresses, so
// places are shared: the table must be the first model; how often that is not the exact word is reported.
#include "Vm2_stubs.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <map>
#include <vector>

static uint32_t rs = 1;
static uint32_t rn() { rs ^= rs << 13; rs ^= rs >> 17; rs ^= rs << 5; return rs; }
static unsigned fold(uint32_t a) { uint32_t w = a >> 2; return (w ^ (w >> 8) ^ (w >> 16) ^ (w >> 24)) & 0xff; }

struct Ent { bool used; uint32_t tag, word; };
static Ent tab[256];
static std::map<uint32_t, uint32_t> exact;

static uint32_t put(uint32_t was, unsigned off, unsigned n, uint64_t wd)
{
	for (unsigned j = 0; j < n && off + j < 4; j++)
	{
		unsigned sh = 8 * (3 - (off + j));
		was = (was & ~(0xffu << sh)) | (uint32_t((wd >> (8 * (n - 1 - j))) & 0xff) << sh);
	}
	return was;
}

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	long per = argc > 1 ? atol(argv[1]) : 300000;
	if (argc > 2) rs = (uint32_t)atol(argv[2]) | 1;
	Vm2_stubs *t = new Vm2_stubs;
	long errors = 0, notexact = 0, checks = 0, resets = 0, clocks = 0;
	auto tick = [&]() { t->clk = 0; t->eval(); t->clk = 1; t->eval(); clocks++; };
	auto reset = [&]() {
		t->rst = 1; t->req = 0; for (int i = 0; i < 3; i++) tick();
		t->rst = 0;
		int n = 0;
		t->eval();
		while (t->clr) { tick(); n++; t->eval(); }
		if (n != 256) { printf("clr lasted %d clocks\n", n); errors++; }
		for (auto &e : tab) e.used = false;
		exact.clear();
		resets++;
	};
	for (int phase = 1; phase <= 2; phase++)
	{
		std::vector<uint32_t> addrs;
		if (phase == 1)
		{
			bool seen[256] = { false };
			while (addrs.size() < 40) { uint32_t a = rn() & ~3u; if (!seen[fold(a)]) { seen[fold(a)] = true; addrs.push_back(a); } }
		}
		else
			for (int i = 0; i < 3000; i++) addrs.push_back((rn() & 0x3f000ffc) | ((rn() & 3) << 16));
		reset();
		long pe = notexact;
		// the access in its second clock (valid), and the next one's first
		bool have = false; uint32_t pa = 0; bool we = false, keep = false; unsigned size = 4; uint64_t wd = 0;
		int gap = 0;
		long next_reset = 10000;
		for (long done = 0; done < per; )
		{
			// (a reset every 20,000 accesses of phase 1: no new access is chosen, the one under way is made, then the reset)
			if (phase == 1 && done >= next_reset)
			{
				if (!have) { reset(); next_reset += 20000; gap = 0; continue; }
				gap = 1;
			}
			// this clock: the access chosen a clock ago is made
			t->req = have;
			t->pa = pa; t->keep = have && we && keep; t->size = size; t->wdata = wd;
			// and the next one's address is taken, or not
			bool choose = gap == 0;
			uint32_t npa = 0;
			unsigned nsz = 4;
			if (choose)
			{
				npa = addrs[rn() % addrs.size()];
				nsz = (rn() % 3 == 0) ? 4 : (rn() & 1) ? 2 : 1;
				npa |= nsz == 4 ? 0 : nsz == 2 ? (rn() & 2) : (rn() & 3);
				t->na = npa >> 2;
			}
			else t->na = rn() >> 2;
			t->eval();
			if (have)
			{
				uint32_t a = pa & ~3u;
				const Ent &e = tab[fold(a)];
				uint32_t want = e.used && e.tag == a ? e.word : 0;
				uint32_t ex = exact.count(a) ? exact[a] : 0;
				checks++;
				if (t->d != want)
				{
					if (errors < 10) printf("clock %ld: %08x reads %08x, the table model %08x\n", clocks, pa, (unsigned)t->d, want);
					errors++;
				}
				if (want != ex) notexact++;
				if (we && keep)
				{
					tab[fold(a)] = { true, a, put(want, pa & 3, size, wd) };
					exact[a] = put(ex, pa & 3, size, wd);
				}
				done++;
			}
			tick();
			have = choose;
			if (choose)
			{
				pa = npa; size = nsz;
				we = (rn() & 3) != 0; keep = (rn() & 7) != 0;
				wd = ((uint64_t)rn() << 32 | rn()) & (size == 4 ? 0xffffffffull : size == 2 ? 0xffffull : 0xffull);
				gap = (rn() & 1) ? 0 : rn() & 3;
			}
			else gap--;
		}
		printf("phase %d: %ld accesses, %zu addresses, %zu kept; the table not the exact word %ld times\n", phase, per, addrs.size(),
		       exact.size(), notexact - pe);
		if (phase == 1 && notexact != pe) { printf("phase 1 must be exact\n"); errors++; }
	}
	printf("%s: %ld checks, %ld errors, %ld resets, %ld clocks\n", errors ? "FAIL" : "PASS", checks, errors, resets, clocks);
	delete t;
	return errors ? 1 : 0;
}
