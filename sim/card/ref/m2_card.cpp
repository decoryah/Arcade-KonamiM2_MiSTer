// m2_card: the M2 console's storage card (m2_card.h), as the M2 emulator's m2_storagecard_device (3dom2.cpp, a MAME build)
#include <errno.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "m2_card.h"
#include "m2_card_blank.h"

namespace m2card
{
	// The card's configuration space, as dipir reads it with READCONFIG (others/dipir/chan.microcard.c, dipir.microcard.c).
	// At 0: StorageCardROM (includes/hardware/microcard.h): chip rev 1 / maker 0; scr_Mem 0x00 = 128 KB (size index 0), one
	// chip, type 0 = SCMT_AT29C; scr_Sector 0x00 = 128-byte sectors (index 0), not write-protected; slot address 0; card ID
	// 0x00 (the IDENTIFY answer). Not "Mark" (0x4D61726B), so dipir takes no MicrocardHeader from it.
	static const uint8_t config[5] = { 0x10, 0x00, 0x00, 0x00, 0x00 };

	// At 0x800000 (SC_ROMOFFSET): the "tiny" volume dipir validates (includes/file/discdata.h TinyVolumeLabel, others/dipir/
	// tiny.c), with an empty signature: the development system's boot ROM and the FZ-35S's have DC_NOKEY set in their dipir
	// RomTag, which makes their key check pass (others/dipir/rsadipir.c). Big-endian, 112 bytes:
	//   0  C2 A5          RECORD_TINY_VOLUME, the sync byte
	//   2  00 70          tl_VolumeSize
	//   4  00 08          tl_DipirID = DIPIRID_MICROCARD
	//   6  00 02          tl_DDDID = DDDID_MICROCARD_MEM
	//   8  00 + 7 x 00    tl_RomTagSubSys, reserved
	//  16  00 00 02 00 00 a 2-byte filler tag of an unused type, so the icon's data starts word-aligned
	//  21  03 00 18       TTAG_ICON, 24 bytes: a VideoImage header with vi_ImageID 1 (VI_VENTURI_ICON), which dipir replaces
	//                     by the system's own storage card icon (others/dipir/display.c ReplaceIcon)
	//  48  64 x 00        the signature
	static const uint8_t tiny[0x70] =
	{
		0xc2, 0xa5, 0x00, 0x70, 0x00, 0x08, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
		0x00, 0x00, 0x02, 0x00, 0x00, 0x03, 0x00, 0x18,
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
		0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
		// (the 64 signature bytes: zero)
	};

	card::~card()
	{
		if (f_) fclose(f_);
	}

	bool card::open(const std::string &path, FILE *log)
	{
		log_ = log;
		if (f_) { fclose(f_); f_ = nullptr; }
		FILE *f = fopen(path.c_str(), "r+be");
		if (f)
		{
			const size_t n = fread(mem_.data(), 1, MEM_SIZE, f);
			if (n != MEM_SIZE)
			{
				fprintf(log_, "m2card: %s is %zu bytes, not a card (%u): the slot stays empty\n", path.c_str(), n, MEM_SIZE);
				fclose(f);
				return false;
			}
			f_ = f;
			fprintf(log_, "m2card: the card is %s\n", path.c_str());
			return true;
		}
		// a new card, formatted (the folder first: saves/3DOM2)
		const size_t slash = path.rfind('/');
		if (slash != std::string::npos) mkdir(path.substr(0, slash).c_str(), 0777);
		std::fill(mem_.begin(), mem_.end(), 0xff);
		for (const blank_run &r : blank_runs) memcpy(&mem_[r.at], r.b, r.n);
		f = fopen(path.c_str(), "w+be");
		if (!f || fwrite(mem_.data(), 1, MEM_SIZE, f) != MEM_SIZE || fflush(f))
		{
			fprintf(log_, "m2card: can't make %s (%s): the slot stays empty\n", path.c_str(), strerror(errno));
			if (f) fclose(f);
			return false;
		}
		fsync(fileno(f));
		f_ = f;
		fprintf(log_, "m2card: a new formatted card, %s\n", path.c_str());
		return true;
	}

	void card::power_on()
	{
		selected_ = false;
		newcard_ = true;
		cmd_len_ = 0;
		wr_left_ = 0;
		flushes_ = 0;
	}

	void card::port_reset()
	{
		cmd_len_ = 0;
		wr_left_ = 0;
		flushes_++;
	}

	uint8_t card::config_byte(uint32_t a) const
	{
		if (a < sizeof(config)) return config[a];
		if (a >= 0x800000 && a < 0x800000 + sizeof(tiny)) return tiny[a - 0x800000];
		return 0xff;
	}

	void card::write_back(uint32_t from, uint32_t to)
	{
		if (!f_ || from >= to) return;
		if (fseek(f_, (long)from, SEEK_SET) || fwrite(&mem_[from], 1, to - from, f_) != to - from || fflush(f_))
			fprintf(log_, "m2card: writing the card's file failed (%s)\n", strerror(errno));
		else
			fsync(fileno(f_));
	}

	void card::word(unsigned reg, uint8_t v, std::vector<uint8_t> &out)
	{
		switch (reg & 3)
		{
			case 0:     // MC_OUTSYNCH: the card lets go of the bus
				flushes_++;
				selected_ = false;
				cmd_len_ = 0;
				wr_left_ = 0;
				break;

			case 1:     // WI: no use found in the OS
				break;

			case 3:     // a packet
				flushes_++;
				if ((v & 0xf3) == 0x40)
				{
					// MC_OUTSELECT | slot << 2: this card answers to slot 0, the console's one slot
					selected_ = (v >> 2 & 3) == 0;
					cmd_len_ = 0;
					wr_left_ = 0;
					break;
				}
				if (!selected_) break;
				cmd_len_ = 0;
				wr_left_ = 0;
				switch (v)
				{
					case 0x04: break;                                  // MC_OUTRESET
					case 0x80: out.push_back(config[4]); break;        // MC_OUTIDENTIFY: the card ID
					case 0xa0:                                         // MC_OUTATTENREG: the attention byte, then cleared
						out.push_back(newcard_ ? 0x01 : 0x00);
						newcard_ = false;
						break;
					default: fprintf(log_, "m2card: packet %02x\n", v); break;
				}
				break;

			case 2:     // a data byte (MC_OUTBYTE)
				if (!selected_) break;
				if (wr_left_)
				{
					// a WRITE's data: the OS writes whole, aligned 128-byte sectors (storagecard.c), as the AT29C programs them
					if (wr_addr_ < MEM_SIZE) mem_[wr_addr_] = v;
					wr_addr_++;
					if (--wr_left_ == 0)
					{
						write_back(wr_from_ < MEM_SIZE ? wr_from_ : MEM_SIZE, wr_addr_ < MEM_SIZE ? wr_addr_ : MEM_SIZE);
						writes++;
					}
					break;
				}
				cmd_[cmd_len_++] = v;
				if (cmd_len_ == 6)
				{
					command(out);
					cmd_len_ = 0;
				}
				break;
		}
	}

	void card::command(std::vector<uint8_t> &out)
	{
		// opcode, address 23:16 15:8 7:0, (length - 1) 15:8 7:0 (devices/storagecard/storagecard.c FormatSCCmd)
		const uint32_t a = uint32_t(cmd_[1]) << 16 | uint32_t(cmd_[2]) << 8 | cmd_[3];
		const uint32_t len = (uint32_t(cmd_[4]) << 8 | cmd_[5]) + 1;
		switch (cmd_[0])
		{
			case 0x00:  // SCC_READ
				for (uint32_t i = 0; i < len; i++) out.push_back(a + i < MEM_SIZE ? mem_[a + i] : 0xff);
				reads++;
				break;
			case 0x01:  // SC_READCONFIG
				for (uint32_t i = 0; i < len; i++) out.push_back(config_byte(a + i));
				break;
			case 0x80:  // SCC_WRITE: the data bytes follow
				wr_addr_ = wr_from_ = a;
				wr_left_ = len;
				break;
			default:
				fprintf(log_, "m2card: command %02x addr %06x len %x\n", cmd_[0], a, len);
				break;
		}
	}
}
