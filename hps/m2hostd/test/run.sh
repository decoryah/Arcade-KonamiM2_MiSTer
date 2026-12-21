#!/bin/bash
# run.sh <MAME's M2_LCCD_LOG lines> <the disc's ISO>: the daemon's CD drive against MAME's log (tb_cd.cpp), e.g. the log
# of fptest's boot and fptest's ISO. MAME=<the MAME tree>: also say if m2lccd.h has drifted from that tree's.
# Run in WSL or on a Linux PC: bash hps/m2hostd/test/run.sh        (B: the build folder, default ~/m2build/hostd_cd)
set -e
R=$(cd "$(dirname "$0")/../../.." && pwd)
B=${B:-$HOME/m2build/hostd_cd}
LOG=${1:?usage: run.sh <M2_LCCD_LOG lines from MAME> <the disc ISO>}
ISO=${2:?usage: run.sh <M2_LCCD_LOG lines from MAME> <the disc ISO>}
mkdir -p "$B"
# the drive is MAME's file: say so if the copy here has drifted from the MAME tree's
M=${MAME:+$MAME/src/mame/konami/m2lccd.h}
if [ -n "$M" ] && [ -f "$M" ]; then cmp -s "$M" "$R/hps/m2hostd/src/m2lccd.h" && echo "m2lccd.h: the same as the MAME tree's" || echo "m2lccd.h: DIFFERS from the MAME tree's"; fi
g++ -std=c++17 -O2 -Wall -Wextra -I"$R/hps/m2hostd/src" -o "$B/tb_cd" "$R/hps/m2hostd/test/tb_cd.cpp" "$R/hps/m2hostd/src/m2hostd_core.cpp"
"$B/tb_cd" "$LOG" "$ISO" "$B/cd.log"
# again with the drive's timer settings counted from 200, so the boot passes 255 (the core's ticks carry 8 bits of the number)
TB_TIMER_ID=200 "$B/tb_cd" "$LOG" "$ISO" "$B/cd_id200.log"
