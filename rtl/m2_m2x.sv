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
	output logic [15:0] ext_out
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
	// verilator lint_off PINCONNECTEMPTY
	hps_ext hps_ext
	(
		.clk_sys(clk), .EXT_BUS(bus),
		.ext_din(sel ? mgmt_q : 16'h0), .ext_dout(ext_dout), .ext_addr(ext_addr), .ext_rd(ext_rd), .ext_wr(ext_wr),
		.cdda_req(1'b0), .cdda_wr(), .cdda_dout(),
		.ext_midi(), .ext_req({5'd0, request}), .ext_hotswap(2'b00)
	);
	// verilator lint_on PINCONNECTEMPTY

	// ---- the IDE core ---------------------------------------------------------------------------------------------------
	logic [3:0]  io_a;
	logic        io_rd, io_wr, io_32;
	logic [31:0] io_d, io_q;
	logic        irq;
	// verilator lint_off PINCONNECTEMPTY
	ide ide
	(
		.clk(clk), .rst_n(!rst),
		.irq(irq), .drq(), .use_fast(1'b0), .no_data(), .drive_en(drive_en),
		.io_address(io_a), .io_read(io_rd), .io_readdata(io_q), .io_write(io_wr), .io_writedata(io_d), .io_32(io_32), .io_wait(),
		.request(request),
		.mgmt_address(ext_addr[3:0]), .mgmt_write(ext_wr && sel), .mgmt_writedata(ext_dout), .mgmt_read(ext_rd && sel),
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
`endif
endmodule
`endif
