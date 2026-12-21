#!/bin/bash
# run.sh [accesses a phase] [seed]: builds the register stubs' bench in WSL (~/m2build/stubs) and runs it (tb_stubs.cpp).
# NOBUILD=1 reuses the build.
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:-~/m2build/stubs}
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH -Wno-MODDUP --top-module m2_stubs $VFLAGS -Mdir $B -o tb_stubs \
  -CFLAGS "-O2 -std=c++17" $R/rtl/m2_boot.sv $R/sim/stubs/tb_stubs.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" $B/build.log | head -40; exit 1; }
fi
$B/tb_stubs "$@"
