// (the console build's only, M2_CONSOLE: files.qip lists it for every build)
`ifdef M2_CONSOLE
// dpram: a dual-port block RAM, both ports reading and writing on one clock, each read a clock after its address (a write
// shows its own data). For rtl/ide.v (dpram #(12,16): 4,096 words of 16 bits), as the module of that name it is written for.
//
//  This program is free software; you can redistribute it and/or modify it under the terms of the GNU General Public License
//  as published by the Free Software Foundation; either version 3 of the License, or (at your option) any later version.
module dpram #(
	parameter AW = 8,
	parameter DW = 8
) (
	input               clock,

	input      [AW-1:0] address_a,
	input      [DW-1:0] data_a,
	input               wren_a,
	output reg [DW-1:0] q_a,

	input      [AW-1:0] address_b,
	input      [DW-1:0] data_b,
	input               wren_b,
	output reg [DW-1:0] q_b
);
	reg [DW-1:0] ram [0:(1 << AW) - 1];

	always @(posedge clock)
		if (wren_a) begin ram[address_a] <= data_a; q_a <= data_a; end
		else q_a <= ram[address_a];

	always @(posedge clock)
		if (wren_b) begin ram[address_b] <= data_b; q_b <= data_b; end
		else q_b <= ram[address_b];
endmodule
`endif
