// vgc_one_lift_tenth_test.v — one allocating thread whose collections cost over a tenth of its
// time raises its headroom until they read under a tenth, bounded by a tenth of the heap's own
// footprint (https://github.com/cx-home/cx-core-code/issues/417,
// DESIGN-417: the 10/10 rule).
//
// The store's journal append row (one appending thread, a ~3 MB live set, fast allocation that
// keeps little) ran its collections at a quarter to a third of its wall against the wall at
// VGC_NEXT_GC_MB=512 (where it barely collects). This shape reads the same on b0a9558f15 (dev1:
// 364-372 permille over the 512 wall, 782 collections, 779 of them at the lift's 2 MB, heap
// ~5.9 MB of spans + 2.2 MB of pool, peak 8.8 MB). A bound of a tenth of the heap (~0.8 MB) cannot
// bring 2 MB of headroom to a tenth of the time (that needs ~3.7x the interval, ~1.6x the heap);
// the rule spends its tenth and the collections fall by the interval it buys.
// Bars (medians of three interleaved rounds; counts, not times, so an untimed box reads them):
//   - the rule's bound (vgc_one_lift_tenth_rule_test.v, vgc_one_lift_tenth_selftest): the lift + a tenth of the heap read without
//     the raised headroom (no ratchet); two readings over a tenth lift, one under a fiftieth ends;
//   - collections with the rule on (VGC_ONE_LIFT_TENTH=1; off by default, see its doc) <= 0.85 x
//     with it off (~0.71 expected);
//   - the heap's footprint (gc_memory_use at the end) with the rule <= 1.10 x with it off; the
//     peak resident size of both arms is printed.
// The wall over the 512 arm is printed for both arms; the issue's bar is the store row on pbm1.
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
	println('CHILD wall_us=${(t1 - t0) / 1000} cycles=${gc_cycles()} heap_kb=${gc_memory_use() / 1024} kept=${kept} acc=${acc} ring=${ring.len}')
}

struct Arm {
	wall_us u64
	rss_kb  u64
	cycles  u64
	heap_kb u64
}

fn run_arm(env string) Arm {
	exe := os.executable()
	// /usr/bin/time -l: the child's maximum resident set size (bytes on macOS)
	r := os.execute('${env} VGC_OLT_CHILD=1 /usr/bin/time -l ${os.quoted_path(exe)} 2>&1')
	assert r.exit_code == 0, r.output
	assert r.output.contains('CHILD wall_us='), r.output
	wall := r.output.all_after('CHILD wall_us=').all_before(' ').u64()
	cycles := r.output.all_after(' cycles=').all_before(' ').u64()
	heap := r.output.all_after(' heap_kb=').all_before(' ').u64()
	mut rss := u64(0)
	for line in r.output.split_into_lines() {
		if line.contains('maximum resident set size') {
			rss = line.trim_space().all_before(' ').u64() / 1024
		}
	}
	return Arm{wall, rss, cycles, heap}
}

fn median(a []u64) u64 {
	mut s := a.clone()
	s.sort()
	return s[s.len / 2]
}

fn test_one_thread_lift_spends_a_tenth_of_the_heap_on_fewer_collections() {
	if os.getenv('VGC_OLT_CHILD') == '1' {
		child()
		return
	}
	mut ship_w := []u64{}
	mut base_w := []u64{}
	mut off_w := []u64{}
	mut ship_r := []u64{}
	mut off_r := []u64{}
	mut ship_c := []u64{}
	mut off_c := []u64{}
	mut ship_h := []u64{}
	mut off_h := []u64{}
	for _ in 0 .. t_rounds {
		s := run_arm('VGC_ONE_LIFT_TENTH=1')
		b := run_arm('VGC_NEXT_GC_MB=512')
		o := run_arm('VGC_ONE_LIFT_TENTH=0')
		ship_w << s.wall_us
		base_w << b.wall_us
		off_w << o.wall_us
		ship_r << s.rss_kb
		off_r << o.rss_kb
		ship_c << s.cycles
		off_c << o.cycles
		ship_h << s.heap_kb
		off_h << o.heap_kb
	}
	sw := median(ship_w)
	bw := median(base_w)
	ow := median(off_w)
	sc := median(ship_c)
	oc := median(off_c)
	sh := median(ship_h)
	oh := median(off_h)
	over_pm := if sw > bw { (sw - bw) * 1000 / bw } else { u64(0) }
	off_pm := if ow > bw { (ow - bw) * 1000 / bw } else { u64(0) }
	println('ONE_LIFT_TENTH cycles rule=${sc} off=${oc}; heap rule=${sh} KB off=${oh} KB; peak RSS rule=${median(ship_r)} KB off=${median(off_r)} KB; wall over the 512 arm: rule=${over_pm} permille off=${off_pm} permille (512 arm ${bw} us)')
	assert sc * 100 <= oc * 85, '${sc} collections with the rule against ${oc} off: the lift spent no headroom'
	assert sh * 100 <= oh * 110, 'heap ${sh} KB is over 1.10 x the rule-off heap ${oh} KB'
}
