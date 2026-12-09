// m2hostd_core: see m2hostd_core.h; the protocol: PROTOCOL.md
#include "m2hostd_core.h"
#include <atomic>
#include <algorithm>
#include <cstring>

namespace m2host
{
	// the debugger block's buffers (dbinfo.16m, at 0x40FFFF00): the OS's request, the host's reply, console text, the monitor's in and out
	constexpr uint32_t H_RECV = 0x40FFFFC0, H_SEND = 0x40FFFFE0, H_TEXT = 0x40FFFF80, H_MIN = 0x40FFFD00, H_MOUT = 0x40FFFB00;

	std::string host::rds(uint32_t a)
	{
		std::string s;
		for (int i = 0; a && i < 64; i++) { const char ch = char(rd8(a + i)); if (!ch) break; s += ch; }
		return s;
	}

	// a byte into M2 RAM: bytes in the same 32-bit word one after another go as one entry
	void host::wr8(uint32_t a, uint8_t v)
	{
		const uint32_t w = a & ~3u, lane = a & 3;
		if (q_.empty() || q_.back().kind != 0 || q_.back().a != w) q_.push_back({ w, 0, 0, false, 0, 0 });
		q_.back().d = (q_.back().d & ~(0xffu << 8 * lane)) | uint32_t(v) << 8 * lane;
		q_.back().be |= uint8_t(1u << lane);
	}

	void host::save(const std::function<void(const void *, size_t)> &w) const
	{
		auto put = [&](const auto &v) { w(&v, sizeof v); };
		put(attached_); put(epoch_); put(handled_); put(tail_); put(kernel_running_); put(mon_state_); put(mon_cause_);
		put(doorbells); put(writes);
		const uint32_t nr = uint32_t(replies_.size()), nq = uint32_t(q_.size()), ns = uint32_t(shell_line.size());
		put(nr); for (const auto &r : replies_) w(r.data(), r.size());
		put(nq); for (const auto &e : q_) put(e);
		put(ns); w(shell_line.data(), ns);
		// the CD drive (its command in progress and its waiting packets are not kept, as in MAME's save states)
		put(cd_on_); put(ev_rd_); put(slot_next_); put(slot_at_); put(slot_used_); put(cd_events); put(cd_blocks); put(cd_lost);
		put(cd_.m_sts_ok); put(cd_.m_sts_armed); put(cd_.m_state); put(cd_.m_format); put(cd_.m_speed); put(cd_.m_cip_report);
		put(cd_.m_qcode_report); put(cd_.m_switch_report); put(cd_.m_frame); put(cd_.m_leadin); put(cd_.m_toc_index); put(cd_.m_timer_id); put(cd_.m_seeked); put(cd_.m_start_ticks); put(cd_.m_seek_us);
		const uint32_t nb = uint32_t(blocks_.size());
		put(nb); for (const auto &b : blocks_) w(b.data(), b.size());
	}

	void host::load(const std::function<void(void *, size_t)> &r)
	{
		auto get = [&](auto &v) { r(&v, sizeof v); };
		get(attached_); get(epoch_); get(handled_); get(tail_); get(kernel_running_); get(mon_state_); get(mon_cause_);
		get(doorbells); get(writes);
		uint32_t nr, nq, ns;
		get(nr); replies_.resize(nr); for (auto &x : replies_) r(x.data(), x.size());
		get(nq); q_.resize(nq); for (auto &e : q_) get(e);
		get(ns); shell_line.resize(ns); r(&shell_line[0], ns);
		get(cd_on_); get(ev_rd_); get(slot_next_); get(slot_at_); get(slot_used_); get(cd_events); get(cd_blocks); get(cd_lost);
		get(cd_.m_sts_ok); get(cd_.m_sts_armed); get(cd_.m_state); get(cd_.m_format); get(cd_.m_speed); get(cd_.m_cip_report);
		get(cd_.m_qcode_report); get(cd_.m_switch_report); get(cd_.m_frame); get(cd_.m_leadin); get(cd_.m_toc_index); get(cd_.m_timer_id); get(cd_.m_seeked); get(cd_.m_start_ticks); get(cd_.m_seek_us);
		uint32_t nb;
		get(nb); blocks_.resize(nb); for (auto &b : blocks_) r(b.data(), b.size());
	}

	void host::reset_state()
	{
		handled_ = ~0u; kernel_running_ = false; mon_state_ = 0; mon_cause_ = 0; replies_.clear(); q_.clear();
		tokens_.clear(); next_token_ = 1;
	}

	void host::flush(uint16_t head)
	{
		bool any = false;
		size_t i = 0;
		// a slot is the core's no more once the head has passed the entry that last used it: freed here, at every flush, so its
		// mark never falls half the 16-bit count behind the head (it did once the host folder's writes, ~50,000 entries of
		// System.m2, went through the ring between two blocks: the old mark then read as "not passed" and the drive stopped)
		for (uint32_t s = 0; s < SLOT_N; s++)
			if (slot_used_[s] && uint16_t(head - slot_at_[s]) < 0x8000) slot_used_[s] = false;
		for (; i < q_.size() && uint16_t(tail_ - head) < RING_N; i++)
		{
			const ent &e = q_[i];
			uint64_t w;
			if (e.kind == 3)
			{
				// a frame's block: into a slot the core is done with (the entry that used it is taken, and one after it:
				// the core takes an entry when the one before is done), then the entry that names the slot
				const uint8_t s = slot_next_;
				if (slot_used_[s]) break;   // (head hasn't passed it: later)
				const auto &b = blocks_.front();
				for (uint32_t o = 0; o < m2lccd::BLOCK_SIZE; o += 8)
				{
					uint64_t v = 0;
					for (int k = 0; k < 8; k++) v |= uint64_t(b[o + k]) << 8 * k;
					m_.blk_wr(OFF_SLOT + SLOT_BYTES * s + o, v);
				}
				blocks_.pop_front();
				slot_used_[s] = true; slot_at_[s] = uint16_t(tail_ + 2); slot_next_ = uint8_t((s + 1) % SLOT_N);
				w = uint64_t(3) << 62 | uint64_t(3) << 58 | s;
			}
			else
				w = e.kind == 2 ? e.raw : e.ack ? uint64_t(2) << 62 :
					uint64_t(1) << 62 | uint64_t(e.be & 15) << 58 | uint64_t((e.a - 0x40000000u) >> 2 & 0x3fffff) << 34 | e.d;
			m_.blk_wr(OFF_RING + 8 * (tail_ % RING_N), w);
			tail_++;
			any = true;
			if (e.kind == 0) writes++;
		}
		q_.erase(q_.begin(), q_.begin() + i);
		// the events answered: all of them, when nothing of their answers is still here (an entry not yet in the ring, a
		// frame waiting for its sector)
		uint16_t ack = ev_ack_;
		if (cd_on_ && q_.empty() && ticks_.empty()) ack = ev_rd_;
		if (any || ack != ev_ack_)
		{
			ev_ack_ = ack;
			std::atomic_thread_fence(std::memory_order_seq_cst);   // (the entries before the tail that says they're there)
			m_.blk_wr(OFF_TAIL, tail_word());
		}
	}

	bool host::step()
	{
		const uint64_t hw = m_.blk_rd(OFF_HEAD);
		if (uint32_t(hw >> 32) != MAGIC) { if (attached_) fprintf(log_, "[host] the core's block is gone\n"); attached_ = false; return false; }
		const uint16_t head = uint16_t(hw);
		if (!attached_)
		{
			// a new session: the ring from where the core is
			if (on_reset) on_reset();
			attached_ = true; tail_ = head; reset_state();
			epoch_ = uint32_t(hw >> 24 & 0xff);
			cd_on_ = (hw >> 16 & 0xff) >= 2;
			m_.blk_wr(OFF_TAIL, tail_word());
			cd_reset();
			fprintf(log_, "[host] the core's block is there (version %u)\n", unsigned(hw >> 16 & 0xff));
			return true;
		}
		const uint32_t epoch = uint32_t(hw >> 24 & 0xff);
		const bool cd = (hw >> 16 & 0xff) >= 2;
		if (epoch != epoch_ || cd != cd_on_)
		{
			// the core was reset (or another core was loaded: its version may be another, its reset count the same by
			// chance): it took our tail as its head; what we had for the last session goes
			fprintf(log_, "[host] the core was reset (version %u)\n", unsigned(hw >> 16 & 0xff));
			if (on_reset) on_reset();
			epoch_ = epoch; cd_on_ = cd; reset_state();
			tail_ = head; m_.blk_wr(OFF_TAIL, tail_word());
			cd_reset();
			return true;
		}
		// the CD drive: the core's events, whatever else waits (it reads no M2 RAM)
		if (cd_on_) cd_step();
		if (head != tail_) { flush(head); return true; }   // (the core is still taking our last entries: M2 RAM isn't all written yet)
		const uint64_t door = m_.blk_rd(OFF_DOOR);
		const uint32_t seq = uint32_t(door >> 32 & 0xffff);
		if (door >> 63 && uint32_t(door >> 48 & 0xff) == epoch && seq != handled_)
		{
			handled_ = seq;
			doorbells++;
			doorbell(uint32_t(door));
		}
		else
			poll();
		flush(head);
		return true;
	}

	void host::doorbell(uint32_t d)
	{
		const uint32_t n = d >> 16;
		if ((d & 0xffff) == 0x8000 && n >= 1 && n <= 0x40)
		{
			for (uint32_t j = 0; j < n; j++) { const char ch = char(rd8(H_TEXT + j)); fputc(ch == '\r' ? '\n' : ch, text_); }
			fflush(text_);
		}
		else if ((d & 0xffff) == 0x8000 && n == 0x81)
			request();                              // (DEBUGGER_CHANNEL_FULL)
		else if ((d & 0xffff) == 0x8000 && n == 0x82)
		{
			// the kernel's monitor stopped: ask it why (IN_GetMonitorInfo)
			kernel_running_ = true;
			wr32(H_MIN, 18);
			mon_state_ = 1;
		}
		else
			fprintf(log_, "[host] doorbell %08x?\n", d);
		ack();
	}

	void host::request()
	{
		if (!rd8(H_SEND)) return;
		const uint8_t unit = rd8(H_SEND + 1), cmd = rd8(H_SEND + 2);
		std::array<uint8_t, 32> r{};
		r[0] = 1; r[1] = unit; r[2] = cmd;
		for (int i = 28; i < 32; i++) r[i] = rd8(H_SEND + i);
		auto put32 = [&](int o, uint32_t v) { r[o] = uint8_t(v >> 24); r[o + 1] = uint8_t(v >> 16); r[o + 2] = uint8_t(v >> 8); r[o + 3] = uint8_t(v); };
		if (unit == 6)
		{
			// the shell asks for a command line
			const uint32_t buf = rd32(H_SEND + 12), n = std::min<uint32_t>(rd32(H_SEND + 16), uint32_t(shell_line.size()));
			for (uint32_t i = 0; i < n; i++) wr8(buf + i, uint8_t(shell_line[i]));
			put32(8, n);
			fprintf(log_, "[host] the shell's prompt \"%s\": %s\n", rds(rd32(H_SEND + 4)).c_str(), shell_line.c_str());
		}
		else if (unit == 2 && remote_on_)
			fs_request(cmd, r);
		else if (unit == 2 && cmd == 0 && kernel_running_ && rd32(H_SEND + 20) == 0)
		{
			// the OS's MOUNTFS: an empty "remote" (a failed mount crashes the OS: konamim2.cpp's note)
			const uint32_t buf = rd32(H_SEND + 12), n = std::min<uint32_t>(rd32(H_SEND + 16), 7);
			for (uint32_t i = 0; i < n; i++) wr8(buf + i, uint8_t("remote"[i]));
			put32(8, n); put32(12, 1);
			fprintf(log_, "[host] request: unit 2 command 0 (MOUNTFS): an empty \"remote\"\n");
		}
		else
		{
			put32(4, 0xd556f103);               // "no such filesystem"
			fprintf(log_, "[host] request: unit %u command %u: no such filesystem\n", unit, cmd);
		}
		wr8(H_SEND, 0);
		replies_.push_back(r);
	}

	void host::poll()
	{
		if (!replies_.empty() && rd8(H_RECV) == 0)
		{
			for (int i = 1; i < 32; i++) wr8(H_RECV + i, replies_.front()[i]);
			wr8(H_RECV, replies_.front()[0]);
			replies_.pop_front();
		}
		if (mon_state_ && rd32(H_MIN) == 0)
		{
			static const char *const causes[] = { "Unknown", "ProgramException", "TraceException", "ExternalException", "TaskLaunch",
				"MachineCheck", "DataAccess", "InstructionAccess", "Alignment", "IOError", "Bad602", "SMI", "Misc", "TaskDied", "ModuleLoaded", "ModuleUnloaded" };
			const uint32_t reply = rd32(H_MOUT);
			const char *const cause = mon_cause_ < 16 ? causes[mon_cause_] : "?";
			if (mon_state_ == 1 && reply == 15)
			{
				mon_cause_ = rd32(H_MOUT + 8);
				if (mon_cause_ == 4 || mon_cause_ == 13) { wr32(H_MIN, 17); mon_state_ = 2; }
				else if (mon_cause_ == 14 || mon_cause_ == 15) { wr32(H_MIN, 19); mon_state_ = 2; }
				else { wr32(H_MIN, 2); mon_state_ = 3; }
			}
			else if (mon_state_ == 2 && (reply == 14 || reply == 17))
			{
				if (mon_cause_ == 4)
					fprintf(log_, "[monitor] %s: %s (text %08x, data %08x)\n", cause, rds(rd32(H_MOUT + 8 + 20)).c_str(), rd32(H_MOUT + 8 + 4), rd32(H_MOUT + 8 + 8));
				else
					fprintf(log_, "[monitor] %s: %s\n", cause, rds(rd32(H_MOUT + 8 + 20)).c_str());
				wr32(H_MIN, 9);                 // IN_AcceptMonMsg
				mon_state_ = 0;
			}
			else if (mon_state_ == 3 && reply == 2)
			{
				fprintf(log_, "[monitor] %s at PC=%08x LR=%08x R1=%08x\n", cause, rd32(H_MOUT + 8 + 144), rd32(H_MOUT + 8 + 136), rd32(H_MOUT + 8 + 4));
				wr32(H_MIN, 7);                 // IN_Propagate
				mon_state_ = 0;
			}
			fflush(log_);
		}
	}
}

// ---- the host folder: file system requests (debugger.h HostFSReq / HostFSReply), as konamim2.cpp host_fs_request ---------
// The request: [4] send buffer (a name), [8] its length, [12] receive buffer, [16] its length, [20] offset, [24] the token of
// the entry it's about. The reply: [4] error, [8] bytes given, [12] a token. Every file in 2,048-byte blocks (System.m2/Boot's
// remotevol label says so). Read only.
namespace m2host
{
	constexpr uint32_t FS_BLOCK = 2048;
	constexpr uint32_t FILE_ERR_NOFILE = 0xd556f101, FILE_ERR_NOFILESYSTEM = 0xd556f103, FILE_ERR_READONLY = 0xd556f10c,
		FILE_ERR_BADPTR = 0xd556f009;

	static uint32_t be32(const uint8_t *p) { return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3]; }
	static void put_be32(uint8_t *p, uint32_t v) { p[0] = uint8_t(v >> 24); p[1] = uint8_t(v >> 16); p[2] = uint8_t(v >> 8); p[3] = uint8_t(v); }

	// an M2 ELF binary's version: its 3DO header (a SHT_NOTE "SKH" section, the ItemNode's n_Version / n_Revision). The OS
	// takes the highest version of a file on several file systems (a module on both the disc and /remote).
	static bool file_version(const std::filesystem::path &path, uint8_t &version, uint8_t &revision)
	{
		FILE *f = fopen(path.string().c_str(), "rb");
		if (!f) return false;
		bool ok = false;
		uint8_t h[52];
		if (fread(h, 1, 52, f) == 52 && !memcmp(h, "\x7f" "ELF", 4))
		{
			const uint32_t shoff = be32(h + 32);
			const uint16_t shentsize = uint16_t(h[46] << 8 | h[47]), shnum = uint16_t(h[48] << 8 | h[49]);
			for (uint16_t i = 0; i < shnum && !ok; i++)
			{
				uint8_t sh[40];
				if (fseek(f, long(shoff + uint32_t(i) * shentsize), SEEK_SET) || fread(sh, 1, 40, f) != 40) break;
				const uint32_t off = be32(sh + 16);
				uint8_t n[16 + 22];
				if (be32(sh + 4) == 7 && be32(sh + 20) >= 16 + 22 && !fseek(f, long(off), SEEK_SET) && fread(n, 1, sizeof n, f) == sizeof n
						&& !memcmp(n + 12, "SKH", 4))
				{
					version = n[16 + 20]; revision = n[16 + 21]; ok = true;
				}
			}
		}
		fclose(f);
		return ok;
	}

	void host::set_remote(const std::string &dir)
	{
		std::error_code err;
		remote_ = dir;
		folder_ = !dir.empty() && std::filesystem::is_directory(remote_, err);
		os_version_ = os_revision_ = 0;
		if (folder_)
			file_version(remote_ / "System.m2" / "Boot" / "kernel", os_version_, os_revision_);
		fprintf(log_, "[host] the host folder \"remote\": %s%s (OS %u.%u)\n", dir.c_str(), folder_ ? "" : " (not a folder: an empty one)",
			os_version_, os_revision_);
		pick_remote();
	}

	// an M2 ELF binary's version from memory (as file_version)
	static bool elf_version(const uint8_t *b, size_t size, uint8_t &version, uint8_t &revision)
	{
		if (size < 52 || memcmp(b, "\x7f" "ELF", 4)) return false;
		const uint32_t shoff = be32(b + 32);
		const uint16_t shentsize = uint16_t(b[46] << 8 | b[47]), shnum = uint16_t(b[48] << 8 | b[49]);
		for (uint16_t i = 0; i < shnum; i++)
		{
			const uint64_t at = uint64_t(shoff) + uint64_t(i) * shentsize;
			if (at + 40 > size) return false;
			const uint8_t *sh = b + at;
			const uint32_t off = be32(sh + 16), len = be32(sh + 20);
			if (be32(sh + 4) == 7 && len >= 16 + 22 && uint64_t(off) + 16 + 22 <= size && !memcmp(b + off + 12, "SKH", 4))
			{
				version = b[off + 16 + 20]; revision = b[off + 16 + 21];
				return true;
			}
		}
		return false;
	}

	// The disc's own OS: the volume label in block 0 (file/discdata.h ExtVolumeLabel: dl_VolumeBlockSize at 76, dl_NumRomTags at
	// 132), the RomTag table in the next block (dipir romtag.c), its RSA_M2_OS tag (0x0F / 0x87, dipir/rom.h: rt_Offset in blocks
	// from the table, rt_Size in bytes) a component file whose first ELF is the kernel. The tag's own version is 22.0 on every
	// disc seen; the kernel's 3DO header has the real one (IMSA, IronBlood, homebrew discs 33.9; the 1996 Mercury demos 32.3).
	bool host::disc_os(uint8_t &version, uint8_t &revision)
	{
		if (!disc_.sectors || !disc_.read) return false;
		uint8_t s[2048];
		if (!disc_.read(0, s) || s[0] != 1 || memcmp(s + 1, "\x5a\x5a\x5a\x5a\x5a", 5)) return false;
		const uint32_t bs = be32(s + 76), n = be32(s + 132);
		if (bs != 2048 || n == 0 || n > 2048 / 32 || !disc_.read(1, s)) return false;
		for (uint32_t i = 0; i < n; i++)
		{
			const uint8_t *t = s + i * 32;
			if (t[0] != 0x0f || t[1] != 0x87) continue;
			const uint32_t first = 1 + be32(t + 8), size = be32(t + 12), blocks = (size + 2047) / 2048;
			if (size < 52 || size > (1u << 20) || first + blocks > disc_.sectors) return false;
			std::vector<uint8_t> b(size_t(blocks) * 2048);
			if (disc_.ahead) disc_.ahead(first);
			for (uint32_t k = 0; k < blocks; k++)
				if (!disc_.read(first + k, &b[size_t(k) * 2048])) return false;
			for (size_t p = 0; p + 52 <= size; p++)
				if (!memcmp(&b[p], "\x7f" "ELF", 4)) return elf_version(&b[p], size - p, version, revision);
			return false;
		}
		return false;
	}

	void host::pick_remote()
	{
		uint8_t v = 0, r = 0;
		const bool own = folder_ && disc_os(v, r);
		remote_on_ = folder_ && !(own && (v << 8 | r) >= (os_version_ << 8 | os_revision_));
		if (!folder_) return;
		if (!disc_.sectors)
			fprintf(log_, "[host] no disc: the host folder is served\n");
		else if (!own)
			fprintf(log_, "[host] the disc has no OS of its own: the host folder is served\n");
		else
			fprintf(log_, "[host] the disc's own OS is %u.%u, the folder's %u.%u: %s\n", v, r, os_version_, os_revision_,
				remote_on_ ? "the host folder is served (OS from remote)" : "an empty \"remote\" (the disc boots its own OS)");
	}

	// the name in the request's send buffer, in the directory of its token
	bool host::fs_lookup(std::filesystem::path &path)
	{
		const uint32_t buf = rd32(H_SEND + 4), len = rd32(H_SEND + 8);
		std::string name;
		for (uint32_t i = 0; i < len && i < 256; i++) { const char c = char(rd8(buf + i)); if (!c) break; name += c; }
		if (name.empty() || name == "." || name == ".." || name.find_first_of("/\\:") != std::string::npos) return false;
		std::error_code err;
		path = tokens_[rd32(H_SEND + 24)] / name;
		const bool found = std::filesystem::exists(path, err);
		fprintf(log_, "[host] remote: %s %s\n", path.lexically_relative(remote_).generic_string().c_str(), found ? "found" : "not found");
		return found;
	}

	// a file folio DirectoryEntry (file/directory.h, 80 bytes)
	void host::fs_entry(uint32_t buf, uint32_t len, const std::filesystem::path &path)
	{
		std::error_code err;
		const bool dir = std::filesystem::is_directory(path, err);
		const uint64_t size = dir ? 0 : std::filesystem::file_size(path, err);
		const std::string name = path.filename().string();
		// other files (device descriptions, error texts) take the folder's OS version, so they replace a disc's older copies as
		// its binaries do
		uint8_t version = os_version_, revision = os_revision_;
		const bool versioned = !dir && (file_version(path, version, revision) || os_version_);
		// (MAME's "MP Driver" setting, default "Host OS": titles built with V33 libraries need the host's mp.driver)
		if (!dir && name == "mp.driver" && disc_mp_driver) { version = 1; revision = 0; }
		std::array<uint8_t, 80> de{};
		put_be32(&de[0], (dir ? 0x29 : 0x22) | (versioned ? 0x2000 : 0));     // de_Flags (+ FILE_HAS_VALID_VERSION)
		put_be32(&de[4], uint32_t(std::hash<std::string>()(path.generic_string())));   // de_UniqueIdentifier
		put_be32(&de[8], dir ? 0x2a646972 : 0);                                // de_Type ('*dir')
		put_be32(&de[12], FS_BLOCK);                                           // de_BlockSize
		put_be32(&de[16], uint32_t(size));                                     // de_ByteCount
		put_be32(&de[20], uint32_t((size + FS_BLOCK - 1) / FS_BLOCK));         // de_BlockCount
		de[24] = version; de[25] = revision;                                   // de_Version, de_Revision
		put_be32(&de[32], 1);                                                  // de_AvatarCount
		memcpy(&de[36], name.c_str(), std::min<size_t>(name.size(), 31));      // de_FileName
		for (uint32_t i = 0; i < std::min<uint32_t>(len, uint32_t(de.size())); i++) wr8(buf + i, de[i]);
	}

	void host::fs_request(uint8_t cmd, std::array<uint8_t, 32> &r)
	{
		const uint32_t recv = rd32(H_SEND + 12), recv_len = rd32(H_SEND + 16), offset = rd32(H_SEND + 20), token = rd32(H_SEND + 24);
		uint32_t error = 0, actual = 0;
		auto tok = tokens_.find(token);
		const bool have = tok != tokens_.end();
		std::error_code err;
		fs_requests++;
		switch (cmd)
		{
			case 0:     // MOUNTFS: file system number [offset] -> its name and root token
				if (offset == 0)
				{
					static const char name[] = "remote";
					actual = std::min<uint32_t>(recv_len, sizeof name);
					for (uint32_t i = 0; i < actual; i++) wr8(recv + i, uint8_t(name[i]));
					tokens_[next_token_] = remote_;
					put_be32(&r[12], next_token_++);
					fprintf(log_, "[host] request: MOUNTFS: \"remote\" = %s\n", remote_.string().c_str());
				}
				else
					error = FILE_ERR_NOFILESYSTEM;
				break;
			case 1:     // OPENENTRY: a name in a directory -> a new token
			{
				std::filesystem::path path;
				if (!have) error = FILE_ERR_BADPTR;
				else if (!fs_lookup(path)) error = FILE_ERR_NOFILE;
				else { tokens_[next_token_] = path; put_be32(&r[12], next_token_++); }
				break;
			}
			case 2:     // CLOSEENTRY
			case 16:    // DISMOUNTFS
				if (have) tokens_.erase(tok);
				break;
			case 6:     // READENTRY: a name in a directory -> its DirectoryEntry
			{
				std::filesystem::path path;
				if (!have) error = FILE_ERR_BADPTR;
				else if (!fs_lookup(path)) error = FILE_ERR_NOFILE;
				else { fs_entry(recv, recv_len, path); actual = std::min<uint32_t>(recv_len, 80); }
				break;
			}
			case 7:     // READDIR: entry [offset] (from 1) of a directory -> its DirectoryEntry
			{
				if (!have || !std::filesystem::is_directory(tok->second, err)) { error = FILE_ERR_BADPTR; break; }
				std::vector<std::filesystem::path> entries;
				for (const auto &e : std::filesystem::directory_iterator(tok->second, err)) entries.push_back(e.path());
				std::sort(entries.begin(), entries.end());
				if (offset == 0 || offset > entries.size()) error = FILE_ERR_NOFILE;
				else { fs_entry(recv, recv_len, entries[offset - 1]); actual = std::min<uint32_t>(recv_len, 80); }
				break;
			}
			case 9:     // BLOCKREAD: [recv len] bytes from block [offset]
			{
				if (!have || !std::filesystem::is_regular_file(tok->second, err)) { error = FILE_ERR_BADPTR; break; }
				FILE *f = fopen(tok->second.string().c_str(), "rb");
				if (!f) { error = FILE_ERR_NOFILE; break; }
				std::vector<uint8_t> data(recv_len);
				if (!fseek(f, long(uint64_t(offset) * FS_BLOCK), SEEK_SET)) actual = uint32_t(fread(data.data(), 1, recv_len, f));
				fclose(f);
				for (uint32_t i = 0; i < actual; i++) wr8(recv + i, data[i]);
				fs_bytes += actual;
				break;
			}
			case 11:    // STATUS -> FileStatus
			{
				if (!have) { error = FILE_ERR_BADPTR; break; }
				const bool dir = std::filesystem::is_directory(tok->second, err);
				const uint64_t size = dir ? 0 : std::filesystem::file_size(tok->second, err);
				std::array<uint8_t, 68> fs{};
				fs[0] = 0x04;                                                   // DI_FILE
				put_be32(&fs[4], uint32_t(fs.size()));
				put_be32(&fs[8], FS_BLOCK);
				put_be32(&fs[12], uint32_t((size + FS_BLOCK - 1) / FS_BLOCK));
				put_be32(&fs[40], uint32_t(size));
				put_be32(&fs[48], dir ? 0x29 : 0x22);                            // DIRECTORY|DIRSCAN|ENTRY : READONLY|ENTRY
				actual = std::min<uint32_t>(recv_len, uint32_t(fs.size()));
				for (uint32_t i = 0; i < actual; i++) wr8(recv + i, fs[i]);
				break;
			}
			case 12:    // FSSTAT -> FileSystemStat
			{
				std::array<uint8_t, 104> fst{};
				put_be32(&fst[0], 0x008 | 0x020);                               // MOUNTNAME | BLOCKSIZE
				memcpy(&fst[44], "remote", 6);
				put_be32(&fst[84], FS_BLOCK);
				actual = std::min<uint32_t>(recv_len, uint32_t(fst.size()));
				for (uint32_t i = 0; i < actual; i++) wr8(recv + i, fst[i]);
				break;
			}
			default:    // everything else changes the file system
				fprintf(log_, "[host] request: file system command %u: read only\n", cmd);
				error = FILE_ERR_READONLY;
				break;
		}
		put_be32(&r[4], error);
		put_be32(&r[8], actual);
		if (cmd != 0 && cmd != 1) put_be32(&r[12], token);
	}
}

// ---- the CD drive (protocol version 2) ---------------------------------------------------------------------------------
namespace m2host
{
	void host::cd_reset()
	{
		blocks_.clear(); ticks_.clear(); ev_rd_ = 0; slot_next_ = 0; ev_ack_ = 0xffff;
		for (uint32_t i = 0; i < SLOT_N; i++) { slot_used_[i] = false; slot_at_[i] = 0; }
		cd_deliver_ = false;
		cd_.reset();                    // (its frame timer's "off" goes into the ring: the core's is off after its reset anyway)
		cd_.m_sts_armed = false;
		// The core counts its events from 0 after a reset, but writes the count only with its first event: until then the
		// word is an older session's. If it could be this session's (the same reset count), start from it: what the core
		// sent before we came is lost anyway, and a count that then goes back is the core's new one (cd_step).
		if (cd_on_)
		{
			const uint64_t evw = m_.blk_rd(OFF_EVW);
			if (uint32_t(evw >> 24 & 0xff) == epoch_) ev_rd_ = uint16_t(evw);
		}
	}

	// Can the frame that ticks next be made without waiting for the disc? (only a playing frame with a data format needs a
	// sector: m2lccd::drive::tick)
	bool host::cd_tick_ready()
	{
		if (!disc_.ready || cd_.m_state != m2lccd::STATE_PLAY || cd_.m_leadin) return true;
		const uint8_t fmt = cd_.m_format & 0xe0;
		if (fmt != 0x40 && fmt != 0x60) return true;
		const uint32_t lba = cd_.m_frame - m2lccd::LEADIN_FRAMES;
		return lba >= disc_.sectors || disc_.ready(lba);
	}

	// the core's events, in order: a write to CD_CMD_WRT, a frame's tick. After each, the packets it queued go out together.
	// A frame whose sector isn't to be had without waiting stays behind (ticks_) and is tried again at each step; what
	// comes after it is not held up (a command that comes meanwhile is as one that came before the frame; a frame that a
	// command has stopped by then is dropped by the drive, by its timer's number or its state). Frames stay in order.
	void host::cd_step()
	{
		while (!ticks_.empty() && cd_tick_ready())
		{
			cd_deliver_ = false;
			cd_.tick(tick_id(ticks_.front()));
			ticks_.pop_front();
			if (cd_deliver_) cd_.deliver_status();
		}
		const uint64_t evw = m_.blk_rd(OFF_EVW);
		if (uint32_t(evw >> 24 & 0xff) != epoch_) return;      // (written before the reset we know of, or after one we don't yet)
		const uint16_t count = uint16_t(evw);
		// (a count behind ours: the core started its count again, and the word we took ours from was an older session's)
		if (uint16_t(count - ev_rd_) >= 0x8000) ev_rd_ = 0;
		while (ev_rd_ != count)
		{
			const uint64_t e = m_.blk_rd(OFF_EVR + 8 * (ev_rd_ % EV_N));
			if (uint8_t(e >> 48) != uint8_t(ev_rd_))
			{
				// the ring went round before we came by: events are lost
				cd_lost += uint16_t(count - ev_rd_);
				fprintf(log_, "[cd] %u events lost (the daemon was away too long)\n", unsigned(uint16_t(count - ev_rd_)));
				ev_rd_ = count;
				break;
			}
			ev_rd_++;
			cd_events++;
			cd_deliver_ = false;
			switch (e >> 56)
			{
				case 1: cd_.command_write(uint32_t(e) & 0x1ff); break;
				case 2:
					if (ticks_.empty() && cd_tick_ready()) cd_.tick(tick_id(uint8_t(e)));
					else { if (ticks_.size() < 64) ticks_.push_back(uint8_t(e)); cd_waits++; }
					break;
				case 3:
				{
					// a state query (0B 01) the port answered itself, with this state: for the log, and checked: the port
					// answers only when nothing is outstanding here, so the state must be the drive's
					const uint8_t st = uint8_t(e);
					cd_local++;
					cd_host_.trace('c', { m2lccd::CMD_CIP_REPORT, 0x01 });
					cd_host_.trace('s', { m2lccd::CMD_CIP_REPORT, uint8_t(m2lccd::REPORT_TAG | m2lccd::CMD_CIP_REPORT), st });
					if (st != cd_.m_state)
					{
						if (cd_stale++ < 20) fprintf(log_, "[cd] the port answered a state query with %02x; the drive's state is %02x\n", st, cd_.m_state);
					}
					break;
				}
				default: break;
			}
			if (cd_deliver_) cd_.deliver_status();
		}
	}

	void host::cd_host::read_data(uint32_t lba, uint8_t *dst)
	{
		if (h_.disc_.ahead && (lba & 63) == 0 && lba + 64 < h_.disc_.sectors) h_.disc_.ahead(lba + 64);
		if (!(lba < h_.disc_.sectors && h_.disc_.read && h_.disc_.read(lba, dst)))
			for (int i = 0; i < 2048; i++) dst[i] = 0;
	}

	void host::cd_host::sector(const uint8_t *block)
	{
		if (!h_.cd_on_) return;
		h_.blocks_.emplace_back();
		for (uint32_t i = 0; i < m2lccd::BLOCK_SIZE; i++) h_.blocks_.back()[i] = block[i];
		h_.q_.push_back({ 0, 0, 0, false, 3, 0 });
		h_.cd_blocks++;
	}

	// a fill of the status FIFO: 6 bytes an entry; the first empties the FIFO, the last raises its interrupt
	// (an empty one is the drive's echo of the CPU's "FIFO empty": the core has emptied it itself)
	void host::cd_host::status_fifo(const std::vector<uint8_t> &bytes)
	{
		if (!h_.cd_on_) return;
		for (size_t o = 0; o < bytes.size(); o += 6)
		{
			const size_t n = std::min<size_t>(6, bytes.size() - o);
			uint64_t w = uint64_t(3) << 62 | uint64_t(1) << 58 | uint64_t(n) << 48;
			if (o == 0) w |= uint64_t(1) << 55;
			if (o + n == bytes.size()) w |= uint64_t(1) << 54;
			for (size_t k = 0; k < n; k++) w |= uint64_t(bytes[o + k]) << 8 * k;
			h_.raw(w);
		}
	}

	// the frame timer: its period in the core's clocks (0: off) and the number its ticks carry
	void host::cd_host::frame_timer(uint32_t hz, uint32_t id)
	{
		if (!h_.cd_on_) return;
		// ([47:40]: the drive's state, for the port's own answers to state queries; every change of state comes by here)
		// (from the rate itself, in 64 bits: Fast's 750 Hz too; at 75 x speed the same as FRAME_1X / speed)
		const uint32_t period = hz ? uint32_t(uint64_t(FRAME_1X) * 75 / hz) : 0;
		h_.raw(uint64_t(3) << 62 | uint64_t(2) << 58 | uint64_t(h_.cd_.m_state) << 40 | uint64_t(id & 0xff) << 32 | period);
	}

	void host::cd_host::trace(char kind, const std::vector<uint8_t> &bytes)
	{
		// (a seek: its frame's sector will be read a frame after the play that follows)
		if (kind == 'c' && bytes.size() == 4 && bytes[0] == m2lccd::CMD_SEEK && h_.disc_.ahead)
		{
			const uint32_t frame = uint32_t(bytes[1] & 0x7f) << 16 | uint32_t(bytes[2]) << 8 | bytes[3];
			if (frame >= m2lccd::LEADIN_FRAMES && frame - m2lccd::LEADIN_FRAMES < h_.disc_.sectors) h_.disc_.ahead(frame - m2lccd::LEADIN_FRAMES);
		}
		if (!h_.cd_log) return;
		fprintf(h_.cd_log, "LCCDLOG %.6f %s", h_.m_.now ? h_.m_.now() : 0.0, kind == 'c' ? "cmd" : "sts");
		for (uint8_t b : bytes) fprintf(h_.cd_log, " %02x", b);
		fputc('\n', h_.cd_log);
	}
}
