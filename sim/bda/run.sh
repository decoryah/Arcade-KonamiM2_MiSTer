#!/bin/bash
# run.sh: rtl/m2_bda.sv's line interrupts (tb_vint.cpp: each VLINE fires once a field at its count; 0 with line 1 at the wrap, VLOC the raster's line + 1 with the field bit 1)
set -e
cd "$(dirname "$0")"
B=~/build_m2/bda_vint
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
verilator --cc --exe --build -j 4 -Wno-fatal -Wno-WIDTH --top-module m2_bda -Mdir $B -o tb ../../rtl/m2_bda.sv tb_vint.cpp > $B/build.log 2>&1 || { grep -E "Error|error" $B/build.log | head; exit 1; }
$B/tb
