#!/bin/bash
# run.sh: rtl/m2_bda.sv's line interrupts (tb_vint.cpp: each VLINE fires once a field at its count; 0 with line 1, VLOC the raster's line + 1, its field bit 1 when progressive),
# as an arcade build and as the console build (M2_CONSOLE: the raster's two fields, 263 and 262 lines, and VLOC's field bit)
set -e
cd "$(dirname "$0")"
export PATH=~/tools/oss-cad-suite/bin:$PATH
for c in arc con; do
	B=~/build_m2/bda_vint_$c
	mkdir -p $B
	if [ $c = con ]; then V="+define+M2_CONSOLE"; CF="-O1 -DTB_CONSOLE"; else V=""; CF="-O1"; fi
	verilator --cc --exe --build -j 4 -Wno-fatal -Wno-WIDTH --top-module m2_bda $V -CFLAGS "$CF" -Mdir $B -o tb ../../rtl/m2_bda.sv tb_vint.cpp > $B/build.log 2>&1 || { grep -E "Error|error" $B/build.log | head; exit 1; }
	$B/tb
done
