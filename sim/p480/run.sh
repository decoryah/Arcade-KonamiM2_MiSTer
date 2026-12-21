#!/bin/bash
# run.sh <build> [tb_p480 args]: builds sim/p480's bench in WSL (~/build_m2/p480_<build>) and runs it. build: p480 (the console's VDU
# with VDU_P480), con (the console's, no VDU_P480); p480sys, consys: the same with the picture on through sys/arcade_video.v
# (TB_SYS: the framework's sync fix, video_mixer and gamma; video_mixer as sim/p480/video_mixer_sim.sv, the same but for where
# three wires are declared, which Verilator needs); p480crt, concrt, p480crtsys, concrtsys: with rtl/m2_crt.sv (CRT Adjust) before
# the output as in KonamiM2.sv (TB_CRT; tb_p480 -crt sets its menu). R: the tree to take rtl/ from (default this one's), for a base
# build to compare. NOBUILD=1 reuses the build.
set -e
H=$(cd "$(dirname "$0")/../.." && pwd)
R=${R:-$H}
K=$1; shift
SYS=""; CF=""; CRT=""
case $K in
	p480) V="+define+M2_CONSOLE +define+VDU_P480";;
	con) V="+define+M2_CONSOLE";;
	p480sys) V="+define+M2_CONSOLE +define+VDU_P480 +define+TB_SYS";;
	consys) V="+define+M2_CONSOLE +define+TB_SYS";;
	p480sysnm) V="+define+M2_CONSOLE +define+VDU_P480 +define+TB_SYS +define+TB_NOMASK";;
	p480crt) V="+define+M2_CONSOLE +define+VDU_P480 +define+TB_CRT";;
	concrt) V="+define+M2_CONSOLE +define+TB_CRT";;
	p480crtsys) V="+define+M2_CONSOLE +define+VDU_P480 +define+TB_CRT +define+TB_SYS";;
	concrtsys) V="+define+M2_CONSOLE +define+TB_CRT +define+TB_SYS";;
	*) echo "build: p480, con, p480sys, consys, p480sysnm, p480crt, concrt, p480crtsys or concrtsys"; exit 2;;
esac
case $K in *sys|*sysnm) CF="-DTB_SYS"; V="$V -Wno-USEBEFOREDECL -Wno-PROCASSWIRE"; SYS="$H/sys/arcade_video.v $H/sim/p480/video_mixer_sim.sv $H/sys/gamma_corr.sv $H/sys/scandoubler.v $H/sys/hq2x.sv $H/sys/video_freezer.sv $H/sim/p480/sync_fix.v";; esac
case $K in *crt*) CF="$CF -DTB_CRT"; CRT="$R/rtl/m2_crt.sv $R/modules/crt-adjust/crt_adjust.sv";; esac
B=${B:-~/build_m2/p480_$K}
export PATH=~/tools/oss-cad-suite/bin:$PATH
mkdir -p $B
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 4 -O2 -Wno-fatal -Wno-WIDTH --top-module p480_top $V -Mdir $B -o tb_p480 \
  -CFLAGS "-O2 -std=c++17 $CF" \
  $R/rtl/ppc_regs.sv $R/rtl/m2_vtiming.sv $R/rtl/m2_vdu.sv $CRT $SYS $H/sim/p480/p480_top.sv \
  $H/sim/p480/tb_p480.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" $B/build.log | head -40; exit 1; }
fi
$B/tb_p480 "$@"
