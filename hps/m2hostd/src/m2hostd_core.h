// m2hostd_core: the M2 development card's host, the ARM's side of PROTOCOL.md (rtl/m2_hlink.sv on the core's side), on any
// mapping of the block and of M2 RAM: on a MiSTer the modified Main maps them, the core's bench (sim/m2boot) gives its
// DDR3 model. What it answers is what MAME's konamim2.cpp (host_doorbell, host_request, host_deliver_reply, console_deliver,
// monitor_tick) answers with no host folder: console text printed; every file system request "no such filesystem" except the
// OS's mount of "remote" (an empty one: a failed mount crashes the OS); the shell's command line "rom" (run the disc); the
// kernel's monitor stops (task launches, module loads, exceptions) printed and let go on.
//
// With a host folder (`remote`, set_remote), the file system requests are answered from it as MAME's -share_directory
// answers them (konamim2.cpp host_fs_request, read only): the OS then boots from the folder's System.m2 ("Booting app from
// CD-ROM, OS from remote"), which 1996 discs on OS V32 need with this boot image (their own kernel doesn't start under it).
// The boot ROM takes a host's OS over a disc's unless the disc's is newer by its RomTag (diplib.replace.c), and every disc's
// RomTag says 22.0: with the folder served, every disc would run the folder's kernel, and a title with newer modules of its
// own (IMSA) runs them on that kernel and fails. So the folder is served only to a disc whose own kernel (the first ELF of
// its RSA_M2_OS component file) is older than the folder's, or that has none, and to no disc; any other disc gets the empty
// "remote" and boots its own OS, as a console with no host does (set_disc, disc_os).
//
// Protocol version 2 (a core with the CD port, rtl/m2_cdport.sv): the host is also the console's CD drive (the LCCD:
// m2lccd.h, the same file as MAME's). The core passes on the CPU's command words and the frames' ticks as events; the
// host answers with status packets, the frame timer's setting and each frame's block. The CD DMA registers stay in the
// core. With a version 1 core the drive is idle.
#pragma once
#include "m2lccd.h"
#include <cstdint>
#include <cstdio>
#include <deque>
#include <array>
#include <string>
#include <vector>
#include <functional>
#include <filesystem>
#include <map>

namespace m2host
{
	constexpr uint32_t MAGIC = 0x4D32484C;     // "M2HL"
	constexpr uint32_t OFF_DOOR = 0x000, OFF_HEAD = 0x008, OFF_TAIL = 0x040, OFF_RING = 0x1000, RING_N = 512;
	constexpr uint32_t BLOCK_DDR3 = 0x30460000;  // the block's DDR3 address
	constexpr uint32_t BLOCK_BYTES = 0xA000;     // (version 1: 0x2000; version 2 adds the CD's block slots)
	// version 2: the CD port
	constexpr uint32_t OFF_EVW = 0x010, OFF_EVR = 0x800, EV_N = 256;      // the core's events: their count, their ring
	constexpr uint32_t OFF_SLOT = 0x2000, SLOT_BYTES = 0x1000, SLOT_N = 8; // the frames' blocks on their way to the core
	constexpr uint32_t TAIL_DISC = 0x10000;                               // the tail word's bit 16: a disc is in
	constexpr uint64_t TAIL_MARK = uint64_t(0x4832) << 32;                // [47:32], with the reset count in [31:24]: the host has seen this reset
	constexpr uint32_t FRAME_1X = 888889;                                 // the core's clocks in a frame at 1x (66.67 MHz / 75)
	constexpr uint32_t RAM_DDR3 = 0x31000000;    // M2 RAM 0x40000000 + (16 MB)
	constexpr uint32_t RAM_BYTES = 0x01000000;

	struct mem
	{
		std::function<uint64_t(uint32_t)> blk_rd;          // a 64-bit word of the block (its offset)
		std::function<void(uint32_t, uint64_t)> blk_wr;
		std::function<uint8_t(uint32_t)> ram_rd8;          // a byte of M2 RAM (its M2 address, 0x40000000 +)
		std::function<double()> now;                       // seconds, for the drive's log and its retry guard (optional)
	};

	// the disc in the drive: a plain image of 2,048-byte sectors, one data track
	struct disc
	{
		uint32_t sectors = 0;                              // 0: no disc
		std::function<bool(uint32_t, uint8_t *)> read;     // a sector's 2,048 bytes; false: unreadable (zeros are sent)
		std::function<bool(uint32_t)> ready;               // optional: can this sector be read without waiting? (if not, the
		                                                   // daemon starts its read; the frame waits, commands don't)
		std::function<void(uint32_t)> ahead;               // optional: sectors from here on will be wanted soon (a seek's target,
		                                                   // and every 64 sectors of a play): the daemon has the kernel read ahead
	};

	class host
	{
	public:
		host(const mem &m, FILE *text, FILE *log) : m_(m), text_(text), log_(log), cd_host_(*this), cd_(cd_host_) { }
		std::string shell_line = "rom";    // what the shell's prompt gets
		// the host folder served as "remote" (empty: an empty "remote"); set before the core's block appears
		void set_remote(const std::string &dir);
		uint64_t fs_requests = 0, fs_bytes = 0;   // file system requests answered from the folder; bytes read
		bool disc_mp_driver = false;       // the disc's mp.driver wins over the folder's (MAME's "MP Driver": V32 titles)
		// the disc (before the core's reset: the drive, like MAME's, takes a disc as there from the start)
		// (it also decides whether the host folder is served to this disc: see the note at the top)
		void set_disc(const disc &d) { disc_ = d; pick_remote(); }
		// called when the core's block appears or the core is reset, before the drive starts again: the place to change the
		// disc (set_disc), as a drive takes one only at its reset (m2hostd: the image now mounted in the OSD)
		std::function<void()> on_reset;
		// tests: the drive's frame timer settings counted on from here (tb_cd's TB_TIMER_ID: a boot that passes 255)
		void test_timer_id(uint32_t id) { cd_.m_timer_id = id; }
		// the drive's Fast setting (m2lccd.h FAST_HZ; the CD console's "CD speed", which the modified Main reads from the OSD)
		void set_cd_fast(bool on) { cd_.m_fast = on; }
		// a tick's timer number: the core's ticks carry its low 8 bits (PROTOCOL.md), the drive counts on past 255; a tick
		// of the setting now gets the whole number, any other a number that isn't it (the drive drops it)
		uint32_t tick_id(uint8_t id8) const { return (cd_.m_timer_id & ~0xffu) | id8; }
		FILE *cd_log = nullptr;            // the drive's commands and status packets, as MAME's M2_LCCD_LOG prints them
		uint64_t cd_events = 0, cd_blocks = 0, cd_lost = 0, cd_waits = 0;
		uint64_t cd_local = 0, cd_stale = 0;   // state queries the port answered itself; of those, with a state that wasn't the drive's
		// once every 50-100 us: false while the core's block isn't there (no magic)
		bool step();
		// the next step that finds the block starts a new session (m2hostd: the console core loaded again after another
		// core; the old session's reset count could be the new core's by chance)
		void detach() { attached_ = false; }
		uint64_t doorbells = 0, writes = 0;
		// the host's state, for the bench's save and restore (sim/m2boot -save-at / -restore)
		void save(const std::function<void(const void *, size_t)> &w) const;
		void load(const std::function<void(void *, size_t)> &r);

	private:
		const mem m_;
		FILE *text_, *log_;
		bool attached_ = false;
		uint32_t epoch_ = ~0u, handled_ = ~0u;
		uint16_t tail_ = 0;
		bool kernel_running_ = false;
		int mon_state_ = 0;                // 0 idle, 1 waiting for the info, 2 for a task / module name, 3 for the GPRs
		uint32_t mon_cause_ = 0;
		std::deque<std::array<uint8_t, 32>> replies_;
		// (kind 0: a write of M2 RAM; 1: the acknowledgement; 2: a ready-made ring entry in raw; 3: the next of blocks_, its slot to choose)
		struct ent { uint32_t a; uint32_t d; uint8_t be; bool ack; uint8_t kind; uint64_t raw; };
		std::vector<ent> q_;

		// the CD drive (version 2)
		class cd_host final : public m2lccd::host
		{
		public:
			explicit cd_host(m2host::host &h) : h_(h) { }
			bool disc_loaded() override { return h_.disc_.sectors != 0; }
			uint32_t last_track() override { return 1; }
			uint32_t track_start(uint32_t track) override { return track == 0xaa ? h_.disc_.sectors : 0; }
			bool track_is_audio(uint32_t) override { return false; }
			uint32_t track_at(uint32_t) override { return 0; }
			void read_data(uint32_t lba, uint8_t *dst) override;
			void sector(const uint8_t *block) override;
			void write_memory(uint32_t, const uint8_t *, uint32_t) override { }   // (the core's: the CD DMA registers are there)
			void interrupt(uint32_t) override { }                                  // (the core's, with the block or the packet)
			void status_fifo(const std::vector<uint8_t> &bytes) override;
			void status_timer() override { h_.cd_deliver_ = true; }
			void frame_timer(uint32_t hz, uint32_t id) override;
			void trace(char kind, const std::vector<uint8_t> &bytes) override;
			// (the retry guard's clock: mem::now; none given, 0)
			uint64_t time_us() override { return h_.m_.now ? uint64_t(h_.m_.now() * 1e6) : 0; }
		private:
			m2host::host &h_;
		};
		friend class cd_host;
		disc disc_;
		cd_host cd_host_;
		m2lccd::drive cd_;
		bool cd_on_ = false;               // the core has the CD port
		bool cd_deliver_ = false;
		std::deque<uint8_t> ticks_;        // frames that tick but wait for their sector (each its timer's number)
		bool cd_tick_ready();
		uint16_t ev_rd_ = 0;               // the core's events taken
		std::deque<std::array<uint8_t, m2lccd::BLOCK_SIZE>> blocks_;
		uint8_t slot_next_ = 0;
		uint16_t slot_at_[SLOT_N] = { };   // the ring entry (its number + 1) that last used each slot
		bool slot_used_[SLOT_N] = { };
		void raw(uint64_t w) { q_.push_back({ 0, 0, 0, false, 2, w }); }
		// ([63:48]: the core's events answered, all answers before this tail: the port answers state queries itself while
		// that is its own count and the ring is taken)
		uint64_t tail_word() const { return uint64_t(ev_ack_) << 48 | TAIL_MARK | uint64_t(epoch_ & 0xff) << 24 | (disc_.sectors ? TAIL_DISC : 0) |
		                                    tail_; }
		uint16_t ev_ack_ = 0;
		void cd_reset();
		void cd_step();

		uint8_t rd8(uint32_t a) { return m_.ram_rd8(a); }
		uint32_t rd32(uint32_t a) { return uint32_t(rd8(a)) << 24 | uint32_t(rd8(a + 1)) << 16 | uint32_t(rd8(a + 2)) << 8 | rd8(a + 3); }
		std::string rds(uint32_t a);
		void wr8(uint32_t a, uint8_t v);
		void wr32(uint32_t a, uint32_t v) { for (int i = 0; i < 4; i++) wr8(a + i, uint8_t(v >> (24 - 8 * i))); }
		void ack() { q_.push_back({ 0, 0, 0, true, 1, 0 }); }
		void reset_state();
		void doorbell(uint32_t v);
		void request();
		void poll();

		// the host folder (konamim2.cpp host_fs_*)
		std::filesystem::path remote_;
		bool folder_ = false;              // there is a host folder
		bool remote_on_ = false;           // it is served to this disc (pick_remote)
		uint8_t os_version_ = 0, os_revision_ = 0;   // the folder's kernel's: other files (not versioned ELF) take it
		void pick_remote();
		bool disc_os(uint8_t &version, uint8_t &revision);   // the disc's own kernel's version; false: it has no OS
		std::map<uint32_t, std::filesystem::path> tokens_;
		uint32_t next_token_ = 1;
		void fs_request(uint8_t cmd, std::array<uint8_t, 32> &r);
		bool fs_lookup(std::filesystem::path &path);
		void fs_entry(uint32_t buf, uint32_t len, const std::filesystem::path &path);
		void flush(uint16_t head);
	};
}
