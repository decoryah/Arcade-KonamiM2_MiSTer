// tb_cd: the daemon's CD drive (m2hostd_core + m2lccd.h) against MAME's log of a boot, with a model of the core's CD port
// (PROTOCOL.md version 2) in between and no delay on either way.
//   tb_cd <MAME's M2_LCCD_LOG lines> <the disc's ISO>
// Each command of the log goes in as the core's events at its time; frames tick by the timer the daemon sets; after each
// fill of the status FIFO the "FIFO empty" word goes back, as the OS's driver sends it. Checked: every fill against the
// log's next "sts" line, byte for byte; every block the daemon sends (its header, its 2,048 bytes against the ISO, its
// completion word, the frames in sequence after a seek); and that a fill never comes before a block of the same frame.
// The log was recorded with no seek time: after a SEEK into the data area and PLAY, the first block must come at the
// frame tick the drive's seek time gives (m2lccd::seek_us of the distance, or the retry guard's RETRY_US), and the rest
// of the log then runs that much later. Then a script of seeks and plays checks the seek times and the retry guard
// against numbers worked out by hand from the table, and one checks the Fast setting (its plays at the end: the log and
// the seek script run with it off, the drive's default).
#include "../src/m2hostd_core.h"

#include <cinttypes>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {
struct line { bool cmd; uint64_t clk; std::vector<uint8_t> b; };
std::vector<uint64_t> blk(m2host::BLOCK_BYTES / 8, 0);
std::vector<uint8_t> iso;
uint64_t now_clk = 0;
int errors = 0;
void fail(const char *what, size_t at) { if (errors++ < 10) printf("FAIL at log line %zu, %.6f s: %s\n", at, double(now_clk) / 66666667.0, what); }
}

int main(int argc, char **argv)
{
	if (argc < 3) { fprintf(stderr, "tb_cd <MAME log> <iso>\n"); return 2; }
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
	m.blk_rd = [&](uint32_t o) { return blk[o / 8]; };
	m.blk_wr = [&](uint32_t o, uint64_t v) { blk[o / 8] = v; };
	m.ram_rd8 = [&](uint32_t) { return uint8_t(0); };
	m.now = [&] { return double(now_clk) / 66666667.0; };
	FILE *nul = fopen("/dev/null", "w");
	m2host::host host(m, nul, nul);
	m2host::disc d;
	d.sectors = sectors;
	d.read = [&](uint32_t lba, uint8_t *dst) { memcpy(dst, &iso[size_t(lba) * 2048], 2048); return true; };
	// (every third sector isn't "ready" the first two times it is asked for: its frame has to wait, and nothing else may)
	std::vector<uint8_t> asked(sectors, 0);
	d.ready = [&](uint32_t lba) { return lba % 3 != 0 || ++asked[lba] > 2; };
	host.set_disc(d);
	if (argc > 3) host.cd_log = fopen(argv[3], "w");

	// ---- the port's side ----
	const uint32_t epoch = 1;
	uint16_t head = 0, evn = 0;
	std::vector<uint8_t> fifo;
	std::vector<std::vector<uint8_t>> fills;       // the fills not yet looked at
	uint32_t period = 0, timer_id = 0;
	uint64_t next_tick = 0;
	uint64_t n_blocks = 0, n_fills = 0, n_ticks = 0;
	int64_t expect_frame = -1;                     // the next block's frame (after a seek: unknown until the first)
	bool block_since_event = false, fill_since_event = false;
	// the seek time: where the drive is (the frame after its last block, or a SEEK's target), the last SEEK's distance (from
	// the last frame passed, as the drive counts it), whether one into the data area came since the last PLAY; after such a
	// PLAY the first block is awaited, and the frame ticks it took are checked
	int64_t pos = 150, seek_d = 0;
	bool seeked = false, first_wait = false;
	uint32_t speed = 2;
	uint64_t play_clk = 0, play_log = 0, play_ticks = 0, play_us = 0, offset = 0;
	uint64_t n_seekplays = 0, n_held = 0, seek_clks = 0;
	const auto first_tick = [&](uint64_t us) { const uint64_t f = (us * 75 * speed + 999999) / 1000000; return f ? f : 1; };
	const auto seek_time = [](int64_t d) { return d == 1 ? uint64_t(0) : uint64_t(m2lccd::seek_us(d ? d : -1)); };
	// Fast (the host's set_cd_fast; only in its script at the end): on, at more than 1x, a play's frame timer goes to
	// 750 Hz, FRAME_1X x 75 / 750 clocks, at its 128th block (numbers written here, not taken from m2lccd.h). The blocks
	// since the last PLAY, their clocks, and the block count at the first 750 Hz setting since it (-1: none)
	bool fast_on = false;
	const uint32_t FAST_PERIOD = uint32_t(uint64_t(m2host::FRAME_1X) * 75 / 750);
	uint64_t play_n = 0;
	int64_t fast_at = -1;
	std::vector<uint64_t> play_clks;
	size_t li = 0;
	unsigned ver = 1;
	auto put_head = [&] { blk[m2host::OFF_HEAD / 8] = uint64_t(m2host::MAGIC) << 32 | uint64_t(epoch) << 24 | uint64_t(ver) << 16 | head; };
	auto bcd = [](uint8_t v) { return (v >> 4) * 10 + (v & 15); };
	auto apply = [&]
	{
		while (head != uint16_t(blk[m2host::OFF_TAIL / 8]))
		{
			const uint64_t w = blk[(m2host::OFF_RING + 8 * (head % m2host::RING_N)) / 8];
			head++;
			if (w >> 62 == 3)
			{
				const unsigned sub = unsigned(w >> 58 & 15);
				if (sub == 1)
				{
					if (w >> 55 & 1) fifo.clear();
					const unsigned n = unsigned(w >> 48 & 7);
					for (unsigned k = 0; k < n; k++) fifo.push_back(uint8_t(w >> 8 * k));
					if (fifo.size() > 12) fail("more than 12 bytes in the FIFO", li);
					if (w >> 54 & 1) { fills.push_back(fifo); n_fills++; fill_since_event = true; }
				}
				else if (sub == 2)
				{
					period = uint32_t(w & 0xfffff); timer_id = uint32_t(w >> 32 & 0xff);
					// (a frame every 1 / (75 x speed) s: the log's times then hold for the blocks after the first; with Fast
					// on, at more than 1x, from the play's 128th block 1 / 750 s)
					const bool fast_now = fast_on && speed > 1 && play_n >= 128;
					if (period && period != (fast_now ? FAST_PERIOD : m2host::FRAME_1X / speed))
						fail(fast_now ? "the frame timer's period is not 1 / 750 s past a play's 128th block (Fast)" : "the frame timer's period is not 1 / (75 x speed) s", li);
					if (period == FAST_PERIOD && fast_at < 0) fast_at = int64_t(play_n);
					next_tick = now_clk + period;
				}
				else if (sub == 3)
				{
					if (fill_since_event) fail("a status fill before a block of the same event", li);
					block_since_event = true;
					const uint8_t *b = reinterpret_cast<const uint8_t *>(&blk[(m2host::OFF_SLOT + m2host::SLOT_BYTES * unsigned(w & 7)) / 8]);
					const int64_t frame = (bcd(b[0]) * 60 + bcd(b[1])) * 75 + bcd(b[2]);
					if (b[3] != 1 || memcmp(b, b + 2340, 3) || b[2343] != 0) fail("a block's header or completion word", li);
					if (frame < 150 || frame - 150 >= int64_t(sectors)) fail("a block's frame is off the disc", li);
					else if (memcmp(b + 4, &iso[size_t(frame - 150) * 2048], 2048)) fail("a block's data is not the ISO's sector", li);
					for (int k = 2052; k < 2340; k++) if (b[k]) { fail("a block's ECC bytes are not zero", li); break; }
					if (expect_frame >= 0 && frame != expect_frame) fail("a block's frame is not the one after the last", li);
					expect_frame = frame + 1;
					pos = frame + 1;
					n_blocks++;
					play_n++;
					if (play_clks.size() < 4096) play_clks.push_back(now_clk);
					if (first_wait)
					{
						// the first block after a SEEK and PLAY: at the tick of the seek time by distance, or of the
						// retry guard's minimum; the log's next lines come that much later than recorded (its first
						// block came at the first tick)
						first_wait = false;
						const uint64_t ticks = n_ticks - play_ticks;
						n_seekplays++;
						seek_clks += now_clk - play_clk;
						if (ticks == first_tick(std::max<uint64_t>(play_us, m2lccd::RETRY_US)) && ticks != first_tick(play_us))
						{
							n_held++;
							printf("held by the retry guard: the PLAY before log line %zu, distance %lld\n", li, (long long)seek_d);
						}
						else if (ticks != first_tick(play_us))
						{
							fail("the first block after a SEEK and PLAY is not at the seek time's tick", li);
							printf("  distance %lld: tick %llu, the table's %llu (%llu us)\n", (long long)seek_d, (unsigned long long)ticks,
								(unsigned long long)first_tick(play_us), (unsigned long long)play_us);
						}
						if (now_clk > play_clk + period) offset += now_clk - (play_clk + period);
					}
				}
			}
			put_head();
		}
	};
	auto settle = [&] { for (int i = 0; i < 4; i++) { host.step(); apply(); } };
	auto event = [&](unsigned kind, uint32_t data)
	{
		block_since_event = false; fill_since_event = false;
		blk[(m2host::OFF_EVR + 8 * (evn % m2host::EV_N)) / 8] = uint64_t(kind) << 56 | uint64_t(evn & 0xff) << 48 | data;
		evn++;
		blk[m2host::OFF_EVW / 8] = uint64_t(epoch) << 24 | evn;
		settle();
	};
	// time goes to t: the frames that tick on the way
	auto advance = [&](uint64_t t)
	{
		while (period && next_tick <= t)
		{
			now_clk = next_tick;
			next_tick += period;
			n_ticks++;
			event(2, timer_id);
		}
		if (t > now_clk) now_clk = t;
	};

	// As on the board: the daemon first finds a version 1 core's block; then the port's core is loaded, with
	// the same reset count by chance, and in DDR3 an event count of an older session
	put_head();
	settle();
	ver = 2;
	blk[m2host::OFF_EVW / 8] = uint64_t(epoch) << 24 | 7;
	put_head();
	settle();
	// TB_TIMER_ID: the drive's timer settings counted from there, so that a boot passes 255 (the core's ticks carry 8 bits
	// of the number: on a MiSTer Pi clone, IronBlood's 259th setting got no frames)
	if (const char *t = getenv("TB_TIMER_ID")) host.test_timer_id(uint32_t(strtoul(t, nullptr, 0)));

	for (li = 0; li < log.size() && errors < 10; li++)
	{
		const line &l = log[li];
		if (l.cmd)
		{
			// (a line recorded after the first block of a PLAY after a SEEK: that block comes first, at most 200 ms on)
			if (first_wait && l.clk > play_log + period)
			{
				while (first_wait && period && next_tick <= play_clk + 13333333) advance(next_tick);
				if (first_wait) { fail("no first block within 200 ms of a PLAY after a SEEK", li); first_wait = false; }
			}
			advance(l.clk + offset);
			// (a seek: the blocks start again from its frame)
			if (l.b.size() == 4 && l.b[0] == 0x09)
			{
				expect_frame = -1;
				const int64_t target = int64_t(l.b[1]) << 16 | int64_t(l.b[2]) << 8 | l.b[3];
				seek_d = target - pos + 1;
				pos = target;
				seeked = target >= 150;
			}
			if (l.b.size() == 3 && l.b[0] == 0x04) speed = std::min<uint32_t>(std::max<uint32_t>(l.b[1], 1), 8);
			for (size_t k = 0; k < l.b.size(); k++) { now_clk += 8; event(1, l.b[k]); }
			if (l.b.size() == 2 && l.b[0] == 0x08 && l.b[1] == 0x03 && seeked)
			{
				if (first_wait) fail("a PLAY after a SEEK whose first block did not come before the next one", li);
				first_wait = true; seeked = false;
				play_us = seek_time(seek_d); play_clk = now_clk; play_log = l.clk; play_ticks = n_ticks;
			}
		}
		else
		{
			// the fill MAME delivered here: ours, by now or within 50 ms of frames (and of the seek time still to go)
			const uint64_t limit = std::max(now_clk + 3333333, first_wait ? play_clk + 13333333 + 3333333 : 0);
			while (fills.empty() && period && next_tick <= limit) advance(next_tick);
			if (fills.empty()) { fail("no status fill for MAME's", li); continue; }
			if (fills.front() != l.b)
			{
				fail("a status fill differs from MAME's", li);
				printf("  MAME:"); for (uint8_t x : l.b) printf(" %02x", x);
				printf("\n  ours:"); for (uint8_t x : fills.front()) printf(" %02x", x);
				printf("\n");
			}
			fills.erase(fills.begin());
			now_clk += 20;
			fifo.clear();
			event(1, 0x100);                       // "the status FIFO is empty"
		}
	}
	if (!fills.empty()) fail("status fills MAME's log doesn't have", li);
	if (first_wait) fail("the last PLAY after a SEEK reached no first block", li);
	if (!n_seekplays) fail("no PLAY after a SEEK into the data area (the log checks no seek time)", li);
	printf("%llu PLAYs after a SEEK: their first block at the seek time's tick (%llu held by the retry guard), %.1f ms in all\n",
		(unsigned long long)n_seekplays, (unsigned long long)n_held, double(seek_clks) / 66666.667);

	// ---- a script of seeks and plays at 4x: the frame tick of the first block, against numbers worked out by hand (the
	// table's time in us, ticks = that x 300 / 1,000,000 rounded up; the retry guard's 100 ms = 30 ticks) ----
	if (!errors)
	{
		const size_t at = log.size();
		auto drain = [&] { while (!fills.empty()) { fills.erase(fills.begin()); now_clk += 20; fifo.clear(); event(1, 0x100); } };
		auto cmd = [&](std::vector<uint8_t> b) { for (uint8_t x : b) { now_clk += 8; event(1, x); } drain(); };
		auto wait_ms = [&](double ms) { const uint64_t t = now_clk + uint64_t(ms * 66666.667); while (period && next_tick <= t) { advance(next_tick); drain(); } advance(t); drain(); };
		auto first = [&] { const uint64_t b0 = n_blocks, t0 = n_ticks; cmd({ 0x08, 0x03 }); while (n_blocks == b0 && period && n_ticks - t0 < 200) { advance(next_tick); drain(); } return n_blocks == b0 ? 0 : n_ticks - t0; };
		auto seek = [&](uint32_t f) { expect_frame = -1; cmd({ 0x09, uint8_t(f >> 16), uint8_t(f >> 8), uint8_t(f) }); };
		auto play_on = [&](unsigned n) { const uint64_t b0 = n_blocks, t0 = n_ticks; while (n_blocks < b0 + n && period && n_ticks - t0 < 200) { advance(next_tick); drain(); } };
		auto pause = [&] { cmd({ 0x08, 0x02 }); };
		int n = 0;
		auto check = [&](const char *what, uint64_t got, uint64_t want)
		{
			n++;
			if (got != want) { fail("a first block not at the expected tick", at); printf("  %s: tick %llu, expected %llu\n", what, (unsigned long long)got, (unsigned long long)want); }
		};
		// (d as the drive counts it: the target less the last frame passed. Each play below runs 20 blocks after its first:
		// the drive is then 21 frames on from where the play began; the comments give where it is after the line)
		pause(); speed = 4; cmd({ 0x04, 0x04, 0x00 }); cmd({ 0x06, 0x78, 0x00 });
		seek(5150); first(); play_on(20); pause();                                   // 5171
		wait_ms(50); seek(5171); check("d 1 (no seek)", first(), 1); play_on(20); pause();                          // 5192
		wait_ms(50); seek(5183); check("d -8 into the last play, 50 ms on (guard)", first(), 30); play_on(20); pause();   // 5204
		wait_ms(400); seek(5195); check("d -8 into the last play, 400 ms on (9.02 ms)", first(), 3); play_on(20); pause(); // 5216
		wait_ms(290); seek(5207); check("d -8 into the last play, 290 ms on (guard)", first(), 30); play_on(20); pause();  // 5228
		wait_ms(50); seek(5188); check("d -39, 50 ms on (9.68 ms)", first(), 3); play_on(20); pause();              // 5209
		wait_ms(5); seek(5187); check("d -21 before the last play, 5 ms on (8.78 ms)", first(), 3); play_on(20); pause();  // 5208
		wait_ms(20); seek(5186); check("d -21 before the last play, 20 ms on (guard)", first(), 30); play_on(20); pause(); // 5207
		check("PLAY with no SEEK", first(), 1); play_on(9);                          // playing, 5217
		seek(5170); wait_ms(2); seek(5155);                                          // d -46 stops the play (overrun); d -14
		check("d -14, 2 ms after an overrun stop (guard)", first(), 30); play_on(20); pause();                      // 5176
		wait_ms(50); seek(5168); wait_ms(30); seek(5168);                            // d -7 held; 30 ms on, d 1
		check("a SEEK while a held one waits (the hold's last 70 ms)", first(), 21); play_on(20); pause();          // 5189
		wait_ms(50); seek(12167); check("d 6,979 (42.50 ms)", first(), 13); play_on(20); pause();                   // 12188
		wait_ms(50); seek(1170); check("d -11,017 (50.03 ms)", first(), 16); play_on(20); pause();                  // 1191
		wait_ms(400); seek(1490); check("d 300 (17.70 ms)", first(), 6); play_on(20); pause();                      // 1511
		wait_ms(400); seek(1510); check("d 0, one frame back, 400 ms on (11.15 ms)", first(), 4); pause();
		printf("%d seek times and retry guard cases scripted\n", n);

		// ---- Fast (set_cd_fast): a play of 300 blocks at 4x with the drive's default, then with Fast on plays of 300 and 96
		// blocks at 4x and of 300 at 1x, then one of 300 at 4x with it off again. Checked: in the long play at 4x with it on
		// the 750 Hz setting comes at the 128th block (before it, the period check in apply() wants 1 / (75 x speed) s), the
		// blocks before it 1 / 300 s apart, from it on 1 / 750 s; no 750 Hz setting with the default, in the 96-block play
		// (a stream's read), at 1x, or with it off, and their blocks at the speed's spacing ----
		auto fast_play = [&](uint32_t from, unsigned blocks)
		{
			wait_ms(400); seek(from);
			play_n = 0; fast_at = -1; play_clks.clear();
			const uint64_t t0 = n_ticks;
			cmd({ 0x08, 0x03 });
			while (play_n < blocks && period && n_ticks - t0 < 4000) { advance(next_tick); drain(); }
			pause();
			if (play_n != blocks) fail("a Fast script play did not deliver its blocks", at);
		};
		// (the clocks from block a to block b, a block: play_clks[k - 1] is block k's)
		auto spacing = [&](size_t a, size_t b) { return play_clks.size() >= b ? double(play_clks[b - 1] - play_clks[a - 1]) / double(b - a) : 0.0; };
		int nf = 0;
		auto fcheck = [&](const char *what, double got, double want)
		{
			nf++;
			if (got < want - 1 || got > want + 1) { fail("a Fast script case", at); printf("  %s: %.1f, expected %.1f\n", what, got, want); }
		};
		fast_play(1000, 300);
		fcheck("the drive's default, 4x, 300 blocks: a 750 Hz setting (-1: none)", double(fast_at), -1);
		fcheck("  clocks a block, blocks 2-300", spacing(2, 300), double(m2host::FRAME_1X / 4));
		fast_on = true; host.set_cd_fast(true);
		fast_play(2000, 300);
		fcheck("Fast on, 4x, 300 blocks: the 750 Hz setting at block", double(fast_at), 128);
		fcheck("  clocks a block, blocks 2-128", spacing(2, 128), double(m2host::FRAME_1X / 4));
		fcheck("  clocks a block, blocks 128-300", spacing(128, 300), double(FAST_PERIOD));
		fast_play(4000, 96);
		fcheck("Fast on, 4x, 96 blocks: a 750 Hz setting (-1: none)", double(fast_at), -1);
		fcheck("  clocks a block, blocks 2-96", spacing(2, 96), double(m2host::FRAME_1X / 4));
		cmd({ 0x04, 0x01, 0x00 }); speed = 1;
		fast_play(6000, 300);
		fcheck("Fast on, 1x, 300 blocks: a 750 Hz setting (-1: none)", double(fast_at), -1);
		fcheck("  clocks a block, blocks 2-300", spacing(2, 300), double(m2host::FRAME_1X));
		cmd({ 0x04, 0x04, 0x00 }); speed = 4;
		fast_on = false; host.set_cd_fast(false);
		fast_play(8000, 300);
		fcheck("Fast off, 4x, 300 blocks: a 750 Hz setting (-1: none)", double(fast_at), -1);
		fcheck("  clocks a block, blocks 2-300", spacing(2, 300), double(m2host::FRAME_1X / 4));
		printf("%d Fast cases scripted\n", nf);
	}
	size_t nc = 0, ns = 0;
	for (const line &l : log) (l.cmd ? nc : ns)++;
	if (!host.cd_waits) fail("no frame waited for its sector (the test's disc makes some wait)", li);
	printf("%zu commands, %zu of MAME's status fills compared (%" PRIu64 " made), %" PRIu64 " frames ticked (%" PRIu64 " waited for the disc), %" PRIu64 " blocks checked against the ISO, %" PRIu64 " events lost: %s\n",
		nc, ns, n_fills, n_ticks, host.cd_waits, n_blocks, host.cd_lost, errors ? "FAIL" : "PASS");
	return errors ? 1 : 0;
}
