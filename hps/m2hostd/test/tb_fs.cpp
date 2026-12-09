// tb_fs: m2hostd_core's host folder ("remote", set_remote) against a folder on the PC. A small core model takes the ring's writes
// into an M2 RAM array and rings the doorbell for each request, laid out as the OS lays out its HostFSReq (debugger.h: the
// block at 0x40FFFFE0, the reply at 0x40FFFFC0). Checks: the mount, opening System.m2/Boot/kernel, its status, every block of
// it read back byte for byte, a directory listing (READDIR) against the folder, READENTRY's version from the 3DO header, a
// name that isn't there, a write refused, a token never given. Usage: tb_fs <the remote folder>
#include "m2hostd_core.h"
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <vector>
#include <algorithm>

static std::vector<uint8_t> ram(m2host::RAM_BYTES), blk(m2host::BLOCK_BYTES);
static int bad = 0;
static uint16_t head = 0, seq = 0;
static const uint32_t EPOCH = 1;
static uint64_t blk64(uint32_t o) { uint64_t v; memcpy(&v, &blk[o], 8); return v; }
static void blk64w(uint32_t o, uint64_t v) { memcpy(&blk[o], &v, 8); }
static uint8_t &r8(uint32_t a) { return ram[(a - 0x40000000u) & (m2host::RAM_BYTES - 1)]; }
static void w32(uint32_t a, uint32_t v) { for (int i = 0; i < 4; i++) r8(a + i) = uint8_t(v >> (24 - 8 * i)); }
static uint32_t g32(uint32_t a) { return uint32_t(r8(a)) << 24 | uint32_t(r8(a + 1)) << 16 | uint32_t(r8(a + 2)) << 8 | r8(a + 3); }
static void wstr(uint32_t a, const char *s) { do r8(a++) = uint8_t(*s); while (*s++); }
static void check(bool ok, const char *what) { printf("%s %s\n", ok ? "ok " : "BAD", what); if (!ok) bad++; }

// the core: take the ring's entries (kind 1: a write of M2 RAM), then write the head word
static void core()
{
	const uint16_t tail = uint16_t(blk64(m2host::OFF_TAIL));
	while (head != tail)
	{
		const uint64_t e = blk64(m2host::OFF_RING + 8 * (head % m2host::RING_N));
		if (e >> 62 == 1)
		{
			const uint32_t a = 0x40000000u + uint32_t((e >> 34 & 0x3fffff) << 2), be = uint32_t(e >> 58 & 15), d = uint32_t(e);
			for (int l = 0; l < 4; l++) if (be >> l & 1) r8(a + l) = uint8_t(d >> 8 * l);
		}
		head++;
	}
	blk64w(m2host::OFF_HEAD, uint64_t(m2host::MAGIC) << 32 | EPOCH << 24 | 1u << 16 | head);
}

struct reply { uint32_t err, actual, token; };
static const uint32_t SEND = 0x40FFFFE0, RECV = 0x40FFFFC0, NAME = 0x40100000, BUF = 0x40200000;
static reply call(m2host::host &h, uint8_t cmd, const char *name, uint32_t len, uint32_t offset, uint32_t token)
{
	if (name) wstr(NAME, name);
	w32(SEND + 4, NAME); w32(SEND + 8, name ? uint32_t(strlen(name) + 1) : 0);
	w32(SEND + 12, BUF); w32(SEND + 16, len); w32(SEND + 20, offset); w32(SEND + 24, token);
	r8(SEND + 1) = 2; r8(SEND + 2) = cmd; r8(SEND) = 1;
	seq++;
	blk64w(m2host::OFF_DOOR, uint64_t(1) << 63 | uint64_t(EPOCH) << 48 | uint64_t(seq) << 32 | (0x81u << 16 | 0x8000));
	for (int i = 0; i < 100000 && !r8(RECV); i++) { h.step(); core(); }
	reply r{ g32(RECV + 4), g32(RECV + 8), g32(RECV + 12) };
	if (!r8(RECV)) { printf("BAD no reply to command %u\n", cmd); bad++; }
	if (r8(RECV + 1) != 2 || r8(RECV + 2) != cmd) { printf("BAD the reply's unit / command\n"); bad++; }
	r8(RECV) = 0;
	return r;
}

int main(int argc, char **argv)
{
	if (argc < 2) { fprintf(stderr, "tb_fs <remote folder>\n"); return 2; }
	const std::filesystem::path root = argv[1];
	m2host::mem m;
	m.blk_rd = [](uint32_t o) { return blk64(o); };
	m.blk_wr = [](uint32_t o, uint64_t v) { blk64w(o, v); };
	m.ram_rd8 = [](uint32_t a) { return r8(a); };
	m2host::host h(m, stdout, stderr);
	h.set_remote(root.string());
	core();
	h.step(); core();                                  // (attaches)

	reply r = call(h, 0, nullptr, 32, 0, 0);
	check(r.err == 0 && r.actual == 7 && !memcmp(&r8(BUF), "remote", 7), "MOUNTFS 0 = \"remote\"");
	const uint32_t root_tok = r.token;
	check(call(h, 0, nullptr, 32, 1, 0).err == 0xd556f103, "MOUNTFS 1: no such file system");

	r = call(h, 1, "System.m2", 0, 0, root_tok); const uint32_t sys = r.token; check(r.err == 0, "OPENENTRY System.m2");
	r = call(h, 1, "Boot", 0, 0, sys); const uint32_t boot = r.token; check(r.err == 0, "OPENENTRY Boot");
	r = call(h, 1, "kernel", 0, 0, boot); const uint32_t kern = r.token; check(r.err == 0, "OPENENTRY kernel");
	check(call(h, 1, "nothere", 0, 0, boot).err == 0xd556f101, "OPENENTRY nothere: no file");
	check(call(h, 1, "..", 0, 0, boot).err == 0xd556f101, "OPENENTRY ..: refused");
	check(call(h, 1, "kernel", 0, 0, 0x7777).err == 0xd556f009, "OPENENTRY with a token never given");

	const auto kpath = root / "System.m2" / "Boot" / "kernel";
	std::ifstream kf(kpath, std::ios::binary);
	std::vector<uint8_t> kdata((std::istreambuf_iterator<char>(kf)), std::istreambuf_iterator<char>());
	r = call(h, 11, nullptr, 68, 0, kern);
	check(r.err == 0 && r.actual == 68 && g32(BUF + 40) == kdata.size() && g32(BUF + 8) == 2048
		&& g32(BUF + 12) == (kdata.size() + 2047) / 2048 && g32(BUF + 48) == 0x22, "STATUS kernel: size, blocks, flags");

	// the whole file, 16 KB a request (as the OS reads), and a last short one
	bool same = true; uint32_t got = 0;
	for (uint32_t b = 0; b * 2048 < kdata.size(); b += 8)
	{
		r = call(h, 9, nullptr, 16384, b, kern);
		const uint32_t want = uint32_t(std::min<size_t>(16384, kdata.size() - b * 2048));
		if (r.err || r.actual != want || memcmp(&r8(BUF), &kdata[b * 2048], want)) same = false;
		got += r.actual;
	}
	printf("    (kernel: %zu bytes, %u read)\n", kdata.size(), got);
	check(same && got == kdata.size(), "BLOCKREAD kernel: every byte");

	// READDIR of Boot against the folder (sorted), then one past the end
	std::vector<std::string> names;
	for (const auto &e : std::filesystem::directory_iterator(root / "System.m2" / "Boot")) names.push_back(e.path().filename().string());
	std::sort(names.begin(), names.end());
	bool list = true;
	for (uint32_t i = 0; i < names.size(); i++)
	{
		r = call(h, 7, nullptr, 80, i + 1, boot);
		if (r.err || r.actual != 80 || strncmp((const char *)&r8(BUF + 36), names[i].c_str(), 31)) list = false;
	}
	check(list, "READDIR Boot: the folder's names in order");
	check(call(h, 7, nullptr, 80, uint32_t(names.size() + 1), boot).err == 0xd556f101, "READDIR past the end: no file");

	// READENTRY kernel: the version from its 3DO header, flags with FILE_HAS_VALID_VERSION, sizes
	r = call(h, 6, "kernel", 80, 0, boot);
	printf("    (kernel's entry: version %u.%u, flags %08x)\n", r8(BUF + 24), r8(BUF + 25), g32(BUF));
	check(r.err == 0 && g32(BUF) == (0x22 | 0x2000) && g32(BUF + 16) == kdata.size() && r8(BUF + 24) != 0, "READENTRY kernel");
	r = call(h, 6, "Boot", 80, 0, sys);
	check(r.err == 0 && g32(BUF) == 0x29 && g32(BUF + 8) == 0x2a646972, "READENTRY Boot: a directory");

	check(call(h, 3, "x", 0, 0, boot).err == 0xd556f10c, "command 3 (a write): read only");
	check(call(h, 2, nullptr, 0, 0, kern).err == 0, "CLOSEENTRY kernel");
	check(call(h, 9, nullptr, 2048, 0, kern).err == 0xd556f009, "BLOCKREAD after CLOSEENTRY: bad token");
	r = call(h, 12, nullptr, 104, 0, root_tok);
	check(r.err == 0 && !memcmp(&r8(BUF + 44), "remote", 6) && g32(BUF + 84) == 2048, "FSSTAT");

	printf("%s (%u requests, %llu bytes read)\n", bad ? "FAIL" : "PASS", unsigned(seq), (unsigned long long)h.fs_bytes);
	return bad != 0;
}
