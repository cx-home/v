// vgc_one_lift_tenth_test.v — one allocating thread whose collections cost over a tenth of its
// time raises its headroom until they read under a tenth, bounded by a tenth of the heap's own
// footprint (https://github.com/cx-home/cx-core-code/issues/417,
// DESIGN-417: the 10/10 rule).
//
// The store's journal append row (one appending thread, a ~3 MB live set, fast allocation that
// keeps little) ran its collections at well over a tenth of its wall: as shipped against the
// wall at VGC_NEXT_GC_MB=512 (where it barely collects). The one-thread lift existed, but under
// 32 MB of marked its bound was the quarter it lifts from, so it did nothing there.
// Bars (medians of three interleaved rounds):
//   - (wall as shipped - wall at VGC_NEXT_GC_MB=512) / wall at 512 <= 0.10;
//   - peak resident size as shipped <= 1.10 x the peak with the rule off (VGC_ONE_LIFT_TENTH=0).
//
// Run: ./v test bench/parallel-alloc/vgc_one_lift_tenth_test.v
module main

import os
import time

const t_live_bytes = 3 * 1024 * 1024
const t_block_bytes = 256
const t_churn_words = 16 // 128-byte objects
const t_churn_n = 12_000_000
const t_rounds = 3

fn child() {
	mut live := [][]u64{cap: t_live_bytes / t_block_bytes}
	for i in 0 .. t_live_bytes / t_block_bytes {
		live << []u64{len: t_block_bytes / 8, init: u64(index + i)}
	}
	mut ring := [][]u64{len: 256}
	mut acc := u64(0)
	t0 := time.sys_mono_now()
	for i in 0 .. t_churn_n {
		b := []u64{len: t_churn_words, init: u64(index + i)}
		acc += b[3]
		ring[i & 255] = b
	}
	t1 := time.sys_mono_now()
	mut kept := u64(0)
	for blk in live {
		kept += blk[1] & 1
	}
	println('CHILD wall_us=${(t1 - t0) / 1000} cycles=${gc_cycles()} kept=${kept} acc=${acc} ring=${ring.len}')
}

struct Arm {
	wall_us u64
	rss_kb  u64
	cycles  u64
}

fn run_arm(env string) Arm {
	exe := os.executable()
	// /usr/bin/time -l: the child's maximum resident set size (bytes on macOS)
	r := os.execute('${env} VGC_OLT_CHILD=1 /usr/bin/time -l ${os.quoted_path(exe)} 2>&1')
	assert r.exit_code == 0, r.output
	assert r.output.contains('CHILD wall_us='), r.output
	wall := r.output.all_after('CHILD wall_us=').all_before(' ').u64()
	cycles := r.output.all_after(' cycles=').all_before(' ').u64()
	mut rss := u64(0)
	for line in r.output.split_into_lines() {
		if line.contains('maximum resident set size') {
			rss = line.trim_space().all_before(' ').u64() / 1024
		}
	}
	return Arm{wall, rss, cycles}
}

fn median(a []u64) u64 {
	mut s := a.clone()
	s.sort()
	return s[s.len / 2]
}

fn test_one_thread_collections_read_under_a_tenth_for_at_most_a_tenth_more_memory() {
	if os.getenv('VGC_OLT_CHILD') == '1' {
		child()
		return
	}
	mut ship_w := []u64{}
	mut base_w := []u64{}
	mut ship_r := []u64{}
	mut off_r := []u64{}
	mut ship_c := []u64{}
	mut off_c := []u64{}
	for _ in 0 .. t_rounds {
		s := run_arm('')
		b := run_arm('VGC_NEXT_GC_MB=512')
		o := run_arm('VGC_ONE_LIFT_TENTH=0')
		ship_w << s.wall_us
		base_w << b.wall_us
		ship_r << s.rss_kb
		off_r << o.rss_kb
		ship_c << s.cycles
		off_c << o.cycles
	}
	sw := median(ship_w)
	bw := median(base_w)
	sr := median(ship_r)
	or_ := median(off_r)
	over_pm := if sw > bw { (sw - bw) * 1000 / bw } else { u64(0) }
	println('ONE_LIFT_TENTH wall shipped=${sw} us at512=${bw} us over=${over_pm} permille; peak shipped=${sr} KB rule-off=${or_} KB; cycles shipped=${median(ship_c)} rule-off=${median(off_c)}')
	assert over_pm <= 100, 'collections cost ${over_pm} permille of the mutator wall (over a tenth)'
	assert sr * 100 <= or_ * 110, 'peak ${sr} KB is over 1.10 x the rule-off peak ${or_} KB'
}
