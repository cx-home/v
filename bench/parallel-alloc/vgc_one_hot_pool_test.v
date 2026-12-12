// vgc_one_hot_pool_test.v — https://github.com/cx-home/v/issues/125: a hot one-thread stop
// takes the pool, and pacing does not move.
//
// One allocating thread over a ~4 MB live set whose collections cost over a tenth of its
// time marked every collection on ONE marker: the stop's work (a mark well under 1 ms)
// stays under half the pool's 5 ms line, so vgc_stop_weighed_cpus never opened the box's
// free CPUs to it. The store's journal append row is that program (4.5-5 MB live, a 592 us
// mark in a 676 us collection every 2.1 MB, 275 of 275 collections on one marker at 96,000
// records: 451.3 ms against 268.5 at a 512 MB goal on pbm1; four markers on every
// collection 355.8 ms at the same peak).
//
// Shape: the child holds a 4 MB live set (96-byte nodes behind one array: a wide mark) and
// allocates churn of 96-byte transients on one thread, with `work` rounds of arithmetic
// between allocations. It is run with VGC_GCTRACE=2 and read from the trace: the summary
// line of each collection (marked, goal, headroom) and its phase line (markers).
// Bars:
//   (a) the premise, VGC_ONE_HOT_POOL=0 (as before): every collection of the expensive
//       child (work 0) runs on one marker — its mark is under the weigh's half line.
//   (b) shipped: past the lift's ramp (the first 8 collections: the start-up cycle and the
//       two readings that lift the pacer) at least 9 of 10 collections of that child run on
//       two or more markers.
//   (c) pacing does not move: against the VGC_ONE_HOT_POOL=0 run the shipped run's settled
//       collections (the last three quarters) pace the same median headroom, the same
//       largest headroom and the same largest goal, and its collection count is within
//       2 % + 2 of it. (The two runs are two processes: the count of a concurrent
//       collector's cycles differs by a cycle run to run on one binary, so the read is the
//       settled state's figures, not a line-by-line diff of the traces.)
//   (d) a one-thread program whose collections are cheap (work 8000: well under a fiftieth
//       of its time) runs every collection on one marker, shipped.
//   (e) G1a (DESIGN design-vgc-g 13:22 ET 12-12): a hot stop fields one marker for every
//       150 us of its mark's one-marker work, so an expensive one-thread child over a SMALL
//       live set (work 0 over 256 KB: a mark far under 225 us, as the
//       https://github.com/cx-home/v/issues/124 walk's 139 us) runs at least 9 of 10
//       collections past the ramp on one marker, shipped — four markers there spin on an
//       emptied grey set (+5.0 % instructions a page on that walk).
// The box: a hot stop takes the CPUs the rest of the box leaves free and none on a busy
// box, so on a box with fewer than four free CPUs (the 1-minute load average against the
// online CPUs) (b) cannot be read and the test says so and passes.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_one_hot_pool_test.v
module main

import os
import runtime

#include <stdlib.h>

fn C.getloadavg(loadavg &f64, nelem int) int

struct Node {
mut:
	pad [12]u64
}

const live_bytes = 4 * 1024 * 1024
const node_bytes = 96
const churn_mb = 256
const cheap_work = 8000
const cheap_churn_mb = 24
const ramp = 8
const small_live_bytes = 256 * 1024
const small_churn_mb = 128

fn child(work int, mb int, live int) {
	mut keep := []&Node{cap: live / node_bytes}
	for i in 0 .. live / node_bytes {
		mut n := &Node{}
		n.pad[0] = u64(i)
		keep << n
	}
	mut sink := u64(0)
	mut x := u64(1)
	for i in 0 .. i64(mb) * 1024 * 1024 / node_bytes {
		mut t := &Node{}
		t.pad[1] = u64(i)
		for _ in 0 .. work {
			x = x * 6364136223846793005 + 1442695040888963407
		}
		sink += (t.pad[1] ^ x) & 1
	}
	mut kept := u64(0)
	for n in keep {
		kept += n.pad[0] & 1
	}
	println('DONE sink=${sink} kept=${kept}')
}

struct Run {
	cycles     int
	markers    []int // per collection, from the phase lines
	pooled     int   // collections past the ramp on two or more markers
	past       int   // collections past the ramp
	one_marker int   // collections on one marker, all of them
	median_kb  u64   // settled (last three quarters) headroom, median
	max_kb     u64   // settled headroom, largest
	max_goal   u64   // settled goal, largest, MB
	marked_m   u64
	mark_us    u64 // mean mark phase, microseconds, all collections
}

fn run(work int, mb int, live int, env string, min int) Run {
	cmd := 'VGC_ONE_HOT_CHILD=${work} VGC_ONE_HOT_MB=${mb} VGC_ONE_HOT_LIVE=${live} VGC_GCTRACE=2 ${env}${os.quoted_path(os.executable())}'
	r := os.execute(cmd)
	assert r.exit_code == 0, r.output#[-600..]
	mut hs := []u64{}
	mut gs := []u64{}
	mut ms := []u64{}
	mut mk := []int{}
	mut mark_sum := u64(0)
	for l in r.output.split_into_lines() {
		if !l.starts_with('[gc ') {
			continue
		}
		if l.contains('] phases ') && l.contains(' markers=') {
			mk << l.all_after(' markers=').all_before(' ').int()
			mark_sum += l.all_after(' mark=').all_before(' ').u64()
		} else if l.contains(' headroom=') {
			hs << l.all_after(' headroom=').all_before('KB').u64()
			gs << l.all_after(' goal=').all_before('MB').u64()
			ms << l.all_after(' marked=').all_before('MB').u64()
		}
	}
	assert hs.len >= min, 'too few collections (${hs.len}): ${r.output#[-400..]}'
	assert mk.len >= min, 'too few phase lines (${mk.len} for ${hs.len} collections): ${r.output#[-400..]}'
	mut pooled := 0
	mut one := 0
	for i, m in mk {
		if m <= 1 {
			one++
		} else if i >= ramp {
			pooled++
		}
	}
	mut tail := hs#[hs.len / 4..].clone()
	tail.sort()
	mut mg := u64(0)
	for g in gs#[gs.len / 4..] {
		if g > mg {
			mg = g
		}
	}
	return Run{
		cycles:     hs.len
		markers:    mk
		pooled:     pooled
		past:       if mk.len > ramp { mk.len - ramp } else { 0 }
		one_marker: one
		median_kb:  tail[tail.len / 2]
		max_kb:     tail[tail.len - 1]
		max_goal:   mg
		marked_m:   ms[ms.len - 1]
		mark_us:    mark_sum / u64(mk.len)
	}
}

fn free_cpus() int {
	la := [1]f64{}
	if C.getloadavg(&la[0], 1) != 1 {
		return runtime.nr_cpus()
	}
	return runtime.nr_cpus() - int(la[0] + 0.5)
}

fn test_a_hot_one_thread_stop_takes_the_pool_and_pacing_does_not_move() {
	w := os.getenv('VGC_ONE_HOT_CHILD')
	if w != '' {
		child(w.int(), os.getenv('VGC_ONE_HOT_MB').int(), os.getenv('VGC_ONE_HOT_LIVE').int())
		return
	}
	env := os.getenv('VGC_ONE_HOT_ENV')
	free0 := free_cpus()
	off := run(0, churn_mb, live_bytes, 'VGC_ONE_HOT_POOL=0 ${env}', 4 * ramp)
	on := run(0, churn_mb, live_bytes, env, 4 * ramp)
	cheap := run(cheap_work, cheap_churn_mb, live_bytes, env, 8)
	small := run(0, small_churn_mb, small_live_bytes, env, 4 * ramp)
	small_one := small.past - small.pooled
	free1 := free_cpus()
	println('vgc_one_hot_pool: work 0 shipped ${on.cycles} collections, ${on.pooled} of ${on.past} past the ramp on 2+ markers (mean mark ${on.mark_us} us; median headroom ${on.median_kb} KB, max ${on.max_kb} KB, max goal ${on.max_goal} MB, marked ${on.marked_m} MB); VGC_ONE_HOT_POOL=0 ${off.cycles} collections, ${off.one_marker} of ${off.markers.len} on one marker (mean mark ${off.mark_us} us; median ${off.median_kb} KB, max ${off.max_kb} KB, max goal ${off.max_goal} MB); work ${cheap_work} shipped ${cheap.cycles} collections, ${cheap.one_marker} of ${cheap.markers.len} on one marker; work 0 over ${small_live_bytes / 1024} KB shipped ${small.cycles} collections, ${small_one} of ${small.past} past the ramp on one marker (mean mark ${small.mark_us} us); free CPUs ${free0} -> ${free1}')
	assert off.one_marker == off.markers.len, '(a) the premise: with VGC_ONE_HOT_POOL=0 a collection of the expensive one-thread child ran on several markers (${off.one_marker} of ${off.markers.len} on one): its mark is not under the weigh\'s half line on this box'
	assert cheap.one_marker == cheap.markers.len, '(d) a one-thread program whose collections are cheap woke the pool: ${cheap.one_marker} of ${cheap.markers.len} collections on one marker'
	assert small_one * 10 >= small.past * 9, '(e) a hot one-thread stop with a small mark (mean ${small.mark_us} us) woke the pool: ${small_one} of ${small.past} collections past the ramp ran on one marker (bar 9 of 10)'
	lo := if on.cycles < off.cycles { on.cycles } else { off.cycles }
	hi := if on.cycles < off.cycles { off.cycles } else { on.cycles }
	assert f64(hi) <= f64(lo) * 1.02 + 2, '(c) the pool moved the pacing: ${on.cycles} collections shipped against ${off.cycles} with VGC_ONE_HOT_POOL=0'
	assert on.median_kb == off.median_kb && on.max_kb == off.max_kb, '(c) the pool moved the headroom: settled median ${on.median_kb} KB / max ${on.max_kb} KB shipped against ${off.median_kb} / ${off.max_kb} KB with VGC_ONE_HOT_POOL=0'
	assert on.max_goal == off.max_goal, '(c) the pool moved the goal: settled max ${on.max_goal} MB shipped against ${off.max_goal} MB with VGC_ONE_HOT_POOL=0'
	if free0 < 4 || free1 < 4 {
		println('vgc_one_hot_pool: (b) NOT READ — fewer than four free CPUs on this box (${free0} -> ${free1}); a hot stop takes only the CPUs the box leaves free')
		return
	}
	assert on.pooled * 10 >= on.past * 9, '(b) a hot one-thread stop did not take the pool: ${on.pooled} of ${on.past} collections past the ramp ran on two or more markers (bar 9 of 10)'
}
