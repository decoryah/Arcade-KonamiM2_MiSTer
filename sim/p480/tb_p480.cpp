// tb_p480: the console's VDU and raster (sim/p480/p480_top.sv) showing a frame buffer from a RAM image, as a display would take the
// output: every pixel at the output's clock enable while neither blank is set, the lines and frames by the blanks and the vertical
// sync. The picture is written as a PPM (480p: one frame; 480i: two fields woven, field 0's rows first, as the M2 emulator draws
// them), for sim/p480/cmp.py to compare with the buffer and with the M2 emulator's snapshot of the same frame.
//
//   tb_p480 -ram ram.bin -fv0 HEX -fv1 HEX [-p480 0|1] [-frames N] [-ppm out.ppm] [-lat N] [-busy PCT] [-seed N] [-hash]
//
// -ram: 16 MB of M2 RAM from 0x40000000 (the M2 emulator's, vcap.lua). The memory answers each read in the order taken, its first
// word -lat clocks after (default 12: DDR3's, measured on a board), the rest one a clock, and takes any number of reads out; -busy
// PCT: busy that share of clocks (random). -hash: a hash of every output and memory request, each clock, printed at the end (to show
// two builds the same). Prints the lines' widths and count per frame, and for each raster line the clocks from its start to its
// line's last word read (the most, and the mean).
#include "Vp480_top.h"
#include "Vp480_top___024root.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <string>
#include <vector>
#include <deque>

static Vp480_top *t;
static std::vector<uint8_t> ram;
static const uint32_t RAM_BASE = 0x40000000, RAM_SIZE = 0x1000000;
static uint64_t clocks, hsh = 1469598103934665603ull;
static int lat = 12, busy_pct = 0;
static uint32_t rnd = 12345;
static uint32_t rn() { rnd = rnd * 1103515245 + 12345; return rnd >> 16; }
struct Rd { uint32_t a; int beats, beat; uint64_t at; };
static std::deque<Rd> q;
static bool busy_now;

static uint64_t rd64(uint32_t a)
{
	uint32_t o = (a - RAM_BASE) & (RAM_SIZE - 1) & ~7u;
	uint64_t v = 0;
	for (int i = 0; i < 8; i++) v |= uint64_t(ram[o + i]) << (8 * i);
	return v;
}
static void mix(uint64_t v) { hsh = (hsh ^ v) * 1099511628211ull; }

// the picture as a display takes it
static std::vector<uint32_t> row;
static std::vector<std::vector<uint32_t>> rows;
static std::vector<std::vector<std::vector<uint32_t>>> frames_got;   // each frame's lines
static std::vector<int> frame_f1;
static int vs_q, hb_q = 1;
static int f1_at_vs;
static uint64_t vs_at, per_min = ~0ull, per_max;
static int nvs;
// the fetch: clocks from a raster line's start to its last word read
static int vpos_q = -1;
static uint64_t line_at, last_word_at;
static uint64_t fetch_max, fetch_sum, fetch_n;

static void clock1()
{
	// memory: the first word lat clocks after it's taken, then one a clock
	t->m_ready = 0;
	if (!q.empty() && clocks >= q.front().at)
	{
		Rd &r = q.front();
		t->m_ready = 1;
		t->m_dout = rd64(r.a + 8 * r.beat);
		if (++r.beat == r.beats) q.pop_front();
		last_word_at = clocks;
	}
	busy_now = busy_pct && int(rn() % 100) < busy_pct;
	t->m_busy = busy_now;
	t->clk = 0; t->eval();
	// a read taken: shown, not busy
	if (t->m_rd && !busy_now)
	{
		uint64_t at = clocks + lat;
		if (!q.empty()) { const Rd &b = q.back(); uint64_t e = b.at + b.beats; if (at < e) at = e; }
		q.push_back({uint32_t(t->m_a) << 3, t->m_four ? 4 : 1, 0, at});
	}
	t->clk = 1; t->eval();
	clocks++;
	mix(t->rgb); mix(t->o_ce | t->o_hs << 1 | t->o_vs << 2 | t->o_hb << 3 | t->o_vb << 4 | t->o_f1 << 5 | t->on << 6 | t->frame << 7 | t->flip << 8 | t->f1 << 9);
	mix(t->m_rd ? (uint64_t(t->m_a) << 4 | t->m_four << 1 | 1) : 0);
	// the display
#ifdef TB_SYS
	// (through sys/arcade_video.v: its clock enable, DE and syncs)
	if (t->v_ce)
	{
		if (t->v_de) row.push_back(uint32_t(t->v_r) << 16 | uint32_t(t->v_g) << 8 | t->v_b);
		if (!t->v_de && !hb_q && !row.empty()) { rows.push_back(row); row.clear(); }
		hb_q = !t->v_de;
	}
	const int vs_now = t->v_vs;
#else
	if (t->o_ce)
	{
		if (!t->o_hb && !t->o_vb) row.push_back(t->rgb);
		if (t->o_hb && !hb_q && !row.empty()) { rows.push_back(row); row.clear(); }
		hb_q = t->o_hb;
	}
	const int vs_now = t->o_vs;
#endif
	if (vs_now && !vs_q)
	{
		if (!rows.empty()) { frames_got.push_back(rows); frame_f1.push_back(f1_at_vs); }
		rows.clear(); row.clear();
		f1_at_vs = t->o_f1;
		// the frame's period, sync to sync
		if (vs_at)
		{
			uint64_t d = clocks - vs_at;
			if (nvs > 1) { if (d < per_min) per_min = d; if (d > per_max) per_max = d; }
			nvs++;
		}
		vs_at = clocks;
	}
	vs_q = vs_now;
	// the fetch's clocks per raster line
	if (int(t->vpos) != vpos_q)
	{
		if (vpos_q >= 0 && last_word_at >= line_at)
		{
			uint64_t d = last_word_at - line_at;
			if (d > fetch_max) fetch_max = d;
			fetch_sum += d; fetch_n++;
		}
		line_at = clocks; vpos_q = t->vpos;
	}
}
static void wr(uint32_t off, uint32_t d) { t->a = off >> 2; t->wd = d; t->we = 1; clock1(); t->we = 0; }

static void ppm(const std::string &fn, const std::vector<std::vector<uint32_t>> &img)
{
	FILE *f = fopen(fn.c_str(), "wb");
	size_t w = 0;
	for (auto &r : img) if (r.size() > w) w = r.size();
	fprintf(f, "P6\n%zu %zu\n255\n", w, img.size());
	for (auto &r : img)
		for (size_t x = 0; x < w; x++)
		{
			uint32_t p = x < r.size() ? r[x] : 0;
			uint8_t c[3] = { uint8_t(p >> 16), uint8_t(p >> 8), uint8_t(p) };
			fwrite(c, 1, 3, f);
		}
	fclose(f);
}

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	std::string rf, pf;
	uint32_t fv0 = 0, fv1 = 0;
	int p480 = 1, nfr = 4;
	bool hash = false;
	int sw_at = -1, ppm_at = -1;
	int crt[4] = { 0, 0, 0, 0 };
	int gamma = 0;      // (TB_SYS, -gamma: 0 the OSD's gamma off; 1 on with a curve of zeros, so it shows black where it acts;
	                    // 2 on with the curve x -> x, the picture unchanged where it acts right)
	for (int i = 1; i < argc; i++)
	{
		std::string a = argv[i];
		if (a == "-ram") rf = argv[++i];
		else if (a == "-fv0") fv0 = uint32_t(strtoul(argv[++i], nullptr, 16));
		else if (a == "-fv1") fv1 = uint32_t(strtoul(argv[++i], nullptr, 16));
		else if (a == "-p480") p480 = atoi(argv[++i]);
		else if (a == "-frames") nfr = atoi(argv[++i]);
		else if (a == "-ppm") pf = argv[++i];
		else if (a == "-lat") lat = atoi(argv[++i]);
		else if (a == "-busy") busy_pct = atoi(argv[++i]);
		else if (a == "-seed") rnd = uint32_t(atoi(argv[++i]));
		else if (a == "-hash") hash = true;
#ifdef TB_SYS
		else if (a == "-gamma") gamma = atoi(argv[++i]);
#endif
#ifdef TB_CRT
		// (-crt ON,SIZE,POS,VSHIFT: the OSD's CRT Adjust, as the menu's indexes: status bits 63, 68:64, 75:69, 80:76)
		else if (a == "-crt") sscanf(argv[++i], "%d,%d,%d,%d", &crt[0], &crt[1], &crt[2], &crt[3]);
#endif
		else if (a == "-switch") sw_at = atoi(argv[++i]);
		else if (a == "-ppmat") ppm_at = atoi(argv[++i]);
	}
	ram.assign(RAM_SIZE, 0);
	if (!rf.empty())
	{
		FILE *f = fopen(rf.c_str(), "rb");
		if (!f) { printf("no %s\n", rf.c_str()); return 2; }
		size_t n = fread(ram.data(), 1, RAM_SIZE, f);
		fclose(f);
		if (n != RAM_SIZE) printf("%s: %zu bytes\n", rf.c_str(), n);
	}
	t = new Vp480_top;
	t->rst = 1; t->we = 0; t->p480 = p480; t->m_busy = 0;
#ifdef TB_CRT
	t->crt_osd = crt[0]; t->crt_size = crt[1]; t->crt_pos = crt[2]; t->crt_vshift = crt[3];
#endif
	for (int i = 0; i < 10; i++) clock1();
#ifdef TB_SYS
	// the gamma curve (768 bytes: red's, green's, blue's) as Main writes it, then the OSD's gamma on or off
	t->g_en = 0;
	for (int i = 0; i < 768; i++) { t->g_wr = 1; t->g_addr = i; t->g_val = gamma == 2 ? (i & 255) : 0; clock1(); }
	t->g_wr = 0; t->g_en = gamma != 0;
#endif
	t->rst = 0;
	wr(0x34, 0);
	wr(0x10, fv0);
	wr(0x14, fv1);
	// the frames: 480p one a field, 480i one a field (two woven)
	// (-switch F: 480p turned over after F frames, as the OSD does: what's after must be as if it had been so from the start)
	while (int(frames_got.size()) < nfr + 2 + (sw_at >= 0 ? sw_at : 0) && clocks < 80000000ull)
	{
		static bool switched;
		if (sw_at >= 0 && int(frames_got.size()) == sw_at && !switched) { switched = true; p480 = !p480; t->p480 = p480; printf("480p %d from frame %d\n", p480, sw_at); }
		clock1();
	}
	printf("%d frames in %llu clocks; sync to sync %llu to %llu clocks\n", int(frames_got.size()), (unsigned long long)clocks,
		(unsigned long long)per_min, (unsigned long long)per_max);
	for (size_t k = 0; k < frames_got.size(); k++)
	{
		auto &fr = frames_got[k];
		size_t wmin = ~size_t(0), wmax = 0;
		for (auto &r : fr) { if (r.size() < wmin) wmin = r.size(); if (r.size() > wmax) wmax = r.size(); }
		printf("  frame %zu: f1 %d, %zu lines, %zu-%zu pixels\n", k, frame_f1[k], fr.size(), fr.empty() ? 0 : wmin, wmax);
	}
	printf("fetch: %llu lines, most %llu clocks from the line's start to its last word, mean %.0f (a line is 4285)\n",
		(unsigned long long)fetch_n, (unsigned long long)fetch_max, fetch_n ? double(fetch_sum) / fetch_n : 0.0);
	if (!pf.empty() && frames_got.size() >= 3)
	{
		size_t k = frames_got.size() - 1;
		// (-ppmat K: frame K, or in 480i the first field 0 from K on and the field after it: the first picture after a -switch)
		if (ppm_at >= 0 && size_t(ppm_at) + 2 < frames_got.size())
		{
			k = size_t(ppm_at);
			if (!p480 && frame_f1[k] != 0) k++;
		}
		if (p480) ppm(pf, frames_got[k]);
		else
		{
			// two fields woven: field 0 (f1 0) the even rows
			if (frame_f1[k] != 0) k--;
			auto &a = frames_got[k], &b = frames_got[k + 1 < frames_got.size() ? k + 1 : k - 1];
			printf("woven: frames %zu and %zu\n", k, k + 1);
			std::vector<std::vector<uint32_t>> img;
			for (size_t y = 0; y < a.size() || y < b.size(); y++)
			{
				if (y < a.size()) img.push_back(a[y]);
				if (y < b.size()) img.push_back(b[y]);
			}
			ppm(pf, img);
		}
		printf("wrote %s\n", pf.c_str());
	}
	if (hash) printf("hash %016llx over %llu clocks\n", (unsigned long long)hsh, (unsigned long long)clocks);
	delete t;
	return 0;
}
