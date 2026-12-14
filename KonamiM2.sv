//============================================================================
//
//  Konami M2 (MAME's konami/konamim2.cpp) for MiSTer -- work in progress.
//
//  The board: two PowerPC 602s at 66.67 MHz, the 3DO M2 BDA (memory controller, triangle engine, video, the DSP that makes
//  the sound, MPEG), the CDE (the CD drive's ATAPI bus) and Konami's I/O; the game on a CD. First target: Tobe! Polystars.
//  For now this is the CPU bring-up (rtl/m2_boot.sv): ppc1 runs the boot ROM (downloaded by the MRA into DDR3) at
//  66.67 MHz, with main RAM in DDR3 and the board's registers as stubs, and the picture's shown
//  in a raster near the NTSC timing MAME gives the board (rtl/m2_vtiming.sv). The rest of the machine comes in as its
//  parts pass their benches (docs/design.md).
//
//  This program is free software; you can redistribute it and/or modify it
//  under the terms of the GNU General Public License as published by the Free
//  Software Foundation; either version 3 of the License, or (at your option)
//  any later version.
//
//  This program is distributed in the hope that it will be useful, but WITHOUT
//  ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
//  FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
//  more details.
//
//============================================================================

module emu
(
	`include "sys/emu_ports.vh"
);

///////// Default values for ports not used in this core /////////

assign ADC_BUS  = 'Z;
assign USER_OUT = '1;
assign {UART_RTS, UART_TXD, UART_DTR} = 0;
assign {SD_SCK, SD_MOSI, SD_CS} = 'Z;
`ifndef M2_CONSOLE
assign VGA_F1 = 0;
`endif
assign VGA_SCALER  = 0;
assign VGA_DISABLE = 0;
assign HDMI_FREEZE = 0;
assign HDMI_BLACKOUT = 0;
assign HDMI_BOB_DEINT = 0;

wire [15:0] audio_l, audio_r;
assign AUDIO_S   = 1;
assign AUDIO_MIX = 0;
assign AUDIO_L   = audio_l;
assign AUDIO_R   = audio_r;

assign LED_DISK  = 0;
assign LED_POWER = 0;
assign BUTTONS   = 0;

// DDR3: the bring-up's ROM and RAM (below). The SDRAM: the Triangle Engine's Z buffer with Z_SDRAM (rtl/m2_zmem.sv, below), else idle
`ifndef Z_SDRAM
assign SDRAM_DQ   = 'Z;
assign SDRAM_A    = 13'd0;
assign SDRAM_BA   = 2'd0;
assign {SDRAM_DQML, SDRAM_DQMH} = 2'b11;
assign {SDRAM_nCS, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS} = 4'b1111;
assign SDRAM_CKE  = 1'b0;
assign SDRAM_CLK  = 1'b0;
`endif

assign DDRAM_CLK      = clk_cpu;

//////////////////////////////////////////////////////////////////

wire [127:0] status;
wire   [1:0] buttons;
wire         forced_scandoubler;
wire         direct_video;
wire  [21:0] gamma_bus;

wire  [1:0] ar = status[122:121];
reg   [2:0] scale_sel;
always @* case (status[34:32])
	3'd1:    scale_sel = 3'd1;
	3'd2:    scale_sel = 3'd4;
	3'd3:    scale_sel = 3'd2;
	3'd4:    scale_sel = 3'd3;
	default: scale_sel = 3'd0;
endcase
wire        fs_int = (ar == 2'd1) && (scale_sel != 3'd0) && (HDMI_WIDTH != 12'd0) && (HDMI_HEIGHT != 12'd0);

`include "build_id.v"
localparam CONF_STR = {
`ifdef M2_3DOM2
	// (the console as a MiSTer console core: _Console/3DOM2_<date>.rbf, no MRA; Main's folder for it is games/3DOM2)
	"3DOM2;;",
`else
	"A.KONAMIM2;;",
`endif
`ifdef M2_CDPORT
	// (the console with the CD drive's logic on the ARM, in the modified Main: the disc is mounted, not downloaded. Main keeps
	// the image open and reads its sectors as the game asks: any size (IMSA's 671 MB) and no wait.
	// The slot's own sector interface isn't used: this build has no ATAPI drive or CD audio stream. C: Main remembers the image
	// and mounts it again when the core loads, as the old "SC0" entry did; without it a reloaded core had no disc. H8: shown
	// on the CD console only, status_menumask bit 8 being the Machine option. M2_FZ35_ONLY, the FZ-35S alone: none of the
	// CD console's lines, H8, are in the menu; its h8 lines are)
`ifndef M2_FZ35_ONLY
	"H8SC0,ISOBIN,Load disc;",
`endif
`ifdef M2_BOTH
	// (the FZ-35S's drives, Main's behind the IDE controller (rtl/m2_m2x.sv): image 3 the DVD-ROM drive's disc (the IDE
	// master), image 4 the hard disk (the slave). Not hps_io's image slots: Main serves them through the EXT_BUS. The disc
	// is the menu's first line on either machine: it is what a user changes most)
	"h8SC3,ISOCHDCUE,DVD-ROM drive;",
`endif
`ifdef M2_CARD_CORE
	// (the storage card in the core, rtl/m2_card.sv: its 128 KB file is image 1, picked once and remembered (C): stock Main
	// mounts it again whenever the core starts; written back when the OSD opens after the M2 wrote the card. The CD console's)
`ifndef M2_FZ35_ONLY
	"H8SC1,SAV,Storage card;",
`endif
`endif
`ifdef M2_BOTH
	// (the FZ-35S's: the M2X board's 128 KB battery-backed RAM, M2XSRAM, in its own file, image 2, remembered: loaded into
	// it and written back from it as the card's file is, on the FZ-35S only; rtl/m2_card.sv)
	"h8SC2,SRM,Battery RAM;",
	"h8SC4,IMGVHD,Hard disk;",
`endif
`ifdef M2_3DOM2
	// (the boot ROM, one for each machine, each remembered (C) under its own menu index; only the selected machine's line
	// is shown. The core keeps both, the Machine option picks the one the M2 runs (rtl/m2_boot.sv). The FZ-35S's: index
	// 0, h8, its default file games/3DOM2/boot.rom. The CD console's: index 6, H8, its default file games/3DOM2/boot1.rom
	// (index 0x40, Main's second boot file); DE* is rom.m2.16.debug, the development ROM, which runs from a RAM image
	// downloaded after it (index 5: the ROM and games/3DOM2/dbinfo.16m). The CD console's line is the combined build's
	// only: M2_FZ35_ONLY has the FZ-35S's line alone, and Main sends it no RAM image. After the discs and the save files: a
	// ROM is picked once)
	"h8FC0,BIN,Load Boot ROM;",
`ifndef M2_FZ35_ONLY
	"H8FC6,BINDE*,Load Boot ROM;",
`endif
`endif
`else
`ifdef M2_CONSOLE
	"F1,ISO,Load disc;",  // (download 1: the LCCD drive's disc, a plain ISO; the boot ROM and RAM image come from the MRA)
`endif
	"SC0,BIN,CD audio image;",
`endif
	"-;",
	"O[122:121],Aspect ratio,Original,Full Screen,[ARC1],[ARC2];",
	"O[34:32],Scale,Normal,V-Integer,HV-Integer,Narrower HV-Integer,HV-Integer+;",
`ifndef NO_CRT_ADJUST
	// (the picture's size and place on an analog CRT: rtl/m2_crt.sv; an H-Position step is 2 of the M2's pixels)
	"P2,CRT Adjust;",
	"P2O[63],CRT Adjust,Off,On;",
	"H7P2O[68:64],CRT H-Size,0,+1,+2,+3,+4,+5,-16,-15,-14,-13,-12,-11,-10,-9,-8,-7,-6,-5,-4,-3,-2,-1;",
	"H7P2O[75:69],CRT H-Position,0,+1,+2,+3,+4,+5,+6,+7,+8,+9,+10,+11,+12,+13,+14,+15,+16,-48,-47,-46,-45,-44,-43,-42,-41,-40,-39,-38,-37,-36,-35,-34,-33,-32,-31,-30,-29,-28,-27,-26,-25,-24,-23,-22,-21,-20,-19,-18,-17,-16,-15,-14,-13,-12,-11,-10,-9,-8,-7,-6,-5,-4,-3,-2,-1;",
	"H7P2O[80:76],CRT V-Shift,0,+1,+2,+3,+4,+5,+6,+7,+8,+9,+10,+11,+12,+13,+14,+15,-16,-15,-14,-13,-12,-11,-10,-9,-8,-7,-6,-5,-4,-3,-2,-1;",
`endif
	"-;",
`ifndef M2_CONSOLE
	// (the console has none of these: no gun board (NO_GUN_BOARD), no Konami I/O board for Service mode's input and 2P Start)
	// (the gun games: each player's Input, and below it only the settings an Input in use has; the bits before 51 were the older gun settings, left unused)
	"H1O[54:53],P1 Input,Controller,Mouse,Sinden,Light gun;",
	"H1O[56:55],P2 Input,Controller,Mouse,Sinden,Light gun;",
	"H2O[58:57],P3 Input,Controller,Mouse,Sinden,Light gun;",
	"H3O[59],Controller stick,Position,Move;",  // (Position: the aim where the stick points, a full push moving it on; Move: moved while pushed, as the d-pad)
	"H4O[60],Crosshair,On,Off;",  // (every gun player's, whatever the Input, once that player aims. A gun that depends on a tracking set-up (a Sinden's border, IR markers) needs it too: it shows where the game is told the gun aims, so precision, jitter and lost tracking can be seen. Off for none)
	"H5O[62:61],Sinden border,16 px,24 px,8 px;",  // (a white border round the picture for a Sinden gun's camera: rtl/m2_guns.sv)
	"H6O[52:51],Off-screen edge,4 px,2 px,8 px,10 px;",  // (a gun this near the left, right or top edge is off the screen: reloads)
	"H1-;",
	"O[3],Service mode,Off,On;",
`endif
	"O[8],Pause when OSD is open,Off,On;",  // (and P1's Pause button; while paused, Step runs a frame: below)
`ifdef M2_BOTH
`ifndef M2_FZ35_ONLY
	"O[86],Machine,FZ-35S (DVD),CD console;",  // (taken at the next reset: the FZ-35S with the M2X board's IDE drives, the default, or the CD console with the LCCD drive and the storage card)
`endif
`endif
`ifdef M2_CONSOLE
	"O[81],Control pads,M2 pad (analog),3DO pad;",  // (rtl/m2_cport.sv: the M2 pad has a stick, analog triggers and D E F; 53 is the gun games' P1 Input since 20261119)
`ifndef M2_FZ35_ONLY
`ifdef M2_CARD_CORE
	"H8O[84],Storage card,In,Out;",  // (taken at the next reset: Out for a boot ROM that checks the 3DO key, the FZ-21S's: the card's volume has no signature)
`endif
`ifdef M2_3DOM2
	"H8O[85],Test station bit,Set,Off;",  // (taken at the next reset. Set, the default: the CDE's VISA_DIS starts with DIPIR_SPECIAL (rtl/m2_cde.sv), so a retail boot ROM's dipir skips the key check and boots unsigned discs and takes an unsigned storage card. Off: the stock console, which checks the key)
	"H8O[88],CD speed,4x,Fast;",  // (the CD console's drive, which is the modified Main's: no logic here reads it. 4x, the default: the speed the OS sets. Fast: a long read goes on at 750 blocks a second after its first 128 blocks, the FZ-35S drive's rate; streams keep the OS's speed: hps/m2hostd/src/m2lccd.h)
`endif
`endif
`endif
`ifdef VDU_P480
`ifdef NO_CRT_ADJUST
	"O[82],Video output,480p,480i;",  // (480p: both fields' lists every field, a progressive 640 x 480 frame for HDMI; 480i as the other console builds: rtl/m2_vdu.sv VDU_P480)
`else
	// (with CRT Adjust: its own bit, 83, 480i first and the default; bit 82 (0 = 480p) is the form without CRT Adjust's, so a
	// value saved by that form doesn't move this one, and a fresh configuration starts at 480i)
	"O[83],Video output,480i,480p;",
`endif
`endif
	"P1,Advanced;",
`ifndef PPC_CACHE_KB
	"P1O[6:5],CPU caches (at reset),32 KB,16 KB,8 KB,4 KB as the 602;",  // (each side: rtl/ppc_cache.sv's size; a build that sets PPC_CACHE_KB has its own)
`endif
`ifdef Z_SDRAM
	"P1O[4],SDRAM read timing,Normal,Late;",  // (the Z buffer's: its read data a clock later, for a module that answers slowly)
`endif
	"P1O[7],CPU 2 DEC interrupt,Off,On;",  // (off: the M2 OS's slave-decrementer race can't start; see the README)
`ifdef M2_FZ35
	"h8P1O[89],DVD-ROM seek time,Off,On;",  // (the FZ-35S's: On holds each read's answer for the drive's seek or read time, rtl/m2_m2x.sv; Off, the default: answered at once. Bit 89: no build has used it)
`endif
`ifndef M2_CONSOLE
	// (the MRA's switches, for the Konami I/O board; the console has neither)
	"DIP;",
`endif
	"R0,Reset;",
`ifdef M2_CONSOLE
	// (the M2 pad's buttons; D E F have no default: IMSA's D is a leftover screenshot key that restarts the game)
	"J1,A,B,C,L,R,Stop,Play,D,E,F,Pause,Step;",
	"jn,A,B,X,L,R,Select,Start;",
`else
	"J1,Button 1,Button 2,Button 3,Start,Coin,Pause,Step;",
`endif
	"V,v",`BUILD_DATE
};

////////////////////   CLOCKS   ///////////////////

wire clk_sys;           // 66.67 MHz: the CPUs and the BDA (M2_CLOCK); the pixels are a fractional clock enable on it
wire clk_mem;           // 133.33 MHz: memory
wire clk_sdram;         // 133.33 MHz, shifted: the SDRAM chip's clock
wire clk_cpu = clk_sys; // the bring-up's CPU and DDR3 port
wire pll_locked;

pll pll
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_sys),
	.outclk_1(clk_mem),
	.outclk_2(clk_sdram),
	.locked(pll_locked)
);

`ifdef Z_SDRAM
wire [15:0] sd_dq_o;
wire        sd_dq_oe;
assign SDRAM_DQ  = sd_dq_oe ? sd_dq_o : 16'bZ;
assign SDRAM_nCS = 1'b0;
assign SDRAM_CKE = 1'b1;
assign SDRAM_CLK = clk_sdram;           // (as the Gaelco 3D core: the PLL's shifted output straight to the pin)
`endif

///////////////////////////////////////////////////

wire         ioctl_download;
wire         ioctl_wr;
wire  [15:0] ioctl_index;
wire  [26:0] ioctl_addr;
wire   [7:0] ioctl_dout;
wire         ioctl_wait;
wire   [7:0] ee_ud;         // the EEPROM, for Main to save (the MRA's nvram, index 2): it asks with ioctl_addr and takes the byte a while later
wire         ee_chg;
wire   [7:0] tk_ud;         // the M48T58's 8 KB, after the EEPROM in the same file (index 2, bytes from 128) for a game with one
wire         tk_chg;
wire  [64:0] rtc;           // the MiSTer's clock (local time), for the M48T58's

wire  [31:0] joystick_0, joystick_1, joystick_2;
wire  [15:0] joystick_l_analog_0, joystick_l_analog_1, joystick_l_analog_2;
wire  [24:0] ps2_mouse;

wire         img_mounted;
wire  [63:0] img_size;
wire  [31:0] sd_lba;
wire         sd_rd, sd_ack, sd_buff_wr;
wire   [7:0] sd_buff_dout;
`ifdef M2_CARD_CORE
`ifdef M2_BOTH
// (three image slots: 0 the disc, as before; 1 the storage card's file; 2 the FZ-35S's M2XSRAM file (both rtl/m2_card.sv,
// one at a time: the Machine option's). img_mounted and sd_ack are the disc's)
wire   [2:0] img_mounted_v, sd_ack_v;
`ifdef M2_FZ35_ONLY
// (the FZ-35S alone: the machine is always the FZ-35S, and status bit 86 is not read. Each "fz35 ?" choice below and in
// rtl/ is then fixed, so the logic behind the CD console's side of each can go from the fit)
wire        fz35 = 1'b1;
`else
reg         fz35 = 1'b0;            // (the machine: below)
`endif
`else
// (two image slots: 0 the disc, as before; 1 the storage card's file (rtl/m2_card.sv). img_mounted and sd_ack are the disc's)
wire   [1:0] img_mounted_v, sd_ack_v;
`endif
wire         img_readonly;
wire  [13:0] sd_buff_addr;
wire  [31:0] card_lba;
wire         card_rd, card_wr, card_busy;
wire   [7:0] card_bdin;
assign img_mounted = img_mounted_v[0];
assign sd_ack = sd_ack_v[0];
`endif

`ifdef M2_FZ35
// (the FZ-35S: Main's IDE drives through the EXT_BUS, rtl/m2_m2x.sv)
wire  [35:0] EXT_BUS;
`endif

`ifdef M2_BOTH
// (the console's configuration string, about 1.5 KB, in block RAM: the framework's CONF_STR_BRAM, not in logic)
hps_io #(.CONF_STR(CONF_STR), .CONF_STR_BRAM(1), .VDNUM(3)) hps_io
`elsif M2_CARD_CORE
hps_io #(.CONF_STR(CONF_STR), .VDNUM(2)) hps_io
`else
hps_io #(.CONF_STR(CONF_STR)) hps_io
`endif
(
	.clk_sys(clk_sys),
	.HPS_BUS(HPS_BUS),
`ifdef M2_FZ35
	.EXT_BUS(EXT_BUS),
`else
	.EXT_BUS(),
`endif

	.buttons(buttons),
	.status(status),
`ifdef M2_FZ35_ONLY
	// (bit 8 set: the FZ-35S's lines, h8, are shown, whatever status bit 86 holds from an earlier core's setting)
	.status_menumask({7'd0, 1'b1, ~status[63], ~gun_game | ~|in_gun, ~gun_game | ~|in_sin, ~gun_game, ~gun_game | ~|in_ctl, ~gun_game | board[2], ~gun_game, direct_video}),
`elsif M2_BOTH
	// (bit 8: the Machine option, FZ-35S: the OSD lines of the other machine's slots and options hidden, H8 / h8)
	.status_menumask({7'd0, ~status[86], ~status[63], ~gun_game | ~|in_gun, ~gun_game | ~|in_sin, ~gun_game, ~gun_game | ~|in_ctl, ~gun_game | board[2], ~gun_game, direct_video}),
`else
	.status_menumask({8'd0, ~status[63], ~gun_game | ~|in_gun, ~gun_game | ~|in_sin, ~gun_game, ~gun_game | ~|in_ctl, ~gun_game | board[2], ~gun_game, direct_video}),
`endif
	.forced_scandoubler(forced_scandoubler),
	.direct_video(direct_video),
	.gamma_bus(gamma_bus),

	.ioctl_download(ioctl_download),
	.ioctl_index(ioctl_index),
	.ioctl_wr(ioctl_wr),
	.ioctl_addr(ioctl_addr),
	.ioctl_dout(ioctl_dout),
	.ioctl_wait(ioctl_wait),
	.ioctl_upload(),
	.ioctl_upload_req(ee_chg | tk_chg), // (Main saves on the OSD's opening only when asked)
	.ioctl_upload_index(8'd2),
	.ioctl_din(ioctl_addr < 27'd128 ? ee_ud : tk_ud),
	.RTC(rtc),
	.ioctl_rd(),

	.joystick_0(joystick_0),
	.joystick_1(joystick_1),
	.joystick_2(joystick_2),
	.joystick_l_analog_0(joystick_l_analog_0),
	.joystick_l_analog_1(joystick_l_analog_1),
	.joystick_l_analog_2(joystick_l_analog_2),
	.ps2_mouse(ps2_mouse),

`ifdef M2_CARD_CORE
	.img_mounted(img_mounted_v),
	.img_readonly(img_readonly),
	.img_size(img_size),
`ifdef M2_BOTH
	// (slots 1 and 2 share the card's requests, its 1 KB buffer and its copy: the Machine option's slot asks; the other's
	// file is never read or written)
	.sd_lba('{sd_lba, card_lba, card_lba}),
	.sd_blk_cnt('{6'd7, 6'd1, 6'd1}),
	.sd_rd({card_rd & fz35, card_rd & ~fz35, sd_rd}),
	.sd_wr({card_wr & fz35, card_wr & ~fz35, 1'b0}),
	.sd_ack(sd_ack_v),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din('{8'd0, card_bdin, card_bdin}),
`else
	.sd_lba('{sd_lba, card_lba}),
	// (the card's requests: the DDR3 image 2 blocks of 512 bytes, its 1 KB buffer; M2_CARD_M10K 32 blocks)
`ifndef M2_CARD_M10K
	.sd_blk_cnt('{6'd7, 6'd1}),
`else
	.sd_blk_cnt('{6'd7, 6'd31}),
`endif
	.sd_rd({card_rd, sd_rd}),
	.sd_wr({card_wr, 1'b0}),
	.sd_ack(sd_ack_v),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din('{8'd0, card_bdin}),
`endif
	.sd_buff_wr(sd_buff_wr)
`else
	.img_mounted(img_mounted),
	.img_size(img_size),
	.sd_lba('{sd_lba}),
	.sd_blk_cnt('{6'd7}),
	.sd_rd(sd_rd),
	.sd_wr(1'b0),
	.sd_ack(sd_ack),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din('{8'd0}),
	.sd_buff_wr(sd_buff_wr)
`endif
);

// the board's byte (the MRA, index 3, after the M48T58's 8 KB): bit 0 RAM 2 x 8 MB (m2_boot), bit 1 the guns and their inputs, bit 2 Total Vice's two players, who reload by shooting off the screen, bit 3 the CD's data sectors streamed from the mounted image (rtl/m2_boot.sv, CD_STREAM: Battle Tryst's build), bit 4 the arcade monitor's raster, 512 x 384, and High Res (rtl/m2_vtiming.sv: Hell Night)
`ifdef M2_3DOM2
wire  [7:0] board = 8'h01;              // (no MRA: the development card's board, as the older console MRA sent it)
`ifndef M2_CDPORT
m2_error_M2_3DOM2_needs_M2_CDPORT m2_3dom2_needs_cdport();   // (the CD drive is the host's: the link)
`endif
`ifndef M2_CARD_CORE
m2_error_M2_3DOM2_needs_M2_CARD_CORE m2_3dom2_needs_card();   // (the storage card is the core's: rtl/m2_card.sv)
`endif
`else
reg   [7:0] board = 8'h00;
`endif
`ifdef NO_GUN_BOARD
wire        gun_game = 1'b0;   // (no guns in this build: the inputs as a stick's, and the OSD without the gun settings, whatever the MRA says)
`else
wire        gun_game = board[1];
`endif
// each gun player's Input (OSD): 0 Controller, 1 Mouse, 2 Sinden, 3 another light gun (GUN4IR and the like); Total Vice has no Player 3
wire  [1:0] gun_in [0:2] = '{status[54:53], status[56:55], status[58:57]};
wire  [2:0] gun_here = {~board[2], 2'b11};
wire  [2:0] in_ctl = gun_here & {gun_in[2] == 2'd0, gun_in[1] == 2'd0, gun_in[0] == 2'd0};
wire  [2:0] in_ms  = gun_here & {gun_in[2] == 2'd1, gun_in[1] == 2'd1, gun_in[0] == 2'd1};
wire  [2:0] in_sin = gun_here & {gun_in[2] == 2'd2, gun_in[1] == 2'd2, gun_in[0] == 2'd2};
wire  [2:0] in_gun = gun_here & {gun_in[2][1], gun_in[1][1], gun_in[0][1]};   // Sinden or another light gun
// the mouse's movement aims the first player on Mouse; its buttons (a light gun's trigger and reload, as MiSTer gives them) are the first player's on Mouse, Sinden or Light gun
wire  [2:0] ms_any = in_ms | in_gun;
wire  [2:0] ms_aim = in_ms[0] ? 3'b001 : in_ms[1] ? 3'b010 : in_ms[2] ? 3'b100 : 3'b000;
wire  [2:0] ms_btn = ms_any[0] ? 3'b001 : ms_any[1] ? 3'b010 : ms_any[2] ? 3'b100 : 3'b000;
`ifdef M2_3DOM2
`else
always @(posedge clk_sys) if (ioctl_wr && ioctl_download && ioctl_index == 16'd3 && ioctl_addr == 27'h2000) board <= ioctl_dout;
`endif

// the DIP switches (the MRA's <switches>, ioctl index 254): byte 0 is IO1 2, MAME's P2: bit 0 the sound, 1 mono, bit 1 the screen, 0 flipped;
// stereo by default
reg   [7:0] dsw = 8'hfe;
always @(posedge clk_sys) if (ioctl_wr && ioctl_download && ioctl_index[7:0] == 8'd254 && ioctl_addr == 27'd0) dsw <= ioctl_dout;

reg cd_mounted = 1'b0;
always @(posedge clk_sys) if (img_mounted) cd_mounted <= |img_size;

wire        reset_sw = RESET | status[0] | buttons[1];
`ifndef M2_CONSOLE
reg         core_rst = 1'b1;
always @(posedge clk_sys) core_rst <= reset_sw | ioctl_download | ~pll_locked;
`else
`ifdef M2_CDPORT
// A disc mounted in the OSD resets the machine, as a disc change does an M2. Main tells the core only after it
// has closed the old image and opened the new one (Main_MiSTer user_io_file_mount, FileOpenEx), and the modified Main's host takes the image mounted
// at a reset (its on_reset), which it sees by the reset count (rtl/m2_hlink.sv). img_mounted lasts one command: about 2 ms of reset
reg  [16:0] mnt_rst = 17'd0;
always @(posedge clk_sys) if (img_mounted) mnt_rst <= 17'h1ffff; else if (mnt_rst != 17'd0) mnt_rst <= mnt_rst - 17'd1;
wire        mount_rst = mnt_rst != 17'd0;
`else
wire        mount_rst = 1'b0;
`endif
reg         core_rst = 1'b1;
`ifdef M2_CARD_CORE
// (and while the storage card loads, if the machine is in reset already: it starts with its card in the slot. A card
// mounted while the machine runs is a card swap, no reset: rtl/m2_card.sv)
always @(posedge clk_sys) core_rst <= reset_sw | ioctl_download | ~pll_locked | mount_rst | (card_busy & core_rst);
`else
always @(posedge clk_sys) core_rst <= reset_sw | ioctl_download | ~pll_locked | mount_rst;
`endif
`endif
`ifdef M2_BOTH
// (the machine, the OSD's Machine option, taken while the core is in reset: status bit 86 clear, the
// default, is the FZ-35S, set the CD console; declared with the image slots above)
`ifndef M2_FZ35_ONLY
always @(posedge clk_sys) if (core_rst) fz35 <= ~status[86];
`endif
`endif
`ifdef M2_FZ35_ONLY
`ifndef M2_BOTH
m2_error_M2_FZ35_ONLY_needs_M2_BOTH m2_fz35_only_needs_both();   // (it ties M2_BOTH's machine to the FZ-35S)
`endif
`endif

///////////////////////   THE BRING-UP   ///////////////////////

// The download (index 0 the boot ROM, 1 the CD image, 2 the EEPROM, 3 the M48T58 and the board) into clk_cpu: each byte a toggle of ld_req, held (ioctl_wait) until the CPU side
// has given it to m2_boot and toggled ld_ack back.
// Fast load (the MRA's address=, as the owner's other cores): Main_MiSTer copies a ROM straight to its place in the DDR3 and ends a download that
// has no bytes, only a start address, the length. Those places are where the bytes would go anyway, so only the status page's sizes need it.
reg         ld_req = 1'b0, ld_ack = 1'b0;
reg  [26:0] ld_a;
reg   [2:0] ld_sel;
reg   [7:0] ld_d;
reg   [1:0] ack_s;
always @(posedge clk_sys) begin
	ack_s <= {ack_s[0], ld_ack};
`ifdef M2_3DOM2
	// (3DOM2: Main gives a file picked in an F entry the index (extension number << 6) | menu index, so the CD console's
	// "Load Boot ROM" comes as 6 or, its second extension DE* (the development ROM), 0x46: the download goes by the menu
	// index, bits 5:0 (5: the RAM image). The boot ROMs (rtl/m2_boot.sv's two areas): 0x00, the FZ-35S's (its "Load Boot
	// ROM", or games/3DOM2/boot.rom), ld_sel 0; 6, the CD console's, ld_sel 6; 0x40, games/3DOM2/boot1.rom, the CD
	// console's default file, ld_sel 7 (m2_boot takes it only while no 6 has come); 0x80 and 0xC0, boot2.rom and boot3.rom,
	// no machine's: not taken. The arcade builds' MRAs give plain indexes, below. M2_FZ35_ONLY: as here; a 6 or 0x40 still
	// fills the CD console's area, which the M2 then never reads)
	if (ioctl_wr && ioctl_download && ioctl_index[5:0] <= 6'd6 && !(ioctl_index[5:0] == 6'd0 && ioctl_index[7])) begin
`elsif M2_CONSOLE
	if (ioctl_wr && ioctl_download && ioctl_index <= 16'd5) begin     // (5: the console build's RAM image, rtl/m2_boot.sv)
`else
	if (ioctl_wr && ioctl_download && ioctl_index <= 16'd4) begin
`endif
		ld_req <= ~ld_req;
		ld_a <= ioctl_addr;
`ifdef M2_3DOM2
		ld_sel <= ioctl_index[5:0] == 6'd0 && ioctl_index[6] ? 3'd7 : ioctl_index[2:0];
`else
		ld_sel <= ioctl_index[2:0];
`endif
		ld_d <= ioctl_dout;
	end
end
assign ioctl_wait = ld_req != ack_s[1];

reg   [1:0] req_s, cpu_rst_s;
reg   [1:0] lst;
reg         ld_wr_c;
wire        ld_wait_c;
always @(posedge clk_cpu) begin
	req_s <= {req_s[0], ld_req};
	cpu_rst_s <= {cpu_rst_s[0], core_rst};
	ld_wr_c <= 1'b0;
	case (lst)
		2'd0: if (req_s[1] != ld_ack) begin ld_wr_c <= 1'b1; lst <= 2'd1; end
		2'd1: lst <= 2'd2;
		default: if (!ld_wait_c) begin ld_ack <= req_s[1]; lst <= 2'd0; end
	endcase
end

// the gun games' 2P Start, and P1's Button 3 while the OSD's Service mode is on: Total Vice's test menu opens an item only with 2P Start
wire        p2_start = joystick_1[7] | (status[3] & joystick_0[6]);

// the pause, for screenshots (rtl/m2_boot.sv's hold: both CPUs, their timers and the sound; the picture stays): P1's Pause button
// toggles it (a reset ends it), and with the OSD's "Pause when OSD is open" an open OSD holds it too; while paused, P1's Step button
// runs the machine to the next frame's start
`ifdef M2_CONSOLE
localparam int JB_PAUSE = 14, JB_STEP = 15;     // (the console's buttons: J1 above)
reg         pad_pause = 1'b0, pad_pause_q = 1'b0, pad_step_q = 1'b0;
reg   [1:0] osd_s = 2'b00;
always @(posedge clk_sys) begin
	pad_pause_q <= joystick_0[JB_PAUSE];
	pad_step_q <= joystick_0[JB_STEP];
	osd_s <= {osd_s[0], OSD_STATUS};
	if (reset_sw) pad_pause <= 1'b0;
	else if (joystick_0[JB_PAUSE] & ~pad_pause_q) pad_pause <= ~pad_pause;
end
wire        m2_pause = pad_pause | (status[8] & osd_s[1]);
wire        m2_step = joystick_0[JB_STEP] & ~pad_step_q;
`else
reg         pad_pause = 1'b0, pad_pause_q = 1'b0, pad_step_q = 1'b0;
reg   [1:0] osd_s = 2'b00;
always @(posedge clk_sys) begin
	pad_pause_q <= joystick_0[9];
	pad_step_q <= joystick_0[10];
	osd_s <= {osd_s[0], OSD_STATUS};
	if (reset_sw) pad_pause <= 1'b0;
	else if (joystick_0[9] & ~pad_pause_q) pad_pause <= ~pad_pause;
end
wire        m2_pause = pad_pause | (status[8] & osd_s[1]);
wire        m2_step = joystick_0[10] & ~pad_step_q;
`endif

`ifdef M2_CONSOLE
// the console's pads (rtl/m2_cport.sv), players 1 and 2: the buttons {D U R L A B C D2 E F Play Stop R L} (joystick bits:
// 0 right, 1 left, 2 down, 3 up, then J1's list from 4: A B C L R Stop Play D E F); the stick from the left analog stick
// (signed, left and up negative: 0-255, 128 the middle); the triggers from L and R, full travel while held (Main gives no
// analog triggers)
wire [31:0] pp_j [0:1] = '{joystick_0, joystick_1};
wire [15:0] pp_s [0:1] = '{joystick_l_analog_0, joystick_l_analog_1};
wire [13:0] pp_btn [0:1];
wire  [7:0] pp_x [0:1];
wire  [7:0] pp_y [0:1];
wire  [3:0] pp_lt [0:1];
wire  [3:0] pp_rt [0:1];
genvar gpp;
generate
	for (gpp = 0; gpp < 2; gpp++) begin : ppad
		assign pp_btn[gpp] = {pp_j[gpp][2], pp_j[gpp][3], pp_j[gpp][0], pp_j[gpp][1], pp_j[gpp][4], pp_j[gpp][5], pp_j[gpp][6],
		                      pp_j[gpp][11], pp_j[gpp][12], pp_j[gpp][13], pp_j[gpp][10], pp_j[gpp][9], pp_j[gpp][8], pp_j[gpp][7]};
		assign pp_x[gpp] = pp_s[gpp][7:0] ^ 8'h80;
		assign pp_y[gpp] = pp_s[gpp][15:8] ^ 8'h80;
		assign pp_lt[gpp] = {4{pp_j[gpp][7]}};
		assign pp_rt[gpp] = {4{pp_j[gpp][8]}};
	end
endgenerate
`endif

wire  [9:0] gun_x [0:2];
wire  [8:0] gun_y [0:2];
wire [15:0] gun_p5;
wire  [9:0] hpos;
wire  [8:0] vpos;
`ifdef VDU_P480
wire  [9:0] p_hpos;
wire        p_half;
`endif
wire [23:0] vdu_rgb;
wire        vdu_on;
`ifdef M2_CONSOLE
// (the console build: the raster's field, rtl/m2_vtiming.sv: the second field's lower rows)
wire        vdu_f1;
wire        vfield;
reg         f1_r;
`ifdef VDU_P480
`ifdef NO_CRT_ADJUST
// (480p, the OSD's Video output, 0 = 480p: progressive, so no field for the scaler)
wire        p480 = ~status[82];
`else
// (480p, the OSD's Video output: with CRT Adjust status bit 83, 1 = 480p, so 0, the reset value, is 480i; bit 82, the form
// without CRT Adjust's, isn't read)
wire        p480 = status[83];
`endif
always @(posedge clk_sys) f1_r <= vfield & ~p480;
`else
always @(posedge clk_sys) f1_r <= vfield;
`endif
assign VGA_F1 = f1_r;
`endif
m2_boot #(.TICK(8)) u_boot
(
	.clk(clk_cpu), .rst(cpu_rst_s[1]),
	.ld_wr(ld_wr_c), .ld_sel(ld_sel), .ld_addr(ld_a[25:0]), .ld_data(ld_d), .ld_wait(ld_wait_c),
	.ee_ua(ioctl_addr[6:0]), .ee_ud(ee_ud), .ee_chg(ee_chg),
	.rtc(rtc), .tk_ua(13'(ioctl_addr - 27'd128)), .tk_ud(tk_ud), .tk_chg(tk_chg),
	.in_p1({6'b111111, ~joystick_1[8], ~joystick_0[8]}),  // (the service coin not on a button: Coin does as much)
	.in_dsw(dsw), .dec2_off(~status[7]),
`ifdef M2_CONSOLE
	.hpos(hpos), .vpos(vpos),
	.vfield(vfield),
`ifdef VDU_P480
	.p480(p480), .p_hpos(p_hpos), .p_half(p_half),
`endif
	.rgb(vdu_rgb), .vdu_on(vdu_on), .vdu_f1(vdu_f1), .audio_l(audio_l), .audio_r(audio_r),
`else
	.hpos(hpos), .vpos(vpos), .rgb(vdu_rgb), .vdu_on(vdu_on), .audio_l(audio_l), .audio_r(audio_r),
`endif
	.cd_mounted(cd_mounted), .sd_lba(sd_lba), .sd_rd(sd_rd), .sd_ack(sd_ack), .sd_wr(sd_buff_wr), .sd_d(sd_buff_dout),
	.in_p4(gun_game ? {~p2_start, 7'h7f, ~joystick_0[7], 3'b111, ~joystick_2[8], ~joystick_2[7], 2'b11}
	               : ~{joystick_1[7:4], joystick_1[2], joystick_1[3], joystick_1[0], joystick_1[1],
	                   joystick_0[7:4], joystick_0[2], joystick_0[3], joystick_0[0], joystick_0[1]}),
	.in_p5(gun_game ? gun_p5 : 16'hffff), .gun_x(gun_x), .gun_y(gun_y),
`ifdef M2_CONSOLE
	.pp_m2pad(~status[81]), .pp_btn(pp_btn), .pp_x(pp_x), .pp_y(pp_y), .pp_lt(pp_lt), .pp_rt(pp_rt),
`ifdef M2_CARD_CORE
`ifdef M2_BOTH
	// (image 1 the card's file, image 2 M2XSRAM's: their requests and acknowledges are the Machine option's slot's)
	.card_opt(~status[84]), .card_mounted(img_mounted_v[1]), .sram_mounted(img_mounted_v[2]), .card_readonly(img_readonly),
	.card_size(img_size), .card_lba(card_lba), .card_rd(card_rd), .card_wr(card_wr), .card_ack(fz35 ? sd_ack_v[2] : sd_ack_v[1]),
	.card_baddr(sd_buff_addr),
`else
	.card_opt(~status[84]), .card_mounted(img_mounted_v[1]), .card_readonly(img_readonly), .card_size(img_size),
	.card_lba(card_lba), .card_rd(card_rd), .card_wr(card_wr), .card_ack(sd_ack_v[1]), .card_baddr(sd_buff_addr),
`endif
	.card_bdout(sd_buff_dout), .card_bdin(card_bdin), .card_bwr(sd_buff_wr), .card_osd(osd_s[1]), .card_busy(card_busy),
`endif
`ifdef M2_3DOM2
	.tstation(~status[85]),
`endif
`ifdef M2_FZ35
	.ext_ctl(EXT_BUS[35:33]), .ext_in(EXT_BUS[31:16]), .ext_oe(EXT_BUS[32]), .ext_out(EXT_BUS[15:0]),
	.fz35(fz35), .fz35_seek(status[89]),
`endif
`endif
	.in_p6({13'h1fff, ~status[3], 2'b11}),
`ifndef PPC_CACHE_KB
	.cache_size(status[6:5]),
`else
	.cache_size(2'd0),
`endif
	.pause(m2_pause), .step(m2_step),
	.ddr_busy(DDRAM_BUSY), .ddr_burstcnt(DDRAM_BURSTCNT), .ddr_addr(DDRAM_ADDR), .ddr_dout(DDRAM_DOUT),
	.ddr_dout_ready(DDRAM_DOUT_READY), .ddr_rd(DDRAM_RD), .ddr_din(DDRAM_DIN), .ddr_be(DDRAM_BE), .ddr_we(DDRAM_WE),
`ifdef Z_SDRAM
	.clk_mem(clk_mem), .sd_late(status[4]), .sd_a(SDRAM_A), .sd_ba(SDRAM_BA), .sd_dqm({SDRAM_DQMH, SDRAM_DQML}),
	.sd_nras(SDRAM_nRAS), .sd_ncas(SDRAM_nCAS), .sd_nwe(SDRAM_nWE), .sd_dq_o(sd_dq_o), .sd_dq_oe(sd_dq_oe), .sd_dq_i(SDRAM_DQ),
`endif
	.st_pc(), .st_count(), .st_exc(), .st_nexc(), .st_dev_a(), .st_dev_d(), .st_dev_w(), .st_ndev(),
	.retire(), .retire2(), .ipc0_o(), .ipc_o(), .p2_retire(), .p2_retire2(), .p2_ipc0_o(), .p2_ipc_o()
);

///////////////////////   VIDEO   ///////////////////////

// The raster: 857 x 262 at 59.39 Hz, 640 x 240 shown (near MAME's set_ntsc(); rtl/m2_vtiming.sv); with the board byte's bit 4 (Hell
// Night's), the arcade monitor's, 673 x 416 at 59.53 Hz, 512 x 384 shown (MAME's set_arcres() rates)
wire        ce_pix, hblank, vblank, hsync, vsync;
`ifdef VDU_P480
wire        p_ce, p_hblank, p_vblank, p_hsync, p_vsync;
`endif
m2_vtiming u_vtiming
(
	.clk(clk_sys), .rst(~pll_locked), .arc(board[4]),
	.ce_pix(ce_pix), .hpos(hpos), .vpos(vpos), .hblank(hblank), .vblank(vblank), .hsync(hsync), .vsync(vsync)
`ifdef M2_CONSOLE
	, .field(vfield)
`endif
`ifdef VDU_P480
	, .p_ce(p_ce), .p_hpos(p_hpos), .p_half(p_half), .p_hblank(p_hblank), .p_vblank(p_vblank), .p_hsync(p_hsync), .p_vsync(p_vsync)
`endif
);
`ifdef VDU_P480
// (480p: the output's timing from the 480p raster; CRT Adjust off, its line buffer is for the 15 kHz raster)
wire        o_ce = p480 ? p_ce : ce_pix;
wire        o_hs = p480 ? p_hsync : hsync;
wire        o_vs = p480 ? p_vsync : vsync;
wire        o_hb = p480 ? p_hblank : hblank;
wire        o_vb = p480 ? p_vblank : vblank;
wire        crt_osd_on = status[63] & ~p480;
`elsif M2_CONSOLE
wire        o_ce = ce_pix, o_hs = hsync, o_vs = vsync, o_hb = hblank, o_vb = vblank;
wire        crt_osd_on = status[63];
`endif

wire [23:0] rgb_game = vdu_on ? vdu_rgb : 24'h0;
wire [23:0] rgb;

// Evil Night's guns (rtl/m2_guns.sv); Button 1 the trigger, Button 2 the reload
wire [31:0] gun_joy [0:2] = '{joystick_0, joystick_1, joystick_2};
wire [15:0] gun_ana [0:2] = '{joystick_l_analog_0, joystick_l_analog_1, joystick_l_analog_2};
// each stick's mode (rtl/m2_guns.sv): a light gun's Aim (1); a Controller's Auto (0), or D-pad (2) with the OSD's Controller stick at Move; the Mouse's Auto
wire  [1:0] gun_mode [0:2] = '{gun_in[0][1] ? 2'd1 : gun_in[0] == 2'd0 && status[59] ? 2'd2 : 2'd0,
                               gun_in[1][1] ? 2'd1 : gun_in[1] == 2'd0 && status[59] ? 2'd2 : 2'd0,
                               gun_in[2][1] ? 2'd1 : gun_in[2] == 2'd0 && status[59] ? 2'd2 : 2'd0};
wire  [2:0] gun_show = gun_game && !status[60] ? gun_here : 3'b000;   // (every player there, whatever the Input: drawn where that player's aim is given to the game, so a Sinden's or an IR gun's tracking, its precision and jitter can be checked by eye; the OSD's Crosshair Off turns them all off)
wire  [9:0] gun_x_o [0:2];
wire  [8:0] gun_y_o [0:2];
`ifndef NO_GUN_BOARD
m2_guns u_guns
(
	.clk(clk_sys), .rst(core_rst | ~gun_game), .vblank(vblank),
	.joy(gun_joy), .ana(gun_ana), .mouse(ps2_mouse), .mode(gun_mode), .ms_aim(ms_aim), .ms_btn(ms_btn), .edge_sel(status[52:51]), .off_fire(board[2]), .arc(board[4]),
	.gun_x(gun_x_o), .gun_y(gun_y_o), .p5(gun_p5),
	.show(gun_show), .border(gun_game && |in_sin ? status[62:61] : 2'd3),  // (3: no border; only when a player's Input is Sinden)
	.hpos(hpos), .vpos(vpos), .rgb_in(rgb_game), .rgb_out(rgb)
);
`else
// (NO_GUN_BOARD: no guns, in a build that isn't for the gun games: Heat of Eleven's, Battle Tryst's)
assign gun_x_o = '{10'd0, 10'd0, 10'd0};
assign gun_y_o = '{9'd0, 9'd0, 9'd0};
assign gun_p5 = 16'hffff;
assign rgb = rgb_game;
`endif
generate
	genvar g;
	for (g = 0; g < 3; g = g + 1)
	begin : gun_out
		assign gun_x[g] = gun_game ? gun_x_o[g] : 10'd0;
		assign gun_y[g] = gun_game ? gun_y_o[g] : 9'd0;
	end
endgenerate

// CRT Adjust (the OSD's page): the picture's size, horizontal place and vertical place on an analog CRT, through a line buffer,
// the sync pulses as they were (rtl/m2_crt.sv: rmonic79's MiSTer-CRT-Adjust). Off, the picture passes straight through. The frame's
// most lines: 262, or Hell Night's build's 416 (its qsf block sets CRT_VTOTAL)
`ifndef CRT_VTOTAL
`define CRT_VTOTAL 262
`endif
wire        crt_ce, crt_hs, crt_vs, crt_hb, crt_vb;
wire [23:0] crt_rgb;
`ifdef NO_CRT_ADJUST
// (NO_CRT_ADJUST: no CRT Adjust, the picture straight through, as m2_crt passes it when off)
assign crt_ce = o_ce;
assign crt_rgb = rgb;
assign crt_hs = o_hs;
assign crt_vs = o_vs;
assign crt_hb = o_hb;
assign crt_vb = o_vb;
`else
m2_crt #(.VTOTAL(`CRT_VTOTAL)) u_crt
(
`ifdef M2_CONSOLE
	.clk(clk_sys), .arc(board[4]), .on(crt_osd_on), .osd_size(status[68:64]), .osd_pos(status[75:69]), .osd_vshift(status[80:76]),
	.ce_in(o_ce), .rgb_in(rgb), .hs_in(o_hs), .vs_in(o_vs), .hb_in(o_hb), .vb_in(o_vb),
`else
	.clk(clk_sys), .arc(board[4]), .on(status[63]), .osd_size(status[68:64]), .osd_pos(status[75:69]), .osd_vshift(status[80:76]),
	.ce_in(ce_pix), .rgb_in(rgb), .hs_in(hsync), .vs_in(vsync), .hb_in(hblank), .vb_in(vblank),
`endif
	.ce_out(crt_ce), .rgb_out(crt_rgb), .hs_out(crt_hs), .vs_out(crt_vs), .hb_out(crt_hb), .vb_out(crt_vb)
);
`endif

wire        vga_de_mix;

`ifdef VDU_P480
// (480p: the OSD's gamma off while it's on. sys/gamma_corr.sv looks a pixel's three colors up on the 3 clocks after its clock
// enable, and 480p's pixel comes every 2 clocks, so with gamma its red and green would be wrong. Gamma stays in 480i)
wire  [21:0] gamma_bus_v;
assign gamma_bus_v[20:0] = {gamma_bus[20], gamma_bus[19] & ~p480, gamma_bus[18:0]};
assign gamma_bus[21] = gamma_bus_v[21];
`endif
arcade_video #(.WIDTH(640), .DW(24)) arcade_video
(
	.*,
`ifdef VDU_P480
	.gamma_bus(gamma_bus_v),
`endif
	.clk_video(clk_sys),
	.ce_pix(crt_ce),
	.RGB_in(crt_rgb),
	.HBlank(crt_hb),
	.VBlank(crt_vb),
	.HSync(crt_hs),
	.VSync(crt_vs),
	.fx(3'd0),
	.forced_scandoubler(1'b0),
	.VGA_DE(vga_de_mix)
);

video_freak video_freak
(
	.CLK_VIDEO(CLK_VIDEO),
	.CE_PIXEL(CE_PIXEL),
	.VGA_VS(VGA_VS),
	.HDMI_WIDTH(HDMI_WIDTH),
	.HDMI_HEIGHT(HDMI_HEIGHT),
	.VGA_DE(VGA_DE),
	.VIDEO_ARX(VIDEO_ARX),
	.VIDEO_ARY(VIDEO_ARY),
	.VGA_DE_IN(vga_de_mix),
	.ARX(fs_int ? HDMI_WIDTH  : (ar == 2'd0) ? 12'd4 : {10'd0, ar - 2'd1}),
	.ARY(fs_int ? HDMI_HEIGHT : (ar == 2'd0) ? 12'd3 : 12'd0),
	.CROP_SIZE(12'd0),
	.CROP_OFF(5'd0),
	.SCALE(scale_sel)
);

///////////////////////   LED   ///////////////////////

assign LED_USER = core_rst;

endmodule
