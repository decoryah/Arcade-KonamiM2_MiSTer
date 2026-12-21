# hps/m2hostd: the console's host and its CD drive

The CD console (the combined console build: `KonamiM2.qsf`'s 3DOM2 lines without `M2_FZ35_ONLY`; the `3dom2` build in
`tools/build.py` is now the FZ-35S alone, which needs no host) boots the M2 development system's OS. That OS talks to a host through the
development card (console text, file requests, the debugger's monitor), and the console's CD drive has its logic on the
host side too. On a MiSTer the host runs on the ARM inside the modified Main (`MiSTer.ini`: `[3DOM2]` `main=`). This folder
holds the host's code, which the core's benches run against the core. The protocol between the two: [PROTOCOL.md](PROTOCOL.md).

| Here | What |
|---|---|
| `src/m2hostd_core.*` | the host: the doorbells and console text, file requests (an empty `/remote` or a host folder), the CD drive's side of the link |
| `src/m2lccd.h` | the CD drive (the LCCD) at the level of the OS's driver, with a seek time by distance, a retry guard and the OSD's "CD speed: Fast" (long reads at 750 blocks a second); begun as the M2 emulator's file |
| `test/run.sh`, `test/run_broken.sh` | the drive against MAME's log of a boot, a script of seeks and one of Fast's plays (`tb_cd.cpp`), and twenty-five drives with a fault put in that it must catch |
| `test/tb_fs.cpp` | the host folder (`g++ -std=c++17 -Isrc test/tb_fs.cpp src/m2hostd_core.cpp`, argument the folder) |

Other benches that run the host: `sim/cdport` (the core's CD port, the link and this host together) and
`sim/m2boot/run_console.sh` (the console's boot).

## The host folder

A host folder answers the OS's file requests, read only, as MAME's `-share_directory` does; the OS then boots from the
folder's `System.m2`. The 1996 Mercury demo discs need it (OS V32, whose own kernel doesn't start under this boot image).
The host serves the folder only to a disc whose own OS is older than the folder's, to a disc with no OS of its own, and
when no disc is in; any other disc boots its own OS, as on a console with no host. A folder's `System.m2` is SDK material
and is not in this repository.
