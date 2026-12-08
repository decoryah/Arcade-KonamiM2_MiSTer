#!/bin/bash
# run_fast.sh [programs] [instructions each]: builds the fast DSP core's bench in WSL (~/build_m2/dspfast<NSETS>) and runs
# it (tb_fast.cpp: random programs against MAME's logic, then the DMA and host cases of tb_dspp). NOBUILD=1 reuses the
# build; NSETS=2..4 sets the core's operand sets (default 3); LINT=1 only lints the RTL. FAST_SV=<file> benches another
# copy of the core (run_fast_broken.sh: copies with one rule taken out, which the bench must catch). VFLAGS and TB_CFLAGS
# (optional): more for verilator and the bench's compile. The bench models the chip's 32 channels, as the core has
# them (TB_NCH in tb_fast.cpp).
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
F=${FAST_SV:-$R/rtl/m2_dspp_fast.sv}
N=${NSETS:-3}
B=${B:-~/build_m2/dspfast$N}
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
if [ -n "$LINT" ]; then
	verilator --lint-only -Wall -Wno-fatal -Wno-WIDTH -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM --top-module m2_dspp_fast -GFROZEN=1 -GNSETS=$N \
	  $R/rtl/ppc_regs.sv $R/rtl/m2_dspp_fast.sv 2>&1 | grep -v "ppc_regs.sv" | head -${LINT_LINES:-60}
	exit 0
fi
if [ -z "$NOBUILD" ]; then
# MAME's logic and the DMA / host cases come from tb_dspp.cpp, so the two benches share them
tr -d '\r' < $R/sim/dspp/tb_dspp.cpp | sed -n '/^struct M {/,/^};/p' | sed '/void wr(uint32_t a, uint16_t q)/{n;s/{/{ WR_HOOK(a, q);/}' > $B/tb_model.inc
[ "$(grep -c WR_HOOK $B/tb_model.inc)" = 1 ] || { echo "tb_dspp.cpp's struct M has changed: no place for the write hook"; exit 1; }
tr -d '\r' < $R/sim/dspp/tb_dspp.cpp | sed -n '/^\/\/ ---- DMA: a program/,/^int main/p' | sed '$d' | sed 's/m2_dspp__DOT__/m2_dspp_fast__DOT__/g' > $B/tb_cases.inc
grep -q "static void host_case" $B/tb_cases.inc || { echo "tb_dspp.cpp's DMA and host cases not found"; exit 1; }
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module m2_dspp_fast -GFROZEN=1 -GNSETS=$N --public-flat-rw $VFLAGS -Mdir $B -o tb_fast \
  -CFLAGS "-O2 -std=c++17 -I$B $TB_CFLAGS" \
  $R/rtl/ppc_regs.sv $F \
  $R/sim/dspp/tb_fast.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" -A3 $B/build.log | head -60; exit 1; }
fi
$B/tb_fast "$@"
