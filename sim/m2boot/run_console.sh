#!/bin/bash
# run_console.sh [tb options]: the console build's boot (M2_CONSOLE) in the bring-up bench: the M2 development system's
# boot image (MAME's roms\3do_m2d16: rom.m2.16.debug and dbinfo.16m) as the boot ROM and, by download 5, in RAM at
# 0x40F00000 with the debugger block at 0x40FFFF00, as MAME's konamim2.cpp machine_reset puts them; RAM 2 x 8 MB.
# No trace to follow: it runs free (-more clocks, default 50 M) and prints the OS's console text through the Bridgit.
# NOBUILD=1 reuses the build. ROMS: the folder with rom.m2.16.debug and dbinfo.16m.
# SAVABLE=1 builds with save and restore (Verilator --savable; tb options -save-at N file, -restore file: N counts -more's
# clocks). Use its own B: the two builds aren't interchangeable.
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:-~/m2build/m2boot_console}
ROMS=${ROMS:?ROMS: a folder with the 3do_m2d16 set (rom.m2.16.debug)}
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
DEFS="-DM2_CONSOLE -DNO_GUN_BOARD -DPPC_NO_FPDOUBLE -DPPC_NO_STRING -DPPC_NO_TLBMISS -DPPC_DATA32"
# CARD=file (run time, with XDEFS="-DM2_3DOM2 -DM2_CARD_CORE"): the storage card in the core, its image slot mounted by the
# bench: a 128 KB file loaded; a missing or empty file is mounted as 0 bytes, which the core takes as no card (Main formats
# new cards: sim/card/mkblank.py makes the formatted blank card)
# CDPORT=1: the CD drive's logic in the host (rtl/m2_cdport.sv in the core; the bench's host gets the -iso file as its disc)
if [ -n "$CDPORT" ]; then DEFS="$DEFS -DM2_CDPORT"; fi
# XDEFS: more defines (e.g. -DSTUB_CHECK: m2_boot.sv's exact model of the register stubs beside its table)
DEFS="$DEFS ${XDEFS:-}"
SAV=""; SAVC=""
if [ -n "$SAVABLE" ]; then SAV="--savable"; SAVC="-DM2_SAVABLE"; fi
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH $SAV --top-module m2_boot $DEFS -Mdir $B -o tb_m2boot \
  -CFLAGS "-O2 -std=c++17 -DM2_CONSOLE $SAVC ${XDEFS:-}" $R/rtl/m2_card.sv \
  $R/rtl/ppc_fpu_pkg.sv $R/rtl/ppc_fpu.sv $R/rtl/ppc_fps.sv $R/rtl/ppc_fpx.sv $R/rtl/ppc_regs.sv $R/rtl/ppc_pipe.sv $R/rtl/ppc_cache.sv $R/rtl/m2_bus.sv $R/rtl/m2_cde.sv $R/rtl/m2_bda.sv $R/rtl/m2_atapi.sv $R/rtl/m2_kio.sv $R/rtl/m2_tk.sv $R/rtl/m2_ymz280b.sv $R/rtl/m2_vdu.sv $R/rtl/m2_te.sv $R/rtl/m2_dspp.sv $R/rtl/m2_dspp_fast.sv $R/rtl/m2_cdda.sv $R/rtl/m2_prof.sv $R/rtl/m2_mpeg.sv $R/rtl/m2_zmem.sv $R/rtl/m2_lccd.sv $R/rtl/m2_cdport.sv $R/rtl/m2_hlink.sv $R/rtl/m2_cport.sv $R/rtl/m2_fps.sv $R/rtl/m2_boot.sv \
  $R/sim/m2boot/tb_m2boot.cpp $R/hps/m2hostd/src/m2hostd_core.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" $B/build.log | head -40; exit 1; }
fi
# the RAM image: the boot image, zeros to 0xFFF00, the debugger block (72 bytes); the M48T58 file: 8 KB of zeros (then
# the bench's board byte 1: RAM 2 x 8 MB); an empty trace
python3 -I - "$ROMS" "$B" <<'EOF'
import sys
roms, b = sys.argv[1], sys.argv[2]
img = open(roms + '/rom.m2.16.debug', 'rb').read()
dbi = open(roms + '/dbinfo.16m', 'rb').read()
assert len(img) <= 0xFFF00
open(b + '/ram5.bin', 'wb').write(img + bytes(0xFFF00 - len(img)) + dbi)
open(b + '/tk0.bin', 'wb').write(bytes(8192))
open(b + '/empty.pcs', 'wb').write(b'')
EOF
$B/tb_m2boot $ROMS/rom.m2.16.debug $B/empty.pcs -ram5 $B/ram5.bin -tk $B/tk0.bin -more ${MORE:-50000000} "$@"
