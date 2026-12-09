#!/bin/bash
# run_broken.sh: the test must FAIL on drives with a fault put in (copies of the sources, sed-mutated; each in its own
# folder under B, default ~/m2build/hostd_cd_broken)
R=${R:-$(cd "$(dirname "$0")/../../.." && pwd)}
B=${B:-$HOME/m2build/hostd_cd_broken}
LOG=${LOG:?LOG: the M2_LCCD_LOG lines of a boot from MAME}
ISO=${ISO:?ISO: the disc of that boot}
try() {
  name=$1; file=$2; from=$3; to=$4; W=$B/$name
  mkdir -p "$W/src" "$W/test"
  cp $R/hps/m2hostd/src/* "$W/src/"; cp $R/hps/m2hostd/test/tb_cd.cpp "$W/test/"
  grep -q -- "$from" "$W/src/$file" || { echo "$name: pattern not found"; return; }
  sed -i "s|$from|$to|" "$W/src/$file"
  g++ -std=c++17 -O2 -w -I"$W/src" -o "$W/tb" "$W/test/tb_cd.cpp" "$W/src/m2hostd_core.cpp" || { echo "$name: build failed"; return; }
  timeout 300 "$W/tb" "$LOG" "$ISO" > "$W/out.txt" 2>&1; rc=$?
  echo "$name: $( [ $rc -ne 0 ] && echo caught || echo NOT CAUGHT ) ($(grep -m1 FAIL "$W/out.txt" | cut -c1-90))"
}
try packets_one_by_one m2lccd.h 'while (!m_pending.empty() \&\& (fifo.size()' 'while (false \&\& (fifo.size()'
try no_pause_at_leadout m2lccd.h 'if (++m_frame >= m_host.track_start(0xaa) + LEADIN_FRAMES)' 'if (++m_frame == 0)'
try frame_not_counted m2lccd.h 'if (++m_frame >=' 'if (m_frame >='
try wrong_sector m2lccd.h 'm_host.read_data(m_frame - LEADIN_FRAMES' 'm_host.read_data(m_frame + 1 - LEADIN_FRAMES'
try status_before_block m2hostd_core.cpp '			h_.raw(w);' '			h_.q_.insert(h_.q_.begin(), { 0, 0, 0, false, 2, w });'
try last_flag_missing m2hostd_core.cpp 'if (o + n == bytes.size()) w' 'if (o + n == bytes.size() \&\& bytes.size() != 2) w'
try timer_double m2hostd_core.cpp 'uint64_t(FRAME_1X) \* 75 / hz' '2 * uint64_t(FRAME_1X) * 75 / hz'
try slot_reused m2hostd_core.cpp 'slot_next_ = uint8_t((s + 1) % SLOT_N);' 'slot_next_ = 0;'
# the seek time and the retry guard
try no_seek_time m2lccd.h 'm_seek_us = (d == 1) ? 0 : seek_us(d ? d : -1);' 'm_seek_us = 0;'
try distance_reversed m2lccd.h 'const int64_t d = int64_t(m_frame) - from + 1;' 'const int64_t d = from - int64_t(m_frame) + 1;'
try table_point_off m2lccd.h '8390, 10390, 17700, 13020' '8390, 10390, 27700, 13020'
try no_retry_guard m2lccd.h 'm_seek_retry = m_retry_us \&\& !playing' 'm_seek_retry = false \&\& !playing'
try guard_window_wider m2lccd.h 'd >= -32 \&\& d <= -2 \&\& m_seek_pause_us' 'd >= -64 \&\& d <= -2 \&\& m_seek_pause_us'
try guard_no_300ms_bound m2lccd.h 'm_seek_pause_us < 300000 \&\&' 'true \&\&'
try guard_no_10ms_floor m2lccd.h 'm_seek_pause_us >= 10000)' 'true)'
try overrun_not_noted m2lccd.h 'm_overrun = true;' 'm_overrun = false;'
try hold_not_kept m2lccd.h 'else if (pending \&\& m_seeked' 'else if (false \&\& m_seeked'
# Fast (the host's set_cd_fast)
try fast_from_block0 m2lccd.h 'm_frame - m_play_from >= FAST_AFTER' 'm_frame - m_play_from >= 0'
try fast_at_1x m2lccd.h 'm_fast \&\& m_speed > 1 \&\&' 'm_fast \&\&'
try fast_a_block_late m2lccd.h 'm_frame - m_play_from == FAST_AFTER)' 'm_frame - m_play_from == FAST_AFTER + 1)'
try fast_never_set m2lccd.h 'else if (m_fast \&\& m_speed > 1' 'else if (false \&\& m_speed > 1'
try fast_rate_off m2lccd.h 'FAST_HZ = 750' 'FAST_HZ = 600'
try fast_after_96 m2lccd.h 'FAST_AFTER = 128' 'FAST_AFTER = 96'
try fast_by_default m2lccd.h 'bool        m_fast = false;' 'bool        m_fast = true;'
try fast_ignored m2hostd_core.h 'cd_.m_fast = on;' 'cd_.m_fast = false;'
