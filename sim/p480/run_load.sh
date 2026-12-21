#!/bin/bash
# run_load.sh [tb_load args]: builds sim/p480's load bench in WSL (~/build_m2/p480_load: a console build's macros for the bus, the
# VDU and the TE, with 480p) and runs it. NOBUILD=1 reuses the build.
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:-~/build_m2/p480_load}
export PATH=~/tools/oss-cad-suite/bin:$PATH
V="+define+M2_CONSOLE +define+VDU_P480 +define+MPEG_CTL +define+MPEG_HPS +define+Z_SDRAM +define+TE_MIPMAP +define+TE_COMPRESSED +define+TE_QTRI"
mkdir -p $B
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 4 -O2 -Wno-fatal -Wno-WIDTH --public-flat-rw --top-module load_top $V -Mdir $B -o tb_load \
  -CFLAGS "-O2 -std=c++17 -DP480" \
  $R/rtl/ppc_regs.sv $R/rtl/ppc_cache.sv $R/rtl/m2_bus.sv $R/rtl/m2_vtiming.sv $R/rtl/m2_vdu.sv $R/rtl/m2_te.sv $R/rtl/m2_zmem.sv \
  $R/sim/p480/load_top.sv $R/sim/p480/tb_load.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" $B/build.log | head -40; exit 1; }
fi
$B/tb_load "$@"
