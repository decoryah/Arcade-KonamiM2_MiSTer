#!/bin/bash
# run_budget.sh code.txt data.txt [frames]: builds the DSP's budget bench in WSL (~/build_m2/dspbud) and runs it on a
# program dumped from the M2 emulator (tb_budget.cpp). NOBUILD=1 reuses the build.
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:-~/build_m2/dspbud}
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module m2_dspp --public-flat-rw -Mdir $B -o tb_budget \
  -CFLAGS "-O2 -std=c++17" \
  $R/rtl/ppc_regs.sv $R/rtl/m2_dspp.sv \
  $R/sim/dspp/tb_budget.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" $B/build.log | head -40; exit 1; }
fi
$B/tb_budget "$@"
