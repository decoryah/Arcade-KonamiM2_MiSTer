#!/bin/bash
# run.sh LIST [XDEFS]: the FZ-35S's IDE controller (rtl/m2_m2x.sv) with the DVD drive's seek time (M2_FZ35_SEEK) and a host
# that makes the reads in LIST ("lba count [gap_clocks]" a line). DVD=image (2,048-byte sectors), B=build folder, NOBUILD=1
# reuses the build, POLL=the host's status poll in clocks (16).
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:?B: a build folder}
LIST=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
DEFS="-DM2_CONSOLE -DM2_FZ35_SEEK ${2:-}"
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module m2_m2x $DEFS -Mdir $B -o tb_m2xseek \
  -CFLAGS "-O2 -std=c++17" $R/rtl/m2_m2x.sv $R/rtl/ide.v $R/rtl/hps_ext.v $R/rtl/dpram.sv \
  $R/sim/m2xseek/tb_m2xseek.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" $B/build.log | head -40; exit 1; }
fi
$B/tb_m2xseek $LIST +seeklog
