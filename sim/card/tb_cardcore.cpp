// tb_cardcore: the storage card in the core (rtl/m2_card.sv behind the real CDE's MicroSlot registers, rtl/m2_cde.sv)
// against a reference model of the card (sim/card/ref/m2_card.cpp, linked in). The CPU side writes
// the MicroSlot words as the OS driver does (devices/operator/microslot.c: status read, word; for input, STATUS polled
// for INFULL, then RWS read); every byte the core's card gives is compared with the reference's answer to the same words
// (the reference's answers queue as the CDE's input FIFO did, emptied by a word to RWS or WO or a port RESET). The SD side
// is a model of Main serving hps_io's image slot (requests acknowledged after a random wait, bytes written into the core's
// buffer / read out of it), its file compared with the reference's file at the end of each scenario.
// The image is in DDR3 (without M2_CARD_M10K): a model of the bus's DMA port (requests taken after random waits, now and then a
// long one as a CD block's; reads answered in order after 20-80 clocks) holds it, and is checked against the SD file too.
//   tb_cardcore <scratch folder> <blank.bin> <FIRST_CLKS> <NEXT_CLKS>
#include "Vcardbench_top.h"
#include "verilated.h"
#include "m2_card.h"

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <deque>
#include <string>
#include <vector>

namespace {
Vcardbench_top *t;
uint64_t clk = 0;
int errors = 0;
uint64_t bytes_checked = 0, words_sent = 0, statuses_checked = 0;
int FIRST = 0, NEXT = 0;
uint64_t outfull_waits = 0, outfull_max = 0;
uint32_t rng_s = 12345;
uint32_t rng() { rng_s = rng_s * 1103515245u + 12345u; return rng_s >> 8; }

void fail(const char *what, long a = -1, long b = -1)
{
	if (++errors <= 40) printf("FAIL @%llu: %s (%ld, %ld)\n", (unsigned long long)clk, what, a, b);
}

#ifndef M2_CARD_M10K
const int REQ = 1024;                   // a request's bytes (sd_blk_cnt 1: 2 blocks)
#else
const int REQ = 16384;                  // (sd_blk_cnt 31: 32 blocks)
#endif
// ---- Main's side of the card's image slot ----------------------------------------------------------------------------
struct sdmodel
{
	std::vector<uint8_t> file;      // the file on the SD card (empty: not there yet / size 0)
	int st = 0, wait = 0, i = 0, sub = 0;
	bool wr = false;
	uint32_t lba = 0;
	uint64_t last_act = 0;
	int requests_r = 0, requests_w = 0;
	void step()
	{
		t->sd_buff_wr = 0;
		switch (st)
		{
			case 0:     // idle: a request, then a while before Main gets to it
				if (t->sd_rd || t->sd_wr) { wr = t->sd_wr; lba = t->sd_lba; wait = 50 + rng() % 400; st = 1; last_act = clk; }
				break;
			case 1:
				if (--wait == 0)
				{
					t->sd_ack = 1; i = 0; sub = 0; st = 2;
					if (wr) { requests_w++; if (file.size() < 0x20000) file.resize(0x20000, 0); }
					else requests_r++;
				}
				break;
			case 2:     // the request's bytes, one every 4 clocks
				last_act = clk;
				if (!wr)
				{
					if (sub == 0) { t->sd_buff_addr = i; t->sd_buff_dout = file[lba * 512 + i]; t->sd_buff_wr = 1; }
				}
				else
				{
					if (sub == 0) t->sd_buff_addr = i;
					if (sub == 3) file[lba * 512 + i] = t->sd_buff_din;
				}
				if (++sub == 4) { sub = 0; if (++i == REQ) { st = 3; wait = 20; } }
				break;
			case 3:
				if (--wait == 0) { t->sd_ack = 0; st = 4; wait = 30; }
				break;
			case 4:
				if (--wait == 0) st = 0;
				break;
		}
	}
} sd;

#ifndef M2_CARD_M10K
// ---- DDR3 behind the bus's DMA port: the card's two 64 KB pieces (bus 0x58050000, 0x58070000) --------------------------
struct ddrmodel
{
	std::vector<uint8_t> mem = std::vector<uint8_t>(0x30000, 0x5a);   // bus 0x58050000 + (0x58060000 + is the link's)
	struct rdq { uint64_t d; uint64_t at; };
	std::deque<rdq> q;
	int hold = 0;                       // a long busy (another client's burst)
	bool take = false, rdy = false;
	uint32_t a = 0; bool rd = false, we = false; uint64_t wdv = 0; uint8_t be = 0;
	uint64_t reads = 0, writes = 0, outside = 0;
	long off(uint32_t a8)
	{
		const uint32_t b = a8 * 8;
		if (b >= 0x58050000u && b < 0x58060000u) return b - 0x58050000u;
		if (b >= 0x58070000u && b < 0x58080000u) return b - 0x58050000u;
		return -1;
	}
	void pre()  // the clock's inputs, from the card's outputs
	{
		rd = t->m_rd; we = t->m_we; a = t->m_a; wdv = t->m_wd; be = t->m_be;
		if (hold > 0) hold--;
		else if (rng() % 6000 == 0) hold = 2000 + rng() % 3000;
		take = (rd || we) && hold == 0 && rng() % 3 != 0;
		t->m_taken = take;
		rdy = !q.empty() && q.front().at <= clk;
		t->m_ready = rdy;
		t->m_dout = rdy ? q.front().d : 0x0123456789abcdefull;
	}
	void post()
	{
		if (rdy) q.pop_front();
		if (!take) return;
		const long o = off(a);
		if (o < 0) { outside++; fail("a DMA request outside the card's DDR3", (long)a * 8); return; }
		if (we)
		{
			writes++;
			for (int i = 0; i < 8; i++) if (be >> i & 1) mem[o + i] = uint8_t(wdv >> 8 * i);
		}
		else
		{
			reads++;
			uint64_t d = 0;
			for (int i = 0; i < 8; i++) d |= uint64_t(mem[o + i]) << 8 * i;
			q.push_back({ d, clk + 20 + rng() % 60 });
		}
	}
	std::vector<uint8_t> image() const
	{
		std::vector<uint8_t> m(mem.begin(), mem.begin() + 0x10000);
		m.insert(m.end(), mem.begin() + 0x20000, mem.begin() + 0x30000);
		return m;
	}
} ddr;
#endif

void edge()
{
	t->clk = 0; t->eval();
#ifndef M2_CARD_M10K
	ddr.pre(); t->eval();
#endif
	t->clk = 1; t->eval();
	clk++;
#ifndef M2_CARD_M10K
	ddr.post();
#endif
}

void tick()
{
	edge();
	t->we = 0; t->re = 0; t->mounted = 0;
	sd.step();
}
void idle(int n) { while (n-- > 0) tick(); }

const uint32_t RWS = 0x290, WOB = 0x298, WO = 0x29c, STATUS = 0x2a0;
bool busy_at_read = false;              // the card's busy in the clock a register read took its value
void cpu_write(uint32_t addr, uint32_t v)
{
	t->a = addr >> 2; t->we = 1; t->wd = v;
	edge();
	t->we = 0; t->mounted = 0; sd.step();
	idle(2 + rng() % 10);
}
uint32_t cpu_read(uint32_t addr)
{
	t->a = addr >> 2; t->re = 1;
	t->clk = 0; t->eval();
	const uint32_t v = t->rd;
	busy_at_read = t->busy;
	edge();
	t->re = 0; t->mounted = 0; sd.step();
	idle(2 + rng() % 10);
	return v;
}

// ---- the reference, and the slot's state as the old core showed it ---------------------------------------------------
m2card::card *ref = nullptr;            // null: no card (nothing answers)
std::deque<uint8_t> exp_q;
bool m_sel = false, m_new = true;       // CDE m2_cde.sv (before M2_CARD_CORE): ms_sel, ms_new
bool present = false;
// a card swap while the M2 runs: hot while the new image loads (the slot empty); in the first status read after the card's
// busy has ended, the new card (hot_ref) is in, new (ATTN), and the reference becomes it, selected as the port is
bool hot = false;
m2card::card *hot_ref = nullptr;
uint64_t hot_empty = 0;
uint64_t last_word_clk = 0, last_pop_clk = 0;
std::vector<uint64_t> first_lat, next_lat;

uint32_t status()
{
	const uint32_t s = cpu_read(STATUS);
	statuses_checked++;
	if (hot && !busy_at_read)
	{
		hot = false; present = true; m_new = true; exp_q.clear();
		ref = hot_ref;
		ref->power_on();
		std::vector<uint8_t> out;
		if (m_sel) ref->word(3, 0x40, out);
	}
	if (hot) { present = false; hot_empty++; }
	const bool cardless = !(present && m_sel), attn = present && m_sel && m_new;
	if (bool(s & 8) != cardless) fail("CARDLESS", s, cardless);
	if (bool(s & 0x10) != attn) fail("ATTN", s, attn);
#ifdef M2_CARD_M10K
	if (s & 0x40) fail("OUTFULL set", s);
#endif
	return s;
}

void word(unsigned reg, uint8_t v)
{
	// (the OS reads STATUS before each word: the state before this word; while OUTFULL it waits, microslot.c)
	{
		uint64_t n = 0;
		while (status() & 0x40) { n++; if (n > 100000) { fail("OUTFULL stuck"); break; } }
		if (n) { outfull_waits++; outfull_max = std::max(outfull_max, n); }
	}
	if (reg == 0 || reg == 3) exp_q.clear();
	if (reg == 0) m_sel = false;
	if (reg == 3)
	{
		if ((v & 0xf3) == 0x40) m_sel = (v >> 2 & 3) == 0;
		else if (m_sel && v == 0xa0) m_new = false;
	}
	if (ref)
	{
		std::vector<uint8_t> out;
		ref->word(reg, v, out);
		for (uint8_t b : out) exp_q.push_back(b);
	}
	cpu_write(RWS + 4 * reg, v);
	last_word_clk = clk;
	words_sent++;
}

void port_reset()
{
	exp_q.clear();
	if (ref) ref->port_reset();
	const uint32_t s = status() & 3;
	cpu_write(STATUS, s | 4);
	cpu_write(STATUS, s);
}

// n bytes as the OS reads them: STATUS polled for INFULL, then RWS; each compared with the reference's
void get(int n)
{
	for (int k = 0; k < n; k++)
	{
		uint64_t t0 = clk;
		bool got = false;
		for (int p = 0; p < 20000 && !got; p++) got = status() & 0x20;
		if (!got) { fail("no INFULL", k, n); return; }
		const uint64_t lat = clk - (k == 0 ? last_word_clk : last_pop_clk);
		(k == 0 ? first_lat : next_lat).push_back(lat);
		(void)t0;
		const uint32_t v = cpu_read(RWS);
		last_pop_clk = clk;
		if (v & 0xffffff00) fail("RWS bits 31:8", v);
		if (exp_q.empty()) { fail("a byte the reference didn't give", v & 0xff); continue; }
		if ((v & 0xff) != exp_q.front()) fail("byte differs", v & 0xff, exp_q.front());
		exp_q.pop_front();
		bytes_checked++;
	}
}

// nothing more comes (the reference has nothing more either)
void none_more()
{
	if (!exp_q.empty()) fail("the reference has bytes left", exp_q.size());
	idle(40 + FIRST + NEXT);
	if (status() & 0x20) fail("INFULL with nothing to give");
}

// ---- the OS's operations (microslot.c, storagecard.c) ------------------------------------------------------------------
void os_select(int slot = 0) { word(0, 0); word(3, 0x40 | slot << 2); idle(2000); word(3, 0x40 | slot << 2); }
void cmd(uint8_t op, uint32_t a, uint32_t len)
{
	const uint8_t b[6] = { op, uint8_t(a >> 16), uint8_t(a >> 8), uint8_t(a), uint8_t((len - 1) >> 8), uint8_t(len - 1) };
	for (uint8_t x : b) word(2, x);
}
void os_read(uint32_t a, uint32_t len) { cmd(0x00, a, len); get(len); none_more(); }
void os_readcfg(uint32_t a, uint32_t len) { cmd(0x01, a, len); get(len); none_more(); }
void os_write(uint32_t a, const std::vector<uint8_t> &d) { cmd(0x80, a, d.size()); for (uint8_t x : d) word(2, x); }
void os_identify() { word(3, 0x80); get(1); none_more(); }
void os_attn() { word(3, 0xa0); get(1); none_more(); }
void os_ping()
{
	port_reset();
	for (int s = 0; s < 4; s++)
	{
		word(0, 0); word(3, 0x40 | s << 2); idle(2000); word(3, 0x40 | s << 2);
		if (!(status() & 8)) os_identify();
	}
}
std::vector<uint8_t> sector(uint8_t seed, int n = 128)
{
	std::vector<uint8_t> d(n);
	for (int i = 0; i < n; i++) d[i] = uint8_t(seed * 37 + i * 11 + (rng() & 3));
	return d;
}

std::vector<uint8_t> readfile(const std::string &p)
{
	std::vector<uint8_t> b;
	FILE *f = fopen(p.c_str(), "rb");
	if (!f) return b;
	b.resize(0x20000);
	if (fread(b.data(), 1, b.size(), f) != b.size()) b.clear();
	fclose(f);
	return b;
}
void writefile(const std::string &p, const std::vector<uint8_t> &b)
{
	FILE *f = fopen(p.c_str(), "wb");
	fwrite(b.data(), 1, b.size(), f);
	fclose(f);
}

// the M2's reset (the card's power-on), with or without the OSD's "card in"
void m2_reset(bool opt = true)
{
	t->opt_in = opt; t->rst = 1; idle(5); t->rst = 0; idle(5);
	m_sel = false; m_new = true; exp_q.clear();
	if (ref) ref->power_on();
}

// Main mounts the card's image: size 0 (a new save) or the file's
void mount(bool readonly = false)
{
	t->size = sd.file.size(); t->readonly = readonly; t->mounted = 1;
	t->rst = 1;                                         // (a download: the machine in reset)
	edge(); t->mounted = 0; sd.step();
	idle(5);
	uint64_t n = 0;
	while (t->busy && n < 20000000) { tick(); n++; }
	if (t->busy) fail("still busy after loading");
	t->rst = 0;
	idle(5);
	printf("  mounted %zu bytes: busy for %llu clocks\n", sd.file.size(), (unsigned long long)n);
}

// write-backs done: no SD request for a while
void settle(uint64_t quiet)
{
	uint64_t n = 0;
	const uint64_t c0 = clk;
	while (clk - c0 < quiet || clk - sd.last_act < quiet || sd.st != 0) { tick(); if (++n > 200000000) { fail("settle: never quiet"); return; } }
}

// the reference card's memory: its whole 128 KB through its own READ (two of 64 KB), straight to the model (the core
// doesn't see these words); leaves the reference selected, as the bench has the core before each compare
std::vector<uint8_t> ref_mem()
{
	std::vector<uint8_t> out;
	ref->word(0, 0, out); ref->word(3, 0x40, out); out.clear();
	for (uint32_t a : { 0u, 0x10000u })
	{
		const uint8_t b[6] = { 0x00, uint8_t(a >> 16), uint8_t(a >> 8), uint8_t(a), 0xff, 0xff };
		for (uint8_t x : b) ref->word(2, x, out);
	}
	return out;
}

// the SD file (what the core wrote back) against the reference's memory (must be equal) and its file (the reference
// writes its file only when a WRITE's last byte comes: a WRITE cut short leaves its bytes in its memory, not its file)
void compare_file(const std::string &refpath, const char *what)
{
	const std::vector<uint8_t> r = readfile(refpath), m = ref_mem();
	if (r.size() != 0x20000 || m.size() != 0x20000) { fail("reference file / memory missing"); return; }
	if (sd.file.size() != 0x20000) { fail("the SD file isn't 128 KB", sd.file.size()); return; }
	int diff = 0, fdiff = 0;
	for (size_t i = 0; i < m.size(); i++)
	{
		if (m[i] != sd.file[i]) { if (diff < 5) printf("    differs at %05zx: core %02x reference %02x\n", i, sd.file[i], m[i]); diff++; }
		if (r[i] != sd.file[i]) { if (fdiff < 3) printf("    (the reference's file at %05zx: %02x, the core's %02x)\n", i, r[i], sd.file[i]); fdiff++; }
	}
	printf("  %s: the SD file against the reference's memory: %d bytes differ (against its file: %d)\n", what, diff, fdiff);
	if (diff) fail("file differs", diff);
#ifndef M2_CARD_M10K
	const std::vector<uint8_t> d = ddr.image();
	int ddiff = 0;
	for (size_t i = 0; i < m.size(); i++) if (d[i] != m[i]) ddiff++;
	printf("  %s: the card's DDR3 against the reference's memory: %d bytes differ\n", what, ddiff);
	if (ddiff) fail("DDR3 differs", ddiff);
#endif
}

void osd_pulse() { t->osd = 1; idle(3); t->osd = 0; }
}

int main(int argc, char **argv)
{
	if (argc < 5) { printf("tb_cardcore <dir> <blank.bin> <FIRST> <NEXT>\n"); return 2; }
	const std::string dir = argv[1];
	FIRST = atoi(argv[3]); NEXT = atoi(argv[4]);
	const std::vector<uint8_t> blank = readfile(argv[2]);
	if (blank.size() != 0x20000) { printf("no blank.bin\n"); return 2; }
	const uint64_t QUIET = 200000;
	Verilated::commandArgs(argc, argv);
	t = new Vcardbench_top;
	t->opt_in = 1; t->rst = 1; t->osd = 0; t->sd_ack = 0; t->sd_buff_wr = 0; t->mounted = 0;
	idle(10); t->rst = 0; idle(10);
	FILE *log = fopen((dir + "/ref.log").c_str(), "w");
	const std::string rp = dir + "/ref.sav";

	// 1. no card at all (nothing mounted): CARDLESS; SELECT, IDENTIFY, a READ get nothing
	printf("1. no image mounted\n");
	present = false; ref = nullptr;
	os_ping(); os_select(); word(3, 0x80); cmd(0x00, 0, 16); none_more();

	// 2. a new card as Main makes it (an empty file picked: formatted by Main, the blank image of m2_card_blank.h): loaded;
	// not written back while the M2 hasn't written it
	printf("2. a new card from Main (the formatted blank card, 128 KB)\n");
	writefile(rp, blank);
	m2card::card r2;
	r2.open(rp, log);
	ref = &r2; present = true;
	sd.file = blank;
	mount();
	m2_reset();
	settle(QUIET);
	if (sd.requests_w != 0) fail("written back without the OSD", sd.requests_w);
	else printf("  nothing written before the OSD opens\n");
	osd_pulse(); settle(QUIET);
	if (sd.requests_w != 0) fail("written back with nothing changed", sd.requests_w);
	else printf("  the OSD, nothing written: no write-back\n");
	compare_file(rp, "new card, as loaded");
	if (sd.file != blank) fail("the new card isn't the blank image (m2_card_blank.h)");
	else printf("  the card is the blank image, md5 59a93a2d... (m2_card_blank.h)\n");

	// 3. dipir and the ping: ATTN, ATTENREG, IDENTIFY, READCONFIG of the ROM and of the tiny volume
	printf("3. dipir's look and the ping\n");
	os_select();
	if (!(status() & 0x10)) fail("no ATTN after power-on");
	os_attn();
	os_attn();                                          // (0x00 the second time)
	os_identify();
	os_readcfg(0, 5); os_readcfg(0, 256); os_readcfg(0x800000, 0x70); os_readcfg(0x800000, 256); os_readcfg(0x7ffff0, 40);
	os_ping(); os_ping();

	// 4. tb_card.cpp's sequence: two sectors, then a third; read back
	printf("4. tb_card's sectors\n");
	{
		auto ws = [&](uint32_t a, uint8_t fill) { std::vector<uint8_t> d(128); for (int i = 0; i < 128; i++) d[i] = uint8_t(fill + i); word(3, 0x40); os_write(a, d); word(0, 0); };
		ws(0x1000, 0x11); ws(0x1080, 0x22); ws(0x2000, 0x33);
		os_select(); os_read(0x1000, 256); os_read(0x2000, 128);
	}

	// 5. a save's shape (as IMSA saves): 64 one-sector writes each verified, 32 other reads, a ping now
	// and then; a write-back triggered by the OSD in the middle of a sector's data
	printf("5. a save: 64 writes + 64 verifies + 32 reads, pings, a write-back mid-command\n");
	{
		int reads = 0, writes = 0;
		for (int k = 0; k < 64; k++)
		{
			if (k % 10 == 0) os_ping();
			os_select();
			const uint32_t a = 0x4000 + 0x80 * ((k * 7) % 200);
			const std::vector<uint8_t> d = sector(uint8_t(k));
			cmd(0x80, a, 128);
			for (int i = 0; i < 128; i++) { word(2, d[i]); if (k == 20 && i == 60) osd_pulse(); }
			writes++;
			os_read(a, 128); reads++;           // the verify
			if (k % 2 == 0) { os_read((rng() % 0x1f00) * 0x10, 1 + rng() % 300); reads++; }
		}
		printf("  %d writes, %d reads\n", writes, reads);
	}

	// 6. edges: past the card's end, a long read (the old input FIFO's 512 bytes), the whole card in one READ, a flush
	// in the middle of an answer, a port RESET in the middle of a command, commands while not selected, an unknown one
	printf("6. edges\n");
	os_select();
	os_read(0x1ffc0, 128);
	os_write(0x1ffc0, sector(9)); os_read(0x1ff80, 192);
	os_read(0x100, 1024);
	os_read(0, 65536);
	os_read(0x10000, 65536);
	cmd(0x00, 0x3000, 128); get(10); word(0, 0); none_more();        // SYNCH drops the rest
	os_select(); cmd(0x00, 0x3000, 128); get(5); word(3, 0x40); none_more();
	os_read(0x3000, 16);
	word(2, 0x00); word(2, 0x00); word(2, 0x30); port_reset(); os_read(0x3000, 16);   // half a command, RESET
	word(0, 0); cmd(0x00, 0, 16); none_more();                       // not selected: ignored
	os_select(); cmd(0x55, 0x10, 16); none_more();                   // unknown: nothing
	cmd(0x80, 0x5000, 4); word(2, 1); word(2, 2); word(0, 0);        // a WRITE cut short by SYNCH
	os_select(); os_read(0x5000, 8);
	word(3, 0x44); word(3, 0x80); none_more();                       // slot 1 selected: CARDLESS, no answer

	// the card's state written back, compared
	os_select();
	osd_pulse();
	settle(QUIET);
	compare_file(rp, "after the save and the edges");

	// 7. the M2 reset: a new card again (ATTN), contents kept
	printf("7. the M2's reset\n");
	m2_reset();
	os_select(); os_attn(); os_read(0x4000, 512);

	// 8. load from an image (the file now on the SD card, as Main would mount it at the next ROM load): the reference
	// opens the same bytes
	printf("8. load from an image\n");
	{
		std::vector<uint8_t> img = sd.file;
		for (int i = 0; i < 0x20000; i += 977) img[i] = uint8_t(i >> 3);
		sd.file = img;
		writefile(rp, img);
		m2card::card r8;
		r8.open(rp, log);
		ref = &r8;
		mount();
		m2_reset();
		os_select(); os_attn(); os_identify();
		os_read(0, 65536); os_read(0x10000, 65536);
		os_write(0x7f80, sector(77)); os_read(0x7f80, 128);
		os_select();
		osd_pulse();
		settle(QUIET);
		compare_file(rp, "loaded card after a write");
		// 9. a write-back while the M2 is in the middle of a WRITE, and another write right after: the image keeps up
		printf("9. write-back mid-command, twice\n");
		for (int k = 0; k < 6; k++)
		{
			cmd(0x80, 0x9000 + 0x80 * k, 128);
			const std::vector<uint8_t> d = sector(uint8_t(100 + k));
			for (int i = 0; i < 128; i++) { word(2, d[i]); if (i == 10 * k + 5) osd_pulse(); }
			if (k == 2) idle(300000);       // (a pass under way)
		}
		os_select();
		osd_pulse();
		settle(QUIET);
		compare_file(rp, "after writes during write-backs");
		ref = nullptr;
	}

	// 10. the OSD's "Storage card: Out" (a boot ROM that checks the key): no card, at the next reset
	printf("10. the OSD's card out\n");
	present = false;
	m2_reset(false);
	os_select(); word(3, 0x80); cmd(0x00, 0, 16); none_more();
	// 11. an image of a wrong size, an empty one (an older Main's new save: the core no longer formats one), a read-only
	// empty one: no card
	printf("11. a wrong image, an empty one, a read-only empty one\n");
	sd.file.assign(1000, 0); mount(); m2_reset();
	os_select(); word(3, 0x80); none_more();
	sd.file.clear(); mount(); m2_reset();
	os_select(); word(3, 0x80); none_more();
	osd_pulse(); settle(QUIET);
	if (!sd.file.empty()) fail("an empty image was written", sd.file.size());
	else printf("  the empty image: no card, nothing written at the OSD\n");
	sd.file.clear(); mount(true); m2_reset();
	os_select(); word(3, 0x80); none_more();

	// 12. a card swap while the M2 runs, no reset: card A loaded, used and saved, one more write to A not saved, a READ
	// half answered; then card B mounted while the OS pings (about once a second on the M2; here back to back): the
	// slot is empty while B loads (the half answer's rest never comes), then B is in as a new card (ATTN once, ATTENREG
	// 0x01 then 0x00) and serves B's contents. A's file holds A's saved state and nothing of B; B's file is untouched
	// until the M2 writes it. Then the image unmounted (0 bytes) while the M2 runs: the slot empty from then on
	printf("12. a card swap while the M2 runs\n");
	{
		const std::string pa = dir + "/a.sav", pb = dir + "/b.sav";
		std::vector<uint8_t> fa = blank, fb = blank;
		for (int i = 0; i < 0x20000; i += 613) fa[i] = uint8_t(0xa0 + (i & 15));
		for (int i = 0; i < 0x20000; i += 401) fb[i] = uint8_t(0x30 + (i & 7));
		writefile(pa, fa); writefile(pb, fb);
		m2card::card ra, rb;
		ra.open(pa, log); rb.open(pb, log);
		// card A, as Main mounts it at the core's start (the machine in reset)
		ref = &ra; present = true;
		sd.file = fa; mount(); m2_reset();
		os_select(); os_attn(); os_identify(); os_read(0, 4096);
		const std::vector<uint8_t> d1 = sector(201), d2 = sector(202);
		os_write(0x6000, d1); os_select(); os_read(0x6000, 128);
		osd_pulse(); settle(QUIET);
		compare_file(pa, "card A, saved");
		std::vector<uint8_t> a_want = fa;
		std::copy(d1.begin(), d1.end(), a_want.begin() + 0x6000);
		if (sd.file != a_want) fail("card A's file isn't A with its write");
		const std::vector<uint8_t> a_file = sd.file;        // (what Main keeps of A when it opens B)
		os_select(); os_write(0x6080, d2); os_select();     // (not saved: no OSD after it)
		cmd(0x00, 0x100, 256); get(10);                     // a READ half answered
		// card B mounted while the M2 runs: no reset from here on
		const int w0 = sd.requests_w;
		sd.file = fb;
		t->size = sd.file.size(); t->readonly = 0; t->mounted = 1;
		edge(); t->mounted = 0; sd.step();
		hot = true; hot_ref = &rb; ref = nullptr; present = false; exp_q.clear();
		none_more();                                        // (the half answer's rest: none)
		uint64_t pings = 0, c0 = clk;
		while (hot && pings < 100000) { os_ping(); pings++; }
		if (hot) fail("card B never came in");
		printf("  card B in after %llu clocks: %llu pings, %llu status reads showed the slot empty\n",
		       (unsigned long long)(clk - c0), (unsigned long long)pings, (unsigned long long)hot_empty);
		if (hot_empty == 0) fail("the slot was never seen empty during the swap");
		os_select();
		if (!(status() & 0x10)) fail("no ATTN after the swap");
		os_attn(); os_attn();                               // (0x01, then 0x00: compared with the reference)
		if (status() & 0x10) fail("ATTN after ATTENREG");
		os_identify();
		os_read(0, 65536); os_read(0x10000, 65536);         // B's contents
		osd_pulse(); settle(QUIET);
		if (sd.requests_w != w0) fail("written back after the swap with nothing written", sd.requests_w - w0);
		if (sd.file != fb) fail("card B's file changed");
		else printf("  card B's file untouched (no write since the swap)\n");
		os_write(0x7000, sector(203)); os_select(); os_read(0x7000, 128);
		osd_pulse(); settle(QUIET);
		compare_file(pb, "card B after a write");
		int ab = 0;
		for (int i = 0; i < 0x20000; i++) if (a_file[i] != a_want[i]) ab++;
		printf("  card A's file: %d bytes differ from A's saved state\n", ab);
		if (ab) fail("card A's file changed", ab);
		// the image unmounted while the M2 runs: the slot empty
		sd.file.clear();
		t->size = 0; t->mounted = 1; edge(); t->mounted = 0; sd.step();
		ref = nullptr; present = false;
		os_ping(); os_select(); word(3, 0x80); cmd(0x00, 0, 16); none_more();
		osd_pulse(); settle(QUIET);
		if (!sd.file.empty()) fail("written to the unmounted slot", sd.file.size());
		else printf("  unmounted: the slot empty, nothing written\n");
	}

	auto stat = [](std::vector<uint64_t> &v, const char *n) {
		if (v.empty()) return;
		uint64_t lo = ~0ull, hi = 0;
		for (uint64_t x : v) { lo = std::min(lo, x); hi = std::max(hi, x); }
		printf("  %s: %zu, %llu-%llu clocks (incl. the bench CPU's status read)\n", n, v.size(), (unsigned long long)lo, (unsigned long long)hi);
	};
	printf("latency, word / read to the RWS read that took the byte:\n");
	stat(first_lat, "first bytes"); stat(next_lat, "next bytes");
#ifndef M2_CARD_M10K
	printf("SD requests: %d reads, %d writes (1 KB each); DDR3: %llu reads, %llu writes, %llu outside; OUTFULL waited for %llu times, at most %llu status reads\n",
	       sd.requests_r, sd.requests_w, (unsigned long long)ddr.reads, (unsigned long long)ddr.writes, (unsigned long long)ddr.outside,
	       (unsigned long long)outfull_waits, (unsigned long long)outfull_max);
#else
	printf("SD requests: %d reads, %d writes (16 KB each)\n", sd.requests_r, sd.requests_w);
#endif
	printf("%llu words, %llu answer bytes compared, %llu status reads checked, %llu clocks; %d differences\n",
	       (unsigned long long)words_sent, (unsigned long long)bytes_checked, (unsigned long long)statuses_checked,
	       (unsigned long long)clk, errors);
	printf("%s\n", errors ? "FAIL" : "PASS");
	delete t;
	return errors ? 1 : 0;
}
