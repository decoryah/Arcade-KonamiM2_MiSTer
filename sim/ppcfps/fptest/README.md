# fptest: what the real 602's float unit takes, in clocks an instruction

An M2 program (`fptest.c`) that times the PowerPC 602's single-precision float instructions on a real M2. The core's
float pipeline (`rtl/ppc_fps.sv`, `ppc_fps3`) takes its 3 clocks from this result. Building it needs the 3DO M2 SDK
and a PowerPC cross compiler, which are not included.

Each test: a block of 64 of one instruction (16 for `fdivs`), unrolled, 256 times in a loop, timed by the time base
(x 8 = CPU clocks), the smallest of 16 runs. `dep`: each uses the one before's result (latency). `x3` / `x8`: three or
eight chains in turn (issue rate; if `x3` reads 1.0 the latency is at most 3). `iadd dep`: integer adds, should read
1.0 (checks the clock ratio). `fmuls+fadds`: a multiply feeding an add feeding the next multiply.

Result on a Panasonic FZ-35S, read from the screen at round 267. "Manual" is the *PowerPC 602 RISC Microprocessor
User's Manual*, Table 6-5.

| Test | FZ-35S | Manual | Ticks |
|---|---|---|---|
| iadd dep (clock check) | 1.03 | 1 | 2113 |
| fmadds dep | 3.00 | 3 | 6147 |
| fmadds x3 / x8 | 1.27 / 1.27 | 1 | 2595 |
| fmuls dep | 3.00 | 3 | 6147 |
| fmuls x8 | 1.27 | 1 | 2595 |
| fadds dep | 3.00 | 3 | 6147 |
| fadds x8 | 1.27 | 1 | 2595 |
| fdivs dep | 20.07 | 18 | 10275 |
| frsqrte dep | 3.00 | 3 | 6147 |
| fmuls + fadds (each feeding the next) | 3.00 | 3 | 6147 |

- The manual's latency holds: a pipelined float result in 3 clocks, a multiply into an add too.
- Independent float instructions go about 4 in 5 clocks (1.27), not 1 a clock; three chains already reach that.
- `fdivs` takes about 20 clocks.
- The clock ratio checks: an integer add chain reads 1.03 clocks an instruction.
