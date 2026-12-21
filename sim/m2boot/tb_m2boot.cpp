// tb_m2boot: the bring-up machine (rtl/m2_boot.sv) on the boot ROM, its DDR3 a model with random wait states and read
// latency. Downloads the ROM through the loader (as the HPS would), releases reset, and checks each instruction it
// retires against the PCs of MAME's power-on trace (work/cap/boot/p1.pcs, from p1.tr by work/scripts/trpcs.py).
//
//   tb_m2boot rom pcs [-n instructions] [-seed n] [-fast] [-more clocks] [-cd image] [-ee eeprom] [-ata log]
//     -fast: DDR3 never busy, reads answered in 2 clocks; -more: after the trace, run on that many clocks (66.67 M a
//     second), printing where it is every million and each register stub access not seen before
#include "Vm2_boot.h"
#include "verilated.h"
#ifdef M2_CONSOLE
#include "../../hps/m2hostd/src/m2hostd_core.h"
#endif
#ifdef M2_FZ35
#include "fz35_main.h"
#endif
#ifdef M2_SAVABLE
#include "verilated_save.h"
#include <sstream>
#endif
#include <algorithm>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <deque>
#include <map>
#include <random>
#include <string>
#include <vector>

static std::vector<uint8_t> slurp(const char *fn)
{
	FILE *f = fopen(fn, "rb");
	if (!f) { perror(fn); exit(1); }
	std::vector<uint8_t> v;
	uint8_t b[65536];
	size_t n;
	while ((n = fread(b, 1, sizeof b, f)) > 0) v.insert(v.end(), b, b + n);
	fclose(f);
	return v;
}

int main(int argc, char **argv)
{
	if (argc < 3) { fprintf(stderr, "tb_m2boot rom pcs [-n N] [-seed n] [-fast]\n"); return 2; }
	std::vector<uint8_t> rom = slurp(argv[1]);
	std::vector<uint8_t> pcb = slurp(argv[2]);
	std::vector<uint32_t> pcs(pcb.size() / 4);
	memcpy(pcs.data(), pcb.data(), pcs.size() * 4);
	size_t limit = pcs.size();
	unsigned seed = 1;
	bool fast = false;
	uint64_t more = 0;
	uint32_t from = 0;                     // -from pc: with -more, the PCs from that one on, to pcs.txt
	std::vector<uint32_t> p2pcs;           // -p2 pcs: ppc2's power-on trace, reported where it first differs
	size_t p2k = 0;
	bool p2off = false;
	uint32_t p2last[8] = {};
	FILE *ffull = nullptr, *faudio = nullptr;
	int snap = 0;                          // -snap n: every n frames the picture, frameNNNN.ppm
	int coin = -1, hist_from = -1;
	std::vector<uint8_t> ymz;
	bool evil = false;
	bool board = false, junk = false;
	std::map<uint32_t, uint32_t> hist[2];
	FILE *fata = nullptr;                  // -ata file: each access to the CD drive, as work/lua/cd_ata.lua logs MAME's
	std::vector<uint8_t> cd, ee, tk;
#ifdef M2_CONSOLE
	std::vector<uint8_t> ram5;             // -ram5 file: download 5, M2 RAM from 0x40F00000 (the console build)
	std::vector<uint8_t> iso;              // -iso file: the console's disc (a plain ISO)
#endif
	FILE *fpc = nullptr;
	long npc = 0;
#ifdef M2_SAVABLE
	// -save-at N file: at clock N of the run past the trace (-more's count), the whole state into file, and on;
	// -restore file: the run goes on from there (the download and the trace skipped; -more is still the run's end)
	const char *save_path = nullptr, *restore_path = nullptr;
	uint64_t save_at = 0;
#endif
	for (int i = 3; i < argc; i++)
	{
		if (!strcmp(argv[i], "-n") && i + 1 < argc) limit = std::min(limit, size_t(strtoull(argv[++i], 0, 0)));
		else if (!strcmp(argv[i], "-seed") && i + 1 < argc) seed = unsigned(strtoul(argv[++i], 0, 0));
		else if (!strcmp(argv[i], "-fast")) fast = true;
		else if (!strcmp(argv[i], "-from") && i + 1 < argc) from = uint32_t(strtoul(argv[++i], 0, 16));
		else if (!strcmp(argv[i], "-more") && i + 1 < argc) more = strtoull(argv[++i], 0, 0);
		else if (!strcmp(argv[i], "-cd") && i + 1 < argc) cd = slurp(argv[++i]);
		else if (!strcmp(argv[i], "-snap") && i + 1 < argc) snap = atoi(argv[++i]);
		else if (!strcmp(argv[i], "-coin") && i + 1 < argc) coin = atoi(argv[++i]);    // at this frame a coin, then start and the buttons in turn
		else if (!strcmp(argv[i], "-board")) board = true;                             // memory about as the board's
		else if (!strcmp(argv[i], "-junk")) junk = true;                               // DDR3 starts with random bytes, as a board's after another core
		else if (!strcmp(argv[i], "-hist") && i + 1 < argc) hist_from = atoi(argv[++i]); // from this frame, every 120 frames, the PCs most retired
		else if (!strcmp(argv[i], "-ee") && i + 1 < argc) ee = slurp(argv[++i]);
		else if (!strcmp(argv[i], "-ymz") && i + 1 < argc) ymz = slurp(argv[++i]);                  // the YMZ280B's samples (Evil Night)
		else if (!strcmp(argv[i], "-evil")) evil = true;                                  // the coin, start and trigger where Evil Night has them
		else if (!strcmp(argv[i], "-tk") && i + 1 < argc) { tk = slurp(argv[++i]); tk.push_back(1); }  // the M48T58, then the board's byte: RAM 2 x 8 MB
#ifdef M2_CONSOLE
		else if (!strcmp(argv[i], "-ram5") && i + 1 < argc) ram5 = slurp(argv[++i]);
		else if (!strcmp(argv[i], "-iso") && i + 1 < argc) iso = slurp(argv[++i]);
#endif
#ifdef M2_SAVABLE
		else if (!strcmp(argv[i], "-save-at") && i + 2 < argc) { save_at = strtoull(argv[++i], 0, 0); save_path = argv[++i]; }
		else if (!strcmp(argv[i], "-restore") && i + 1 < argc) restore_path = argv[++i];
#endif
		else if (!strcmp(argv[i], "-ata") && i + 1 < argc) fata = fopen(argv[++i], "w");
		else if (!strcmp(argv[i], "-full") && i + 1 < argc) ffull = fopen(argv[++i], "rb");     // the disc's raw image, as the SD card has it
		else if (!strcmp(argv[i], "-audio") && i + 1 < argc) faudio = fopen(argv[++i], "wb");   // what comes out: 16-bit stereo at 44.1 kHz
		else if (!strcmp(argv[i], "-p2") && i + 1 < argc)
		{
			std::vector<uint8_t> b = slurp(argv[++i]);
			p2pcs.resize(b.size() / 4);
			memcpy(p2pcs.data(), b.data(), p2pcs.size() * 4);
		}
	}
	std::mt19937 rng(seed);

	// DDR3 from 0x30000000: 104 MB, 8-byte words; the CD image from 0x32000000, loaded directly (it would take 24 M clocks)
	const uint32_t BASE = 0x30000000u >> 3, WORDS = 13u << 20, CDW = 0x02000000u >> 3;
	std::vector<uint64_t> ddr(WORDS, 0);
	if (junk) { std::mt19937_64 jr(seed + 12345); for (auto &w : ddr) w = jr(); }
	for (size_t i = 0; i < cd.size(); i++) { uint64_t &w = ddr[CDW + i / 8]; if (i % 8 == 0) w = 0; w |= uint64_t(cd[i]) << 8 * (i % 8); }
	for (size_t i = 0; i < ymz.size(); i++) { uint64_t &w = ddr[0x6000000 / 8 + i / 8]; if (i % 8 == 0) w = 0; w |= uint64_t(ymz[i]) << 8 * (i % 8); }
	struct rd { uint64_t d; int wait; };
	std::deque<rd> rq;

	static uint8_t sd_buf[4096];
	int sd_left = 0, sd_wait = 0, sd_div = 0, au_div = 0;
	// (the plusargs the RTL asks for: +stublog, the console build's (rtl/m2_boot.sv); +idelog, the FZ-35S's (rtl/m2_m2x.sv).
	// Without this a build that asks for one stops at its start)
	Verilated::commandArgs(argc, argv);
#ifdef M2_FZ35
	setvbuf(stdout, nullptr, _IOLBF, 0);    // (long runs: each line as it comes)
#endif
	Vm2_boot t;
	t.clk = 0; t.rst = 1; t.ld_wr = 0; t.ld_sel = 0; t.ddr_busy = 0; t.ddr_dout_ready = 0;
	t.cd_mounted = ffull != nullptr; t.sd_ack = 0; t.sd_wr = 0;
	t.in_p1 = 0xff; t.in_dsw = 0xff; t.in_p4 = 0xffff; t.in_p6 = 0xffff; t.in_p5 = 0xffff;
	for (int i = 0; i < 3; i++) { t.gun_x[i] = 320; t.gun_y[i] = 120; }
#ifdef M2_3DOM2
	// the OSD's "Test station bit": Set, as the core's default (rtl/m2_cde.sv: VISA_DIS starts with DIPIR_SPECIAL);
	// TSTATION=0: Off, the stock console
	t.tstation = !(getenv("TSTATION") && atoi(getenv("TSTATION")) == 0);
#endif
#ifdef M2_FZ35
	// the OSD's "DVD-ROM seek time" (rtl/m2_m2x.sv): Off, the default; SEEK=1 On
	t.fz35_seek = getenv("SEEK") && atoi(getenv("SEEK")) != 0;
#endif
#ifdef M2_BOTH
	// the combined console build: FZ35=1 the FZ-35S, else the CD console (the OSD's Machine option)
	t.fz35 = getenv("FZ35") && atoi(getenv("FZ35")) != 0;
	// the boot ROMs, one area each (rtl/m2_boot.sv; KonamiM2.sv turns Main's indexes into these): the ROM goes in as
	// download 0 (the FZ-35S's) on the FZ-35S, as 6 (a ROM picked in the CD console's "Load Boot ROM") on the CD console;
	// ROMSEL=0/6/7 another (7: games/3DOM2/boot1.rom, the CD console's default file). ROMSEQ=sel:file,sel:file...: more
	// boot ROMs after it, in that order. The areas are checked after the downloads against what each should leave: 0 the
	// FZ-35S's area, 6 the CD console's, 7 the CD console's only while no 6 has come; and after the run, that the machine
	// read no byte of the other machine's area
	const int rom_sel = getenv("ROMSEL") ? atoi(getenv("ROMSEL")) : t.fz35 ? 0 : 6;
	std::vector<std::pair<int, std::vector<uint8_t>>> rom_seq;
	if (const char *v = getenv("ROMSEQ"))
		for (std::string s = v; !s.empty(); )
		{
			const size_t c = s.find(','), k = s.find(':');
			const std::string e = s.substr(0, c);
			if (k == std::string::npos || k > c) { fprintf(stderr, "ROMSEQ: sel:file,...\n"); return 2; }
			rom_seq.push_back({ atoi(e.substr(0, k).c_str()), slurp(e.substr(k + 1).c_str()) });
			s = c == std::string::npos ? "" : s.substr(c + 1);
		}
	std::vector<uint8_t> rom_f, rom_c;      // (what each area should hold)
	bool rom_picked = false;
	auto rom_expect = [&](int sel, const std::vector<uint8_t> &b) {
		if (sel == 0) rom_f = b;
		else if (sel == 6) { rom_c = b; rom_picked = true; }
		else if (sel == 7 && !rom_picked) rom_c = b;
	};
	uint64_t rom_reads[2] = { 0, 0 };       // (DDR3 words read from each area: the FZ-35S's, the CD console's)
#endif
#ifdef M2_FZ35
	// the FZ-35S build: Main's IDE drives (sim/m2boot/fz35_main.h) on the EXT_BUS. DVD=image (2,048-byte sectors): the master;
	// HDD=raw image or HDDBLANK=sectors: the slave (its writes kept in memory); MAINLOG=file: the ATA commands Main gets;
	// MAINPOLL / MAINWORD: clocks between polls / a word; MAINOFF=TOC2,BE,AD,READY: those additions off, as stock Main
	t.ext_ctl = 0; t.ext_in = 0;
	fz35_main fm;
	fm.ext_ctl = &t.ext_ctl; fm.ext_in = &t.ext_in; fm.ext_oe = &t.ext_oe; fm.ext_out = &t.ext_out;
	uint64_t fm_cyc = 0;
	fm.now = [&]() { return double(fm_cyc) / 66666667.0; };
	if (const char *v = getenv("DVD")) fm.cd_path = v;
	if (const char *v = getenv("HDD")) fm.hd_path = v;
	if (const char *v = getenv("HDDBLANK")) fm.hd_blank = strtoull(v, nullptr, 0);
	if (const char *v = getenv("MAINLOG")) { fm.log = fopen(v, "w"); if (fm.log) setvbuf(fm.log, nullptr, _IOLBF, 0); }
	if (const char *v = getenv("MAINPOLL")) fm.POLL = atoi(v);
	if (const char *v = getenv("MAINWORD")) fm.WORD = atoi(v);
	if (const char *v = getenv("MAINOFF"))
	{
		const std::string off = v;
		fm.opt_toc2 = off.find("TOC2") == std::string::npos; fm.opt_be = off.find("BE") == std::string::npos;
		fm.opt_ad = off.find("AD") == std::string::npos; fm.opt_ready = off.find("READY") == std::string::npos;
	}
	if (!fm.open()) return 1;
	printf("Main: DVD-ROM %s, hard disk %s; poll every %d clocks, a word every %d; additions TOC2 %d BE %d AD %d READY %d\n",
		fm.cd_path.empty() ? "none" : fm.cd_path.c_str(), !fm.hd_path.empty() ? fm.hd_path.c_str() : fm.hd_blank ? "blank" : "none",
		fm.POLL, fm.WORD, fm.opt_toc2, fm.opt_be, fm.opt_ad, fm.opt_ready);
#endif
	t.eval();

	uint64_t cyc = 0;
	bool bad = false;
	// one clock: the DDR3 model's outputs for this clock, then the edge
	uint32_t ata_n = 0;
	// the raster, as rtl/m2_vtiming.sv
	int r_div = 0, r_h = 0, r_v = 0, r_frame = 0;
#ifdef M2_CONSOLE
	const int r_v0 = 15;                // the first shown line (the console: line 15, rtl/m2_vtiming.sv VVIS0)
#else
	const int r_v0 = 20;
#endif
	std::vector<uint8_t> pic(640 * 240 * 3);
#ifdef M2_CARD_CORE
	// the card slot's write-back, as Main serves it: CARDOSD=n: the OSD opens n clocks after the reset's end (for 1,000
	// clocks); CARDOUT=file: the slot's file after the run (the mounted image, with what was written back over it). The
	// console build: SRAMOUT=file the same for the FZ-35S's M2XSRAM slot (image 2); requests go to the Machine option's
	// slot, as KonamiM2.sv routes them
	const uint64_t card_osd_at = getenv("CARDOSD") ? strtoull(getenv("CARDOSD"), nullptr, 0) : 0;
	std::vector<uint8_t> card_file, sram_file;
	uint64_t run0 = ~0ull;              // (the clock the reset ended)
	int cw_i = -1, cw_n = 0;
	uint32_t cw_base = 0;
#endif
	auto clock = [&]() {
#ifdef M2_CARD_CORE
		if (card_osd_at && run0 != ~0ull) t.card_osd = cyc - run0 >= card_osd_at && cyc - run0 < card_osd_at + 1000;
		// a write request: acknowledged, then its 1,024 bytes read from the core's buffer (a byte the clock after its address)
#ifdef M2_BOTH
		std::vector<uint8_t> &wf = t.fz35 ? sram_file : card_file;
#else
		std::vector<uint8_t> &wf = card_file;
#endif
		if (cw_i < 0 && t.card_wr && !t.card_ack) { cw_i = 0; cw_base = t.card_lba * 512; t.card_ack = 1; cw_n++; }
		else if (cw_i >= 0)
		{
			if (cw_i >= 1 && cw_i <= 1024 && cw_base + cw_i - 1 < wf.size()) wf[cw_base + cw_i - 1] = t.card_bdin;
			if (cw_i <= 1023) t.card_baddr = cw_i;
			if (cw_i <= 1024) cw_i++;
			else { t.card_ack = 0; cw_i = -1; }
		}
#endif
#ifdef M2_FZ35
		fm.pre();
#endif
		if (++r_div == 5)
		{
			r_div = 0;
			int x = r_h - 172, y = r_v - r_v0;
			if (snap && x >= 0 && x < 640 && y >= 0 && y < 240)
			{
				uint8_t *p = &pic[3 * (640 * y + x)];
				p[0] = t.rgb >> 16; p[1] = t.rgb >> 8; p[2] = t.rgb;
			}
			if (++r_h == 857)
			{
				r_h = 0;
				if (++r_v == 262)
				{
					r_v = 0;
					if (snap && r_frame % snap == 0)
					{
						char fn[64];
						snprintf(fn, sizeof fn, "frame%04d.ppm", r_frame);
						FILE *f = fopen(fn, "wb");
						if (f) { fprintf(f, "P6\n640 240\n255\n"); fwrite(pic.data(), 1, pic.size(), f); fclose(f); }
					}
					r_frame++;
					if (coin >= 0)
					{
						int d = r_frame - coin;
						t.in_p1 = 0xff & ~((d >= 0 && d < 8) ? 1 : 0) & ~((d >= 120 && d % 240 < 8) ? 16 : 0);
						if (evil)
						{
							t.in_p1 = 0xff & ~((d >= 0 && d < 8) ? 1 : 0);
							t.in_p4 = 0xffff & ~((d >= 120 && d % 240 < 8) ? 0x80 : 0);
							t.in_p5 = 0xffff & ~((d >= 300 && d % 40 < 6) ? 0x100 : 0);
						}
						else
						{
						int b = 0;
						for (int q = 0; q < 4; q++) if (d >= 240 && (d + 40 * q) % 120 < 8) b |= 16 << q;
						t.in_p4 = 0xffff & ~b;
						}
					}
					if (hist_from >= 0 && r_frame >= hist_from && (r_frame - hist_from) % 120 == 119)
						for (int j = 0; j < 2; j++)
						{
							std::vector<std::pair<uint32_t, uint32_t>> h;
							uint64_t all = 0;
							for (auto &e : hist[j]) { h.push_back({ e.second, e.first }); all += e.second; }
							std::sort(h.rbegin(), h.rend());
							printf("HIST f%d ppc%d %llu:", r_frame, j + 1, (unsigned long long)all);
							for (size_t q = 0; q < h.size() && q < 24; q++) printf(" %08X=%u", h[q].second, h[q].first);
							printf("\n");
							fflush(stdout);
							hist[j].clear();
						}
				}
			}
			t.hpos = (r_h - 172) & 1023;
			t.vpos = (r_v - r_v0) & 511;
		}
		// the SD card: 4 KB a go, after a while
		t.sd_wr = 0;
		if (sd_left == 0 && !t.sd_ack && t.sd_rd)
		{
			if (sd_wait == 0) sd_wait = 2000 + rng() % 20000;
			else if (--sd_wait == 0)
			{
				fseek(ffull, long(uint64_t(t.sd_lba) * 512), SEEK_SET);
				size_t got = fread(sd_buf, 1, 4096, ffull);
				if (got < 4096) memset(sd_buf + got, 0, 4096 - got);
				sd_left = 4096; t.sd_ack = 1;
			}
		}
		else if (sd_left > 0)
		{
			if (++sd_div == 8) { sd_div = 0; t.sd_wr = 1; t.sd_d = sd_buf[4096 - sd_left]; sd_left--; }
		}
		else if (t.sd_ack && ++sd_div == 8) { sd_div = 0; t.sd_ack = 0; }
		if (faudio && ++au_div == 1512)
		{
			au_div = 0;
			int16_t a[2] = { int16_t(t.audio_l), int16_t(t.audio_r) };
			fwrite(a, 2, 2, faudio);
		}
		if (hist_from >= 0 && r_frame >= hist_from)
		{
			if (t.retire) hist[0][t.ipc_o & ~31u]++;
			if (t.p2_retire) hist[1][t.p2_ipc_o & ~31u]++;
		}
		t.ddr_busy = fast ? 0 : board ? (rng() % 4 != 0) : (rng() % 4 == 0);
		t.ddr_dout_ready = 0;
		if (!rq.empty() && rq.front().wait <= 0)
		{
			t.ddr_dout_ready = 1;
			t.ddr_dout = rq.front().d;
		}
		t.eval();
		if (!t.ddr_busy && (t.ddr_rd || t.ddr_we))
		{
			uint32_t w = t.ddr_addr;
			int burst = t.ddr_burstcnt;
			if (w < BASE || w + burst > BASE + WORDS || (burst != 1 && !(burst == 4 && !t.ddr_we && (w & 3) == 0))) { printf("DDR3 access out of range: %08X, burst %d\n", w, burst); bad = true; }
			else if (t.ddr_we)
			{
				uint64_t &m = ddr[w - BASE];
				for (int b = 0; b < 8; b++)
					if (t.ddr_be >> b & 1) m = (m & ~(0xffull << 8 * b)) | (uint64_t(t.ddr_din) & (0xffull << 8 * b));
#if defined(M2_FZ35) && defined(M2_CARD_CORE)
				// SRAMLOG=1: the run's writes to M2XSRAM (DDR3 0x30C00000, 128 KB), by its CPU address, after the reset
				static const bool sramlog = getenv("SRAMLOG") != nullptr;
				if (sramlog && run0 != ~0ull && (w >> 14) == 0x1860)
					printf("SRAM w %08X be %02X data %016llX (clock %llu)\n", 0x3FC00000u + (w - 0x6180000u) * 8, unsigned(t.ddr_be),
					       (unsigned long long)t.ddr_din, (unsigned long long)(cyc - run0));
#endif
			}
			else
			{
#if defined(M2_FZ35) && defined(M2_CARD_CORE)
				static const bool sramlog_r = getenv("SRAMLOG") != nullptr;
				static int sram_reads = 0;
				if (sramlog_r && run0 != ~0ull && (w >> 14) == 0x1860 && sram_reads < 64)
				{
					sram_reads++;
					printf("SRAM r %08X x%d:", 0x3FC00000u + (w - 0x6180000u) * 8, burst);
					for (int k = 0; k < burst; k++)
						for (int b = 0; b < 8; b++) printf(" %02x", unsigned(uint8_t(ddr[w - BASE + k] >> 8 * b)));
					printf(" (clock %llu)\n", (unsigned long long)(cyc - run0));
				}
#endif
#ifdef M2_BOTH
				if (w - BASE < (0x400000u >> 3)) rom_reads[(w - BASE) >> 18] += burst;
#endif
				// (a line's words one a clock, after the delay)
				int wait = fast ? 1 : board ? 30 : 2 + int(rng() % 12);
				for (int k = 0; k < burst; k++) rq.push_back({ ddr[w - BASE + k], wait + k });
			}
		}
		if (t.ddr_dout_ready) rq.pop_front();
		for (auto &r : rq) r.wait--;
		t.clk = 1; t.eval();
		t.clk = 0; t.eval();
		cyc++;
#ifdef M2_FZ35
		fm_cyc++;
		fm.post();
#endif
		if (fata && t.st_ndev != ata_n)
		{
			ata_n = t.st_ndev;
			if ((t.st_dev_a >> 24) == 0x3f || (t.st_dev_a >> 20) == 0x376)
				fprintf(fata, "1 %c %X 10 %X pc%08X f%llu\n", t.st_dev_w ? 'w' : 'r', t.st_dev_a, t.st_dev_d & 0xffff, t.st_pc[0], (unsigned long long)(cyc / 1122000));
		}
		if (t.p2_retire && !p2off && p2k < p2pcs.size())
			for (int j = t.p2_retire2 ? 0 : 1; j < 2 && !p2off; j++)
			{
				uint32_t pc = j ? t.p2_ipc_o : t.p2_ipc0_o;
				if (p2k < p2pcs.size() && pc != p2pcs[p2k])
				{
					printf("ppc2 instruction %zu: RTL %08X, MAME %08X (clock %llu); RTL before:", p2k, pc, p2pcs[p2k], (unsigned long long)cyc);
					for (int q = 0; q < 8; q++) printf(" %08X", p2last[q]);
					printf("\n  MAME next:");
					for (size_t q = p2k; q < p2k + 8 && q < p2pcs.size(); q++) printf(" %08X", p2pcs[q]);
					printf("\n");
					p2off = true;
				}
				memmove(p2last, p2last + 1, 7 * 4); p2last[7] = pc;
				p2k++;
			}
	};

#ifdef M2_SAVABLE
#ifndef M2_CONSOLE
#error "M2_SAVABLE is for the console build's bench"
#endif
	// The bench's own state beside the model's (the order is the file's): the clock, the raster, the SD card's counters,
	// the DDR3 model, its reads on their way, the random numbers; then (in the run's loop) the run's clock, its "first
	// access" list and the host's state
	uint64_t r_c = 0, r_lists = 0;
	uint32_t r_ndev = 0;
	std::vector<std::pair<uint64_t, uint64_t>> r_seen;
	std::vector<uint8_t> r_host;
	bool restored = false;
	const uint64_t SAVE_MAGIC = 0x4D32534156450001ull;
	auto fields = [&](const std::function<void(void *, size_t)> &io) {
		io(&cyc, sizeof cyc); io(&r_div, sizeof r_div); io(&r_h, sizeof r_h); io(&r_v, sizeof r_v); io(&r_frame, sizeof r_frame);
		io(&au_div, sizeof au_div); io(&sd_left, sizeof sd_left); io(&sd_wait, sizeof sd_wait); io(&sd_div, sizeof sd_div);
		io(ddr.data(), ddr.size() * sizeof(uint64_t));
	};
	if (restore_path)
	{
		VerilatedRestore is;
		is.open(restore_path);
		is >> t;
		auto r = [&](void *p, size_t n) { is.read(p, n); };
		uint64_t magic = 0, n = 0;
		r(&magic, 8);
		if (magic != SAVE_MAGIC) { printf("%s: not a saved state of this bench\n", restore_path); return 1; }
		r(&r_c, 8);
		fields(r);
		r(&n, 8); std::string s(n, '\0'); r(&s[0], n); { std::istringstream rs(s); rs >> rng; }
		r(&n, 8); rq.clear(); for (uint64_t i = 0; i < n; i++) { rd e; r(&e, sizeof e); rq.push_back(e); }
		r(&r_lists, 8); r(&r_ndev, 4);
		r(&n, 8); r_seen.resize(n); for (auto &kv : r_seen) { r(&kv.first, 8); r(&kv.second, 8); }
		r(&n, 8); r_host.resize(n); r(r_host.data(), n);
		is.close();
		restored = true;
		printf("restored %s: clock %llu of the run (%llu in all)\n", restore_path, (unsigned long long)r_c, (unsigned long long)cyc);
	}
#endif
	uint64_t ldcyc = 0;
#ifdef M2_SAVABLE
	if (!restored) {
#endif
	// the download, then 16 clocks more in reset
#ifdef M2_BOTH
	t.ld_sel = rom_sel;
	rom_expect(rom_sel, rom);
#endif
	for (size_t i = 0; i < rom.size(); )
	{
		t.ld_wr = !t.ld_wait;
		if (t.ld_wr) { t.ld_addr = uint32_t(i); t.ld_data = rom[i]; i++; }
		clock();
		t.ld_wr = 0;
	}
#ifdef M2_BOTH
	for (const auto &d : rom_seq)
	{
		t.ld_sel = d.first;
		rom_expect(d.first, d.second);
		for (size_t i = 0; i < d.second.size(); )
		{
			t.ld_wr = !t.ld_wait;
			if (t.ld_wr) { t.ld_addr = uint32_t(i); t.ld_data = d.second[i]; i++; }
			clock();
			t.ld_wr = 0;
		}
		printf("ROM area download %d: %zu bytes\n", d.first, d.second.size());
	}
#endif
	t.ld_sel = 2;
	for (size_t i = 0; i < ee.size(); i++)
	{
		t.ld_wr = 1; t.ld_addr = uint32_t(i); t.ld_data = ee[i];
		clock();
		t.ld_wr = 0;
	}
	t.ld_sel = 3;
	for (size_t i = 0; i < tk.size(); i++)
	{
		t.ld_wr = 1; t.ld_addr = uint32_t(i); t.ld_data = tk[i];
		clock();
		t.ld_wr = 0;
	}
#ifdef M2_CONSOLE
	// -iso: the console's disc, a plain ISO, where download 1 would put it (DDR3 0x32000000 on; put in directly, as -cd
	// does), then its last byte through download 1, so the core takes the disc's size from the download
	// (a disc larger than the DDR3 model's room, as IMSA's 671 MB: only the host reads it, a core with the CD port, M2_CDPORT;
	// its bytes aren't put in DDR3 then)
	if (!iso.empty() && CDW + (iso.size() + 7) / 8 > WORDS)
	{
#ifndef M2_CDPORT
		printf("the disc (%zu bytes) is larger than the DDR3 model holds; a core with the CD port (CDPORT=1) only\n", iso.size());
		return 1;
#endif
		t.ld_sel = 1;
		while (t.ld_wait) clock();
		t.ld_wr = 1; t.ld_addr = uint32_t(iso.size() - 1) & 0x3ffffff; t.ld_data = iso.back(); clock(); t.ld_wr = 0;
		while (t.ld_wait) clock();
		printf("the disc: %zu bytes, %zu sectors (the host's alone)\n", iso.size(), iso.size() / 2048);
	}
	else if (!iso.empty())
	{
		for (size_t i = 0; i < iso.size(); i++) { uint64_t &w = ddr[CDW + i / 8]; if (i % 8 == 0) w = 0; w |= uint64_t(iso[i]) << 8 * (i % 8); }
		t.ld_sel = 1;
		while (t.ld_wait) clock();
		t.ld_wr = 1; t.ld_addr = uint32_t(iso.size() - 1); t.ld_data = iso.back(); clock(); t.ld_wr = 0;
		while (t.ld_wait) clock();
		printf("the disc: %zu bytes, %zu sectors\n", iso.size(), iso.size() / 2048);
	}
	// download 5: into DDR3 like the boot ROM, so it waits for ld_wait
	t.ld_sel = 5;
	for (size_t i = 0; i < ram5.size(); )
	{
		t.ld_wr = !t.ld_wait;
		if (t.ld_wr) { t.ld_addr = uint32_t(i); t.ld_data = ram5[i]; i++; }
		clock();
		t.ld_wr = 0;
	}
	for (int i = 0; i < 16; i++) clock();
	for (size_t i = 0; i < ram5.size(); i++)
	{
		const size_t b = 0x01F00000 + i;           // DDR3 0x31F00000 + i, from the model's 0x30000000
		if (uint8_t(ddr[b / 8] >> 8 * (b % 8)) != ram5[i]) { printf("download 5: byte %zu wrong\n", i); return 1; }
	}
	printf("downloaded %zu bytes of RAM image (M2 0x40F00000)\n", ram5.size());
#endif
	t.ld_sel = 0;
	for (int i = 0; i < 16; i++) clock();
	ldcyc = cyc;
#ifdef M2_BOTH
	for (int a = 0; a < 2; a++)
	{
		const std::vector<uint8_t> &e = a ? rom_c : rom_f;
		const size_t at = a ? 0x200000 : 0;     // (DDR3 0x30000000 / 0x30200000, from the model's 0x30000000)
		for (size_t i = 0; i < e.size(); i++)
			if (uint8_t(ddr[(at + i) / 8] >> 8 * ((at + i) % 8)) != e[i])
			{
				printf("ROM area FAIL: the %s's area, byte %zu is %02X, not %02X\n", a ? "CD console" : "FZ-35S", i, unsigned(uint8_t(ddr[(at + i) / 8] >> 8 * ((at + i) % 8))), unsigned(e[i]));
				return 1;
			}
	}
	printf("ROM areas: the FZ-35S's holds the %zu bytes, the CD console's the %zu bytes the downloads should leave\n", rom_f.size(), rom_c.size());
#else
	for (uint32_t w = 0; w < rom.size() / 8; w++)
	{
		uint64_t e = 0;
		for (int b = 0; b < 8; b++) e |= uint64_t(rom[8 * w + b]) << 8 * b;
		if (ddr[w] != e) { printf("download: word %u is %016llX, not %016llX\n", w, (unsigned long long)ddr[w], (unsigned long long)e); return 1; }
	}
#endif
	printf("downloaded %zu bytes in %llu clocks\n", rom.size(), (unsigned long long)ldcyc);
#ifdef M2_SAVABLE
	}
#endif
#ifdef M2_CARD_CORE
	// the storage card in the core (rtl/m2_card.sv): its image slot (image 1) mounted as Main would, CARD=file: a 128 KB
	// file is loaded (the requests served here, a byte every 4 clocks), a missing file is mounted as 0 bytes (no card:
	// sim/card/mkblank.py makes a formatted one), no CARD: nothing mounted. The console build also has the FZ-35S's
	// M2XSRAM slot (image 2): SRAM=file, the same way. The core's requests go to the Machine option's slot (KonamiM2.sv
	// routes them), so that slot's file is served. FZ35SWITCH=1: the option is the other machine while the files are
	// mounted, then changes (still in reset): the core loads the new machine's file. The machine waits in reset
	// meanwhile, as KonamiM2.sv holds it (card_busy)
	t.card_opt = 1; t.card_readonly = 0; t.card_ack = 0; t.card_bwr = 0; t.card_osd = 0;
#ifdef M2_BOTH
	t.sram_mounted = 0;
	const bool fz35_switch = getenv("FZ35SWITCH") && atoi(getenv("FZ35SWITCH")) != 0;
	if (fz35_switch) t.fz35 = !t.fz35;
#endif
#ifndef M2_CARD_M10K
	const int req = 1024;           // (sd_blk_cnt 1)
#else
	const int req = 16384;          // (sd_blk_cnt 31)
#endif
	auto load_file = [](const char *path, std::vector<uint8_t> &img) {
		img.clear();
		if (FILE *f = fopen(path, "rb")) { img.resize(0x20000); img.resize(fread(img.data(), 1, img.size(), f)); fclose(f); }
	};
	auto serve = [&](const char *what) {
		uint64_t n = 0;
		int nreq = 0;
		for (int i = 0; i < 4; i++) { clock(); n++; }
		while (t.card_busy)
		{
			if (t.card_rd && !t.card_ack)
			{
#ifdef M2_BOTH
				const std::vector<uint8_t> &img = t.fz35 ? sram_file : card_file;
#else
				const std::vector<uint8_t> &img = card_file;
#endif
				const uint32_t base = t.card_lba * 512;
				for (int w = 0; w < 50; w++) clock();
				t.card_ack = 1;
				for (int i = 0; i < req; i++)
				{
					t.card_baddr = i; t.card_bdout = base + i < img.size() ? img[base + i] : 0; t.card_bwr = 1; clock();
					t.card_bwr = 0; clock(); clock(); clock();
				}
				t.card_ack = 0;
				nreq++;
			}
			clock(); n++;
		}
		printf("%s: %d load requests, ready after %llu clocks\n", what, nreq, (unsigned long long)n);
	};
	if (const char *cp = getenv("CARD"))
	{
		load_file(cp, card_file);
		t.card_size = card_file.size();
		t.card_mounted = 1; clock(); t.card_mounted = 0;
		printf("the card's file (image 1) mounted: %zu bytes\n", card_file.size());
		serve("  the core");
	}
#ifdef M2_BOTH
	if (const char *sp = getenv("SRAM"))
	{
		load_file(sp, sram_file);
		t.card_size = sram_file.size();
		t.sram_mounted = 1; clock(); t.sram_mounted = 0;
		printf("the M2XSRAM file (image 2) mounted: %zu bytes\n", sram_file.size());
		serve("  the core");
	}
	if (fz35_switch)
	{
		t.fz35 = !t.fz35;
		printf("the Machine option changed to %s\n", t.fz35 ? "the FZ-35S" : "the CD console");
		serve("  the core");
	}
#endif
#endif
	t.rst = 0;
#ifdef M2_CARD_CORE
	run0 = cyc;
#endif
#ifdef M2_FZ35
	fm_cyc = 0;         // (Main's log: seconds from the reset's end, as an emulator's from power-on)
#endif

	size_t k = 0;
	uint64_t last = cyc, start = cyc;
	auto check = [&](uint32_t pc) {
		if (k < limit && pc != pcs[k])
		{
			printf("instruction %zu: RTL %08X, MAME %08X (clock %llu)\n", k, pc, pcs[k], (unsigned long long)(cyc - start));
			printf("  MAME before:");
			for (size_t j = k >= 8 ? k - 8 : 0; j < k; j++) printf(" %08X", pcs[j]);
			printf("\n");
			bad = true;
		}
		k++;
	};
	while (k < limit && !bad)
	{
		clock();
		if (t.retire)
		{
			if (t.retire2) check(t.ipc0_o);
			if (!bad) check(t.ipc_o);
			last = cyc;
		}
		if (cyc - last > 100000) { printf("instruction %zu: nothing retired for 100000 clocks (MAME %08X)\n", k, pcs[k]); bad = true; }
	}
	printf("%s: %zu instructions in %llu clocks (%.2f clocks an instruction), last PC %08X; status: pc %08X count %u exc %u/%u, %u register accesses, last %08X %s %08X\n",
		bad ? "FAIL" : "PASS", std::min(k, limit), (unsigned long long)(cyc - start), double(cyc - start) / double(std::max<size_t>(k, 1)),
		k ? pcs[std::min(k, limit) - 1] : 0, t.st_pc[0], t.st_count[0], t.st_exc[0], t.st_nexc[0], t.st_ndev, t.st_dev_a, t.st_dev_w ? "<-" : "->", t.st_dev_d);
#ifdef MPEG_HPS_CHECK
	{
		// a build with MPEG_CTL and MPEG_HPS (-CFLAGS -DMPEG_HPS_CHECK): the block the MPEG unit shares with the ARM, at DDR3 0x30400000,
		// as its reset leaves it through the bus: the header, the count, the line the ARM writes and the log clear
		const uint32_t mb = 0x00400000u >> 3;
		int nz = 0;
		for (uint32_t i = 0; i < 4096; i++) if (ddr[mb + 0x200 + i]) nz++;
		for (uint32_t i = 8; i < 12; i++) if (ddr[mb + i]) nz++;
		bool ok = ddr[mb] == 0x4D324D5000010C12ull && nz == 0 && ddr[mb + 1] <= (cyc >> 20) && ddr[mb + 1] + 1 >= ((cyc - ldcyc) >> 20);
		printf("MPEG block: header %016llX, count %llu after %llu clocks, %d words of the log and the ARM's line not clear: %s\n", (unsigned long long)ddr[mb],
			(unsigned long long)ddr[mb + 1], (unsigned long long)cyc, nz, ok ? "as it should be" : "WRONG");
		if (!ok) bad = true;
	}
#endif
#ifdef MPEG_HPS_TEST
	// A build with MPEG_CTL and MPEG_HPS, run on a test ROM (made outside this repo) with
	// -n 0 -more N: the CPU gives the MPEG unit one picture after another (its data put in RAM here) and waits for each one's
	// end-of-picture bit; this bench is the ARM's side, in the DDR3 block at 0x30400000. So the unit's log, ring, line read and hold
	// go through the real register path, m2_bus and m2_boot. Checked: every log entry against the CPU's writes (seen at the
	// register access itself) and the pictures' ends; each picture's bytes in the ring; the first two pictures let go at once (no
	// "MPGD" yet); the later ones only after this bench has written their done word (3 ms after the end entry), and within a
	// poll of it.
	const uint32_t mt_mb = 0x00400000u >> 3;
	const int MT_L = 3005, MT_TOT = 3016, MT_NP = 6;
	auto mt_byte = [&](int pic, int j) -> uint8_t {
		if (j < MT_L - 4) return uint8_t(1 + (uint32_t(pic * 7919 + j) * 2654435761u >> 16) % 255);
		if (j < MT_L) return j == MT_L - 2 ? 1 : 0;          // 00 00 01 00: the start code that ends the picture
		return uint8_t(0xa0 + j % 16);
	};
	for (int i = 0; i < MT_NP + 4; i++)
		for (int j = 0; j < MT_TOT; j++)
		{
			uint32_t a = 0x01100000u + uint32_t(i) * 0x2000 + uint32_t(j);
			ddr[a / 8] = (ddr[a / 8] & ~(0xffull << 8 * (a % 8))) | uint64_t(mt_byte(i, j)) << 8 * (a % 8);
		}
	struct mt_ent { uint32_t kind; uint64_t payload; };
	std::deque<mt_ent> mt_exp;
	uint32_t mt_nd = t.st_ndev, mt_nlog = 0, mt_pos = 0, mt_seq = 0, mt_hb = 0;
	int mt_ends = 0, mt_done_pics = 0, mt_bad = 0;
	bool mt_attached = false, mt_end_open = false;
	uint64_t mt_end_clock = 0, mt_done_at = 0, mt_done_clock = 0, mt_once_max = 0, mt_held_min = ~0ull, mt_held_max = 0, mt_after_done_max = 0;
	auto mt_clock = [&]() {
		if (t.st_ndev != mt_nd)
		{
			mt_nd = t.st_ndev;
			if (t.st_dev_w && (t.st_dev_a >> 16) == 0x0008)
			{
				mt_exp.push_back({ 0, uint64_t((t.st_dev_a >> 2) & 0xff) << 32 | t.st_dev_d });
				if (t.st_dev_a == 0x00080004 && t.st_dev_d == 2)
				{
					mt_pos = (mt_pos + MT_L) & 0xffffff;
					mt_exp.push_back({ 1, uint64_t(MT_L) << 24 | mt_pos });
				}
				if (t.st_dev_a == 0x0008000c && (t.st_dev_d & 2) && t.st_dev_d != 0xff)     // (not the program's clear of all the bits)
				{
					// the CPU has seen the end-of-picture bit
					if (!mt_end_open) { printf("MPEG test: picture %d's end-of-picture bit before its end entry\n", mt_done_pics); mt_bad++; }
					else if (!mt_attached)
					{
						mt_once_max = std::max(mt_once_max, cyc - mt_end_clock);
						if (cyc - mt_end_clock > 3000) { printf("MPEG test: picture %d, no ARM side: let go after %llu clocks\n", mt_done_pics, (unsigned long long)(cyc - mt_end_clock)); mt_bad++; }
					}
					else if (!mt_done_clock) { printf("MPEG test: picture %d let go before its done word (%llu clocks after its end entry)\n", mt_done_pics, (unsigned long long)(cyc - mt_end_clock)); mt_bad++; }
					else
					{
						mt_held_min = std::min(mt_held_min, cyc - mt_end_clock); mt_held_max = std::max(mt_held_max, cyc - mt_end_clock);
						mt_after_done_max = std::max(mt_after_done_max, cyc - mt_done_clock);
						if (cyc - mt_done_clock > 16384 + 4000) { printf("MPEG test: picture %d let go %llu clocks after its done word\n", mt_done_pics, (unsigned long long)(cyc - mt_done_clock)); mt_bad++; }
					}
					mt_end_open = false; mt_done_clock = 0;
					mt_done_pics++;
					// (from the third picture on an ARM side is there)
					if (mt_done_pics == 2) { mt_attached = true; ddr[mt_mb + 8] = 0x4D50474400000000ull | ++mt_hb; }
				}
			}
		}
		if (mt_attached && cyc % 300000 == 0) ddr[mt_mb + 8] = 0x4D50474400000000ull | ++mt_hb;
		for (uint64_t e; (e = ddr[mt_mb + 0x200 + (mt_nlog & 4095)]) >> 63 && ((e >> 48) & 0x1fff) == mt_nlog; mt_nlog++)
		{
			uint32_t kind = uint32_t(e >> 61) & 3;
			uint64_t payload = e & 0xffffffffffffull;
			if (mt_exp.empty() || mt_exp.front().kind != kind || mt_exp.front().payload != payload)
			{
				printf("MPEG test: entry %u is kind %u %012llX, expected %s %012llX\n", mt_nlog, kind, (unsigned long long)payload, mt_exp.empty() ? "none" : mt_exp.front().kind ? "kind 1" : "kind 0",
					(unsigned long long)(mt_exp.empty() ? 0 : mt_exp.front().payload));
				mt_bad++;
			}
			if (!mt_exp.empty()) mt_exp.pop_front();
			if (kind == 1)
			{
				uint32_t pos = uint32_t(payload) & 0xffffff;
				for (int i = 0; i < MT_L; i++)
				{
					uint32_t a = 0x10000u + ((pos - MT_L + i) & 0x3ffff);
					if (uint8_t(ddr[mt_mb + a / 8] >> 8 * (a % 8)) != mt_byte(mt_ends, i)) { printf("MPEG test: picture %d's ring byte %d isn't its data\n", mt_ends, i); mt_bad++; break; }
				}
				mt_ends++; mt_seq = mt_nlog; mt_end_clock = cyc; mt_end_open = true;
				if (mt_attached) mt_done_at = cyc + 200000;
			}
		}
		if (mt_done_at && cyc >= mt_done_at) { ddr[mt_mb + 9] = 0x80000000ull | mt_seq; mt_done_clock = cyc; mt_done_at = 0; }
	};
#endif
	if (!bad && more)
	{
		// on past the trace: where it goes
		std::map<uint64_t, uint64_t> seen;     // register stub accesses: (address, write) -> times
		uint64_t lists = 0;                    // the Triangle Engine's, started
		uint32_t ndev = t.st_ndev;
#ifdef M2_CONSOLE
		// the bench as the ARM's host (hps/m2hostd/src): the same host as on the MiSTer, on this DDR3 model, run every 100 us
		// as the ARM side polls. It talks to the core only through the block (rtl/m2_hlink.sv): the doorbell posted there, its
		// writes into M2 RAM and its acknowledgements through the ring
		const size_t HB = (m2host::BLOCK_DDR3 - 0x30000000u) / 8;
		m2host::mem hm;
		hm.blk_rd = [&](uint32_t off) { return ddr[HB + off / 8]; };
		hm.blk_wr = [&](uint32_t off, uint64_t v) { ddr[HB + off / 8] = v; };
		hm.ram_rd8 = [&](uint32_t a) { const size_t b = size_t(m2host::RAM_DDR3 - 0x30000000u) + (a - 0x40000000u); return uint8_t(ddr[b / 8] >> 8 * (b % 8)); };
		// (the host's clock, as Main's: the drive's log and its retry guard)
		hm.now = [&] { return double(cyc) / 66666667.0; };
		m2host::host host(hm, stdout, stdout);
		// (a core with the CD port, M2_CDPORT: the host is the CD drive too, its disc the -iso file; LCCDCMD=1: its log)
		m2host::disc hdisc;
		if (!iso.empty())
		{
			hdisc.sectors = uint32_t(iso.size() / 2048);
			hdisc.read = [&](uint32_t lba, uint8_t *dst) { memcpy(dst, &iso[size_t(lba) * 2048], 2048); return true; };
		}
		host.set_disc(hdisc);
		if (getenv("LCCDCMD")) host.cd_log = stdout;
		// REMOTE=folder: the host folder served as "remote": the OS boots from its System.m2
		if (const char *r = getenv("REMOTE")) host.set_remote(r);
#endif
		uint64_t c0 = 0;
#ifdef M2_SAVABLE
		if (restored)
		{
			c0 = r_c; lists = r_lists; ndev = r_ndev;
			for (auto &kv : r_seen) seen[kv.first] = kv.second;
			size_t hp = 0;
			host.load([&](void *p, size_t n) { memcpy(p, r_host.data() + hp, n); hp += n; });
		}
		auto save_state = [&](uint64_t c) {
			VerilatedSave os;
			os.open(save_path);
			os << t;
			auto w = [&](const void *p, size_t n) { os.write(p, n); };
			uint64_t n = 0;
			w(&SAVE_MAGIC, 8);
			w(&c, 8);
			fields([&](void *p, size_t m) { w(p, m); });
			std::ostringstream rs; rs << rng; const std::string s = rs.str(); n = s.size(); w(&n, 8); w(s.data(), n);
			n = rq.size(); w(&n, 8); for (const rd &e : rq) w(&e, sizeof e);
			w(&lists, 8); w(&ndev, 4);
			n = seen.size(); w(&n, 8); for (const auto &kv : seen) { w(&kv.first, 8); w(&kv.second, 8); }
			std::vector<uint8_t> hb;
			host.save([&](const void *p, size_t m) { const uint8_t *b = static_cast<const uint8_t *>(p); hb.insert(hb.end(), b, b + m); });
			n = hb.size(); w(&n, 8); w(hb.data(), n);
			os.close();
			printf("saved %s at clock %llu of the run\n", save_path, (unsigned long long)c);
			fflush(stdout);
		};
#endif
		for (uint64_t c = c0; c < more; c++)
		{
#ifdef M2_SAVABLE
			if (save_path && c == save_at && !(restored && c == r_c)) save_state(c);
#endif
#ifdef M2_CONSOLE
			if (c % 6667 == 0) host.step();
#endif
			clock();
#ifdef MPEG_HPS_TEST
			mt_clock();
#endif
#ifdef M2_FZ35
			// VDULOG=N: from clock N, every access to the VDU's register page (0x00030000-0x00030FFF) and, each frame, the
			// clocks the VDU's output was on. FBDUMP=addr:bytes:clock,clock,...: at those clocks, M2 RAM from addr into
			// fb_<addr>_<clock>.bin (what the Triangle Engine drew)
			{
				static const uint64_t vdulog = getenv("VDULOG") ? strtoull(getenv("VDULOG"), nullptr, 0) : ~0ull;
				static uint32_t v_ndev = 0, v_on = 0;
				static int v_frame = -1;
				if (c >= vdulog)
				{
					if (t.st_ndev != v_ndev && (t.st_dev_a >> 12) == 0x00030)
						printf("VDU %llu %s %08x %08x pc %08X\n", (unsigned long long)c, t.st_dev_w ? "w" : "r", t.st_dev_a, t.st_dev_d, t.st_pc[0]);
					v_on += t.vdu_on;
					if (r_frame != v_frame)
					{
						if (v_frame >= 0) printf("VDU frame %d: on %u clocks\n", v_frame, v_on);
						v_frame = r_frame; v_on = 0;
					}
				}
				v_ndev = t.st_ndev;
				static std::vector<uint64_t> fb_at;
				static uint32_t fb_addr = 0, fb_len = 0;
				static bool fb_init = false;
				if (!fb_init)
				{
					fb_init = true;
					if (const char *v = getenv("FBDUMP"))
					{
						char *p;
						fb_addr = uint32_t(strtoul(v, &p, 0)); if (*p == ':') p++;
						fb_len = uint32_t(strtoul(p, &p, 0));
						while (*p == ':' || *p == ',') { p++; fb_at.push_back(strtoull(p, &p, 0)); }
					}
				}
				for (uint64_t at : fb_at)
					if (c == at)
					{
						char fn[64];
						snprintf(fn, sizeof fn, "fb_%08x_%llu.bin", fb_addr, (unsigned long long)c);
						if (FILE *f = fopen(fn, "wb"))
						{
							for (uint32_t i = 0; i < fb_len; i++)
							{
								const size_t b = size_t(0x01000000u) + ((fb_addr + i) & 0xffffffu);    // (M2 RAM: DDR3 0x31000000 +)
								fputc(int(uint8_t(ddr[b / 8] >> 8 * (b % 8))), f);
							}
							fclose(f);
							printf("FBDUMP %s\n", fn);
						}
					}
			}
#endif
			if (from && t.retire)
			{
				if (!fpc && (t.ipc_o == from || (t.retire2 && t.ipc0_o == from))) fpc = fopen("pcs.txt", "w");
				if (fpc && npc < 8000000)
				{
					if (t.retire2) fprintf(fpc, "%08X\n", t.ipc0_o);
					fprintf(fpc, "%08X\n", t.ipc_o);
					npc++;
				}
			}
			if (t.st_ndev != ndev)
			{
				ndev = t.st_ndev;
#ifdef M2_CONSOLE
				// (the Bridgit's doorbell and its console text: the host above, through rtl/m2_hlink.sv's block)
				// LCCDLOG=1: the drive's command bytes (CDE +0x28) and status bytes read (+0x2C), as MAME's M2_LCCD_LOG (sim/lccd)
				static const bool lccd_log = getenv("LCCDLOG") != nullptr;
				if (lccd_log && ((t.st_dev_w && t.st_dev_a == 0x04000028) || (!t.st_dev_w && t.st_dev_a == 0x0400002C)))
					printf("LCCDB %.6f %s %02x\n", double(c) / 66666667.0, t.st_dev_w ? "cmd" : "sts", t.st_dev_d & 0x1ff);
				if (lccd_log && t.st_dev_w && (t.st_dev_a & 0xfffffbc0) == 0x04000300)   // (the CD DMA registers, +0x400 the clear)
					printf("LCCDB %.6f dma %03x %08x\n", double(c) / 66666667.0, t.st_dev_a & 0x7ff, t.st_dev_d);
				// (and the CDE's interrupt status / enable, 0x18 / 0x1C, +0x400 the clear: writes, and reads of the status)
				if (lccd_log && ((t.st_dev_a & 0xfffffbf8) == 0x04000018) && (t.st_dev_w || (t.st_dev_a & 0x4) == 0))
					printf("LCCDB %.6f int %s %03x %08x\n", double(c) / 66666667.0, t.st_dev_w ? "w" : "r", t.st_dev_a & 0x7ff, t.st_dev_d);
				// CDELOG=1: the CDE's boot registers (serial debug control / read, reset, BBLOCK, BBLOCK_EN, SYSTEM_CONF,
				// VISA_DIS, the DMA and DEVn_SETUP registers; +0x400 the clears), each access with the CPU's last PC
				static const bool cde_log = getenv("CDELOG") != nullptr;
				static uint64_t cde_lines = 0, soft_resets = 0;
				if (cde_log && (t.st_dev_a >> 16) == 0x0400)
				{
					const uint32_t o = t.st_dev_a & 0xfbff;
					const bool hit = o == 0x00c || o == 0x010 || o == 0x020 || o == 0x204 || o == 0x208 || o == 0x280 || o == 0x284 ||
						o == 0x224 || o == 0x220 || (o >= 0x240 && o < 0x280) || (o >= 0x1000 && o < 0x1030);
					if (t.st_dev_w && o == 0x020 && (t.st_dev_d & 1)) soft_resets++;
					if (hit && cde_lines++ < 200000)
						printf("CDE %.6f %s %04x %08x pc %08X/%08X%s\n", double(c) / 66666667.0, t.st_dev_w ? "w" : "r", t.st_dev_a & 0xffff,
							t.st_dev_d, t.st_pc[0], t.st_pc[1], (t.st_dev_w && o == 0x020 && (t.st_dev_d & 1)) ? " SOFT RESET" : "");
				}
				// REGWATCH=hex: every access in the 16 MB from that address's top byte (e.g. 3C: BIOBUS slot 7)
				static const char *rw_env = getenv("REGWATCH");
				static const uint32_t rw_top = rw_env ? uint32_t(strtoul(rw_env, nullptr, 16)) : 0x100;
				if ((t.st_dev_a >> 24) == rw_top)
					printf("REG %.6f %s %08x %08x pc %08X\n", double(c) / 66666667.0, t.st_dev_w ? "w" : "r", t.st_dev_a, t.st_dev_d, t.st_pc[0]);
				// the CDE's debug serial port (CDE_SDBG_WRT, 0x04000014): the boot ROM's own text ("<", "M2 alive...")
				if (t.st_dev_w && t.st_dev_a == 0x04000014)
				{
					const char ch = char(t.st_dev_d & 0xff);
					putchar(ch == '\r' ? '\n' : ch);
					fflush(stdout);
				}
#endif
				uint64_t key = uint64_t(t.st_dev_a) << 1 | t.st_dev_w;
				if (t.st_dev_a == 0x0004000C && t.st_dev_w) lists++;
				if (seen[key]++ == 0)
					printf("  clock %llu, %u retired, pc %08X %08X: first %s %08X (%08X)\n",(unsigned long long)c, t.st_count[0], t.st_pc[0], t.st_pc[1],
						t.st_dev_w ? "write" : "read ", t.st_dev_a, t.st_dev_d);
			}
			if (c % 1000000 == 999999)
				printf("clock %llu: ppc1 pc %08X, %u retired, exceptions %u (last %u); ppc2 pc %08X, %u retired, exceptions %u (last %u); %u register accesses, %llu lists\n",(unsigned long long)c + 1,
					t.st_pc[0], t.st_count[0], t.st_nexc[0], t.st_exc[0], t.st_pc[1], t.st_count[1], t.st_nexc[1], t.st_exc[1], t.st_ndev, (unsigned long long)lists);
#ifdef M2_CONSOLE
			// HOSTSTAT=1: the host's CD counts with each line above
			static const bool hoststat = getenv("HOSTSTAT") != nullptr;
			if (hoststat && c % 1000000 == 999999)
				printf("  host: %llu CD events, %llu blocks, %llu waits, %llu lost, %llu doorbells, %llu writes\n", (unsigned long long)host.cd_events,
					(unsigned long long)host.cd_blocks, (unsigned long long)host.cd_waits, (unsigned long long)host.cd_lost,
					(unsigned long long)host.doorbells, (unsigned long long)host.writes);
			// HOSTPEEK=hex: M2 RAM's 8 bytes there with each line (e.g. a CD DMA buffer, to see a block land)
			static const uint32_t peek = getenv("HOSTPEEK") ? uint32_t(strtoul(getenv("HOSTPEEK"), nullptr, 16)) : 0;
			if (peek && c % 1000000 == 999999)
			{
				const size_t b = size_t(m2host::RAM_DDR3 - 0x30000000u) + (peek - 0x40000000u);
				printf("  peek %08X:", peek);
				for (int k = 0; k < 8; k++) printf(" %02x", unsigned(uint8_t(ddr[(b + k) / 8] >> 8 * ((b + k) % 8))));
				printf("\n");
			}
#endif
		}
	}
#ifdef MPEG_HPS_TEST
	{
		bool ok = mt_bad == 0 && mt_done_pics >= MT_NP && ddr[mt_mb] == 0x4D324D5000010C12ull;
		printf("MPEG test: %d pictures given and let go, %u log entries (%zu of the CPU's writes not in the log yet), header %016llX\n", mt_done_pics, mt_nlog, mt_exp.size(),
			(unsigned long long)ddr[mt_mb]);
		printf("MPEG test: with no ARM side let go within %llu clocks of the end entry; with one, %llu-%llu clocks after it (the done word comes 200000 after), at most %llu after the done word: %s\n",
			(unsigned long long)mt_once_max, (unsigned long long)mt_held_min, (unsigned long long)mt_held_max, (unsigned long long)mt_after_done_max, ok ? "PASS" : "FAIL");
		if (!ok) bad = true;
	}
#endif
#ifdef M2_FZ35
	printf("Main: %llu polls, %llu commands, %llu packets, %llu words to the core, %llu from it, %llu hard disk sectors written\n",
		(unsigned long long)fm.n_polls, (unsigned long long)fm.n_cmds, (unsigned long long)fm.n_pkts, (unsigned long long)fm.n_words_out,
		(unsigned long long)fm.n_words_in, (unsigned long long)fm.hd_writes);
	if (fm.log) fclose(fm.log);
#endif
#ifdef M2_CARD_CORE
	if (card_osd_at) printf("the card slot: %d write-back requests of 1 KB served\n", cw_n);
	if (const char *v = getenv("CARDOUT"))
		if (FILE *f = fopen(v, "wb")) { fwrite(card_file.data(), 1, card_file.size(), f); fclose(f); }
#ifdef M2_BOTH
	if (const char *v = getenv("SRAMOUT"))
		if (FILE *f = fopen(v, "wb")) { fwrite(sram_file.data(), 1, sram_file.size(), f); fclose(f); }
#endif
#endif
#ifdef M2_FZ35
	// SRAMDUMP=file: M2XSRAM after the run (DDR3 0x30C00000, 128 KB), its bytes in the CPU's order (0x3FC00000 on)
	if (const char *v = getenv("SRAMDUMP"))
		if (FILE *f = fopen(v, "wb"))
		{
			for (size_t i = 0; i < 0x20000; i++) { const size_t b = 0x00C00000 + i; fputc(int(uint8_t(ddr[b / 8] >> 8 * (b % 8))), f); }
			fclose(f);
		}
#endif
#ifdef M2_BOTH
	{
		const bool other = rom_reads[t.fz35 ? 1 : 0] != 0;
		printf("ROM area reads: %llu words of the FZ-35S's, %llu of the CD console's; the %s's own only: %s\n", (unsigned long long)rom_reads[0],
			(unsigned long long)rom_reads[1], t.fz35 ? "FZ-35S" : "CD console", other ? "FAIL" : "yes");
		if (other) bad = true;
	}
#endif
#ifdef M2_CONSOLE
	// (download 5, the development RAM image: how much of it is still in M2 RAM after the run)
	if (!ram5.empty())
	{
		size_t same = 0;
		for (size_t i = 0; i < ram5.size(); i++) { const size_t b = 0x01F00000 + i; same += uint8_t(ddr[b / 8] >> 8 * (b % 8)) == ram5[i]; }
		printf("ROM area note: the RAM image (M2 0x40F00000) after the run: %zu of its %zu bytes as downloaded\n", same, ram5.size());
	}
#endif
	if (fpc) fclose(fpc);
	if (fata) fclose(fata);
	return bad ? 1 : 0;
}
