// (the console build's only, M2_CONSOLE: files.qip lists it for every build)
`ifdef M2_CONSOLE
// m2_m2x: the Panasonic FZ-35S's IDE controller (its "M2X" board, BIOBUS slot 5), for the M2_FZ35 build. The drives aren't
// here: MiSTer's shared IDE core (rtl/ide.v, the one ao486, Minimig and Archie use) holds the task file and a sector buffer,
// and Main answers each command through the HPS's EXT_BUS (rtl/hps_ext.v): its master is the DVD-ROM drive (ATAPI), its slave
// a hard disk. The map is MAME's FZ-35S machine's (konamim2.cpp, m2fz35_map); the byte order, the interrupt request and the
// register block's odd bytes and 32-bit reads are as measured on an FZ-35S:
//
//   0x35000000-0x3500000F   the command block, a byte register every 2 addresses (register n at +2n), register 0 the 16-bit data
//   0x35000010-0x3500001F   the control block, the same way (+0x1C: the alternate status / device control)
//   0x35C00000-0x35FFFFFF   the data register again, at every address: the OS's driver reads a packet's data here, and the
//                           CDE's DMA reads it here (16 bits a read, the address held)
//
// The ATA bus's low byte is on the PowerPC's high byte lane, so a 16-bit word reads and writes byte-swapped (the ROM's driver
// stores a word low byte first and reads IDENTIFY's word 0 big-endian). A 32-bit access to the data register moves two words,
// the first at the lower address.
//
// The CPU's accesses come in the register path's access clock (rtl/m2_boot.sv) and are answered the clock after; the CDE's
// DMA reads take the clocks the CPU leaves.
`default_nettype none
module m2_m2x (
	input  logic        clk,
	input  logic        rst,

	// the CPU: a read of the command or control block chosen a clock before its access (pre, its address's low 5 bits pre_a:
	// a byte register is read then, so a 32-bit read can read the next one in its access clock); then the access to the
	// command or control block (a, the byte address's low 5 bits) or to the data window (win)
	input  logic        pre,
	input  logic [4:0]  pre_a,
	input  logic        req,
	input  logic        we,
	input  logic        win,
	input  logic [4:0]  a,
	input  logic [3:0]  size,
	input  logic [31:0] wd,             // (right-aligned: a byte in bits 7:0, a halfword in 15:0)
	output logic [31:0] rd,             // a read's word, big-endian, the clock after req

	// the CDE's DMA from the data window: ata_rd a clock; ata_valid with the word, its first byte in bits 15:8, later. And
	// to it: ata_wr a clock, its word ata_wd (the ATA bus's word: the first byte from memory in bits 7:0); ata_valid when done
	input  logic        ata_rd,
	input  logic        ata_wr,
	input  logic [15:0] ata_wd,
	output logic        ata_valid,
	output logic [15:0] ata_d,

	output logic        intrq,          // the drives' interrupt request
	output logic        slave,          // a slave drive is there (Main has mounted one)

	// the HPS's EXT_BUS, split: in, bits 35:33 and 31:16; out, bits 32 and 15:0
	input  logic [2:0]  ext_ctl,
	input  logic [15:0] ext_in,
	output logic        ext_oe,
	output logic [15:0] ext_out,

	input  logic        seek_on         // the OSD's "DVD-ROM seek time": the drive's seek and read times (below)
);
	// ---- Main's side: hps_ext (EXT_BUS commands 0x61 write, 0x62 read, 0x63 the requests), the IDE core at 0xF000 ----------
	wire  [35:0] bus;
	assign bus[35:33] = ext_ctl;
	assign bus[31:16] = ext_in;
	assign ext_oe = bus[32];
	assign ext_out = bus[15:0];
	logic [15:0] ext_addr, ext_dout, mgmt_q;
	logic        ext_rd, ext_wr;
	logic [2:0]  request;
	logic [1:0]  drive_en;
	wire         sel = ext_addr[15:8] == 8'hf0;
	logic        sk_held;           // (the drive's times below: Main's answer is held, so its request reads 0)
	// verilator lint_off PINCONNECTEMPTY
	hps_ext hps_ext
	(
		.clk_sys(clk), .EXT_BUS(bus),
		.ext_din(sel ? mgmt_q : 16'h0), .ext_dout(ext_dout), .ext_addr(ext_addr), .ext_rd(ext_rd), .ext_wr(ext_wr),
		.cdda_req(1'b0), .cdda_wr(), .cdda_dout(),
		.ext_midi(), .ext_req({5'd0, sk_held ? 3'd0 : request}), .ext_hotswap(2'b00)
	);
	// verilator lint_on PINCONNECTEMPTY

	// ---- the IDE core ---------------------------------------------------------------------------------------------------
	logic [3:0]  io_a;
	logic        io_rd, io_wr, io_32;
	logic [31:0] io_d, io_q;
	logic        irq;
	logic        sk_drq, sk_rp, sk_rp_q, sk_block;
	logic [15:0] sk_wd;
	// verilator lint_off PINCONNECTEMPTY
	ide ide
	(
		.clk(clk), .rst_n(!rst),
		.irq(irq), .drq(sk_drq), .use_fast(1'b0), .no_data(), .drive_en(drive_en),
		.io_address(io_a), .io_read(io_rd), .io_readdata(io_q), .io_write(io_wr), .io_writedata(io_d), .io_32(io_32), .io_wait(),
		.request(request),
		// (the held write goes in as Main's would: address 5, and address 5 the clock after, for the core's buffer pointer)
		.mgmt_address(sk_rp || sk_rp_q ? 4'd5 : ext_addr[3:0]), .mgmt_write(sk_rp || (ext_wr && sel && !sk_block)),
		.mgmt_writedata(sk_rp ? sk_wd : ext_dout), .mgmt_read(ext_rd && sel),
		.mgmt_readdata(mgmt_q)
	);
	// verilator lint_on PINCONNECTEMPTY
	assign intrq = irq;
	assign slave = drive_en[1];

	// ---- the CPU's accesses and the DMA's reads --------------------------------------------------------------------------
	function automatic logic [15:0] sw(input logic [15:0] w);
		return {w[7:0], w[15:8]};
	endfunction
	// The byte registers, measured on an FZ-35S: each is the low half of a 16-bit bus whose high half nothing drives, so the
	// odd addresses read FF (0x35000007, 0x3500001F; bytes 1 and 3 of a 32-bit read: 00FF08FF); the register at 0x3500001E
	// (the drive address) reads FF too; a 32-bit read gives the register at its address in byte 0 and the next one, at
	// address + 2, in byte 2. Writes to the odd addresses go nowhere. The data register's odd byte, 0x35000001, is the data
	// word's high byte (it read 00 with DRQ clear).
	wire         data = win || a[4:1] == 4'd0;       // (the data register: the window, or command block register 0)
	wire         wide = data && size == 4'd4;
	wire         odd = !data && (a[0] || a[4:1] == 4'd15);   // (nothing there: reads FF)
	wire         two = !data && !odd && size == 4'd4 && a[4:1] != 4'd14;   // (and the next register, at a + 2; 0x1E reads FF)
	// (a byte register read is made a clock early, as it is chosen: pre; its value is kept for the answer)
	wire         pre_go = pre && pre_a[4:1] != 4'd0 && !pre_a[0] && pre_a[4:1] != 4'd15;
	logic        dma_p, dma_w;              // a DMA access waiting for a clock the CPU leaves; it's a write
	logic [15:0] dma_d;
	wire         dma_go = dma_p && !req && !pre_go;
	assign io_rd = pre_go || (req && !we && (data || two)) || (dma_go && !dma_w);
	assign io_wr = (req && we && !odd) || (dma_go && dma_w);
	assign io_a = pre_go ? pre_a[4:1] : req && !data ? a[4:1] + {3'd0, two} : 4'd0;
	assign io_32 = req && wide;
	assign io_d = !req ? {16'h0, dma_d} : wide ? {sw(wd[15:0]), sw(wd[31:16])} :
		data ? {16'h0, sw(wd[15:0])} : {24'h0, size == 4'd1 ? wd[7:0] : size == 4'd2 ? wd[15:8] : wd[31:24]};

	logic        q_wide, q_data, q_odd, q_two, q_four;
	logic [7:0]  q_reg, q_next;             // the register at the address (read a clock early), and the next one's (FF for 0x1E)
	always_ff @(posedge clk)
	begin
		q_wide <= wide; q_data <= data; q_odd <= odd; q_two <= two; q_four <= size == 4'd4;
		if (req) q_reg <= io_q[7:0];
		ata_valid <= dma_go;
		if (rst) dma_p <= 1'b0;
		else if (ata_rd || ata_wr) begin dma_p <= 1'b1; dma_w <= ata_wr; dma_d <= ata_wd; end
		else if (dma_go) dma_p <= 1'b0;
	end
	assign q_next = q_two ? io_q[7:0] : 8'hff;
	assign rd = q_odd ? 32'hffffffff : q_wide ? {sw(io_q[15:0]), sw(io_q[31:16])} : q_data ? {2{sw(io_q[15:0])}} :
		q_four ? {q_reg, 8'hff, q_next, 8'hff} : {2{q_reg, 8'hff}};
	assign ata_d = sw(io_q[15:0]);

	// ---- the DVD-ROM drive's seek and read times (the OSD's "DVD-ROM seek time", seek_on) ---------------------------------
	// Main answers a read at once; the FZ-35S's drive first seeks, and a read that needs no seek still takes its time. With
	// seek_on, for READ(10), READ(12) and READ CD with a count, Main's answer to the first data phase, its write of
	// management address 5 (status and interrupt), is held until the drive's time from the packet's last word is up; then
	// that write goes to the IDE core. Main's writes of addresses 0-4 go through at once (the status stays BSY meanwhile,
	// and a host reads them after BSY drops); its request reads 0 while the write is held, so it does not answer again.
	//  - a read that does not go on from the last one (its start within the last read's blocks and its end not past them,
	//    or its start at the last one's end): the seek time, from a table on the distance's leading one and the bit after
	//    it, in ticks of 2^16 clocks (0.983 ms): the median of the times measured on an FZ-35S; 200 ms more when the drive
	//    was idle for 10 s
	//  - any other read (and the first after a reset): 53,248 clocks (0.799 ms), under the shortest measured 1-block read
	// An answer with ERR is never held. A command, a soft reset or a reset ends a hold; seek_on off lets a held answer go
	// at once. With seek_on off nothing is held and the controller is as without this block.
	wire         sk_cmd = io_wr && io_a == 4'd7;                     // (a command: ends anything going on)
	wire         sk_srst = io_wr && io_a == 4'd14 && io_d[2];
	wire         sk_a5 = ext_wr && sel && ext_addr[3:0] == 4'd5;    // (Main's answer)
	logic        sk_pk;                     // a PACKET command's packet is being written
	logic [2:0]  sk_wc;                     // its words so far
	logic        sk_28, sk_a8, sk_be, sk_lsat;
	logic [5:0]  sk_l3;
	logic [15:0] sk_w2, sk_w3, sk_w4;       // (the packet's words 2-4: the ATA bus's words, the first byte in bits 7:0)
	// the packet's LBA (22 bits, saturating) and count (16 bits, saturating)
	wire  [21:0] sk_lba = sk_lsat ? 22'h3fffff : {sk_l3, sk_w2[7:0], sk_w2[15:8]};
	wire         sk_csat = (sk_a8 && sk_w3 != 16'h0) || (sk_be && sk_w3[7:0] != 8'h0);
	wire  [15:0] sk_c16 = sk_a8 ? {sk_w4[7:0], sk_w4[15:8]} : {sk_w3[15:8], sk_w4[7:0]};
	wire  [15:0] sk_cnt = sk_csat ? 16'hffff : sk_c16;
	wire  [22:0] sk_end = {1'b0, sk_lba} + {7'd0, sk_cnt};
	// the last read: its start and end
	logic        sk_known;
	logic [21:0] sk_plba;
	logic [22:0] sk_pend;
	// the packet's last word, then two clocks: the distance, then the time
	logic [1:0]  sk_st;
	logic        sk_rd, sk_next, sk_neg;
	logic [21:0] sk_a;
	wire  [22:0] sk_d = {1'b0, sk_lba} - {1'b0, sk_plba};
	logic [15:0] sk_pre;                   // (a tick every 2^16 clocks, from the last read that waited)
	wire         sk_tick = &sk_pre;
	logic [8:0]  sk_hold;                   // the ticks still to wait
	logic [13:0] sk_idle;                   // the ticks since the last read's answer, up to 10173 (10 s)
	wire         sk_idl = sk_idle == 14'd10173;
	wire         sk_seek = sk_rd && sk_known && (sk_idl || !sk_next);   // (this read waits)
	logic        sk_armed;                  // a read's first answer not yet come
	logic        sk_q;
	logic        sk_min;                    // a read that needs no seek: its time is running
	wire         sk_wait = seek_on && (sk_st != 2'd0 || sk_hold != 9'd0 || sk_min);
	wire         sk_quiet = !ext_ctl[2] && !ext_ctl[1] && !ext_wr && !ext_rd && !sk_q;   // (no EXT_BUS transfer, now or a clock ago)
	assign sk_block = sk_a5 && sk_armed && sk_wait && !ext_dout[8];
	assign sk_rp = sk_held && !sk_wait && sk_quiet && !sk_cmd && !sk_srst;

	// the time for distance a (blocks), in ticks: by a's leading one (p) and the bit after it; a backward distance under 16
	// has its own entries. The median measured at the distances in the entry less a 1-block read (0.90 ms), or between
	// the measured distances on a log scale (forward 0-2: 14.3 ms ... 300,000 or more: 156.3 ms).
	logic [4:0]  sk_p;
	logic        sk_nb;
	logic [7:0]  sk_tab;
	always_comb
	begin
		sk_p = 5'd0; sk_nb = 1'b0;
		for (int i = 1; i < 22; i++) if (sk_a[i]) begin sk_p = 5'(i); sk_nb = sk_a[i - 1]; end
		case ({sk_neg && sk_p < 5'd4, sk_p, sk_nb})
			7'h00: sk_tab = 8'd15; 7'h02: sk_tab = 8'd15; 7'h03: sk_tab = 8'd16; 7'h04: sk_tab = 8'd17; 7'h05: sk_tab = 8'd17;
			7'h06: sk_tab = 8'd18; 7'h07: sk_tab = 8'd17; 7'h08: sk_tab = 8'd16; 7'h09: sk_tab = 8'd18; 7'h0a: sk_tab = 8'd19;
			7'h0b: sk_tab = 8'd20; 7'h0c: sk_tab = 8'd20; 7'h0d: sk_tab = 8'd20; 7'h0e: sk_tab = 8'd20; 7'h0f: sk_tab = 8'd20;
			7'h10: sk_tab = 8'd19; 7'h11: sk_tab = 8'd22; 7'h12: sk_tab = 8'd24; 7'h13: sk_tab = 8'd26; 7'h14: sk_tab = 8'd28;
			7'h15: sk_tab = 8'd30; 7'h16: sk_tab = 8'd34; 7'h17: sk_tab = 8'd37; 7'h18: sk_tab = 8'd43; 7'h19: sk_tab = 8'd50;
			7'h1a: sk_tab = 8'd56; 7'h1b: sk_tab = 8'd58; 7'h1c: sk_tab = 8'd59; 7'h1d: sk_tab = 8'd67; 7'h1e: sk_tab = 8'd74;
			7'h1f: sk_tab = 8'd79; 7'h20: sk_tab = 8'd90; 7'h21: sk_tab = 8'd96; 7'h22: sk_tab = 8'd117; 7'h23: sk_tab = 8'd126;
			7'h40: sk_tab = 8'd18; 7'h42: sk_tab = 8'd23; 7'h43: sk_tab = 8'd22; 7'h44: sk_tab = 8'd20; 7'h45: sk_tab = 8'd19;
			7'h46: sk_tab = 8'd18; 7'h47: sk_tab = 8'd17;
			default: sk_tab = 8'd159;
		endcase
	end

	// a packet word: the k-th of this write (16-bit: one; 32-bit: two)
	wire         sk_w = sk_pk && sk_drq && io_wr && io_a == 4'd0;
	function automatic logic sk_at(input logic [2:0] wc, input logic w32, input logic [2:0] k);
		return wc == k || (w32 && wc + 3'd1 == k);
	endfunction
	wire  [15:0] sk_v1 = sk_wc == 3'd1 ? io_d[15:0] : io_d[31:16];
	wire  [15:0] sk_v2 = sk_wc == 3'd2 ? io_d[15:0] : io_d[31:16];
	wire  [15:0] sk_v3 = sk_wc == 3'd3 ? io_d[15:0] : io_d[31:16];
	wire  [15:0] sk_v4 = sk_wc == 3'd4 ? io_d[15:0] : io_d[31:16];

	always_ff @(posedge clk)
	begin
		sk_q <= ext_ctl[2] || ext_ctl[1] || ext_wr || ext_rd;
		sk_rp_q <= sk_rp;
		sk_pre <= sk_pre + 16'd1;
		if (sk_tick && !sk_idl) sk_idle <= sk_idle + 14'd1;
		if (sk_tick && sk_hold != 9'd0) sk_hold <= sk_hold - 9'd1;

		// the packet
		if (sk_w)
		begin
			sk_wc <= sk_wc + (io_32 ? 3'd2 : 3'd1);
			if (sk_wc == 3'd0) begin sk_28 <= io_d[7:0] == 8'h28; sk_a8 <= io_d[7:0] == 8'ha8; sk_be <= io_d[7:0] == 8'hbe; end
			if (sk_at(sk_wc, io_32, 3'd1)) begin sk_lsat <= sk_v1[7:0] != 8'h0 || sk_v1[15:14] != 2'd0; sk_l3 <= sk_v1[13:8]; end
			if (sk_at(sk_wc, io_32, 3'd2)) sk_w2 <= sk_v2;
			if (sk_at(sk_wc, io_32, 3'd3)) sk_w3 <= sk_v3;
			if (sk_at(sk_wc, io_32, 3'd4)) sk_w4 <= sk_v4;
		end
		if (sk_pk && request == 3'b101)        // (the packet is in: the IDE core asks Main to take it)
		begin
			sk_pk <= 1'b0; sk_armed <= 1'b1; sk_st <= 2'd1;
		end

		// the distance, then the time
		if (sk_st == 2'd1)
		begin
			sk_rd <= (sk_28 || sk_a8 || sk_be) && sk_cnt != 16'd0;
			sk_next <= (sk_lba >= sk_plba && sk_end <= sk_pend) || {1'b0, sk_lba} == sk_pend;
			sk_neg <= sk_d[22];
			sk_a <= sk_d[22] ? 22'd0 - sk_d[21:0] : sk_d[21:0];
			sk_st <= 2'd2;
		end
		if (sk_st == 2'd2)
		begin
			sk_hold <= sk_seek ? {1'b0, sk_tab} + (sk_idl ? 9'd203 : 9'd0) : 9'd0;
			sk_min <= sk_rd && !sk_seek;
			if (sk_rd) sk_pre <= 16'd0;    // (the ticks from here; a packet that is no read leaves them alone)
			sk_st <= 2'd0;
		end
		if (sk_min && sk_pre[15] && sk_pre[14] && sk_pre[12]) sk_min <= 1'b0;    // (0xD000 clocks: 0.799 ms)

		// Main's answer: the read's first one is held while the time runs (an answer with ERR never is). (Main cannot answer
		// within the two clocks of sk_st: it reads the packet over the EXT_BUS first.)
		if (sk_a5 && sk_armed)
		begin
			sk_armed <= 1'b0;
			if (sk_rd && !ext_dout[8]) begin sk_known <= 1'b1; sk_plba <= sk_lba; sk_pend <= sk_end; sk_idle <= 14'd0; end
			if (sk_block) begin sk_held <= 1'b1; sk_wd <= ext_dout; end
		end
		if (sk_rp) begin sk_held <= 1'b0; sk_idle <= 14'd0; end

		// a command, a soft reset or a reset ends it all
		if (sk_cmd || sk_srst || rst)
		begin
			sk_pk <= sk_cmd && io_d[7:0] == 8'ha0 && !rst; sk_wc <= 3'd0;
			sk_armed <= 1'b0; sk_held <= 1'b0; sk_st <= 2'd0; sk_hold <= 9'd0; sk_min <= 1'b0;
		end
		if (rst) begin sk_known <= 1'b0; sk_idle <= 14'd0; end
	end

`ifdef VERILATOR
	// (the bench, +idelog: every access, a read's word in its answer clock)
	logic       lg_rd, lg_win;
	logic [4:0] lg_a;
	logic [3:0] lg_sz;
	logic [5:0] lg_cnt;
	logic [63:0] lg_clk, lg_from, lg_to;    // (the clock count from the reset's end; +idefrom=N / +ideto=M: the log from N to M)
	logic       lg_irq;
	logic [2:0] lg_req;
	initial
	begin
		lg_from = 64'd0; lg_to = ~64'd0;
		if (!$value$plusargs("idefrom=%d", lg_from)) lg_from = 64'd0;
		if (!$value$plusargs("ideto=%d", lg_to)) lg_to = ~64'd0;
	end
	wire        idelog = $test$plusargs("idelog") && lg_clk >= lg_from && lg_clk < lg_to;
	always_ff @(posedge clk)
	begin
		lg_clk <= rst ? 64'd0 : lg_clk + 64'd1;
		lg_rd <= req && !we; lg_a <= a; lg_sz <= size; lg_win <= win; lg_cnt <= ide.io_cnt[5:0];
		lg_irq <= irq; lg_req <= request;
		if (idelog && req && we) $display("M2X %0d w %s%02x/%0d %08x (st %02x cnt %0d)", lg_clk, win ? "W" : "", a, size, wd, ide.status, ide.io_cnt);
		if (idelog && lg_rd) $display("M2X %0d r %s%02x/%0d %08x (cnt %0d)", lg_clk, lg_win ? "W" : "", lg_a, lg_sz, rd, lg_cnt);
		if (idelog && irq != lg_irq) $display("M2X %0d irq %0d", lg_clk, irq);
		if (idelog && request != lg_req) $display("M2X %0d request %0d", lg_clk, request);	end
	// (accesses the driver isn't known to make, the first of each kind)
	logic [3:0] seen;
	always_ff @(posedge clk)
		if (rst) seen <= 4'h0;
		else if (req)
		begin
			if (data && size != 4'd2 && size != 4'd4 && !seen[0]) begin $display("M2X: a %0d-byte access to the IDE data register", size); seen[0] <= 1'b1; end
			if (wide && ide.io_cnt[0] && !seen[1]) begin $display("M2X: a 32-bit data access at an odd word"); seen[1] <= 1'b1; end
			if (!data && size != 4'd1 && !seen[2]) begin $display("M2X: a %0d-byte access to IDE register %0d", size, a[4:1]); seen[2] <= 1'b1; end
			if (!data && a[0] && !seen[3]) begin $display("M2X: an IDE register at an odd address (%02x)", a); seen[3] <= 1'b1; end
		end
	// (+seeklog: each packet, its time, Main's answer, the interrupt and the first status read without BSY after it)
	logic sk_lg_bsy;
	wire  sk_log = $test$plusargs("seeklog");
	always_ff @(posedge clk)
	begin
		if (sk_log && sk_pk && request == 3'b101) begin $display("SEEK %0d pkt", lg_clk); sk_lg_bsy <= 1'b1; end
		if (sk_log && sk_st == 2'd2)
			$display("SEEK %0d calc op %0d lba %0d cnt %0d rd %0d known %0d next %0d idle %0d a %0d neg %0d tab %0d", lg_clk,
				{sk_28, sk_a8, sk_be}, sk_lba, sk_cnt, sk_rd, sk_known, sk_next, sk_idl, sk_a, sk_neg, sk_tab);
		if (sk_log && sk_st == 2'd0 && $past(sk_st) == 2'd2) $display("SEEK %0d hold %0d min %0d on %0d", lg_clk, sk_hold, sk_min, seek_on);
		if (sk_log && sk_a5 && sk_armed) $display("SEEK %0d answer %04x %s", lg_clk, ext_dout, sk_block ? "held" : "passed");
		if (sk_log && sk_rp) $display("SEEK %0d replay", lg_clk);
		if (sk_log && irq && !lg_irq) $display("SEEK %0d irq", lg_clk);
		if (sk_log && sk_lg_bsy && lg_rd && !lg_win && (lg_a[4:1] == 4'd7 || lg_a[4:1] == 4'd14) && !rd[31])
		begin
			$display("SEEK %0d notbsy %02x", lg_clk, rd[31:24]); sk_lg_bsy <= 1'b0;
		end
	end
`endif
endmodule
`endif
