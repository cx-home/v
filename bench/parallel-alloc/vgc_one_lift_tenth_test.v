// vgc_one_lift_tenth_test.v — one allocating thread whose collections cost over a tenth of its
// time raises its headroom until they read under a tenth, bounded by a tenth of the heap's own
// footprint (https://github.com/cx-home/cx-core-code/issues/417,
// DESIGN-417: the 10/10 rule).
//
// The store's journal append row (one appending thread, a ~3 MB live set, fast allocation that
// keeps little) ran its collections at a quarter to a third of its wall against the wall at
// VGC_NEXT_GC_MB=512 (where it barely collects). This shape reads the same on b0a9558f15 (dev1:
// 364-372 permille over the 512 wall, 782 collections at the lift's 2 MB, peak 8.8 MB). On a heap
// this small the two numbers of DESIGN-417's first test (a tenth of the time AND a tenth more
// memory) cannot both hold (vgc-pace-a 18:11, design-vgc-a 18:11 ET 12-11); the test asserts
// what the rule promises (design-vgc-a's amended (a)-(e)):
//   (a) the bound: at most a tenth over its base, the process's resident size read once
//       (vgc_one_lift_tenth_rule_test.v, vgc_one_lift_tenth_selftest);
//   (b) peak resident size with the rule on (VGC_ONE_LIFT_TENTH=1) <= 1.10 x with it off;
//   (c) fewer collections with the rule on than off (the collector's share lower);
//   (d) the lifted state follows the readings from either start (vgc_one_lift_history_test.v);
//   (e) a cheap program (collections under a fiftieth of its time) collects the same with the
//       rule on as off: it never lifts.
// Medians of three interleaved rounds; counts and resident sizes, so an untimed box reads them;
// the wall over the 512 arm is printed for both arms.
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
const t_cheap_n = 200_000 // the cheap program: 128-byte objects with ~4 us of work between them

fn child_cheap() {
	mut live := [][]u64{cap: t_live_bytes / t_block_bytes}
	for i in 0 .. t_live_bytes / t_block_bytes {
		live << []u64{len: t_block_bytes / 8, init: u64(index + i)}
	}
	mut ring := [][]u64{len: 256}
	mut acc := u64(0)
	for i in 0 .. t_cheap_n {
		b := []u64{len: t_churn_words, init: u64(index + i)}
		ring[i & 255] = b
		mut x := u64(i) | 1
		for _ in 0 .. 4000 {
			x = x * 6364136223846793005 + 1442695040888963407
		}
		acc += x + b[3]
	}
	println('CHILD cheap wall_us=0 cycles=${gc_cycles()} heap_kb=${gc_memory_use() / 1024} kept=${live.len} acc=${acc} ring=${ring.len}')
}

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
	r := os.execute('${env} /usr/bin/time -l ${os.quoted_path(exe)} 2>&1')
	assert r.exit_code == 0, r.output
	assert r.output.contains(' wall_us='), r.output
	wall := r.output.all_after(' wall_us=').all_before(' ').u64()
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

fn test_one_thread_lift_spends_a_tenth_of_the_process_on_fewer_collections() {
	if os.getenv('VGC_OLT_CHILD') == '1' {
		child()
		return
	}
	if os.getenv('VGC_OLT_CHILD') != '' {
		return
	}
	mut ship_w := []u64{}
	mut base_w := []u64{}
	mut off_w := []u64{}
	mut ship_r := []u64{}
	mut off_r := []u64{}
	mut ship_c := []u64{}
	mut off_c := []u64{}
	for _ in 0 .. t_rounds {
		s := run_arm('VGC_OLT_CHILD=1 VGC_ONE_LIFT_TENTH=1')
		b := run_arm('VGC_OLT_CHILD=1 VGC_NEXT_GC_MB=512')
		o := run_arm('VGC_OLT_CHILD=1 VGC_ONE_LIFT_TENTH=0')
		ship_w << s.wall_us
		base_w << b.wall_us
		off_w << o.wall_us
		ship_r << s.rss_kb
		off_r << o.rss_kb
		ship_c << s.cycles
		off_c << o.cycles
	}
	sw := median(ship_w)
	bw := median(base_w)
	ow := median(off_w)
	sr := median(ship_r)
	or_ := median(off_r)
	sc := median(ship_c)
	oc := median(off_c)
	over_pm := if sw > bw { (sw - bw) * 1000 / bw } else { u64(0) }
	off_pm := if ow > bw { (ow - bw) * 1000 / bw } else { u64(0) }
	println('ONE_LIFT_TENTH cycles rule=${sc} off=${oc}; peak RSS rule=${sr} KB off=${or_} KB; wall over the 512 arm: rule=${over_pm} permille off=${off_pm} permille (512 arm ${bw} us)')
	assert sc < oc, '(c) ${sc} collections with the rule against ${oc} off: the lift spent nothing'
	assert sr * 100 <= or_ * 110, '(b) peak ${sr} KB is over 1.10 x the rule-off peak ${or_} KB'
}

fn test_a_cheap_program_never_lifts() {
	if os.getenv('VGC_OLT_CHILD') == 'cheap' {
		child_cheap()
		return
	}
	if os.getenv('VGC_OLT_CHILD') != '' {
		return
	}
	on := run_arm('VGC_OLT_CHILD=cheap VGC_ONE_LIFT_TENTH=1')
	off := run_arm('VGC_OLT_CHILD=cheap VGC_ONE_LIFT_TENTH=0')
	println('ONE_LIFT_TENTH_CHEAP cycles rule=${on.cycles} off=${off.cycles}; peak RSS rule=${on.rss_kb} KB off=${off.rss_kb} KB')
	assert off.cycles >= 8, 'the cheap program collected only ${off.cycles} times'
	assert on.cycles + 1 >= off.cycles && on.cycles <= off.cycles + 1, '(e) the cheap program collected ${on.cycles} times with the rule against ${off.cycles} off'
}
