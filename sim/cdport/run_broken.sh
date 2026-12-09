#!/bin/bash
# run_broken.sh: the bench must FAIL on a port or a link with a fault put in (copies of the RTL, sed-mutated).
# Each line: caught, or NOT CAUGHT. In WSL: LOG=... ISO=... bash sim/cdport/run_broken.sh (LOG, ISO: as for run.sh)
export LOG=${LOG:?LOG: the M2_LCCD_LOG lines of a boot from MAME (of fptest)}
export ISO=${ISO:?ISO: the disc of that boot}
R=$(cd "$(dirname "$0")/../.." && pwd)
W=${W:-$HOME/m2build/cdport_broken}
try() {
  name=$1; file=$2; from=$3; to=$4
  mkdir -p "$W/src"
  cp "$R/rtl/m2_cdport.sv" "$R/rtl/m2_hlink.sv" "$R/rtl/m2_cde.sv" "$W/src/"
  grep -q -- "$from" "$W/src/$file" || { echo "$name: pattern not found"; return; }
  sed -i "s#$from#$to#" "$W/src/$file"
  cmp -s "$W/src/$file" "$R/rtl/$file" && { echo "$name: the fault didn't go in"; return; }
  out=$(B="$W/build" CDE_SV="$W/src/m2_cde.sv" CDPORT_SV="$W/src/m2_cdport.sv" HLINK_SV="$W/src/m2_hlink.sv" bash "$R/sim/cdport/run.sh" 2>&1); rc=$?
  echo "$name: $( [ $rc -ne 0 ] && echo caught || echo NOT CAUGHT ) ($(echo "$out" | grep -m1 -E "FAIL|Error" | cut -c1-100))"
}
try link_does_not_wait_for_the_port m2_hlink.sv 'S_CD: if (!cd_v \&\& !cd_busy) st <= S_IDLE;' 'S_CD: st <= S_IDLE;'
try event_count_not_written m2_hlink.sv 'S_EV: if (m_taken) begin ev_taken <= 1.b1; st <= S_EVN;' 'S_EV: if (m_taken) begin ev_taken <= 1'"'"'b1; st <= S_IDLE;'
try disc_bit_ignored m2_hlink.sv 'disc <= m_dout\[16\]; synced' 'disc <= 1'"'"'b0; synced'
try channel_does_not_move_on m2_cdport.sv 'cpad <= npad; ccnt <= ncnt;' 'ccnt <= ncnt;'
try no_status_interrupt m2_cdport.sv 'if (s_last) begin i_sts <= 1.b1; sts_ok <= 1.b0; end' 'if (s_last) sts_ok <= 1'"'"'b0;'
try always_slot_0 m2_cdport.sv 'SLOT_BASE + 29.({b_slot, 9.h000})' 'SLOT_BASE'
try tick_without_its_number m2_cdport.sv 'pd = {2.d1, 1.b0, tid};' 'pd = {2'"'"'d1, 9'"'"'d0};'
try write_past_the_count m2_cdport.sv 'wire         x_write = x_pos < x_len;' 'wire         x_write = 1'"'"'b1;'
try last_word_not_written m2_cdport.sv 'if (x_write || w_be != 8.h0) w_full <= 1.b1;' ';'
try block_ends_8_bytes_early m2_cdport.sv 'if (x_pos == BLK - 12.d1)' 'if (x_pos == BLK - 12'"'"'d9)'
try chain_ignores_forever m2_cdport.sv 'if ((cntl \& C_FOREVER) == 32.h0) cntl <= cntl \& ~C_NEXT;' 'cntl <= cntl \& ~C_NEXT;'
try port_always_idle m2_cdport.sv 'wire         idle = hl_idle \&\& !ev_v \&\& !cd_busy \&\& !cd_v \&\& !tick_pend \&\& !p2_v;' 'wire         idle = 1'"'"'b1;'
try state_never_updated m2_cdport.sv 'f_cnt <= 20.d0; d_state <= cd_w\[47:40\];' 'f_cnt <= 20'"'"'d0;'
try blocks_back_to_back m2_cdport.sv 'b_gap <= period - {2.b00, period\[19:2\]};' ';'
# Not seen by the bench (tried):
# - a fill of the host's while the CPU still reads one the port made ("if (s_act && !l_fill)"): the bench's CPU reads
#   a fill at once, so the two never meet;
# - the idle test at a state query's second byte alone, and the port's own "no event waits" in its idle: another test
#   of the same thing still holds (the first byte's, the link's);
try idle_without_the_hosts_count m2_hlink.sv 'head == tail \&\& ev_ack == evn \&\& !ev_v' 'head == tail \&\& !ev_v'
# (not a fault the bench can see, by design: the FIFO is emptied both by the CPU's "FIFO empty" word and by a fill's
# first entry; either alone is enough)
