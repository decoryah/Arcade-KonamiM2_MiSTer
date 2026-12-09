// tb_cdport: the core's CD port (rtl/m2_cdport.sv in rtl/m2_cde.sv, with rtl/m2_hlink.sv: sim/cdport/cdport_top.sv) and
// the daemon's drive (hps/m2hostd/src/m2hostd_core.cpp, m2lccd.h) together, against MAME's log of a boot.
//   tb_cdport <MAME's M2_LCCD_LOG lines> <the disc's ISO> [seed]
// The bench is the CPU, as the OS's driver uses the drive: each command of the log is written to CD_CMD_WRT byte by byte
// at its time (waiting for CD_CMD_WRT_DONE); on the status interrupt the FIFO is read out and "FIFO empty" sent; before a
// play CD DMA channel 0 is armed with two of four buffers (two not on a word's boundary; one with a count 8 short of the
// block, the bytes after it marked), and on CD_DMA1_DONE the next buffer's address is written, as the OS's sector
// interrupt does. The bench is also the bus (the DMA port and the ATAPI
// drive's port, busy at random, reads answered after a random time) and runs the daemon's host every 300-3,000 clocks.
// Checked: every status fill against the log's next "sts" line, byte for byte; every block that lands (its buffer, its
// header, its 2,048 bytes against the ISO, its completion word, the frames in sequence after a seek, nothing written
// past the count); that the port gets
// no entry while it is busy with one; that as many blocks land as CD_DMA1_DONE were raised.
#include "Vcdport_top.h"
#include "verilated.h"
#include "../../hps/m2hostd/src/m2hostd_core.h"

#include <cinttypes>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <string>
#include <unordered_map>
#include <vector>

namespace {
struct line { bool cmd; uint64_t clk; std::vector<uint8_t> b; };
struct resp { uint64_t due; bool ata; uint64_t d; };

Vcdport_top *top;
std::unordered_map<uint32_t, uint64_t> mem;        // the bus's 64-bit words, by address >> 3
std::vector<uint8_t> iso;
std::deque<resp> resps;
uint64_t clkn = 0, next_host = 0, rng = 0x9e3779b97f4a7c15ull;
m2host::host *host;
int errors = 0;
size_t li = 0;
uint64_t n_dma1 = 0, n_sts = 0, n_entries = 0, n_events = 0, n_ticks = 0, n_local = 0, n_stalls = 0;
bool want_entry = false;                           // the clock of the port's next block entry is wanted (first_entry_clk)
uint64_t first_entry_clk = 0;
const uint32_t BLOCK_BUS = 0x58060000;

uint32_t rnd() { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return uint32_t(rng >> 20); }
void fail(const char *what) { if (errors++ < 10) printf("FAIL at log line %zu, %.6f s: %s\n", li, double(clkn) / 66666667.0, what); }
uint8_t mem8(uint32_t a) { return uint8_t(mem[a >> 3] >> 8 * (a & 7)); }

// one clock, with the register access that is set up; returns the register's read value
uint32_t cycle()
{
	// the bus: one port at most free this clock; one answer at most
	const uint32_t r = rnd();
	top->dma_busy = (r & 3) == 0 || (r & 4) != 0;
	top->sl_busy = (r & 3) == 0 || (r & 4) == 0;
	top->dma_ready = 0; top->sl_ready = 0;
	if (!resps.empty() && resps.front().due <= clkn)
	{
		(resps.front().ata ? top->sl_ready : top->dma_ready) = 1;
		top->dout = resps.front().d;
		resps.pop_front();
	}
	top->clk = 0; top->eval();
	const uint32_t rd = top->rd;
	const uint64_t lat = 2 + (r >> 8) % 12, due = std::max(clkn + lat, resps.empty() ? 0 : resps.back().due + 1);
	if (top->dma_we && !top->dma_busy)
	{
		uint64_t &w = mem[top->dma_a];
		for (int k = 0; k < 8; k++) if (top->dma_be >> k & 1) w = (w & ~(0xffull << 8 * k)) | (top->dma_wd & (0xffull << 8 * k));
	}
	else if (top->dma_rd && !top->dma_busy) resps.push_back({ due, false, mem[top->dma_a] });	if (top->sl_rd && !top->sl_busy) for (uint32_t k = 0; k < 4; k++) resps.push_back({ due + k, true, mem[top->sl_a + k] });
	// what is watched
	if (top->w_cd_v) { n_entries++; if (top->w_cd_busy) fail("an entry for the port while it is busy with one"); }
	if (top->w_cd_v && want_entry && unsigned(top->w_cd_w >> 58 & 15) == 3) { first_entry_clk = clkn; want_entry = false; }
	// (DBG: each entry for the port: a block's slot and the frame in it, a timer setting, a status entry)
	if (top->w_cd_v && getenv("DBG"))
	{
		const uint64_t w = top->w_cd_w;
		const unsigned sub = unsigned(w >> 58 & 15);
		if (sub == 3) { const uint32_t s = BLOCK_BUS + 0x2000 + 0x1000 * unsigned(w & 7); printf("  [%.6f] entry: block, slot %u, frame bytes %02x %02x %02x\n", double(clkn) / 66666667.0, unsigned(w & 7), mem8(s), mem8(s + 1), mem8(s + 2)); }
		else if (sub == 2) printf("  [%.6f] entry: timer period %u, number %u, state %u\n", double(clkn) / 66666667.0, unsigned(w & 0xfffff), unsigned(w >> 32 & 0xff), unsigned(w >> 40 & 0xff));
	}
	if (top->w_i_dma1) n_dma1++;
	if (top->w_i_sts) n_sts++;
	if (top->w_ev_taken) { n_events++; if (top->w_ev_kind == 1) n_ticks++; if (top->w_ev_kind == 2) n_local++; }
	// (DBG: at a command byte 0B, why the port isn't idle, if it isn't)
	static uint64_t why[64];
	static bool dbg = getenv("DBG") != nullptr;
	if (dbg && top->we && top->a == (0x028 >> 2) && (top->wd & 0x1ff) == 0x0b) why[top->w_why]++;
	if (dbg && top->we && top->a == (0x028 >> 2) && top->wd == 0xdeb9) for (int k = 0; k < 64; k++) if (why[k]) printf("  0B written with why = %02x: %" PRIu64 " times\n", k, why[k]);
	top->clk = 1; top->eval();
	top->we = 0; top->re = 0;
	clkn++;
	// the host: every 300-3,000 clocks; one time in 400 it is away for 20 ms (a sector from the SD card, the scheduler)
	if (clkn >= next_host)
	{
		host->step();
		next_host = clkn + 300 + rnd() % 2700;
		if (rnd() % 4000 == 0) { next_host += 1333333; n_stalls++; }
	}
	return rd;
}
void reg_wr(uint32_t off, uint32_t d) { top->a = off >> 2; top->we = 1; top->wd = d; cycle(); for (uint32_t k = rnd() % 6; k; k--) cycle(); }
uint32_t reg_rd(uint32_t off, bool take = false) { top->a = off >> 2; top->re = take; const uint32_t v = cycle(); for (uint32_t k = rnd() % 6; k; k--) cycle(); return v; }
}

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	if (argc < 3) { fprintf(stderr, "tb_cdport <MAME log> <iso> [seed]\n"); return 2; }
	if (argc > 3) rng ^= strtoull(argv[3], nullptr, 0) * 0x2545f4914f6cdd1dull;
	std::vector<line> log;
	{
		FILE *f = fopen(argv[1], "r");
		if (!f) { perror(argv[1]); return 2; }
		char s[512];
		while (fgets(s, sizeof s, f))
		{
			const char *p = strstr(s, "LCCDLOG ");
			if (!p) continue;
			char *q;
			const double t = strtod(p + 8, &q);
			while (*q == ' ') q++;
			line l; l.cmd = !strncmp(q, "cmd", 3); l.clk = uint64_t(t * 66666667.0);
			q += 3;
			for (;;) { char *e; const unsigned long v = strtoul(q, &e, 16); if (e == q) break; l.b.push_back(uint8_t(v)); q = e; }
			log.push_back(l);
		}
		fclose(f);
		f = fopen(argv[2], "rb");
		if (!f) { perror(argv[2]); return 2; }
		fseek(f, 0, SEEK_END); iso.resize(size_t(ftell(f))); fseek(f, 0, SEEK_SET);
		if (fread(iso.data(), 1, iso.size(), f) != iso.size()) return 2;
		fclose(f);
	}
	const uint32_t sectors = uint32_t(iso.size() / 2048);

	m2host::mem m;
	m.blk_rd = [&](uint32_t o) { return mem[(BLOCK_BUS + o) >> 3]; };
	m.blk_wr = [&](uint32_t o, uint64_t v) { mem[(BLOCK_BUS + o) >> 3] = v; };
	m.ram_rd8 = [&](uint32_t a) { return mem8(a); };
	m.now = [&] { return double(clkn) / 66666667.0; };
	FILE *nul = fopen("/dev/null", "w");
	m2host::host h(m, nul, nul);
	host = &h;
	m2host::disc d;
	d.sectors = sectors;
	d.read = [&](uint32_t lba, uint8_t *dst) { memcpy(dst, &iso[size_t(lba) * 2048], 2048); return true; };
	h.set_disc(d);
	if (getenv("DBG")) h.cd_log = stdout;          // (the drive's commands and fills, in the form of MAME's M2_LCCD_LOG)
	mem[(BLOCK_BUS + m2host::OFF_TAIL) >> 3] = 0x0123456789a5ffffull & ~0xffffull;   // (leftovers: they must not count as "a disc is in" or "none")

	top = new Vcdport_top;
	top->rst = 1; top->we = 0; top->re = 0; top->a = 0; top->wd = 0;
	for (int i = 0; i < 8; i++) cycle();
	top->rst = 0;
	for (int i = 0; i < 20000; i++) cycle();
	if (getenv("DBG")) printf("head word %016llx tail %016llx bblock %x intr %d\n", (unsigned long long)mem[(BLOCK_BUS + 8) >> 3], (unsigned long long)mem[(BLOCK_BUS + 0x40) >> 3], reg_rd(0x204), int(top->intr));
	if (reg_rd(0x204) != 0x88) fail("BBLOCK isn't 0x88 with a disc in, once the host has answered");
	reg_wr(0x01c, 0x438);                          // the drive's interrupts on

	// ---- the CPU's side, as the OS's driver ----
	const uint32_t buf[4] = { 0x40004930, 0x40005263, 0x40005b90, 0x400064c5 };
	const uint32_t cnt[4] = { 0x928, 0x928, 0x928, 0x920 };
	auto mark = [&](unsigned i) { for (uint32_t k = cnt[i]; k < 2344 + 8; k++) { uint64_t &w = mem[(buf[i] + k) >> 3]; const int s = 8 * ((buf[i] + k) & 7); w = (w & ~(0xffull << s)) | 0xa5ull << s; } };
	unsigned cur = 0, nxt = 1;
	std::vector<std::vector<uint8_t>> fills;
	uint64_t n_landed = 0, n_fills = 0;
	int64_t expect_frame = -1;
	bool sought = false;
	// the drive's seek time (the log was recorded with none): after a PLAY after a SEEK into the data area, the first block
	// reaches the port some frames later than the log's did (one frame after the PLAY); the log's lines after it then run
	// that many frames later (offset), in step with the frames as before
	bool data_seek = false, first_wait = false;
	uint64_t play_clk = 0, play_log = 0, offset = 0, period = m2host::FRAME_1X / 2, n_seekplays = 0, seek_clks = 0;
	auto first_seen = [&]
	{
		if (!first_wait || want_entry) return;
		first_wait = false;
		n_seekplays++;		seek_clks += first_entry_clk - play_clk;
		const uint64_t frames = (first_entry_clk - play_clk) / period;
		if (frames > 1) offset += (frames - 1) * period;
	};
	int probe = -1;
	uint64_t n_probes = 0;
	bool in_service = false;
	auto bcd = [](uint8_t v) { return (v >> 4) * 10 + (v & 15); };
	auto wait_cmd_done = [&]
	{
		int n = 0;
		while (!(reg_rd(0x018) & 0x20)) if (++n > 1000) { fail("no CD_CMD_WRT_DONE"); break; }
		reg_wr(0x418, 0x20);
	};
	auto service = [&]
	{
		if (in_service) return;
		in_service = true;
		uint32_t st = reg_rd(0x018);
		if (st & 0x400)
		{
			// (the OS's sector interrupt comes 75-300 us after the block: the next block must not be taken before it has
			// written the next buffer's address)
			for (uint32_t k = 5000 + rnd() % 15000; k; k--) cycle();
			st = reg_rd(0x018);
			// a block has landed in the current buffer
			uint8_t b[2344];
			for (uint32_t k = 0; k < 2344; k++) b[k] = mem8(buf[cur] + k);
			const int64_t frame = (bcd(b[0]) * 60 + bcd(b[1])) * 75 + bcd(b[2]);
			if (b[3] != 1 || (cnt[cur] == 2344 && (memcmp(b, b + 2340, 3) || b[2343] != 0))) fail("a landed block's header or completion word");
			for (uint32_t k = cnt[cur]; k < 2344 + 8; k++) if (mem8(buf[cur] + k) != 0xa5) { fail("bytes written past the channel's count"); break; }
			if (frame < 150 || frame - 150 >= int64_t(sectors)) fail("a landed block's frame is off the disc");
			else if (memcmp(b + 4, &iso[size_t(frame - 150) * 2048], 2048)) fail("a landed block's data is not the ISO's sector");
			if (expect_frame >= 0 && frame != expect_frame)
			{
				fail("a landed block's frame is not the one after the last");
				printf("  frame %lld landed in buffer %u, %lld was expected (%" PRIu64 " landed so far, the host away %" PRIu64 " times)\n", (long long)frame, cur, (long long)expect_frame, n_landed, n_stalls);
			}
			expect_frame = frame + 1;
			n_landed++;
			cur = nxt; nxt = (nxt + 1) % 4;
			mark(nxt);
			reg_wr(0x318, buf[nxt]); reg_wr(0x31c, cnt[nxt]);
			reg_wr(0x418, 0x400);
		}
		if (st & 0x08)
		{
			std::vector<uint8_t> f;
			for (;;) { const uint32_t v = reg_rd(0x02c, true); if (!(v & 0x100)) break; f.push_back(uint8_t(v)); if (f.size() > 12) { fail("more than 12 bytes in the status FIFO"); break; } }
			fills.push_back(f); n_fills++;
			reg_wr(0x418, 0x18);
			reg_wr(0x028, 0x180);
			wait_cmd_done();
		}
		in_service = false;
	};
	auto advance = [&](uint64_t t) { while (clkn < t) { cycle(); if (top->intr) service(); } };

	for (li = 0; li < log.size() && errors < 10; li++)
	{
		const line &l = log[li];
		if (l.cmd)
		{
			// (a line recorded after the first block of a PLAY after a SEEK: that block comes first, at most 200 ms on)
			if (first_wait && l.clk > play_log + period)
			{
				while (want_entry && clkn < play_clk + 13333333) { cycle(); if (top->intr) service(); }
				if (want_entry) { fail("no first block within 200 ms of a PLAY after a SEEK"); want_entry = false; first_wait = false; }
				first_seen();
			}
			advance(l.clk + offset);
			first_seen();
			if (l.b.size() == 4 && l.b[0] == 0x09) { sought = true; data_seek = (uint32_t(l.b[1]) << 16 | uint32_t(l.b[2]) << 8 | l.b[3]) >= 150; }
			if (l.b.size() == 3 && l.b[0] == 0x04) period = m2host::FRAME_1X / std::min<uint32_t>(std::max<uint32_t>(l.b[1], 1), 8);
			const bool seek_play = l.b.size() == 2 && l.b[0] == 0x08 && l.b[1] == 0x03 && data_seek;
			if (seek_play)
			{
				if (first_wait) fail("a PLAY after a SEEK whose first block did not come before the next one");				data_seek = false; first_wait = true; want_entry = true; play_log = l.clk;
			}
			if (l.b.size() == 2 && l.b[0] == 0x08 && l.b[1] == 0x03)
			{
				// before a play: the channel armed anew, as the OS's InitPrefetchEngine. (After a seek the frames start
				// again from here, not from the seek's command: blocks made before the seek may land until its answer,
				// which the log's "sts" line before this play has waited for)
				if (sought) { expect_frame = -1; sought = false; }
				reg_wr(0x700, 0xe0); reg_wr(0x300, 0x200); reg_wr(0x700, 0x7ff);
				cur = 0; nxt = 1;
				mark(0); mark(1);
				reg_wr(0x308, buf[0]); reg_wr(0x30c, cnt[0]); reg_wr(0x318, buf[1]); reg_wr(0x31c, cnt[1]);
				reg_wr(0x418, 0x400);
				reg_wr(0x300, 0xe0);
			}
			in_service = true;                     // (the status interrupt is off around a command's bytes, as in SendCmdToDev)
			for (uint8_t x : l.b) { reg_wr(0x028, x); wait_cmd_done(); }
			if (seek_play) play_clk = clkn;
			// One time in four, right behind a seek or a play / pause: "what is your state?" (0B 01), as the boot ROM asks
			// at once after its seek. The answer has to come after the command's own, with the state the command leaves;
			// a port that answered by itself here would give the state of before it.
			probe = -1;
			if ((l.b[0] == 0x09 || l.b[0] == 0x08) && rnd() % 4 == 0)
			{
				probe = l.b[0] == 0x09 ? 2 : l.b[1];
				reg_wr(0x028, 0x0b); wait_cmd_done();
				reg_wr(0x028, 0x01); wait_cmd_done();
				n_probes++;
			}
			in_service = false;
		}
		else
		{
			// (within 50 ms, and of the seek time still to go)
			const uint64_t limit = std::max(clkn + 3333333, first_wait ? play_clk + 13333333 + 3333333 : 0);
			while (fills.empty() && clkn < limit) { cycle(); if (top->intr) service(); }
			first_seen();
			if (fills.empty()) { fail("no status fill for MAME's"); continue; }
			if (fills.front() != l.b)
			{
				fail("a status fill differs from MAME's");
				printf("  MAME:"); for (uint8_t x : l.b) printf(" %02x", x);
				printf("\n  ours:"); for (uint8_t x : fills.front()) printf(" %02x", x);
				printf("\n");
			}
			fills.erase(fills.begin());
			if (probe >= 0)
			{
				// the probe's answer: the next fill, the tag and the state the command left
				const uint64_t lim = clkn + 3333333;
				while (fills.empty() && clkn < lim) { cycle(); if (top->intr) service(); }
				const std::vector<uint8_t> want = { 0x0b, 0x1b, uint8_t(probe) };
				if (fills.empty()) fail("no answer to a state query sent right behind a command");
				else
				{
					if (fills.front() != want)
					{
						fail("the answer to a state query sent right behind a command");
						printf("  wanted: 0b 1b %02x\n  ours:", unsigned(probe)); for (uint8_t x : fills.front()) printf(" %02x", x);
						printf("\n");
					}
					fills.erase(fills.begin());
				}
				probe = -1;
			}
		}
	}
	advance(clkn + 400000);
	first_seen();
	if (first_wait) fail("the last PLAY after a SEEK reached no first block");
	if (getenv("DBG")) { top->a = 0x028 >> 2; top->we = 1; top->wd = 0xdeb9; cycle(); }
	if (!fills.empty()) fail("status fills MAME's log doesn't have");
	if (n_landed != n_dma1) fail("blocks landed and CD_DMA1_DONE raised differ in number");
	if (n_landed < h.cd_blocks * 9 / 10) fail("fewer than nine in ten of the daemon's blocks landed");
	if (h.cd_lost) fail("the daemon lost events");
	if (h.cd_stale) fail("the port answered a state query with a state that wasn't the drive's");
	if (n_local < 100) fail("fewer than 100 state queries were answered by the port");
	if (n_local != h.cd_local) fail("state queries answered by the port, and the daemon's count of them");
	if (!n_seekplays) fail("no PLAY after a SEEK into the data area reached its first block");
	printf("%" PRIu64 " PLAYs after a SEEK, %.1f ms from PLAY to the first block in all\n", n_seekplays, double(seek_clks) / 66666.667);
	size_t nc = 0, ns = 0;
	for (const line &l : log) (l.cmd ? nc : ns)++;
	printf("%zu commands, %zu of MAME's status fills compared (%" PRIu64 " read), %" PRIu64 " events (%" PRIu64 " ticks, %" PRIu64 " state queries answered by the port), "
		"%" PRIu64 " entries for the port, %" PRIu64 " blocks from the daemon, %" PRIu64 " landed and checked against the ISO, the host away %" PRIu64 " times, %" PRIu64 " state queries right behind a command, %" PRIu64 " M clocks: %s\n",
		nc, ns, n_fills, n_events, n_ticks, n_local, n_entries, h.cd_blocks, n_landed, n_stalls, n_probes, clkn / 1000000, errors ? "FAIL" : "PASS");
	delete top;
	return errors ? 1 : 0;
}
