// sync_fix: a copy of the module of that name in sys/sys_top.v (the MiSTer framework; sys_top.v itself can't be built in the
// bench), for sys/arcade_video.v in sim/p480's TB_SYS builds. Keep it the same as sys_top.v's.
module sync_fix
(
	input clk,

	input sync_in,
	output sync_out
);

assign sync_out = sync_in ^ pol;

reg pol;
always @(posedge clk) begin
	reg [31:0] cnt;
	reg s1,s2;

	s1 <= sync_in;
	s2 <= s1;
	cnt <= s2 ? (cnt - 1) : (cnt + 1);

	if(~s2 & s1) begin
		cnt <= 0;
		pol <= cnt[31];
	end
end

endmodule
