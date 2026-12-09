#!/bin/bash
# run_fz35.sh [tb options]: the 3DOM2 console build on the FZ-35S machine (the OSD's Machine option FZ-35S: the M2X board's
# IDE controller, rtl/m2_m2x.sv) in the bring-up bench on the FZ-35S's boot ROM (BOOTROM), with Main's IDE drives modeled on
# the EXT_BUS (sim/m2boot/fz35_main.h): DVD=image (2,048-byte sectors) the master, HDD=raw image or HDDBLANK=sectors the
# slave (its writes kept in memory only); MAINLOG=file the ATA commands Main gets; MAINPOLL / MAINWORD Main's pace;
# MAINOFF=TOC2,BE,AD,READY to leave those out. The rest as run_os33.sh (B, NOBUILD, XDEFS, VFLAGS, MORE; tb options
# +idelog (+idefrom=N): every IDE access from clock N).
FZ35=1 exec bash "$(dirname "$0")/run_os33.sh" "$@"
