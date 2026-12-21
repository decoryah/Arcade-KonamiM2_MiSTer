#!/bin/bash
# sim/card/run.sh: the storage card in the core (rtl/m2_card.sv behind the real CDE, rtl/m2_cde.sv) against a reference model
# of the card (sim/card/ref/m2_card.cpp, linked in): tb_cardcore.cpp. Three builds: the DDR3 image
# (the default) at pace 0 / 0 and 300 / 50 clocks, the M10K image (M2_CARD_M10K) at 0 / 0. mkblank.py first makes
# blank.bin, the formatted blank card of ref/m2_card_blank.h (a new card as Main makes it), for the bench.
# B: the build folder (default ~/m2build/card_bench). Prints each run's summary; exit 1 if any run fails.
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:-~/m2build/card_bench}
mkdir -p $B/run
export PATH=~/tools/oss-cad-suite/bin:$PATH
python3 -I $R/sim/card/mkblank.py $R/sim/card/ref/m2_card_blank.h $B/blank.bin
build() {   # build <name> <FIRST> <NEXT> [define]
	verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module cardbench_top \
	  -DM2_CONSOLE -DM2_CDPORT -DM2_3DOM2 -DM2_CARD_CORE -DM2_FZ35 -DDDR_REQ_REG -DM2_BOTH ${4:-} \
	  -GFIRST_CLKS=$2 -GNEXT_CLKS=$3 -Mdir $B/obj_$1 -o tb_cardcore -CFLAGS "-O2 -std=c++17 -I$R/sim/card/ref ${4:-}" \
	  $R/sim/card/cardbench_top.sv $R/rtl/m2_cdport.sv $R/rtl/m2_cde.sv $R/rtl/m2_card.sv $R/sim/card/tb_cardcore.cpp \
	  $R/sim/card/ref/m2_card.cpp > $B/build_$1.log 2>&1 || { grep -E "%Error|error:" $B/build_$1.log | head -30; exit 1; }
}
fail=0
run() {     # run <name> <FIRST> <NEXT>
	mkdir -p $B/run/$1
	echo "=== $1: FIRST_CLKS $2 NEXT_CLKS $3"
	timeout 3000 $B/obj_$1/tb_cardcore $B/run/$1 $B/blank.bin $2 $3 > $B/run/$1.txt 2>&1 || fail=1
	grep -E "words,|^PASS|^FAIL$" $B/run/$1.txt
}
build ddr 0 0; build ddrslow 300 50; build m10k 0 0 -DM2_CARD_M10K
run ddr 0 0; run ddrslow 300 50; run m10k 0 0
exit $fail
