// fz35_main.h: the bench's MiSTer Main for the FZ-35S build (M2_FZ35): its IDE drives as Main's ide.cpp / ide_cdrom.cpp
// serve ao486's IDE core, speaking to the core word by word on the EXT_BUS (rtl/hps_ext.v: commands 0x61 write, 0x62 read,
// 0x63 the requests; the IDE core at 0xF000). The master is a CD / DVD-ROM drive (a 2,048-byte-sector image), the slave a
// hard disk (a raw image, or a blank disk of N sectors; its writes kept in memory, the file never written).
//
// Main's code as it answers today, with four additions the FZ-35S's discs need (each can be turned off for a test):
//   TOC2   READ TOC format 2, the full TOC (points A0, A1, A2 and track 1)
//   BE     READ CD (0xBE), the user data of 2,048-byte sectors
//   AD     READ DISC STRUCTURE (0xAD): on a DVD, GOOD with zeroed data; on a CD, ILLEGAL REQUEST 05/30/02
//   READY  the drive ready from the first command (stock Main answers the first one NOT READY after a mount)
// Main's timing is only roughly modeled: it polls every POLL clocks, moves a word every WORD clocks, and (as ide.cpp) goes on
// with a hard disk transfer's next blocks within the poll, waiting up to 1 ms for each and 4 ms in all.
//
// The model runs as a coroutine (ucontext) beside the clock: pre() before each clock sets EXT_BUS's inputs, post() after it
// reads its outputs and resumes Main when its word, wait or poll is done.
#pragma once
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <map>
#include <string>
#include <ucontext.h>
#include <vector>

struct fz35_main
{
	// ---- the bench's side ----
	uint8_t *ext_ctl = nullptr;     // EXT_BUS[35:33]: bit 1 the I/O enable, bit 0 the strobe
	uint16_t *ext_in = nullptr;     // EXT_BUS[31:16]
	const uint8_t *ext_oe = nullptr;
	const uint16_t *ext_out = nullptr;
	std::function<double()> now;    // emulated seconds, for the log
	FILE *log = nullptr;            // one line per ATA command and packet
	int WORD = 8, POLL = 2000;
	bool opt_toc2 = true, opt_be = true, opt_ad = true, opt_ready = true;

	// the drives: cd_path an image of 2,048-byte sectors; hd_path a raw image, or hd_blank sectors of zeros
	std::string cd_path, hd_path;
	uint64_t hd_blank = 0;

	// counts
	uint64_t n_cmds = 0, n_pkts = 0, n_words_out = 0, n_words_in = 0, n_polls = 0, hd_writes = 0;

	bool open()
	{
		if (!cd_path.empty())
		{
			cdf = fopen(cd_path.c_str(), "rb");
			if (!cdf) { perror(cd_path.c_str()); return false; }
			fseek(cdf, 0, SEEK_END);
			const uint64_t sz = uint64_t(ftello(cdf));
			drive_t &d = drv[0];
			d.present = 1; d.cd = 1; d.spb = 16;
			d.frames = uint32_t(sz / 2048);
			for (int i = 0; i < 10; i++) d.id[i] = 0;
			d.id[0] = 0x8580;
			set_str(d.id, 10, 10, "AOCD0000");
			set_str(d.id, 27, 20, "");
			d.id[49] = 1 << 9; d.id[53] = 7; d.id[65] = d.id[66] = d.id[67] = d.id[68] = 120;
			d.id[80] = 0x7e; d.id[82] = (1 << 9) | (1 << 4); d.id[83] = 1 << 14; d.id[84] = 1 << 14;
			d.id[85] = (1 << 14) | (1 << 9) | (1 << 4); d.id[87] = 1 << 14;
			d.id[93] = 1 | (1 << 14) | (1 << 13) | (1 << 9) | (1 << 8) | (1 << 3) | (1 << 1) | (1 << 0);
			d.load_state = opt_ready ? 0 : 1;
			name_into_id(d, base(cd_path));
		}
		if (!hd_path.empty() || hd_blank)
		{
			drive_t &d = drv[1];
			if (!hd_path.empty())
			{
				hdf = fopen(hd_path.c_str(), "rb");
				if (!hdf) { perror(hd_path.c_str()); return false; }
				fseek(hdf, 0, SEEK_END);
				d.total_sectors = uint32_t(uint64_t(ftello(hdf)) / 512);
			}
			else d.total_sectors = uint32_t(hd_blank);
			d.present = 1; d.cd = 0; d.spb = 16;
			set_geometry(d, 63, 16);
			hdd_identify(d);
			name_into_id(d, hd_path.empty() ? "blank" : base(hd_path));
		}
		return true;
	}

	// ---- the clock ----
	void pre()
	{
		if (!started) start();
		*ext_ctl = 0;
		if (op == OP_WORD)
		{
			*ext_ctl = (k == 0) ? 3 : 2;
			if (k == 0) *ext_in = w_out;
		}
		else if (op == OP_BEGIN) *ext_ctl = 2;
	}
	void post()
	{
		clk++;
		switch (op)
		{
		case OP_WORD:
			if (k == 0) w_in = *ext_oe ? *ext_out : 0;    // (hps_ext's answer, set at the strobe's clock)
			if (++k >= WORD) resume();
			break;
		case OP_BEGIN: case OP_END:
			if (++k >= 2) resume();
			break;
		case OP_WAIT:
			if (++k >= wait_n) resume();
			break;
		default: break;
		}
	}

private:
	enum { OP_NONE, OP_BEGIN, OP_WORD, OP_END, OP_WAIT };
	int op = OP_NONE, k = 0, wait_n = 0;
	uint64_t clk = 0;                   // (the bench's clocks, for Main's time: 66.67 a microsecond)
	uint16_t w_out = 0, w_in = 0;
	bool started = false;
	ucontext_t ctx_bench, ctx_main;
	std::vector<uint8_t> stack;
	FILE *cdf = nullptr, *hdf = nullptr;
	std::map<uint32_t, std::vector<uint8_t>> hd_over;    // the hard disk's written sectors

	static void entry(uint32_t lo, uint32_t hi)
	{
		fz35_main *m = reinterpret_cast<fz35_main *>((uintptr_t(hi) << 32) | lo);
		m->run();
	}
	void start()
	{
		started = true;
		stack.resize(1 << 20);
		getcontext(&ctx_main);
		ctx_main.uc_stack.ss_sp = stack.data();
		ctx_main.uc_stack.ss_size = stack.size();
		ctx_main.uc_link = &ctx_bench;
		const uintptr_t p = uintptr_t(this);
		makecontext(&ctx_main, (void (*)())entry, 2, uint32_t(p), uint32_t(p >> 32));
		swapcontext(&ctx_bench, &ctx_main);
	}
	void resume() { k = 0; op = OP_NONE; swapcontext(&ctx_bench, &ctx_main); }
	void yield() { k = 0; swapcontext(&ctx_main, &ctx_bench); }

	// ---- Main's SPI to the FPGA (EnableIO / spi_w / DisableIO) ----
	void io_begin() { op = OP_BEGIN; yield(); }
	void io_end() { op = OP_END; yield(); }
	uint16_t spi_w(uint16_t v) { w_out = v; op = OP_WORD; yield(); return w_in; }
	void wait_clocks(int n) { wait_n = n; op = OP_WAIT; yield(); }

	static constexpr uint16_t BASE = 0xF000;
	void ide_reg_set(uint16_t reg, uint16_t value)
	{
		io_begin(); spi_w(0x61); spi_w(BASE + reg); spi_w(0); spi_w(value); io_end();
	}
	void sendbuf(uint16_t reg, uint32_t n, const uint16_t *d)
	{
		io_begin(); spi_w(0x61); spi_w(BASE + reg); spi_w(0);
		for (uint32_t i = 0; i < n; i++) spi_w(d[i]);
		io_end();
		n_words_out += n;
	}
	void recvbuf(uint16_t reg, uint32_t n, uint16_t *d)
	{
		io_begin(); spi_w(0x62); spi_w(BASE + reg); spi_w(0);
		for (uint32_t i = 0; i < n; i++) d[i] = spi_w(0);
		io_end();
		n_words_in += n;
	}
	uint16_t ide_check()
	{
		io_begin();
		uint16_t res = spi_w(0x63);
		if (!res) res = uint8_t(spi_w(0));
		io_end();
		return res;
	}
	// ide.cpp ide_wait_req / ide_xfer_budget_left: within one poll Main waits up to 1 ms for the core's next request, and goes on
	// moving a transfer's blocks for up to 4 ms
	uint64_t us() const { return clk * 3 / 200; }
	uint16_t ide_wait_req()
	{
		uint32_t spins = 0;
		const uint64_t start = us();
		for (;;)
		{
			const uint16_t all = ide_check();
			const uint16_t req = all & 7;
			if (req) return req;
			if ((all >> 3) & 7) return 0;
			if (!(++spins & 15) && us() - start >= 1000) return 0;
		}
	}
	bool budget_left(uint64_t start) const { return us() - start < 4000; }
	void read_continue()
	{
		const uint64_t start = us();
		while (read_send_block() && budget_left(start) && ide_wait_req() == 5) {}
	}
	void write_continue(uint64_t start)
	{
		while (budget_left(start) && ide_wait_req() == 5 && write_recv_block()) {}
	}

	// ---- Main's types (ide.h), the parts used ----
	struct regs_t
	{
		uint8_t io_done = 0, io_fast = 0, features = 0, sector_count = 0, sector = 0;
		uint16_t cylinder = 0;
		uint8_t head = 0, drv = 0, lba = 0, cmd = 0;
		uint16_t pkt_size_limit = 0, pkt_io_size = 0;
		uint32_t pkt_lba = 0, pkt_cnt = 0;
		uint8_t io_size = 0, error = 0, status = 0;
	};
	struct drive_t
	{
		uint8_t present = 0, cd = 0;
		uint16_t cylinders = 0, heads = 0, spt = 0;
		uint32_t total_sectors = 0, spb = 0;
		uint8_t load_state = 0, sense_key = 0, asc = 0, ascq = 0;
		uint32_t frames = 0;
		uint16_t id[256] = {};
	};
	enum { STATE_IDLE = 0, STATE_RESET, STATE_INIT_RW, STATE_WAIT_PKT_CMD, STATE_WAIT_PKT_RD, STATE_WAIT_PKT_END,
		STATE_WAIT_PKT_MODE, STATE_WAIT_RD, STATE_WAIT_WR };
	enum : uint8_t { ST_BSY = 0x80, ST_RDY = 0x40, ST_RDP = 0x20, ST_DSC = 0x10, ST_DRQ = 0x08, ST_IRQ = 0x04, ST_END = 0x02, ST_ERR = 0x01 };
	static constexpr uint32_t IO_MAX = 32;

	regs_t regs;
	uint32_t state = STATE_IDLE, null = 0, xfer_lba = 0;
	uint16_t xfer_cnt = 0;
	uint8_t xfer_multi = 0, xfer_irq = 0;
	drive_t drv[2];
	uint8_t ide_buf[IO_MAX * 512] = {};
	uint8_t rd_buf[IO_MAX * 512] = {};
	uint32_t cd_lba = 0;

	// ---- Main's loop: the drives set up (ide_img_set), then a poll every POLL clocks (x86_ide_poll) ----
	void run()
	{
		for (int d = 0; d < 2; d++) ide_reg_set(6, uint16_t((drv[d].present ? 9 : 8) << (d * 4)));
		ide_reg_set(6, 0x200);
		for (;;)
		{
			wait_clocks(POLL);
			const uint16_t req = ide_check();
			n_polls++;
			ide_io(req & 7);
		}
	}

	void send_data(const void *data, uint32_t words)
	{
		std::vector<uint16_t> w(words);
		memcpy(w.data(), data, words * 2);
		sendbuf(255, words, w.data());
	}
	void recv_data(void *data, uint32_t words)
	{
		std::vector<uint16_t> w(words);
		recvbuf(255, words, w.data());
		memcpy(data, w.data(), words * 2);
	}

	// ide.cpp ide_get_regs / ide_set_regs
	void get_regs()
	{
		uint16_t w[6];
		recvbuf(0, 6, w);
		const uint32_t d0 = w[0] | (uint32_t(w[1]) << 16), d1 = w[2] | (uint32_t(w[3]) << 16), d2 = w[4] | (uint32_t(w[5]) << 16);
		regs.io_done = d0 & 1; regs.io_fast = d0 & 2; regs.features = uint8_t(d0 >> 8);
		regs.sector_count = uint8_t(d0 >> 16); regs.sector = uint8_t(d0 >> 24);
		regs.cylinder = d1 & 0xffff;
		regs.head = (d2 >> 16) & 0xf; regs.drv = (d2 >> 20) & 1; regs.lba = (d2 >> 22) & 1; regs.cmd = uint8_t(d2 >> 24);
		regs.error = 0; regs.status = 0;
	}
	void set_regs()
	{
		drive_t &d = drv[regs.drv];
		if (!d.cd && !(regs.status & (ST_BSY | ST_ERR))) regs.status |= ST_DSC;
		const uint8_t b[12] = {
			uint8_t(d.cd ? 0x80 : regs.io_size), regs.error, regs.sector_count, regs.sector,
			uint8_t(regs.cylinder), uint8_t(regs.cylinder >> 8), 0, 0,
			uint8_t(d.cd ? regs.pkt_io_size : 0), uint8_t(d.cd ? regs.pkt_io_size >> 8 : 0),
			uint8_t((regs.lba ? 0xe0 : 0xa0) | (regs.drv ? 0x10 : 0x00) | regs.head), regs.status };
		uint16_t w[6];
		for (int i = 0; i < 6; i++) w[i] = b[2 * i] | (b[2 * i + 1] << 8);
		sendbuf(0, 6, w);
	}

	// a command as the host wrote its task file (a packet command's line waits for its packet)
	char a0pfx[96] = {};
	void logcmd()
	{
		n_cmds++;
		if (!log) return;
		snprintf(a0pfx, sizeof a0pfx, "%.4f ATA %s cmd %02x f%02x n%02x s%02x c%04x d%02x", now(), regs.drv ? "S" : "M", regs.cmd, regs.features,
			regs.sector_count, regs.sector, regs.cylinder, (regs.lba ? 0xe0 : 0xa0) | (regs.drv ? 0x10 : 0) | regs.head);
		if (regs.cmd != 0xa0) fprintf(log, "%s\n", a0pfx);
	}

	// ide.cpp ide_io
	void ide_io(int req)
	{
		if (req == 0)
		{
			if (state == STATE_RESET) { state = STATE_IDLE; regs.status = ST_RDY; set_regs(); }
		}
		else if (req == 4)
		{
			state = STATE_IDLE;
			get_regs();
			logcmd();
			int err;
			if (regs.cmd == 0xfa) err = 1;
			else if (drv[regs.drv].cd) err = cdrom_handle_cmd();
			else if (!drv[regs.drv].present) err = 1;
			else err = handle_hdd();
			if (err)
			{
				if (log) fprintf(log, "%.4f MAIN: %s cmd %02x -> ABRT\n", now(), regs.drv ? "slave" : "master", regs.cmd);
				regs.status = ST_RDY | ST_ERR | ST_IRQ; regs.error = 0x04; set_regs();
			}
		}
		else if (req == 5)
		{
			if (state == STATE_WAIT_RD) read_continue();
			else if (state == STATE_WAIT_WR) { const uint64_t start = us(); if (write_recv_block()) write_continue(start); }
			else if (state == STATE_WAIT_PKT_CMD) cdrom_handle_pkt();
			else if (state == STATE_WAIT_PKT_RD)
			{
				if (regs.pkt_cnt) cdrom_read();
				else cdrom_reply(0);
			}
			else if (state == STATE_WAIT_PKT_MODE)
			{
				recv_data(ide_buf, 256);
				cdrom_reply(0);
			}
			else { state = STATE_IDLE; regs.status = ST_RDY | ST_ERR | ST_IRQ; regs.error = 0x04; set_regs(); }
		}
		else if (req == 6)
		{
			get_regs();
			if (log && state != STATE_RESET) fprintf(log, "%.4f MAIN: reset (drive %u)\n", now(), regs.drv);
			regs.head = 0;
			regs.error = drv[regs.drv].cd ? 1 : 0;
			regs.sector = 1;
			regs.sector_count = 1;
			regs.cylinder = !drv[regs.drv].present ? 0xffff : drv[regs.drv].cd ? 0xeb14 : 0x0000;
			regs.status = ST_BSY;
			set_regs();
			state = STATE_RESET;
		}
	}

	// ---- the hard disk (ide.cpp) ----
	static const char *base(const std::string &p)
	{
		const size_t s = p.find_last_of('/');
		return p.c_str() + (s == std::string::npos ? 0 : s + 1);
	}
	static void set_str(uint16_t *id, int w, int words, const char *s)
	{
		for (int i = 0; i < words; i++)
		{
			const char a = *s ? *s++ : ' ';
			const char b = *s ? *s++ : ' ';
			id[w + i] = uint16_t((uint8_t(a) << 8) | uint8_t(b));
		}
	}
	static void name_into_id(drive_t &d, const char *name)
	{
		for (int i = 0; i < 20; i++)
		{
			if (*name) d.id[27 + i] = uint16_t(((*name++) << 8) | 0x20);
			if (*name) d.id[27 + i] = uint16_t((d.id[27 + i] & 0xff00) | uint8_t(*name++));
		}
	}
	static void set_geometry(drive_t &d, uint16_t sectors, uint16_t heads)
	{
		d.heads = heads ? heads : 16;
		d.spt = sectors ? sectors : 256;
		uint32_t cyl = uint32_t(uint64_t(d.total_sectors) / (d.heads * d.spt));
		if (cyl > 65535) cyl = 65535;
		d.cylinders = uint16_t(cyl);
	}
	static void hdd_identify(drive_t &d)
	{
		uint16_t *id = d.id;
		memset(id, 0, sizeof(d.id));
		id[0] = 0x0040; id[1] = d.cylinders; id[3] = d.heads; id[4] = uint16_t(512 * d.spt); id[5] = 512; id[6] = d.spt;
		set_str(id, 10, 10, "AOHD00000");
		id[20] = 3; id[21] = 512; id[22] = 4;
		set_str(id, 27, 20, "");
		id[47] = 0x8020; id[48] = 1; id[49] = 1 << 9; id[50] = 0x4001; id[51] = 0x0200; id[52] = 0x0200; id[53] = 0x0007;
		id[54] = d.cylinders; id[55] = d.heads; id[56] = d.spt;
		id[57] = d.total_sectors & 0xffff; id[58] = d.total_sectors >> 16; id[59] = 0x110;
		id[60] = d.total_sectors & 0xffff; id[61] = d.total_sectors >> 16;
		id[65] = id[66] = id[67] = id[68] = 120;
		id[80] = 0x007e; id[82] = (1 << 14) | (1 << 9); id[83] = (1 << 14) | (1 << 13) | (1 << 12); id[84] = 1 << 14;
		id[85] = (1 << 14) | (1 << 9); id[86] = (1 << 14) | (1 << 13) | (1 << 12); id[87] = 1 << 14;
		id[93] = (1 << 14) | (1 << 13) | (1 << 9) | (1 << 8) | (1 << 3) | (1 << 1) | (1 << 0);
		id[100] = d.total_sectors & 0xffff; id[101] = d.total_sectors >> 16;
	}
	uint32_t get_lba()
	{
		if (regs.lba) return regs.sector | (uint32_t(regs.cylinder) << 8) | (uint32_t(regs.head) << 24);
		drive_t &d = drv[regs.drv];
		uint32_t lba = regs.cylinder;
		lba *= d.heads; lba += regs.head; lba *= d.spt; lba += regs.sector - 1;
		return lba;
	}
	void put_lba(uint32_t lba)
	{
		lba--;
		if (regs.lba) { regs.sector = uint8_t(lba); lba >>= 8; regs.cylinder = uint16_t(lba); lba >>= 16; regs.head = lba & 0xf; }
		else
		{
			drive_t &d = drv[regs.drv];
			const uint32_t hspt = d.heads * d.spt;
			regs.cylinder = uint16_t(lba / hspt); lba %= hspt; regs.head = uint8_t(lba / d.spt); lba %= d.spt; regs.sector = uint8_t(lba + 1);
		}
	}
	uint16_t get_cnt()
	{
		drive_t &d = drv[regs.drv];
		uint16_t cnt = regs.sector_count;
		if (!cnt || cnt > d.spb) cnt = uint16_t(d.spb);
		return cnt;
	}
	int readhdd(uint32_t lba, int cnt, uint8_t *buf)
	{
		for (int i = 0; i < cnt; i++)
		{
			if (lba + i >= drv[1].total_sectors) return 0;
			auto o = hd_over.find(lba + i);
			if (o != hd_over.end()) memcpy(buf + i * 512, o->second.data(), 512);
			else if (hdf)
			{
				fseeko(hdf, off_t(uint64_t(lba + i) * 512), SEEK_SET);
				if (fread(buf + i * 512, 1, 512, hdf) != 512) return 0;
			}
			else memset(buf + i * 512, 0, 512);
		}
		return 1;
	}
	int read_send_block()
	{
		uint32_t cnt = xfer_cnt;
		xfer_lba += cnt;
		regs.sector_count = uint8_t(regs.sector_count - cnt);
		put_lba(xfer_lba);
		regs.io_size = uint8_t(cnt);
		regs.status = ST_RDP | ST_RDY | ST_DRQ | ST_IRQ;
		if (!regs.sector_count) regs.status |= ST_END;
		send_data(rd_buf, cnt * 256);
		regs.status &= ~ST_RDP;
		set_regs();
		if (!regs.sector_count) { state = STATE_IDLE; return 0; }
		cnt = xfer_multi ? get_cnt() : 1;
		xfer_cnt = uint16_t(cnt);
		if (!null) null = (readhdd(xfer_lba, int(cnt), rd_buf) <= 0);
		if (null) memset(rd_buf, 0, cnt * 512);
		state = STATE_WAIT_RD;
		return 1;
	}
	void process_read(int multi)
	{
		const uint32_t lba = get_lba();
		const uint32_t cnt = multi ? get_cnt() : 1;
		null = (lba >= drv[regs.drv].total_sectors);
		if (!null) null = (readhdd(lba, int(cnt), rd_buf) <= 0);
		if (null) memset(rd_buf, 0, cnt * 512);
		xfer_lba = lba; xfer_cnt = uint16_t(cnt); xfer_multi = uint8_t(multi);
		read_continue();
	}
	void write_request_block()
	{
		const uint32_t cnt = xfer_multi ? get_cnt() : 1;
		xfer_cnt = uint16_t(cnt);
		regs.status = ST_RDY | ST_DRQ | xfer_irq;
		xfer_irq = ST_IRQ;
		regs.io_size = uint8_t(cnt);
		set_regs();
		state = STATE_WAIT_WR;
	}
	int write_recv_block()
	{
		const uint32_t cnt = xfer_cnt;
		recv_data(ide_buf, cnt * 256);
		uint32_t lba = xfer_lba;
		if (!null)
			for (uint32_t i = 0; i < cnt; i++)
			{
				if (lba + i >= drv[1].total_sectors) { null = 1; break; }
				// (the sector as it was, for the log: how many bytes the write changed)
				uint8_t was[512];
				const bool had = readhdd(lba + i, 1, was) > 0;
				hd_over[lba + i].assign(ide_buf + i * 512, ide_buf + (i + 1) * 512);
				hd_writes++;
				if (log)        // (each sector written, its CRC-32: to compare with another run's or an emulator's disk)
				{
					const uint8_t *s = ide_buf + i * 512;
					uint32_t c = 0xffffffffu;
					for (int j = 0; j < 512; j++) { c ^= s[j]; for (int q = 0; q < 8; q++) c = (c >> 1) ^ (0xedb88320u & (0u - (c & 1))); }
					int changed = 0;
					for (int j = 0; j < 512; j++) changed += had && was[j] != s[j];
					fprintf(log, "%.4f MAIN: wrote %08x crc %08x, %d bytes changed\n", now(), lba + i, ~c, changed);
					// (the first sectors' first 64 bytes, to see the byte order)
					if (hd_writes <= 64)
					{
						fprintf(log, "    ");
						for (int j = 0; j < 64; j++) fprintf(log, "%02x", s[j]);
						fprintf(log, "  ");
						for (int j = 0; j < 64; j++) fputc(s[j] >= 32 && s[j] < 127 ? s[j] : '.', log);
						fprintf(log, "\n");
					}
				}
			}
		lba += cnt;
		xfer_lba = lba;
		regs.sector_count = uint8_t(regs.sector_count - cnt);
		put_lba(lba);
		if (!regs.sector_count) { state = STATE_IDLE; regs.status = ST_RDY | ST_IRQ; set_regs(); return 0; }
		write_request_block();
		return 1;
	}
	void process_write(int multi)
	{
		const uint32_t lba = get_lba();
		null = (lba >= drv[regs.drv].total_sectors);
		xfer_lba = lba; xfer_multi = uint8_t(multi); xfer_irq = 0;
		write_request_block();
		write_continue(us());
	}
	int handle_hdd()
	{
		drive_t &d = drv[regs.drv];
		switch (regs.cmd)
		{
		case 0xec:
		{
			const uint8_t dr = regs.drv;
			regs = regs_t(); regs.drv = dr;
			regs.io_size = 1;
			regs.status = ST_RDY | ST_DRQ | ST_IRQ | ST_END;
			send_data(d.id, 256);
			set_regs();
			break;
		}
		case 0xc4: process_read(1); break;
		case 0x20: case 0x21: process_read(0); break;
		case 0xc5: process_write(1); break;
		case 0x30: case 0x31: process_write(0); break;
		case 0xc6:
			if (regs.sector_count > IO_MAX) return 1;
			d.spb = regs.sector_count;
			regs.status = ST_RDY | ST_IRQ; set_regs();
			break;
		case 0x08: return 1;
		case 0x10: case 0x11: case 0x12: case 0x13: case 0x14: case 0x15: case 0x16: case 0x17:
		case 0x18: case 0x19: case 0x1a: case 0x1b: case 0x1c: case 0x1d: case 0x1e: case 0x1f:
			regs.status = ST_RDY | ST_IRQ; regs.cylinder = 0; set_regs();
			break;
		case 0x40: case 0x70: case 0xe3:
			regs.error = 0; regs.status = ST_RDY | ST_DSC | ST_IRQ; set_regs();
			break;
		case 0x90:
			regs.error = 0x01; regs.status = ST_RDY | ST_DSC | ST_IRQ; set_regs();
			break;
		case 0x91:
			set_geometry(d, regs.sector_count, uint16_t(regs.head + 1));
			regs.status = ST_RDY | ST_IRQ; set_regs();
			break;
		default:
			return 1;
		}
		return 0;
	}

	// ---- the CD / DVD-ROM drive (ide_cdrom.cpp) ----
	void pkt_send(const void *data, uint16_t size)
	{
		regs.pkt_io_size = uint16_t((size + 1) / 2);
		if (data != ide_buf) memmove(ide_buf, data, size);
		send_data(ide_buf, regs.pkt_io_size);
		regs.cylinder = size;
		regs.sector_count = 2;
		regs.status = ST_RDY | ST_DRQ | ST_IRQ;
		set_regs();
		state = STATE_WAIT_PKT_RD;
	}
	void cdrom_reply(uint8_t error, uint8_t asc = 0, uint8_t ascq = 0, uint8_t extra = 0)
	{
		drive_t &d = drv[regs.drv];
		state = STATE_IDLE;
		regs.sector_count = 3;
		regs.status = uint8_t(ST_RDY | ST_IRQ | (error ? ST_ERR : 0) | extra);
		regs.error = uint8_t(error << 4);
		d.sense_key = error; d.asc = asc; d.ascq = ascq;
		set_regs();
	}
	void cdrom_nodisk()
	{
		drive_t &d = drv[regs.drv];
		if (d.load_state && d.load_state < 3) d.load_state--;
		cdrom_reply(2);
	}
	int cdrom_handle_cmd()
	{
		drive_t &d = drv[regs.drv];
		switch (regs.cmd)
		{
		case 0xa1:
		{
			send_data(d.id, 256);
			const uint8_t dr = regs.drv;
			regs = regs_t(); regs.drv = dr;
			regs.pkt_io_size = 256;
			regs.status = ST_RDY | ST_DRQ | ST_IRQ | ST_END;
			set_regs();
			state = STATE_IDLE;
			break;
		}
		case 0xec:
			regs.sector = 1; regs.sector_count = 1; regs.cylinder = 0xeb14; regs.head = 0; regs.io_size = 0;
			return 1;
		case 0xa0:
			if (regs.features & 1) return 1;
			regs.pkt_size_limit = regs.cylinder;
			if (!regs.pkt_size_limit) regs.pkt_size_limit = IO_MAX * 512;
			regs.pkt_io_size = 6;
			regs.sector_count = 1;
			regs.status = ST_RDY | ST_DRQ;
			set_regs();
			state = STATE_WAIT_PKT_CMD;
			break;
		case 0x08:
			regs.sector = 1; regs.sector_count = 1; regs.cylinder = 0xeb14; regs.head = 0;
			regs.error = 1; regs.io_size = 0; regs.status = 0;
			set_regs();
			break;
		case 0xef:
			if (regs.features == 0x03) { regs.status = ST_RDY | ST_IRQ; set_regs(); break; }
			return 1;
		default:
			return 1;
		}
		return 0;
	}
	void cdrom_read()
	{
		uint32_t cnt = regs.pkt_cnt;
		if ((cnt * 4) > IO_MAX) cnt = IO_MAX / 4;
		while ((cnt * 2048) > regs.pkt_size_limit) { if (cnt <= 1) break; cnt--; }
		drive_t &d = drv[regs.drv];
		if (state == STATE_INIT_RW) { cd_lba = regs.pkt_lba; null = 0; }
		if (regs.pkt_lba >= d.frames) { null = 1; memset(ide_buf, 0, cnt * 2048); }
		else
			for (uint32_t i = 0; i < cnt; i++)
			{
				if (!null)
				{
					null = !(cd_lba < d.frames && fseeko(cdf, off_t(uint64_t(cd_lba) * 2048), SEEK_SET) == 0 &&
						fread(ide_buf + i * 2048, 1, 2048, cdf) == 2048);
				}
				if (null) memset(ide_buf + i * 2048, 0, 2048);
				cd_lba++;
			}
		regs.pkt_cnt -= cnt;
		pkt_send(ide_buf, uint16_t(cnt * 2048));
	}
	int read_toc(const uint8_t *cmdbuf)
	{
		drive_t &d = drv[regs.drv];
		const unsigned alloc = (cmdbuf[7] << 8) | cmdbuf[8];
		const uint8_t format = cmdbuf[2] & 0xf, trk = cmdbuf[6];
		const bool time = (cmdbuf[1] >> 1) & 1;
		uint8_t *b = ide_buf;
		memset(b, 0, 8);
		uint8_t *w = b + 2;
		auto addr = [&](uint32_t lba) {
			if (time) { const uint32_t f = lba + 150; *w++ = 0; *w++ = uint8_t(f / (75 * 60)); *w++ = (f / 75) % 60; *w++ = f % 75; }
			else { *w++ = uint8_t(lba >> 24); *w++ = uint8_t(lba >> 16); *w++ = uint8_t(lba >> 8); *w++ = uint8_t(lba); }
		};
		if (format == 1)
		{
			*w++ = 1; *w++ = 1;
			*w++ = 0; *w++ = (0x40 >> 4) | 0x10; *w++ = 1; *w++ = 0; addr(0);
		}
		else if (format == 0)
		{
			*w++ = 1; *w++ = 1;
			if (1 >= trk && (w + 8) <= (b + alloc)) { *w++ = 0; *w++ = (0x40 >> 4) | 0x10; *w++ = 1; *w++ = 0; addr(0); }
			if ((w + 8) <= (b + alloc)) { *w++ = 0; *w++ = 0x14; *w++ = 0xaa; *w++ = 0; addr(d.frames); }
		}
		else if (format == 2 && opt_toc2)
		{
			// TOC2: the full TOC for one data track: points A0, A1, A2, 1
			auto msf = [&](uint32_t lba) { const uint32_t f = lba + 150; *w++ = uint8_t(f / (75 * 60)); *w++ = (f / 75) % 60; *w++ = f % 75; };
			*w++ = 1; *w++ = 1;
			const uint8_t pts[4] = { 0xa0, 0xa1, 0xa2, 0x01 };
			for (uint8_t pt : pts)
			{
				*w++ = 1; *w++ = 0x14; *w++ = 0; *w++ = pt; *w++ = 0; *w++ = 0; *w++ = 0; *w++ = 0;
				if (pt == 0xa0 || pt == 0xa1) { *w++ = 1; *w++ = 0; *w++ = 0; }
				else if (pt == 0xa2) msf(d.frames);
				else msf(0);
			}
			const unsigned len = unsigned(w - b) - 2;
			b[0] = uint8_t(len >> 8); b[1] = uint8_t(len);
			return int(std::min<unsigned>(unsigned(w - b), alloc));
		}
		else
			return 8;
		const unsigned x = unsigned(w - b) - 2;
		b[0] = uint8_t(x >> 8); b[1] = uint8_t(x);
		return int(w - b);
	}
	uint16_t mode_sense(int page)
	{
		uint8_t *b = ide_buf, *w = b, *plen;
		memset(b, 0, 8); w += 8;
		bool valid = false;
		if (page == 0x01 || page == 0x3f) { valid = true; *w++ = 1; plen = w; *w++ = 0; *w++ = 0; *w++ = 3; *w++ = 0; *w++ = 0; *w++ = 0; *w++ = 0; *plen = uint8_t(w - plen - 1); }
		if (page == 0x0e || page == 0x3f)
		{
			valid = true; *w++ = 0x0e; plen = w; *w++ = 0;
			const uint8_t p[14] = { 0x04, 0, 0, 0, 0, 75, 0x01, 0xff, 0x02, 0xff, 0, 0, 0, 0 };
			memcpy(w, p, 14); w += 14; *plen = uint8_t(w - plen - 1);
		}
		if (page == 0x2a || page == 0x3f)
		{
			valid = true; *w++ = 0x2a; plen = w; *w++ = 0;
			const uint8_t p[14] = { 0x07, 0x00, 0x71, 0xff, 0x2f, 0x03, (176 * 8) >> 8, (176 * 8) & 0xff, 1, 0, (6 * 256) >> 8, 0, (176 * 8) >> 8, (176 * 8) & 0xff };
			memcpy(w, p, 14); w += 14; *plen = uint8_t(w - plen - 1);
		}
		if (!valid) { *w++ = uint8_t(page); *w++ = 6; memset(w, 0, 6); w += 6; }
		const uint32_t x = uint32_t(w - b) - 2;
		b[0] = uint8_t(x >> 8); b[1] = uint8_t(x);
		return uint16_t(x + 2);
	}
	int get_sense(drive_t &d)
	{
		auto set = [&](uint8_t sk, uint8_t asc, uint8_t ascq) { memset(ide_buf, 0, 18); ide_buf[0] = 0x70; ide_buf[2] = sk & 0xf; ide_buf[12] = asc; ide_buf[13] = ascq; };
		switch (d.load_state)
		{
		case 3: set(2, 0x3a, 0); break;
		case 2: set(2, 4, 1); d.load_state--; break;
		case 1: set(2, 28, 0); d.load_state--; break;
		default:
			set(d.sense_key, d.asc, d.ascq);
			if (d.sense_key == 6) d.sense_key = d.asc = d.ascq = 0;
			break;
		}
		return 18;
	}
	void cdrom_handle_pkt()
	{
		drive_t &d = drv[regs.drv];
		uint8_t cmdbuf[16] = {};
		recv_data(cmdbuf, 6);
		ide_reg_set(7, 0);      // (ide_reset_buf: the IDE core's buffer pointer back to 0 for the reply)
		n_pkts++;
		if (log)
		{
			fprintf(log, "%s pkt", a0pfx);
			for (int i = 0; i < 12; i++) fprintf(log, " %02x", cmdbuf[i]);
			fprintf(log, "\n");
		}
		regs.pkt_cnt = 0;
		int err = 0;
		if (d.load_state)
			if (cmdbuf[0] != 0x46 && cmdbuf[0] != 0x4a && cmdbuf[0] != 0x12 && cmdbuf[0] != 0x03)
			{
				if (log) fprintf(log, "%.4f MAIN: pkt %02x -> not ready (load_state %u)\n", now(), cmdbuf[0], d.load_state);
				cdrom_nodisk();
				return;
			}
		switch (cmdbuf[0])
		{
		case 0xa8: case 0x28:
			regs.pkt_cnt = (cmdbuf[0] == 0x28) ? ((cmdbuf[7] << 8) | cmdbuf[8]) : ((uint32_t(cmdbuf[6]) << 24) | (cmdbuf[7] << 16) | (cmdbuf[8] << 8) | cmdbuf[9]);
			regs.pkt_lba = (uint32_t(cmdbuf[2]) << 24) | (cmdbuf[3] << 16) | (cmdbuf[4] << 8) | cmdbuf[5];
			if (!regs.pkt_cnt) { cdrom_reply(0); break; }
			state = STATE_INIT_RW;
			cdrom_read();
			break;
		case 0x25:
		{
			const uint32_t tmp = d.frames;
			const uint8_t b[8] = { uint8_t(tmp >> 24), uint8_t(tmp >> 16), uint8_t(tmp >> 8), uint8_t(tmp), 0, 0, 0x08, 0x00 };
			memcpy(ide_buf, b, 8);
			pkt_send(ide_buf, 8);
			break;
		}
		case 0x2b: cdrom_reply(0, 0, 0, ST_DSC); break;
		case 0x1b: case 0x1e: case 0x35: case 0x4e: case 0x45: case 0x47: cdrom_reply(0); break;
		case 0x4b: cdrom_reply(5, 0x2c); break;
		case 0x5a: pkt_send(ide_buf, mode_sense(cmdbuf[2])); break;
		case 0x43: pkt_send(ide_buf, uint16_t(read_toc(cmdbuf))); break;
		case 0x12:
		{
			const uint8_t maxlen = cmdbuf[4];
			memset(ide_buf, 0, 47);
			ide_buf[0] = 5; ide_buf[1] = 0x80; ide_buf[3] = 0x21; ide_buf[4] = uint8_t(maxlen - 5);
			memcpy(ide_buf + 8, "MiSTer  CDROM           ", 24);
			memset(ide_buf + 32, ' ', 15);
			pkt_send(ide_buf, maxlen);
			break;
		}
		case 0x46:
		{
			uint16_t maxlen = uint16_t((cmdbuf[7] << 8) | cmdbuf[8]);
			if (cmdbuf[2] == 0 && cmdbuf[3] == 0)
			{
				if (!maxlen) { cdrom_reply(0); break; }
				if (maxlen > 16) maxlen = 16;
				memset(ide_buf, 0, 16);
				ide_buf[3] = 0x0f; ide_buf[7] = 0x08; ide_buf[10] = 0x03; ide_buf[11] = 0x04; ide_buf[13] = 0x08; ide_buf[14] = 0x01;
				pkt_send(ide_buf, maxlen);
			}
			else cdrom_reply(5, 0x24);
			break;
		}
		case 0x03: pkt_send(ide_buf, uint16_t(get_sense(d))); break;
		case 0x55:
			regs.cylinder = uint16_t((cmdbuf[7] << 8) | cmdbuf[8]);
			if (regs.cylinder > 512) regs.cylinder = 512;
			regs.pkt_io_size = uint16_t((regs.cylinder + 1) / 2);
			regs.sector_count = 0;
			regs.status = ST_RDY | ST_DRQ | ST_IRQ;
			set_regs();
			state = STATE_WAIT_PKT_MODE;
			break;
		case 0x00: cdrom_reply(0, 0); break;
		case 0xad:
			if (opt_ad)
			{
				// AD: a CD (up to 449,999 sectors) is rejected as a drive rejects a DVD structure on a CD; a DVD gets GOOD and the
				// allocation length of zeros (format 4: a 14-byte header)
				if (d.frames <= 449999) { cdrom_reply(5, 0x30, 0x02); break; }
				const uint16_t len = uint16_t((cmdbuf[8] << 8) | cmdbuf[9]);
				memset(ide_buf, 0, len);
				if ((cmdbuf[1] & 0x0f) == 0 && cmdbuf[7] == 0x04 && len > 1) ide_buf[1] = 0x0e;
				if (!len) { cdrom_reply(0); break; }
				pkt_send(ide_buf, len);
				break;
			}
			err = 1;
			break;
		case 0xbe:
			if (opt_be)
			{
				// BE: READ CD with the user data only (the flags the discs use): as READ(12)
				const uint8_t flags = cmdbuf[9];
				if (flags != 0x10 && flags != 0x00 && log) fprintf(log, "%.4f MAIN: READ CD flags %02x not modeled (user data only)\n", now(), flags);
				regs.pkt_cnt = (uint32_t(cmdbuf[6]) << 16) | (cmdbuf[7] << 8) | cmdbuf[8];
				regs.pkt_lba = (uint32_t(cmdbuf[2]) << 24) | (cmdbuf[3] << 16) | (cmdbuf[4] << 8) | cmdbuf[5];
				if (!regs.pkt_cnt || !flags) { cdrom_reply(0); break; }
				state = STATE_INIT_RW;
				cdrom_read();
				break;
			}
			err = 1;
			break;
		default:
			err = 1;
			break;
		}
		if (err)
		{
			if (log) fprintf(log, "%.4f MAIN: pkt %02x -> ILLEGAL REQUEST 05/20/00\n", now(), cmdbuf[0]);
			cdrom_reply(5, 0x20);
		}
	}
};
