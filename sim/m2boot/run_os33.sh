#!/bin/bash
# run_os33.sh [tb options]: the 3DOM2 console build (M2_CONSOLE, both machines: M2_BOTH) in the bring-up bench on a retail
# boot ROM (BOOTROM: the M2OS 3.3 ROM for the CD console, the FZ-35S's own for the FZ-35S), with no development RAM image
# (no download 5). FZ35=1: the OSD's Machine option is FZ-35S (DVD= / HDD= / HDDBLANK= the drives: run_fz35.sh); else the
# CD console: CARD=file the storage card's image (see run_console.sh), ISO=file the disc (the host's CD drive). The OSD's
# "Test station bit" is Set, as the core's default; TSTATION=0: Off (a run-time input: one build serves both).
# NOBUILD=1 reuses the build (B: the build folder). XDEFS: more defines. VFLAGS: more Verilator options (e.g. --threads 4).
# CDELOG=1 / LCCDLOG=1 / HOSTSTAT=1 / REGWATCH=hex: the bench's logs (tb_m2boot.cpp). The boot ROM goes into the selected
# machine's own area (rtl/m2_boot.sv); ROMSEL / ROMSEQ: another area, more boot ROMs (tb_m2boot.cpp).
set -e
R=$(cd "$(dirname "$0")/../.." && pwd)
B=${B:?B: a build folder}
BOOTROM=${BOOTROM:?BOOTROM: the boot ROM file}
mkdir -p $B
export PATH=~/tools/oss-cad-suite/bin:$PATH
X="-DM2_3DOM2 -DM2_CARD_CORE -DM2_CDPORT -DM2_FZ35 -DDDR_REQ_REG -DM2_BOTH -DDSPP_FAST -DPPC_CACHE_KB=8 ${XDEFS:-}"
DEFS="-DM2_CONSOLE -DNO_GUN_BOARD -DPPC_NO_FPDOUBLE -DPPC_NO_STRING -DPPC_NO_TLBMISS -DPPC_DATA32 $X"
if [ -z "$NOBUILD" ]; then
verilator --cc --exe --build -j 8 -O2 -Wno-fatal -Wno-WIDTH ${VFLAGS:-} --top-module m2_boot $DEFS -Mdir $B -o tb_m2boot \
  -CFLAGS "-O2 -std=c++17 -DM2_CONSOLE $X" $R/rtl/m2_card.sv \
  $R/rtl/ppc_fpu_pkg.sv $R/rtl/ppc_fpu.sv $R/rtl/ppc_fps.sv $R/rtl/ppc_fpx.sv $R/rtl/ppc_regs.sv $R/rtl/ppc_pipe.sv $R/rtl/ppc_cache.sv $R/rtl/m2_bus.sv $R/rtl/m2_cde.sv $R/rtl/m2_bda.sv $R/rtl/m2_atapi.sv $R/rtl/m2_kio.sv $R/rtl/m2_tk.sv $R/rtl/m2_ymz280b.sv $R/rtl/m2_vdu.sv $R/rtl/m2_te.sv $R/rtl/m2_dspp.sv $R/rtl/m2_dspp_fast.sv $R/rtl/m2_cdda.sv $R/rtl/m2_prof.sv $R/rtl/m2_mpeg.sv $R/rtl/m2_zmem.sv $R/rtl/m2_lccd.sv $R/rtl/m2_cdport.sv $R/rtl/m2_hlink.sv $R/rtl/m2_cport.sv $R/rtl/m2_fps.sv $R/rtl/m2_m2x.sv $R/rtl/ide.v $R/rtl/hps_ext.v $R/rtl/dpram.sv $R/rtl/m2_boot.sv \
  $R/sim/m2boot/tb_m2boot.cpp $R/hps/m2hostd/src/m2hostd_core.cpp > $B/build.log 2>&1 || { grep -E "%Error|error:" $B/build.log | head -40; exit 1; }
fi
python3 -I -c "import sys; open(sys.argv[1] + '/tk0.bin', 'wb').write(bytes(8192)); open(sys.argv[1] + '/empty.pcs', 'wb').write(b'')" "$B"
ISOARG=""
if [ -n "$ISO" ]; then ISOARG="-iso $ISO"; fi
$B/tb_m2boot $BOOTROM $B/empty.pcs -tk $B/tk0.bin $ISOARG -more ${MORE:-50000000} "$@"
