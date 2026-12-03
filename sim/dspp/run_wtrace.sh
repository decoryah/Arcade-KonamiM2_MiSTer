#!/bin/bash
# run_wtrace.sh code.txt data.txt [frames] [fifo depth]: the old DSP core (m2_dspp) and the fast one (m2_dspp_fast) on the
# same dumped program (tb_wtrace.cpp): every write the program makes and every frame's output must be the same.
# Builds in WSL (~/build_m2/dspwt_old, dspwt_fast<NSETS>). NSETS=2..4 (default 3).
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
N=${NSETS:-3}
export PATH=~/tools/oss-cad-suite/bin:$PATH
build() {   # top, rtl file, build folder, extra -G
	mkdir -p $3
	# (which core: a header, as the names don't survive make's quoting as -D options)
	printf '#include "V%s.h"\n#include "V%s___024root.h"\n#define VTOP V%s\n#define SIG(x) %s__DOT__##x\n' $1 $1 $1 $1 > $3/tb_wtrace_top.h
	verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module $1 -GFROZEN=1 $4 --public-flat-rw -Mdir $3 -o tb_wtrace \
	  -CFLAGS "-O2 -std=c++17 -I$3" \
	  $R/rtl/ppc_regs.sv $2 $R/sim/dspp/tb_wtrace.cpp > $3/build.log 2>&1 || { grep -E "%Error|error:" -A3 $3/build.log | head -40; exit 1; }
}
build m2_dspp $R/rtl/m2_dspp.sv ~/build_m2/dspwt_old ""
build m2_dspp_fast $R/rtl/m2_dspp_fast.sv ~/build_m2/dspwt_fast$N "-GNSETS=$N"
~/build_m2/dspwt_old/tb_wtrace "$@" > ~/build_m2/dspwt_old/trace.txt
~/build_m2/dspwt_fast$N/tb_wtrace "$@" > ~/build_m2/dspwt_fast$N/trace.txt
echo "old: $(wc -l < ~/build_m2/dspwt_old/trace.txt) lines, $(grep -c ^frame ~/build_m2/dspwt_old/trace.txt) frames, md5 $(md5sum < ~/build_m2/dspwt_old/trace.txt | cut -c1-32)"
echo "fast ($N sets): $(wc -l < ~/build_m2/dspwt_fast$N/trace.txt) lines, $(grep -c ^frame ~/build_m2/dspwt_fast$N/trace.txt) frames, md5 $(md5sum < ~/build_m2/dspwt_fast$N/trace.txt | cut -c1-32)"
if cmp -s ~/build_m2/dspwt_old/trace.txt ~/build_m2/dspwt_fast$N/trace.txt; then echo "SAME"; else echo "DIFFERENT:"; diff ~/build_m2/dspwt_old/trace.txt ~/build_m2/dspwt_fast$N/trace.txt | head -20; exit 1; fi
