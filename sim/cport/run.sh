#!/bin/bash
# run.sh: rtl/m2_cport.sv's bench (tb_cport.cpp: against the M2 emulator's control port bytes and timing), in WSL (~/build_m2/cport)
set -e
cd "$(dirname "$0")"
B=~/build_m2/cport
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
verilator --cc --exe --build -j 4 -Wno-fatal -Wno-WIDTH --top-module m2_cport +define+M2_CONSOLE -GBYTE_CLK=10 -Mdir $B -o tb \
  ../../rtl/m2_cport.sv tb_cport.cpp > $B/build.log 2>&1 || { grep -E "Error|error" $B/build.log | head; exit 1; }
$B/tb
