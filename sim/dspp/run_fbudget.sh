#!/bin/bash
# run_fbudget.sh code.txt data.txt [frames] [fifo depth]: builds the fast DSP core's budget bench in WSL
# (~/build_m2/dspfbud<NSETS>) and runs it on a program dumped from the M2 emulator (tb_fbudget.cpp). NOBUILD=1 reuses the
# build; NSETS=2..4 sets the core's operand sets (default 3).
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
N=${NSETS:-3}
B=${B:-~/build_m2/dspfbud$N}
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module m2_dspp_fast -GNSETS=$N --public-flat-rw -Mdir $B -o tb_fbudget \
  -CFLAGS "-O2 -std=c++17" \
  $R/rtl/ppc_regs.sv $R/rtl/m2_dspp_fast.sv \
  $R/sim/dspp/tb_fbudget.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" -A3 $B/build.log | head -40; exit 1; }
fi
$B/tb_fbudget "$@"
