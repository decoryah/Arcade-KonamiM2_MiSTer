#!/bin/bash
# run.sh <MAME log with LCCDLOG lines> [sectors]: builds the CD drive's replay bench in WSL (~/m2build/lccd) and runs it
# (tb_lccd.cpp). NOBUILD=1 reuses the build.
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:-~/m2build/lccd}
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module m2_lccd +define+M2_CONSOLE -Mdir $B -o tb_lccd \
  -CFLAGS "-O2 -std=c++17" \
  $R/rtl/m2_lccd.sv $R/sim/lccd/tb_lccd.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" -A3 $B/build.log | head -40; exit 1; }
fi
$B/tb_lccd "$@"
