// vgc_one_hot_pool_test.v — https://github.com/cx-home/v/issues/125: a hot one-thread stop
// takes the pool, one marker for every 150 us of its mark's one-marker work, and pacing does
// not move.
//
// One allocating thread over a few MB of live set whose collections cost over a tenth of its
// time marked every collection on ONE marker: the stop's work (a mark well under 1 ms) stays
// under half the pool's 5 ms line, so vgc_stop_weighed_cpus never opened the box's free CPUs
// to it. The store's journal append row is that program (4.5-5 MB live, a 592 us mark in a
// 676 us collection every 2.1 MB, 275 of 275 collections on one marker at 96,000 records:
// 451.3 ms against 268.5 at a 512 MB goal on pbm1; four markers on every collection 355.8 ms
// at the same peak).
//
// Shape: the child holds a live set of 96-byte nodes behind one array (a wide mark) and
// allocates churn of 96-byte transients on one thread, with `work` rounds of arithmetic
// between allocations. It is run with VGC_GCTRACE=2 and read from the trace: the summary
// line of each collection (marked, goal, headroom) and its phase line (markers, mark us).
// Three children: EXPENSIVE (work 0 over 2.5 MB: a one-marker mark of ~0.4 ms on pbm1,
// ~1.5 ms on dev1 — over a slice and a half, under the weigh's 2.5 ms on both), SMALL
// (work 0 over 64 KB: as expensive, a mark of a slice or two) and CHEAP (work 8000 over
// 2.5 MB: collections well under a fiftieth of its time). Each is run shipped and with
// VGC_ONE_HOT_POOL=0 (as before), and the marker counts are read against the box's own
// one-marker mark time (the VGC_ONE_HOT_POOL=0 run's mean mark), so the bars hold on a box
// that marks four times slower than another.
// Bars:
//   (a) the premise, VGC_ONE_HOT_POOL=0: at least 9 of 10 collections of the expensive
//       child run on one marker — its mark is under the weigh's half line. On a box where it
//       is not, (b) is not read (said so) and the test passes on the other bars.
//   (b) shipped: past the lift's ramp (the first 8 collections: the start-up cycle and the
//       two readings that lift the pacer) at least 9 of 10 collections of the expensive
//       child run on two or more markers.
//   (c) pacing does not move: against the VGC_ONE_HOT_POOL=0 run the shipped run's settled
//       collections (the last three quarters) pace the same median headroom, the same
//       largest headroom and the same largest goal, and its collection count is within
//       2 % + 2 of it. (The two runs are two processes: the count of a concurrent
//       collector's cycles differs by a cycle run to run on one binary, so the read is the
//       settled state's figures, not a line-by-line diff of the traces.)
//   (d) a one-thread program whose collections are cheap does not keep the pool: past the
//       lift's ramp the cheap child's collections on two or more markers, shipped, are as
//       many as with VGC_ONE_HOT_POOL=0 (one more at most). Its start-up (the live set
//       built with no work between allocations) lifts the pacer as any expensive program
//       does, so a hot stop or two inside the ramp take the pool; the lift's own readings
//       end it there. (The first read on a quiet box, pbm1: one hot stop on four markers
//       recorded four times its wall as the mark's work, the weigh opened on it and 22 of
//       24 collections ran on four markers against 0 of 26 with the switch off.)
//   (e) G1a (DESIGN design-vgc-g 13:22 ET 12-12): one marker for every 150 us of the
//       mark's one-marker work, the nearest whole number, four at most. For the expensive
//       and the small child, the marker count most collections past the ramp ran on,
//       shipped, lies between the rule's answer for 3/4 of the box's one-marker mark time
//       and its answer for 5/4 of it. (Four markers on every hot stop, the first rule,
//       spin on a small mark: the https://github.com/cx-home/v/issues/124 walk by name,
//       a 139 us mark, read +5.0 % instructions a page.)
// The box: a hot stop takes the CPUs the rest of the box leaves free and none on a busy
// box, so on a box with fewer than four free CPUs (the 1-minute load average against the
// online CPUs) (b) and (e) cannot be read and the test says so and passes.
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

const live_bytes = 5 * 512 * 1024
const node_bytes = 96
const churn_mb = 256
const cheap_work = 8000
const cheap_churn_mb = 24
const ramp = 8
const small_live_bytes = 64 * 1024
const small_churn_mb = 128
const slice_us = 150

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
	modal      int   // the marker count most collections past the ramp ran on
	median_kb  u64   // settled (last three quarters) headroom, median
	max_kb     u64   // settled headroom, largest
	max_goal   u64   // settled goal, largest, MB
	marked_k   u64   // marked, KB (the summary line's MB x 1024)
	mark_us    u64   // mean mark phase, microseconds, all collections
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
	mut by_count := []int{len: 65}
	for i, m in mk {
		if m <= 1 {
			one++
		} else if i >= ramp {
			pooled++
		}
		if i >= ramp && m >= 0 && m < by_count.len {
			by_count[m]++
		}
	}
	mut modal := 1
	for m, c in by_count {
		if c > by_count[modal] {
			modal = m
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
		modal:      modal
		median_kb:  tail[tail.len / 2]
		max_kb:     tail[tail.len - 1]
		max_goal:   mg
		marked_k:   ms[ms.len - 1] * 1024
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

// the rule's answer for `us` microseconds of one-marker mark work (vgc_hot_markers)
fn rule(us u64) int {
	n := int((us + slice_us / 2) / slice_us)
	return if n < 1 {
		1
	} else if n > 4 {
		4
	} else {
		n
	}
}

fn test_a_hot_one_thread_stop_takes_the_pool_and_pacing_does_not_move() {
	w := os.getenv('VGC_ONE_HOT_CHILD')
	if w != '' {
		child(w.int(), os.getenv('VGC_ONE_HOT_MB').int(), os.getenv('VGC_ONE_HOT_LIVE').int())
		return
	}
	env := os.getenv('VGC_ONE_HOT_ENV')
	no_pool := 'VGC_ONE_HOT_POOL=0 ${env}'
	free0 := free_cpus()
	off := run(0, churn_mb, live_bytes, no_pool, 4 * ramp)
	on := run(0, churn_mb, live_bytes, env, 4 * ramp)
	small_off := run(0, small_churn_mb, small_live_bytes, no_pool, 4 * ramp)
	small := run(0, small_churn_mb, small_live_bytes, env, 4 * ramp)
	cheap_off := run(cheap_work, cheap_churn_mb, live_bytes, no_pool, 8)
	cheap := run(cheap_work, cheap_churn_mb, live_bytes, env, 8)
	free1 := free_cpus()
	on_lo, on_hi := rule(off.mark_us * 3 / 4), rule(off.mark_us * 5 / 4)
	sm_lo, sm_hi := rule(small_off.mark_us * 3 / 4), rule(small_off.mark_us * 5 / 4)
	println('vgc_one_hot_pool: expensive (work 0 over ${live_bytes / 1024} KB) shipped ${on.cycles} collections, ${on.pooled} of ${on.past} past the ramp on 2+ markers, most on ${on.modal} (mean mark ${on.mark_us} us; median headroom ${on.median_kb} KB, max ${on.max_kb} KB, max goal ${on.max_goal} MB); VGC_ONE_HOT_POOL=0 ${off.cycles} collections, ${off.one_marker} of ${off.markers.len} on one marker (mean mark ${off.mark_us} us: the rule ${on_lo}-${on_hi} markers; median ${off.median_kb} KB, max ${off.max_kb} KB, max goal ${off.max_goal} MB)')
	println('vgc_one_hot_pool: small (work 0 over ${small_live_bytes / 1024} KB) shipped ${small.cycles} collections, most on ${small.modal} marker(s) (mean mark ${small.mark_us} us); VGC_ONE_HOT_POOL=0 ${small_off.one_marker} of ${small_off.markers.len} on one marker (mean mark ${small_off.mark_us} us: the rule ${sm_lo}-${sm_hi}); cheap (work ${cheap_work}) shipped ${cheap.pooled} of ${cheap.past} past the ramp on 2+ markers (${cheap.one_marker} of ${cheap.markers.len} on one), VGC_ONE_HOT_POOL=0 ${cheap_off.pooled} of ${cheap_off.past} (${cheap_off.one_marker} of ${cheap_off.markers.len}); free CPUs ${free0} -> ${free1}')
	cheap_as_before := cheap.pooled <= cheap_off.pooled + 1
		&& cheap.markers.len <= cheap_off.markers.len + 2
	assert cheap_as_before, '(d) a one-thread program whose collections are cheap kept the pool: ${cheap.pooled} of ${cheap.past} collections past the ramp on two or more markers shipped against ${cheap_off.pooled} of ${cheap_off.past} with VGC_ONE_HOT_POOL=0'
	lo := if on.cycles < off.cycles { on.cycles } else { off.cycles }
	hi := if on.cycles < off.cycles { off.cycles } else { on.cycles }
	assert f64(hi) <= f64(lo) * 1.02 + 2, '(c) the pool moved the pacing: ${on.cycles} collections shipped against ${off.cycles} with VGC_ONE_HOT_POOL=0'
	assert on.median_kb == off.median_kb && on.max_kb == off.max_kb, '(c) the pool moved the headroom: settled median ${on.median_kb} KB / max ${on.max_kb} KB shipped against ${off.median_kb} / ${off.max_kb} KB with VGC_ONE_HOT_POOL=0'
	assert on.max_goal == off.max_goal, '(c) the pool moved the goal: settled max ${on.max_goal} MB shipped against ${off.max_goal} MB with VGC_ONE_HOT_POOL=0'
	if free0 < 4 || free1 < 4 {
		println('vgc_one_hot_pool: (b) and (e) NOT READ — fewer than four free CPUs on this box (${free0} -> ${free1}); a hot stop takes only the CPUs the box leaves free')
		return
	}
	assert small.modal >= sm_lo && small.modal <= sm_hi, '(e) the small child\'s hot stops ran mostly on ${small.modal} marker(s); its one-marker mark is ${small_off.mark_us} us, for which the rule fields ${sm_lo} to ${sm_hi}'
	if off.one_marker * 10 < off.markers.len * 9 {
		println('vgc_one_hot_pool: (b) NOT READ — (a) the premise does not hold on this box: with VGC_ONE_HOT_POOL=0 only ${off.one_marker} of ${off.markers.len} collections of the expensive child ran on one marker (mean mark ${off.mark_us} us: over the weigh\'s half line)')
		return
	}
	assert on.pooled * 10 >= on.past * 9, '(b) a hot one-thread stop did not take the pool: ${on.pooled} of ${on.past} collections past the ramp ran on two or more markers (bar 9 of 10)'
	assert on.modal >= on_lo && on.modal <= on_hi, '(e) the expensive child\'s hot stops ran mostly on ${on.modal} marker(s); its one-marker mark is ${off.mark_us} us, for which the rule fields ${on_lo} to ${on_hi}'
}
