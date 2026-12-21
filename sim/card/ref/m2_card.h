// m2_card: the M2 console's storage card (the card in the CDE's MicroSlot: 128 KB of AT29C flash in 128-byte sectors), the
// card's side of the MicroSlot protocol. The same card as the M2 emulator's m2_storagecard_device (3dom2.cpp): its
// packets (SELECT, IDENTIFY, ATTENREG), its commands (READ, WRITE, READCONFIG) and its config space (the StorageCardROM at 0,
// the tiny volume at 0x800000 with the empty signature the development and FZ-35S boot ROMs accept: DC_NOKEY).
//
// It is the reference model of sim/card's bench (tb_cardcore.cpp): the bench gives it the same MicroSlot words the CPU
// writes to the core's port and compares every answer byte with the core's card (rtl/m2_card.sv). It counts the port's
// flushes (every word to RWS (sync) or WO (a packet) and every port reset) as a card behind a FIFO would need.
//
// Its contents are a file: a missing one is made as a freshly formatted card (m2_card_blank.h: games save only to a
// formatted card); a written sector goes to the file at once.
#pragma once
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

namespace m2card
{
	constexpr uint32_t MEM_SIZE = 0x20000;

	class card
	{
	public:
		// the card's file: opened, or made as a formatted card; false if it can't be used (the slot then stays empty)
		bool open(const std::string &path, FILE *log);
		bool is_open() const { return f_ != nullptr; }
		~card();
		// the core's reset: a card in the slot at power-on is a new card
		void power_on();
		// a MicroSlot word: reg 0 RWS (sync), 1 WI, 2 WOB (a data byte), 3 WO (a packet); the card's answer bytes are added to out
		void word(unsigned reg, uint8_t v, std::vector<uint8_t> &out);
		// the CDE's RESET bit: a command half received is dropped
		void port_reset();
		uint8_t flushes() const { return flushes_; }
		uint64_t reads = 0, writes = 0;      // commands served

	private:
		void command(std::vector<uint8_t> &out);
		uint8_t config_byte(uint32_t a) const;
		void write_back(uint32_t from, uint32_t to);

		std::vector<uint8_t> mem_ = std::vector<uint8_t>(MEM_SIZE, 0xff);
		FILE *f_ = nullptr, *log_ = nullptr;
		uint8_t cmd_[6] = {};
		unsigned cmd_len_ = 0;
		uint32_t wr_addr_ = 0, wr_left_ = 0, wr_from_ = 0;
		bool selected_ = false, newcard_ = true;
		uint8_t flushes_ = 0;
	};
}
