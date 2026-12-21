#!/bin/bash
# run_fast_broken.sh: does tb_fast catch a fast core with one of its rules taken out? Each case is a copy of
# rtl/m2_dspp_fast.sv with one edit (sed; the edit must change the file), benched; every case must FAIL.
R=$(cd "$(dirname "$0")/../.." && pwd)
T=~/build_m2/dspfast_broken
mkdir -p $T
bad=0
Q="'"
try() {
	name=$1; shift
	tr -d '\r' < $R/rtl/m2_dspp_fast.sv | sed "$@" > $T/$name.sv
	if tr -d '\r' < $R/rtl/m2_dspp_fast.sv | cmp -s - $T/$name.sv; then echo "$name: the edit changed nothing (the core's text has moved)"; bad=1; return; fi
	out=$(FAST_SV=$T/$name.sv B=$T/b_$name VFLAGS="$VFLAGS" TB_CFLAGS="$TB_CFLAGS" bash $R/sim/dspp/run_fast.sh 60 3000 2>&1 | tail -1)
	case "$out" in
		FAIL*|"too many") echo "$name: caught ($out)";;
		*) echo "$name: NOT CAUGHT ($out)"; bad=1;;
	esac
}
try no_wait_for_set     "s/if (3.(j) < m && ag_dv\[j\] && ag_da\[j\] == ad) h = 1.b1;/;/"
try no_wait_for_execute "s/ || (e_v && e_dv && e_da == ad);/;/"
try special_read_early  "s/&& s_done\[xs\] && !e_v && wst == W_IDLE;/;/"
try branch_no_wait      "s/default: if (settled) begin f_take = 1.b1; pc_n = branch/default: if (1) begin f_take = 1${Q}b1; pc_n = branch/"
try no_serialize        "s/return ad == 10.h3d7 || ad == 10.h3ee || ad == 10.h3f6;/return 1${Q}b0;/"
try no_host_hold        "s/h = (wst == W_WR \&\& hw \&\& wa == ad) ||/h =/"
try pointer_no_wait     "s/: !haz(ptr_a, nset - 3.d1);/: 1${Q}b1;/"
# the 32 channels: the program's writes to channel 16 and up taken as channel 0 and up (the old 4-bit decode)
TB_CFLAGS=-DTB_NCH=32 try ch16_aliases_ch0 "s/wire \[CB-1:0\] wa_ch = wa\[CB+2:3\];/wire [CB-1:0] wa_ch = CB'(wa[6:3]);/"
# SQXD: a delta without its shift; the previous sample lost between a channel's rounds
TB_CFLAGS=-DTB_NCH=32 try sqxd_no_shift "s/16'(\$signed(sq_e) >>> 2) + d_prev/sq_e + d_prev/"
TB_CFLAGS=-DTB_NCH=32 try sqxd_prev_lost "s/d_prev <= sq_valid\[dc\] ? sq_q : 16'h0;/d_prev <= 16'h0;/"
# DMA out of a FIFO: a sample's bytes low first; the newest sample taken, not the oldest
TB_CFLAGS=-DTB_NCH=32 try odma_low_first "s/64'({d_ow\[7:0\], d_ow\[15:8\]})/64'(d_ow)/"
TB_CFLAGS=-DTB_NCH=32 try odma_newest "s/\.ra({dc, 1'b0, dspi\[dc\] - 3'(depth\[dc\])})/.ra({dc, 1'b0, dspi[dc] - 3'd1})/"
[ $bad = 0 ] && echo "all broken cores caught" || echo "SOME NOT CAUGHT"
exit $bad
