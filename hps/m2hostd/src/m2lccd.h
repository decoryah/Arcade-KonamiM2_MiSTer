// license:BSD-3-Clause
// copyright-holders:Philip Bennett
/***************************************************************************

    m2lccd.h

    The 3DO M2's low-cost CD drive (LCCD: the "Babette" interface and the
    drive's firmware behind the CDE), at the level the M2 OS's drivers talk
    to it (dipir dev.lccd.c / lccd_cde.c, devices m2cd.c).

    This file has no dependency on the emulator: the same file runs in MAME
    (3dom2.cpp), in the MiSTer core's benches and in the core's ARM daemon
    (hps/m2hostd), each giving it a host: the disc, the machine's memory and
    interrupts, and two timers.

    The CPU sends command bytes through CDE_CD_CMD_WRT (bit 8 there is the
    "status FIFO empty" handshake instead) and receives tagged status
    packets through CDE_CD_STS_RD. While playing, a frame goes by every
    1 / (75 x speed) s (with the host's Fast setting, a long play's frames
    after its first ones faster: see FAST_HZ); with a data format and CD DMA
    channel 0 armed, each frame's 2,344-byte block (a header with the
    frame's MSF, 2,048 data bytes, 288 bytes of ECC as zeros, a completion
    word) is written to memory at the channel's address.

    A seek takes time by its distance: after a SEEK into the data area,
    PLAY's first block comes seek_us() later (a table measured on a real
    drive, see there). A driver's quick retry a few blocks back waits at
    least RETRY_US (see there).

    Not emulated: CD audio, spin-up, READ_FIRMWARE and GET_WDATA (an error
    packet).

***************************************************************************/
#ifndef MAME_KONAMI_M2LCCD_H
#define MAME_KONAMI_M2LCCD_H

#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <deque>
#include <vector>

namespace m2lccd {

// CDE_INT_STS bits the drive raises
constexpr uint32_t INT_STS_FL_DONE  = 0x00000008;
constexpr uint32_t INT_STS_RD_DONE  = 0x00000010;
constexpr uint32_t INT_DMA1_DONE    = 0x00000400;

// CD DMA registers: byte offsets from CDE_CD_DMA1_CNTL (0x300); the second channel's are + 0x20
constexpr uint32_t DMA_CNTL = 0x00;
constexpr uint32_t DMA_CPAD = 0x08;
constexpr uint32_t DMA_CCNT = 0x0c;
constexpr uint32_t DMA_NPAD = 0x18;
constexpr uint32_t DMA_NCNT = 0x1c;

constexpr uint32_t DMA_RESET        = 0x00000200;
constexpr uint32_t DMA_CURR_VALID   = 0x00000080;
constexpr uint32_t DMA_NEXT_VALID   = 0x00000040;
constexpr uint32_t DMA_GO_FOREVER   = 0x00000020;

constexpr uint32_t STS_FIFO_SIZE = 12;
constexpr uint32_t BLOCK_SIZE = 4 + 2048 + 288 + 4; // header + data + ECC + completion
constexpr uint32_t LEADIN_FRAMES = 150;

// Retry guard: a SEEK 2 to 32 frames back that starts a play again soon after the drive left PLAY gets at least this
// many microseconds before its first block (see CMD_SEEK). The 1996 CD driver (m2cd.c) re-reads that way after an
// overrun or a bad header, and loses PLAY's tag when its daemon is starved past the 18th block after PLAY (IMSA's
// hang after a card save). The window and the 300 ms bound were read from drive logs at 4x.
constexpr uint32_t RETRY_US = 100000;

// Fast (the host's setting m_fast: the CD console's "CD speed: Fast" in the MiSTer core's OSD, off by default): a PLAY at
// more than 1x that has delivered FAST_AFTER blocks at the speed the OS set goes on at FAST_HZ blocks a second until it
// ends, the rate measured on an FZ-35S's DVD-ROM drive. The OS's streams (reads of 33, 48 and 96 blocks) keep the
// speed it set; 1x is never changed. Not the LCCD drive's own behavior: an option for faster loads.
constexpr uint32_t FAST_HZ = 750;
constexpr uint32_t FAST_AFTER = 128;

// Seek time: after a SEEK to a data-area frame (not the lead-in) followed by PLAY, the first block comes this many
// microseconds after the PLAY (at the first frame tick at or after it); the blocks after it keep their spacing,
// status packets go out at once, a PLAY with no SEEK before it has none. A SEEK into the lead-in has none: dipir's
// TOC read allows 100 ms for the first Q report. d: the target frame less the last frame the drive passed. The table
// is from a Panasonic FZ-35S's DVD-ROM drive reading a CD-R (the fastest start position's median at each distance,
// less the 0.9 ms of a 1-block read); straight lines in log |d| between the points, held past 300,000. No unit at
// hand has the LCCD drive itself: these are the closest real numbers.
inline uint32_t seek_us(int64_t d)
{
	static const double far_d[] = { 16, 64, 300, 1000, 3000, 10000, 20000, 50000, 100000, 200000, 300000 };
	static const double far_us[] = { 8390, 10390, 17700, 13020, 25800, 49610, 52620, 64920, 87790, 106320, 145240 };
	static const double back_d[] = { 1, 2, 16 };
	static const double back_us[] = { 11150, 10280, 8390 };
	static const double fwd_d[] = { 2, 8, 16 };
	static const double fwd_us[] = { 13200, 9690, 8390 };
	const double a = double(d < 0 ? -d : d);
	const double *x, *y;
	int n;

	// Below 16 frames the time depends on the direction
	if (d >= -16 && d < 0)
	{
		x = back_d; y = back_us; n = 3;
	}
	else if (d >= 0 && d <= 16)
	{
		if (d <= 2) return uint32_t(fwd_us[0]);
		x = fwd_d; y = fwd_us; n = 3;
	}
	else
	{
		if (a >= far_d[10]) return uint32_t(far_us[10]);
		x = far_d; y = far_us; n = 11;
	}
	if (a <= x[0]) return uint32_t(y[0]);

	int i = 0;
	while (i < n - 2 && a > x[i + 1]) i++;
	return uint32_t(y[i] + (y[i + 1] - y[i]) * std::log(a / x[i]) / std::log(x[i + 1] / x[i]));
}

enum : uint8_t
{
	STATE_OPEN      = 0,
	STATE_STOP      = 1,
	STATE_PAUSE     = 2,
	STATE_PLAY      = 3,
	STATE_SEEKING   = 13
};

enum : uint8_t
{
	CMD_LED             = 0x01,
	CMD_SET_SPEED       = 0x04,
	CMD_SPIN_DOWN_TIME  = 0x05,
	CMD_SECTOR_FORMAT   = 0x06,
	CMD_PPSO            = 0x08,
	CMD_SEEK            = 0x09,
	CMD_CHECK_WO        = 0x0a,
	CMD_CIP_REPORT      = 0x0b,
	CMD_QCODE_REPORT    = 0x0c,
	CMD_SWITCH_REPORT   = 0x0d,
	CMD_READ_FIRMWARE   = 0x20,
	CMD_MECH_TYPE       = 0x21,
	CMD_GET_WDATA       = 0x24,
	CMD_READ_ERROR      = 0x82,
	CMD_READ_ID         = 0x83
};

constexpr uint8_t REPORT_TAG = 0x10;
constexpr uint8_t TAG_ERROR = 0x80;


//**************************************************************************
//  What the drive needs from its surroundings
//**************************************************************************

class host
{
public:
	virtual ~host() = default;

	// The disc
	virtual bool disc_loaded() = 0;
	virtual uint32_t last_track() = 0;                      // its number of tracks
	virtual uint32_t track_start(uint32_t track) = 0;       // a track's first LBA (track from 0; 0xaa: the lead-out)
	virtual bool track_is_audio(uint32_t track) = 0;
	virtual uint32_t track_at(uint32_t lba) = 0;            // the track (from 0) an LBA is in
	virtual void read_data(uint32_t lba, uint8_t *dst) = 0; // a sector's 2,048 bytes

	// The machine. The drive's calls come in the order the CPU must see them: a frame's block, its
	// CD_DMA1_DONE, then the status packets queued in that frame.
	// sector: a frame's block (BLOCK_SIZE bytes) is read; the host gives it to land(), at once or when it has
	// arrived where the CD DMA registers are. land() then calls write_memory and interrupt.
	virtual void sector(const uint8_t *block) = 0;
	virtual void write_memory(uint32_t address, const uint8_t *src, uint32_t length) = 0;
	virtual void interrupt(uint32_t int_sts_bits) = 0;
	virtual void status_fifo(const std::vector<uint8_t> &bytes) = 0;    // the status FIFO's new contents

	// Time
	virtual void status_timer() = 0;                        // call deliver_status() 20 us from now (again: from now)
	virtual void frame_timer(uint32_t hz, uint32_t id) = 0; // call tick(id) every 1 / hz s from now; hz 0: stop

	// Debugging
	virtual void trace(char /*kind*/, const std::vector<uint8_t> &/*bytes*/) { }  // kind 'c': a command, 's': a FIFO fill
	virtual void feature(const char * /*name*/) { }

	// The host's clock in microseconds, for the retry guard's pause after a play. A host without a clock keeps 0:
	// every pause then counts as 0 (the guard acts only on an overrun or a re-read).
	virtual uint64_t time_us() { return 0; }
};


//**************************************************************************
//  The drive
//**************************************************************************

class drive
{
public:
	explicit drive(host &h) : m_host(h) { }

	// The CDE's registers that are the drive's
	void command_write(uint32_t data);                      // CDE_CD_CMD_WRT (9 bits)
	void dma_write(uint32_t reg, uint32_t data, bool clear);    // reg: offset from CDE_CD_DMA1_CNTL; clear: the +0x400 address
	uint32_t dma_read(uint32_t reg) const;

	// The host's timers
	void deliver_status();
	void tick(uint32_t id);

	// A block from sector(): CD DMA channel 0 takes it (if it is armed) and moves on
	void land(const uint8_t *block);

	void reset();

	static int cmd_length(uint8_t cmd);
	static uint32_t frame_to_msf(uint32_t frame);

	// State (public for the host's save states)
	struct dma_channel
	{
		uint32_t    m_cntl = 0;
		uint32_t    m_cpad = 0;
		uint32_t    m_ccnt = 0;
		uint32_t    m_npad = 0;
		uint32_t    m_ncnt = 0;
	} m_dma[2];

	bool        m_sts_ok = true;        // The host has signalled that the status FIFO is empty
	bool        m_sts_armed = false;    // The status timer is running
	uint8_t     m_state = STATE_OPEN;
	uint8_t     m_format = 0x70;
	uint8_t     m_speed = 2;
	uint8_t     m_cip_report = 0;
	uint8_t     m_qcode_report = 0;
	uint8_t     m_switch_report = 0;
	uint32_t    m_frame = LEADIN_FRAMES;    // Current position in frames from 00:00:00
	bool        m_leadin = false;       // Reading the TOC area after a seek to 0
	uint32_t    m_toc_index = 0;
	uint32_t    m_timer_id = 0;         // The frame timer's setting now (ticks of an older one are dropped)
	bool        m_seeked = false;       // A SEEK into the data area since the last PLAY: the next PLAY waits
	uint32_t    m_start_ticks = 0;      // Frame ticks still to drop before PLAY's first block (the seek time)
	uint32_t    m_seek_us = 0;          // The last SEEK's time, microseconds: the next PLAY's first block waits this long
	bool        m_stopped = false;      // The drive has left PLAY since its reset
	uint64_t    m_stop_us = 0;          // When it last left PLAY (host::time_us)
	uint32_t    m_seek_pause_us = 0;    // At the last SEEK: the time since the drive left PLAY (0: it was playing)
	bool        m_seek_retry = false;   // The last SEEK is held by the retry guard
	bool        m_overrun = false;      // A SEEK back from the position stopped the play since the last PLAY
	uint64_t    m_retry_at_us = 0;      // When the retry guard last held a SEEK
	uint32_t    m_play_from = 0;        // The frames the last play delivered: from its start ...
	uint32_t    m_play_to = 0;          // ... to where it left PLAY

	// Host setting (not state): the retry guard's minimum, microseconds (0: no guard)
	uint32_t    m_retry_us = RETRY_US;
	// Host setting (not state): long plays at FAST_HZ after FAST_AFTER blocks (see there; false: the speed the OS set)
	bool        m_fast = false;

private:
	void execute();
	void queue(std::vector<uint8_t> &&packet);
	void set_state(uint8_t state);
	void queue_state_report();
	void queue_qcode_report();
	void transfer_sector();
	void update_frame_timer();

	static uint8_t bcd(uint32_t v) { return uint8_t(((v / 10) << 4) | (v % 10)); }

	host &m_host;

	std::vector<uint8_t>                m_cmd;
	std::deque<std::vector<uint8_t>>    m_pending;      // Packets waiting in the drive
};


//-------------------------------------------------
//  reset - power-on state of the drive
//-------------------------------------------------

inline void drive::reset()
{
	for (dma_channel &ch : m_dma)
		ch = dma_channel{};

	m_cmd.clear();
	m_pending.clear();
	m_host.status_fifo(std::vector<uint8_t>());
	m_sts_ok = true;
	m_state = m_host.disc_loaded() ? STATE_PAUSE : STATE_OPEN;
	m_format = 0x70; // Mode 1 + header + completion on channel 0
	m_speed = 2;
	m_cip_report = 0;
	m_qcode_report = 0;
	m_switch_report = 0;
	m_frame = LEADIN_FRAMES;
	m_leadin = false;
	m_toc_index = 0;
	m_seeked = false;
	m_start_ticks = 0;
	m_seek_us = 0;
	m_stopped = false;
	m_stop_us = 0;
	m_seek_pause_us = 0;
	m_seek_retry = false;
	m_overrun = false;
	m_retry_at_us = 0;
	m_play_from = 0;
	m_play_to = 0;

	m_host.frame_timer(0, ++m_timer_id);
}


//-------------------------------------------------
//  cmd_length - total bytes in a command
//-------------------------------------------------

inline int drive::cmd_length(uint8_t cmd)
{
	switch (cmd)
	{
		case CMD_CHECK_WO:          return 1;
		case CMD_READ_ERROR:        return 1; // TODO: Unverified
		case CMD_LED:
		case CMD_SPIN_DOWN_TIME:    // TODO: Unverified
		case CMD_PPSO:
		case CMD_CIP_REPORT:
		case CMD_QCODE_REPORT:
		case CMD_SWITCH_REPORT:     return 2;
		case CMD_SET_SPEED:
		case CMD_SECTOR_FORMAT:     return 3;
		case CMD_SEEK:
		case CMD_READ_FIRMWARE:
		case CMD_MECH_TYPE:
		case CMD_GET_WDATA:         return 4;
		case CMD_READ_ID:           return 7;
		default:                    return 1;
	}
}


//-------------------------------------------------
//  frame_to_msf - frame number to BCD MSF
//-------------------------------------------------

inline uint32_t drive::frame_to_msf(uint32_t frame)
{
	const uint32_t m = frame / (75 * 60);
	const uint32_t s = (frame / 75) % 60;
	const uint32_t f = frame % 75;
	return (uint32_t(bcd(m)) << 16) | (uint32_t(bcd(s)) << 8) | bcd(f);
}


//-------------------------------------------------
//  command_write - a write to CDE_CD_CMD_WRT
//-------------------------------------------------

inline void drive::command_write(uint32_t data)
{
	if (data & 0x100)
	{
		// Status FIFO empty handshake: the drive may send another packet
		m_sts_ok = true;
		m_host.status_fifo(std::vector<uint8_t>());
		m_sts_armed = true;
		m_host.status_timer();
	}
	else
	{
		m_cmd.push_back(uint8_t(data));

		if (int(m_cmd.size()) >= cmd_length(m_cmd[0]))
		{
			execute();
			m_cmd.clear();
		}
	}
}


//-------------------------------------------------
//  dma_write, dma_read - the CD DMA registers
//-------------------------------------------------

inline void drive::dma_write(uint32_t reg, uint32_t data, bool clear)
{
	dma_channel &ch = m_dma[(reg & 0x20) ? 1 : 0];

	switch (reg & 0x1f)
	{
		case DMA_CNTL:
			if (clear)
				ch.m_cntl &= ~data;
			else
				ch.m_cntl |= data;

			if (ch.m_cntl & DMA_RESET)
				ch = dma_channel{};
			break;

		case DMA_CPAD:  ch.m_cpad = clear ? (ch.m_cpad & ~data) : data; break;
		case DMA_CCNT:  ch.m_ccnt = clear ? (ch.m_ccnt & ~data) : data; break;
		case DMA_NPAD:  ch.m_npad = clear ? (ch.m_npad & ~data) : data; break;
		case DMA_NCNT:  ch.m_ncnt = clear ? (ch.m_ncnt & ~data) : data; break;
	}
}

inline uint32_t drive::dma_read(uint32_t reg) const
{
	const dma_channel &ch = m_dma[(reg & 0x20) ? 1 : 0];

	switch (reg & 0x1f)
	{
		case DMA_CNTL:  return ch.m_cntl;
		case DMA_CPAD:  return ch.m_cpad;
		case DMA_CCNT:  return ch.m_ccnt;
		default:        return 0;
	}
}


//-------------------------------------------------
//  execute - run a complete drive command
//-------------------------------------------------

inline void drive::execute()
{
	const std::vector<uint8_t> &cmd = m_cmd;
	const uint8_t tag = cmd[0];

	m_host.trace('c', cmd);

	switch (tag)
	{
		case CMD_READ_ID:
			// Bytes 5-6: hardware version (avoid 0x3000, which the BIOS limits to 2x)
			queue({ tag, 0x00, 0x00, 0x00, 0x00, 0x30, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00 });
			break;

		case CMD_MECH_TYPE:
			// Byte 2: drive function bits; 0x02 = 4x capable, as the M2's
			// quad-speed drive (none set = 2x, too slow for IMSA's movies)
			queue({ tag, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00, 0x00 });
			break;

		case CMD_SET_SPEED:
			m_speed = std::min<uint8_t>(std::max<uint8_t>(cmd[1], 1), 8);
			queue({ tag });
			update_frame_timer();
			break;

		case CMD_SECTOR_FORMAT:
			m_format = cmd[1];
			queue({ tag });
			break;

		case CMD_PPSO:
			queue({ tag });
			if (!m_host.disc_loaded())
			{
				set_state(STATE_OPEN);
				break;
			}
			switch (cmd[1])
			{
				case 0: set_state(STATE_OPEN);  break;
				case 1: set_state(STATE_STOP);  break;
				case 2: set_state(STATE_PAUSE); break;
				case 3: set_state(STATE_PLAY);  break;
			}
			break;

		case CMD_SEEK:
		{
			queue({ tag });
			if (!m_host.disc_loaded())
				break;

			const int64_t from = m_frame;
			const bool playing = m_state == STATE_PLAY;
			const bool pending = m_seeked && m_seek_retry;
			const uint64_t now = m_host.time_us();
			m_frame = (uint32_t(cmd[1]) << 16) | (uint32_t(cmd[2]) << 8) | cmd[3];
			m_leadin = m_frame < LEADIN_FRAMES;
			m_seeked = !m_leadin;

			// The seek time by distance from the last frame passed (m_frame is the next one): d 1 lands where the
			// drive is (no seek), d 0 is one frame back (seek_us(-1))
			const int64_t d = int64_t(m_frame) - from + 1;
			m_seek_us = (d == 1) ? 0 : seek_us(d ? d : -1);

			// The pause since the drive left PLAY (a SEEK that stops a play has none; never stopped: the longest)
			if (playing)
				m_seek_pause_us = 0;
			else
				m_seek_pause_us = (m_stopped && now >= m_stop_us) ? uint32_t(std::min<uint64_t>(now - m_stop_us, 0xffffffffu)) : 0xffffffffu;
			// A SEEK back from the position during a play: the driver stops an overrun
			if (playing && d <= -2)
				m_overrun = true;

			// Retry guard: 2 to 32 frames back, not stopping a play, less than 300 ms after the drive left PLAY, and an
			// overrun since the last PLAY, a target inside the last play's frames, or a pause of 10 ms or more
			const bool reread = m_stopped && m_frame > m_play_from && m_frame < m_play_to;
			m_seek_retry = m_retry_us && !playing && d >= -32 && d <= -2 && m_seek_pause_us < 300000 &&
				(m_overrun || reread || m_seek_pause_us >= 10000);
			if (m_seek_retry)
			{
				m_seek_us = std::max(m_seek_us, m_retry_us);
				m_retry_at_us = now;
			}
			// A SEEK while a held one waits for its PLAY keeps the rest of the hold
			else if (pending && m_seeked && now - m_retry_at_us < m_retry_us)
			{
				m_seek_us = std::max(m_seek_us, uint32_t(m_retry_us - (now - m_retry_at_us)));
				m_seek_retry = true;
			}
			m_toc_index = 0;

			// Seeking always ends in PAUSE
			set_state(STATE_SEEKING);
			set_state(STATE_PAUSE);
			break;
		}

		case CMD_CIP_REPORT:
			queue({ tag });
			if (cmd[1] != 1)
				m_cip_report = cmd[1];
			if (cmd[1] != 0)
				queue_state_report();
			break;

		case CMD_QCODE_REPORT:
			queue({ tag });
			if (cmd[1] != 1)
				m_qcode_report = cmd[1];
			if (cmd[1] == 1)
				queue_qcode_report();
			break;

		case CMD_SWITCH_REPORT:
			queue({ tag });
			if (cmd[1] != 1)
				m_switch_report = cmd[1];
			if (cmd[1] != 0)
				queue({ uint8_t(REPORT_TAG | tag), uint8_t(m_host.disc_loaded() ? 0x02 : 0x01), 0x00 });
			break;

		case CMD_CHECK_WO:
			queue({ tag, 0, 0, 0, 0, 0, 0, 0, 0 });
			break;

		case CMD_READ_FIRMWARE:
		case CMD_GET_WDATA:
			// TODO: Not emulated; report an error
			queue({ uint8_t(tag | TAG_ERROR), 0, 0, 0, 0, 0, 0, 0 });
			break;

		default:
			queue({ tag });
			break;
	}
}


//-------------------------------------------------
//  queue - queue a status packet
//-------------------------------------------------

inline void drive::queue(std::vector<uint8_t> &&packet)
{
	m_pending.emplace_back(std::move(packet));

	if (m_sts_ok && !m_sts_armed)
	{
		m_sts_armed = true;
		m_host.status_timer();
	}
}


//-------------------------------------------------
//  deliver_status - move the next packets into
//  the CDE status FIFO
//-------------------------------------------------

inline void drive::deliver_status()
{
	m_sts_armed = false;

	if (!m_sts_ok || m_pending.empty())
		return;

	// Everything waiting goes out in one flush, up to the size of the FIFO;
	// e.g. a report-enable command's tag and its immediate report arrive together
	// (the OS's driver counts on that: m2cd.c InitReports)
	std::vector<uint8_t> fifo = std::move(m_pending.front());
	m_pending.pop_front();
	while (!m_pending.empty() && (fifo.size() + m_pending.front().size()) <= STS_FIFO_SIZE)
	{
		fifo.insert(fifo.end(), m_pending.front().begin(), m_pending.front().end());
		m_pending.pop_front();
	}
	m_sts_ok = false;

	m_host.trace('s', fifo);
	m_host.status_fifo(fifo);
	m_host.interrupt(INT_STS_RD_DONE | INT_STS_FL_DONE);
}


//-------------------------------------------------
//  set_state - change drive state and report
//-------------------------------------------------

inline void drive::set_state(uint8_t state)
{
	if (state == m_state)
		return;

	// For the retry guard: when and where a play ends, where one starts
	if (m_state == STATE_PLAY)
	{
		m_stopped = true;
		m_stop_us = m_host.time_us();
		m_play_to = m_frame;
	}
	if (state == STATE_PLAY)
	{
		m_overrun = false;
		m_play_from = m_frame;
	}

	m_state = state;

	// Transient states are only reported in detailed mode
	if (m_cip_report == 3 || (m_cip_report == 2 && state != STATE_SEEKING))
		queue_state_report();

	update_frame_timer();
}


//-------------------------------------------------
//  queue_state_report - CIP (drive state)
//-------------------------------------------------

inline void drive::queue_state_report()
{
	queue({ uint8_t(REPORT_TAG | CMD_CIP_REPORT), m_state });
}


//-------------------------------------------------
//  queue_qcode_report - Q subchannel report
//-------------------------------------------------

inline void drive::queue_qcode_report()
{
	if (!m_host.disc_loaded())
		return;

	const uint32_t tracks = m_host.last_track();
	const uint32_t leadout = m_host.track_start(0xaa) + LEADIN_FRAMES;
	auto ctl = [this] (uint32_t track) -> uint8_t
	{
		return m_host.track_is_audio(track) ? 0x01 : 0x41;
	};

	uint8_t adrctl, tno, point;
	uint32_t pmsf;

	if (m_leadin)
	{
		// Lead-in: cycle through the TOC entries
		const uint32_t index = m_toc_index++ % (tracks + 3);

		tno = 0;
		if (index < tracks)
		{
			adrctl = ctl(index);
			point = bcd(index + 1);
			pmsf = frame_to_msf(m_host.track_start(index) + LEADIN_FRAMES);
		}
		else if (index == tracks)
		{
			adrctl = ctl(0);
			point = 0xa0;
			pmsf = 0x010000; // First track 1, disc type CD-DA/CD-ROM
		}
		else if (index == tracks + 1)
		{
			adrctl = ctl(tracks - 1);
			point = 0xa1;
			pmsf = uint32_t(bcd(tracks)) << 16;
		}
		else
		{
			adrctl = ctl(tracks - 1);
			point = 0xa2;
			pmsf = frame_to_msf(leadout);
		}
	}
	else
	{
		const uint32_t lba = m_frame - LEADIN_FRAMES;
		const uint32_t track = m_host.track_at(lba);

		adrctl = ctl(track);
		tno = bcd(track + 1);
		point = 0x01; // Index
		pmsf = frame_to_msf(m_frame);
	}

	const uint32_t rmsf = frame_to_msf(m_frame);

	queue({ uint8_t(REPORT_TAG | CMD_QCODE_REPORT), adrctl, tno, point,
			uint8_t(rmsf >> 16), uint8_t(rmsf >> 8), uint8_t(rmsf), 0x00,
			uint8_t(pmsf >> 16), uint8_t(pmsf >> 8), uint8_t(pmsf) });
}


//-------------------------------------------------
//  update_frame_timer - run while playing
//-------------------------------------------------

inline void drive::update_frame_timer()
{
	// (Fast: from the play's FAST_AFTER-th block on, at more than 1x; tick() sets the timer again at that block)
	const bool fast = m_fast && m_speed > 1 && m_frame - m_play_from >= FAST_AFTER;
	const uint32_t hz = (m_state == STATE_PLAY) ? (fast ? FAST_HZ : 75 * m_speed) : 0;

	// Seek time (m_seek_us): the PLAY after a data-area SEEK drops the ticks before the first one at or after it (tick
	// n comes n / hz s after the PLAY)
	m_start_ticks = 0;
	if (hz != 0)
	{
		if (m_seeked)
		{
			const uint64_t first = (uint64_t(m_seek_us) * hz + 999999) / 1000000;
			m_start_ticks = first ? uint32_t(first - 1) : 0;
		}
		m_seeked = false;
	}

	m_host.frame_timer(hz, ++m_timer_id);
}


//-------------------------------------------------
//  tick - one frame of playback
//-------------------------------------------------

inline void drive::tick(uint32_t id)
{
	// A tick of a timer setting since replaced (it was on its way when a command stopped or restarted the timer)
	if (id != m_timer_id || m_state != STATE_PLAY)
		return;

	// The seek time: the drive is still on its way (no block, no Q report, no move)
	if (m_start_ticks != 0)
	{
		--m_start_ticks;
		return;
	}

	// Don't flood the status queue with Q reports
	if (m_qcode_report >= 2 && m_pending.size() < 2)
		queue_qcode_report();

	// The lead-in only produces subcode
	if (m_leadin)
		return;

	// Data formats: Mode 1 or Mode 1 + aux on channel 0
	const uint8_t fmt = m_format & 0xe0;
	if (fmt == 0x40 || fmt == 0x60)
		transfer_sector();

	if (++m_frame >= m_host.track_start(0xaa) + LEADIN_FRAMES)
		set_state(STATE_PAUSE);
	else if (m_fast && m_speed > 1 && m_frame - m_play_from == FAST_AFTER)
		update_frame_timer();
}


//-------------------------------------------------
//  transfer_sector - read the current sector's
//  block; land - DMA it
//-------------------------------------------------

inline void drive::transfer_sector()
{
	uint8_t block[BLOCK_SIZE];
	std::fill(std::begin(block), std::end(block), 0);

	const uint32_t msf = frame_to_msf(m_frame);
	const uint32_t header = (msf << 8) | 0x01;
	const uint32_t completion = msf << 8;
	for (int i = 0; i < 4; i++)
	{
		block[i] = uint8_t(header >> (24 - 8 * i));
		block[BLOCK_SIZE - 4 + i] = uint8_t(completion >> (24 - 8 * i));
	}
	m_host.read_data(m_frame - LEADIN_FRAMES, &block[4]);

	m_host.sector(block);
}

inline void drive::land(const uint8_t *block)
{
	dma_channel &ch = m_dma[0];

	if (!(ch.m_cntl & DMA_CURR_VALID))
		return;

	m_host.write_memory(ch.m_cpad, block, std::min(ch.m_ccnt, BLOCK_SIZE));
	m_host.interrupt(INT_DMA1_DONE);

	if (ch.m_cntl & DMA_NEXT_VALID)
	{
		m_host.feature("cde.cd_dma.next");
		ch.m_cpad = ch.m_npad;
		ch.m_ccnt = ch.m_ncnt;

		if (!(ch.m_cntl & DMA_GO_FOREVER))
			ch.m_cntl &= ~DMA_NEXT_VALID;
	}
	else
	{
		ch.m_cntl &= ~DMA_CURR_VALID;
	}
}

} // namespace m2lccd

#endif // MAME_KONAMI_M2LCCD_H
