# m2hostd protocol: the DDR3 block between the core's host link and the ARM's host

Version 1. The console build's `rtl/m2_hlink.sv` (inside `rtl/m2_boot.sv`) and `src/m2hostd_core.cpp` on the
MiSTer's ARM: there the modified Main runs this host in its console thread. The core's bench (`sim/m2boot`,
`run_console.sh`) runs the same `m2hostd_core.cpp` on its DDR3 model. The versions in use are 1 and 2 (the head word
says which); no build says 3 (a host-side storage card, retired: the 3DOM2 build's card is in the core).

## Why

The console build boots the M2 development system's OS (`rom.m2.16.debug` + `dbinfo.16m`). That OS talks to a host
through the development card's Bridgit (`0x03000000`): it writes a doorbell (`BR_MISC`, `+0x34`: `count << 16 | 0x8000`)
and reads it until it is 0 again. 0x81 is a request in the debugger block's send buffer, 0x82 the kernel's monitor
stopped, 0x83 "channel empty", 1-0x40 that many characters of console text. On the real card the host was a Mac or PC
writing into M2 RAM over the PowerBus, where the 602s' caches snoop it. Here the host is a program on the ARM, and its
writes into M2 RAM go through the core's DMA port, where both CPUs' caches see them (written straight into DDR3, a cache
holding the line wouldn't: dipir spins on its command channel's busy flag without invalidating). The host reads M2 RAM
itself, straight from DDR3 (the OS has written back what it hands the host).

"Channel empty" is taken at once; every other doorbell waits until the host acknowledges it.

## Where

- **The block:** DDR3 `0x30460000`, 8 KB, in the 512 KB the MPEG unit shares with its daemon (`hps/m2mpegd/PROTOCOL.md`
  uses `0x30400000` - `0x3044FFFF`). The core's bus reaches it at `0x58060000`.
- **M2 RAM:** DDR3 `0x31000000` + (M2 address - `0x40000000`), 16 MB, in the M2's byte order.

## Layout (offsets from the block)

All words are 64-bit, little-endian as the core's DDR3 port stores them: on the ARM a native load gives the value. The core
writes each in one DDR3 write. The ARM reads one as high half, low half, high half again (again until the highs agree).

| Offset | Writer | Contents |
|---|---|---|
| `0x000` | core | **door**: [63] waiting for the host, [55:48] the core's reset count, [47:32] the doorbell's number since the reset (from 1), [31:0] the value the OS wrote |
| `0x008` | core | **head**: [63:32] `0x4D32484C` ("M2HL"), [31:24] the reset count, [23:16] version (1), [15:0] ring entries taken since the reset |
| `0x040` | ARM | **tail**: [15:0] ring entries written (the core reads only this word, every ~60 us while it has nothing to do) |
| `0x1000` | ARM | **the ring**: 512 entries of 8 bytes; entry n at `0x1000 + 8 * (n mod 512)` |

A ring entry:

| Bits | Contents |
|---|---|
| [63:62] | 1: write M2 RAM; 2: acknowledge the doorbell; 0, 3: nothing |
| [61:58] | byte enables: bit i, the byte at A + i |
| [55:34] | A[23:2]: the word's M2 address is `0x40000000 + A` |
| [31:0] | the bytes: bits 8i + 7 : 8i, the byte at A + i |

The core takes entries in order: a write goes into M2 RAM through the DMA port before the next entry is read, so an
acknowledgement comes after every write before it. After the last entry it has (head = tail), it writes the head word.

## The core's side

- **After a reset** (the OSD's, a download's): the reset count goes up by one; the core reads the tail, takes it as its
  head (entries written before are dropped) and writes the head word.
- **A doorbell that waits** (the OS's write to `BR_MISC` with 0x81, 0x82 or 1-0x40): the number goes up, the door word is
  written with [63] set.
- **An acknowledgement** while one waits: the doorbell register reads 0 (the OS goes on); the door word is written again
  with [63] clear. One that comes with nothing waiting does nothing.

## The ARM's side (`m2hostd_core.cpp`)

1. Read the head word; no magic: no core (write nothing). A new reset count: start over (replies not yet given, the
   monitor's state), and the tail = the head.
2. Head != the tail it wrote: the core is still applying entries (M2 RAM isn't all written): wait.
3. The door word with [63] set, this reset count and a number not yet answered: answer it, as MAME's `konamim2.cpp`
   does (console text printed; a request answered; the monitor asked why it stopped), and acknowledge.
4. Else: give the next reply when the OS's receive buffer is free; go on with the monitor's dialogue.
5. Write the new entries, a barrier, then the tail.

# Version 2: the CD drive (the core's side: `rtl/m2_cdport.sv`)

The console's CD drive (the LCCD behind the CDE) is the host's too: its logic is `src/m2lccd.h`, begun as the file
MAME's `3dom2.cpp` uses (`src/mame/konami/m2lccd.h`; `test/run.sh` says if the two have drifted). Since then it has a
seek time by distance (a table measured on a real drive), a retry guard and a Fast setting (the OSD's "CD speed": a long
read goes on at 750 blocks a second after its first 128 blocks; the host only sets the frame timer's period faster). The
core keeps what must answer in the same clock or by the CPU's latest write.

A version 1 core (head word [23:16] = 1) has none of this: the host then leaves the drive idle and sends no kind 3 entry.

## Who does what

| | The core (`m2_cdport`) | The host |
|---|---|---|
| `CD_CMD_WRT` (CDE +0x28) | raises `CD_CMD_WRT_DONE` at once; bit 8 set ("FIFO empty") also empties its status FIFO; passes the 9 bits on as an event | command bytes are assembled and run; "FIFO empty" lets the next packets go |
| `CD_STS_RD` (+0x2C) | its 12-byte FIFO, filled by kind 3 / 1 entries; `STS_RD_DONE \| STS_FL_DONE` with the last | makes each fill: the packets waiting, whole, as many as fit in 12 bytes |
| CD DMA registers (+0x300 ...) | **all of it**: the registers, and for each block that arrives: if channel 0's `CURR_VALID`, `min(CCNT, 2344)` bytes to `CPAD` through the bus's DMA port, `CD_DMA1_DONE`, then `NEXT` to `CURRENT` (or `CURR_VALID` cleared), as MAME's `m2lccd::drive::land` | never sees them |
| The frame clock | a counter with the period the host sets; each period, a tick event | sets it (play, pause, speed); on a tick: the Q report if asked for, the frame's block, the lead-out's PAUSE |
| The disc | "a disc is in" (the tail word's bit 16) for `BBLOCK` at reset | the image file |

Order is the whole point (the OS's driver hangs if a frame's status packet is handled before its block): the core takes
ring entries one at a time, each done before the next is read, so a frame's block, its `CD_DMA1_DONE` and the packets
queued after it reach the CPU in that order. The host makes a command's packets one fill (the OS's driver needs a
report in the same fill as its command's tag).

## The core's events (new; offsets from the block)

| Offset | Writer | Contents |
|---|---|---|
| `0x010` | core | **events**: [31:24] the reset count, [15:0] events written since the reset (written after the entry) |
| `0x800` | core | **the event ring**: 256 entries of 8 bytes; event n at `0x800 + 8 * (n mod 256)` |

An event: [63:56] kind, [55:48] the low 8 bits of n (the host sees by it that the ring went round), [31:0] data.

| Kind | Data |
|---|---|
| 1 | a write to `CD_CMD_WRT`: [8:0] |
| 2 | a frame's tick: [7:0] the timer setting's number (below) |

The host takes events in order, whatever else waits. Events of before the host attached are dropped. If the ring goes
round unread the host says so in its log and drops them (the OS's driver then waits for an answer for ever: reset).

## The host's ring: kind 3 (new)

[63:62] = 3, [61:58] what:

| [61:58] | Contents |
|---|---|
| 1 | status bytes: [55] first of a fill (empty the FIFO), [54] last (raise `STS_RD_DONE \| STS_FL_DONE`), [50:48] how many (1-6), [47:0] the bytes, the first in [7:0] |
| 2 | the frame timer: [39:32] the setting's number, [19:0] the period in clocks, 0 = off (4x: 222,222). The counter starts again from this entry; its ticks carry the number, and the host drops ticks of an older setting |
| 3 | a frame's block is in slot [2:0] |

**The block slots:** 8 slots of 4 KB at `0x2000 + 0x1000 * slot` (so the block is 40 KB now, DDR3 `0x30460000` -
`0x30469FFF`); the frame's 2,344 bytes in order (as 64-bit words: byte i of a word in bits 8i + 7 : 8i). The host
writes a slot, then the entry. It uses the slots in turn and reuses one only when the core has taken an entry after the
one that named it.

**The tail word:** [47:32] `0x4832` and [31:24] the reset count once the host has seen this reset (it writes the tail
when it attaches and after each reset it sees); with those, [16]: a disc is in. `BBLOCK` after a reset is 0x80; the
disc's bit (0x08) is set from the first such tail the core reads. (A tail of before the host came, or of another
core's leftovers in DDR3, says nothing. The boot image's first console text waits for the host anyway, so the boot ROM
reads `BBLOCK` after that.)

## Timing the host has to keep

Measured in the emulator with a model of this port: with a
command's way there and back at 1 ms the boot's commands are MAME's; from 2 ms the boot ROM retries (it asks the drive's
state between sectors, 3.3 ms apart at 4x) and the boot takes seconds longer. The OS's driver didn't mind any delay
tried (5 ms, 10 ms hiccups). So: the core looks at the tail every few microseconds while the drive is in use (not every
60 us), and the host doesn't sleep for 100 ms after an event.

## The disc

The host reads the disc mounted in the OSD; the modified Main hands it the image. The benches give it a file (plain
2,048-byte sectors, one data track). Every command and status fill can be logged in the form of MAME's `M2_LCCD_LOG`
(`test/run.sh` writes `cd.log`).

## Proof so far (`test/`)

`test/run.sh`: MAME's log of fptest's boot (604 commands) through `m2hostd_core` and a C++ model of the port above: all
615 status fills the same bytes as MAME's, every block checked against the ISO (header, data, completion, frames in
sequence), no fill before a block of the same event. The log has no seek time: each of its 25 PLAYs after a SEEK gets
its first block at the seek time's tick, and the log's later lines run that much later. Then a script of 14 seeks and
plays checks the seek times and the retry guard against numbers worked out by hand, and one of five plays checks the
Fast setting (750 Hz from a long play's 128th block at 4x; not in a 96-block play, at 1x, or with it off).
`test/run_broken.sh`: twenty-five drives with a fault put in, all caught. Not proven by this: the core's side (`sim/cdport` does that), the host's timing on the ARM.

## Since the first board runs: the state query in the port, blocks kept apart

On a board the host's answers were sometimes later than a sector (the scheduler, a sector read from the SD card), and
the boot ROM, which asks the drive's state (`0B 01`) before each look for a block, started its reads again. And after
such a stall the frames came in a burst, one landing before the OS's sector interrupt had written the next buffer's
address. So:

**The port answers `0B 01` itself** (`0B 1B state` in one fill, its interrupt at once) when all of this holds: the
command starts at a command's first byte; the CPU has said "FIFO empty" since the last fill; no event is waiting or on
its way; the host has answered every event (below) and the core has taken all its entries; the port isn't working on
one. Then the host would answer with the same state, which it gave with its last timer setting. In any other case the
two bytes go to the host as before, in order. A fill made by the port is the port's business: its "FIFO empty" isn't
passed on, and a fill of the host's waits until it has come.

| Where | What is new |
|---|---|
| Event kind 3 | a state query the port answered: [7:0] the state it gave. The host logs it as the command and the fill it was (`--cdlog`) and checks the state against the drive's (`[cd] the port answered a state query with ...` if not; counted in its last log line) |
| Ring kind 3 / 2 (the frame timer) | [47:40] the drive's state (every change of state sets the timer, so the port's copy is current once the entry is taken) |
| The tail word | [63:48] the events the host has answered, all its answers to them being in the ring before this tail. The host writes the tail also when only this changes |

A host that doesn't write [63:48] (one from before this change) never looks idle to the port: every query goes to it, as
before. A core that doesn't send kind 3 events or read these bits (one from before this change) works with this host as before.

**Blocks at least three quarters of a frame apart:** the port takes a block's entry only that long after it took the
one before (the period is the frame timer's). After a stall the host's frames catch up at that rate, and the entries
behind them (a pause's answer) wait their turn.

**The host's polling:** every 200 us for 100 ms after a doorbell or a CD event, else every 1,000 us. At 20,000 looks a
second it took half an ARM core (on a MiSTer Pi clone). It runs at a real-time priority, which now mostly protects the
frames' timing; with the port answering the state queries the boot ROM's limit no longer rests on it.

Proof: `sim/cdport/run.sh` now has the host away for 20 ms one step in 4,000 and the CPU's sector interrupt 75-300 us
late; `run_broken.sh` has the port answering while busy, a state never updated, blocks back to back, a host's fill
over the port's, idle without the host's count. Not run on a board yet.
