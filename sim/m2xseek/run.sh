#!/bin/bash
# run.sh LIST [XDEFS]: the FZ-35S's IDE controller (rtl/m2_m2x.sv) with the DVD drive's times (SEEK=0: off) and a host
# that makes the reads in LIST ("lba count [gap_clocks]" a line). DVD=image (2,048-byte sectors), B=build folder, NOBUILD=1
# reuses the build, POLL=the host's status poll in clocks (16). RTL=another rtl folder and TBCFLAGS=-DTB_NO_SEEK: a
# controller without the option (the one before it), for a comparison with the option off.
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:?B: a build folder}
LIST=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
DEFS="-DM2_CONSOLE ${2:-}"
RTL=${RTL:-$R/rtl}
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module m2_m2x $DEFS -Mdir $B -o tb_m2xseek \
  -CFLAGS "-O2 -std=c++17 ${TBCFLAGS:-}" $RTL/m2_m2x.sv $RTL/ide.v $RTL/hps_ext.v $RTL/dpram.sv \
  $R/sim/m2xseek/tb_m2xseek.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" $B/build.log | head -40; exit 1; }
fi
$B/tb_m2xseek $LIST +seeklog
