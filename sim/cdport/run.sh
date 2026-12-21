#!/bin/bash
# run.sh [seed]: the CD port's bench in WSL (~/m2build/cdport; tb_cdport.cpp): the core's port, the host link and the
# daemon's drive against MAME's log of fptest's boot. NOBUILD=1 reuses the build. LOG / ISO: another boot's log and disc.
# FAST_LOG2 / HOLD_LOG2 / POLL_LOG2: the link's poll settings (rtl/m2_hlink.sv), to see what they cost.
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:-$HOME/m2build/cdport}
LOG=${LOG:?LOG: the M2_LCCD_LOG lines of a boot from MAME (of fptest)}
ISO=${ISO:?ISO: the disc of that boot}
mkdir -p "$B"
export PATH=~/tools/oss-cad-suite/bin:$PATH
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH --top-module cdport_top -Mdir "$B" -o tb_cdport \
  -DM2_CONSOLE=1 -DM2_CDPORT=1 ${RTL_DEFS:-} \
  -CFLAGS "-O2 -std=c++17" \
  "$R/sim/cdport/cdport_top.sv" "${CDE_SV:-$R/rtl/m2_cde.sv}" "${CDPORT_SV:-$R/rtl/m2_cdport.sv}" "${HLINK_SV:-$R/rtl/m2_hlink.sv}" \
  "$R/sim/cdport/tb_cdport.cpp" "${CORE_CPP:-$R/hps/m2hostd/src/m2hostd_core.cpp}" > "$B/build.log" 2>&1 || { grep -E "%Error|error:" -A3 "$B/build.log" | head -40; exit 1; }
grep -E "%Warning" "$B/build.log" | grep -v "WIDTH\|UNUSED\|PINCONNECTEMPTY\|DECLFILENAME" | head -10 || true
fi
"$B/tb_cdport" "$LOG" "$ISO" "$@"
