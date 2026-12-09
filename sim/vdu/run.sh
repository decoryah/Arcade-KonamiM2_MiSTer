#!/bin/bash
# run.sh: builds the VDU's field bench in WSL (~/build_m2/vdu_con, ~/build_m2/vdu_arc) and runs it, as the console build
# (M2_CONSOLE: the two fields) and as an arcade build (one list, f1 = 0). tb_vdu.cpp has the cases.
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
export PATH=~/tools/oss-cad-suite/bin:$PATH
for c in con arc; do
	B=~/build_m2/vdu_$c; mkdir -p $B
	if [ $c = con ]; then V="+define+M2_CONSOLE"; CF="-DTB_CONSOLE"; else V=""; CF=""; fi
	verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module tb_top $V -Mdir $B -o tb_vdu \
	  -CFLAGS "-O2 -std=c++17 $CF" \
	  $R/rtl/ppc_regs.sv $R/rtl/m2_vtiming.sv $R/rtl/m2_vdu.sv $R/sim/vdu/tb_top.sv \
	  $R/sim/vdu/tb_vdu.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" $B/build.log | head -40; exit 1; }
	$B/tb_vdu
done
