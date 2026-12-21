#!/bin/bash
# run_broken.sh: the bench must fail on a table with a fault put in (a copy of rtl/m2_boot.sv in ~/m2build/stubs_broken):
#   nofw    the last entry written isn't used before the table can be read (the access right behind a write)
#   notag   an entry answers for any address at its place
#   noclr   the table isn't cleared after a reset
set -u
R=$(cd "$(dirname "$0")/../.." && pwd)
B=~/m2build/stubs_broken
export PATH=~/tools/oss-cad-suite/bin:$PATH
fail=0
for f in nofw notag noclr; do
	mkdir -p $B/$f
	case $f in
		nofw)  sed 's/wire  \[54:0\] e = fwv \&\& fwi == ui ? fw : q;/wire  [54:0] e = q;/' $R/rtl/m2_boot.sv > $B/$f/m2_boot.sv ;;
		notag) sed 's/wire         hit = e\[54\] \&\& e\[53:32\] == pa\[31:10\];/wire         hit = e[54];/' $R/rtl/m2_boot.sv > $B/$f/m2_boot.sv ;;
		noclr) sed "s/if (clr || wr) mem\[clr ? ci : ui\] <= clr ? 55'h0 : /if (wr) mem[ui] <= /" $R/rtl/m2_boot.sv > $B/$f/m2_boot.sv ;;
	esac
	if cmp -s $R/rtl/m2_boot.sv $B/$f/m2_boot.sv; then echo "$f: the fault was not put in (the source changed?)"; fail=1; continue; fi
	verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH -Wno-MODDUP --top-module m2_stubs -Mdir $B/$f/obj -o tb_stubs \
		-CFLAGS "-O2 -std=c++17" $B/$f/m2_boot.sv $R/sim/stubs/tb_stubs.cpp > $B/$f/build.log 2>&1 || { echo "$f: build failed"; fail=1; continue; }
	out=$($B/$f/obj/tb_stubs 100000 5 2>&1 | tail -1)
	if echo "$out" | grep -q '^FAIL'; then echo "$f: caught ($out)"; else echo "$f: NOT caught ($out)"; fail=1; fi
done
exit $fail
