// vgc_flat_budget_test.v — a program gives the collector a FLAT BUDGET between collections for a
// stretch of its run and takes it back (gc_set_flat_budget_mb,
// https://github.com/cx-home/cx-platform-store/issues/99): the next collection starts once the
// heap has grown B MB over the smaller of the last two marked sets.
//
// cx's columnar put-docs session paces at GOGC 400 (cx-platform-store#26): the goal is about five
// times the marked set. Two or three collections of a 10M-row load find 50-65 MB more alive than
// the ones before and after, and the term multiplies that into a 416-578 MB goal (peak RSS 673 /
// 731 MB against the walker's 532-540). Under a budget a set alive for one collection raises the
// goal by nothing: the goal sits under that collection's marked set, the next collection comes
// at once, finds the set gone and the budget carries on from the smaller one. Bars:
//   - budget 64 MB, ~10 MB held: a collection that marks ~80 MB (+70 MB held for it) reads a goal
//     <= the smaller marked set + 64 + 1 MB (at GOGC 400 without the budget: ~400 MB); the step is
//     built under a 128 MB budget with the grow gate off, so no collection meets it before that one;
//   - the 70 MB dropped, the next collection's goal reads the same bound;
//   - gc_flat_budget_mb() answers what was set; gc_set_flat_budget_mb(0) answers 64 and the
//     earlier pacing is back: the same 80 MB collection reads a goal >= 3 x its marked set;
//   - real growth (the held set 10 -> 250 MB in 30 MB steps) collects at most twice per 64 MB it
//     allocates, + 1 (the goal trails the growth by one collection: min of two + B; no livelock).
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_flat_budget_test.v (VGC_NEXT_GC_MB and
// VGC_GC_PERCENT unset)
module main

import os

const mb = u64(1024 * 1024)

// hold answers `n` MB the caller keeps: 4 KB buffers, each written. Small objects: the marked
// bytes in large pointer-free spans count at 25 % in the GOGC term (vgc_large_noscan_pct), and the
// store's held set is small objects
@[noinline]
fn hold(n int) [][]u8 {
	mut kept := [][]u8{cap: n * 256}
	for _ in 0 .. n * 256 {
		mut b := []u8{len: 4096}
		b[0] = 1
		kept << b
	}
	return kept
}

fn sum(kept [][]u8) int {
	mut s := 0
	for b in kept {
		s += b[0]
	}
	return s
}

// collect runs a collection and answers the marked set and the goal it left, in bytes
fn collect(what string) (u64, u64) {
	gc_collect()
	m, g := vgc_flat_budget_selftest_goal()
	eprintln('${what}: marked ${m / mb} MB, goal ${g / mb} MB')
	return m, g
}

fn min_u64(a u64, b u64) u64 {
	return if a < b { a } else { b }
}

fn skip() bool {
	if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
		eprintln('skip: VGC_NEXT_GC_MB or VGC_GC_PERCENT is set')
		return true
	}
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return true
	}
	return false
}

fn test_a_one_collection_set_does_not_raise_the_goal_under_a_flat_budget() {
	if skip() {
		return
	}
	assert gc_flat_budget_mb() == 0, 'no budget before a call'
	pct := gc_set_percent(400)
	defer {
		gc_set_percent(pct)
	}
	base := hold(10)
	collect('10 MB held, no budget')
	// the step (+70 MB) is more than the 64 MB budget, so it is built under a 128 MB one (its
	// goal ~138 MB) and the collection that meets it runs at 64; the grow gate (a collection
	// before an arena is carved 30 % of the way to the goal) is off for the build, so no
	// collection meets the step before that one
	gate := vgc_flat_budget_selftest_gate(0)
	defer {
		vgc_flat_budget_selftest_gate(gate)
	}
	assert gc_set_flat_budget_mb(128) == 0
	defer {
		gc_set_flat_budget_mb(0)
	}
	m0, _ := collect('10 MB held, budget 128 MB')
	assert m0 <= 12 * mb, 'the held set: ${m0 / mb} MB marked'
	c0 := gc_cycles()
	mut big := hold(70)
	c1 := gc_cycles()
	assert gc_set_flat_budget_mb(64) == 128
	m1, g1 := collect('+70 MB held for one collection, budget 64 MB')
	assert m1 >= 75 * mb, 'the step: ${m1 / mb} MB marked'
	assert g1 <= min_u64(m0, m1) + 65 * mb, 'goal after the 80 MB collection ${g1 / mb} MB, bar ${(min_u64(m0, m1) + 65 * mb) / mb} MB'
	assert c1 == c0, '${c1 - c0} collections inside the build under the 128 MB budget'
	assert sum(big) == 70 * 256
	unsafe { big.free() }
	big = [][]u8{}
	m2, g2 := collect('the 70 MB dropped')
	assert m2 <= 12 * mb, 'after the drop: ${m2 / mb} MB marked'
	assert g2 <= min_u64(m1, m2) + 65 * mb, 'goal after the next collection ${g2 / mb} MB, bar ${(min_u64(m1, m2) + 65 * mb) / mb} MB'
	assert gc_flat_budget_mb() == 64
	assert gc_set_flat_budget_mb(-1) == 64
	assert gc_flat_budget_mb() == 64
	assert gc_set_flat_budget_mb(0) == 64
	assert gc_flat_budget_mb() == 0
	big = hold(70)
	m3, g3 := collect('budget cleared, +70 MB held again')
	assert m3 >= 75 * mb
	assert g3 >= 3 * m3, 'cleared: goal ${g3 / mb} MB over ${m3 / mb} MB marked (GOGC 400)'
	assert sum(big) == 70 * 256
	assert sum(base) == 10 * 256
	// the next test starts from its own 10 MB
	unsafe {
		big.free()
		base.free()
	}
}

fn test_real_growth_under_a_flat_budget_collects_at_most_twice_per_budget() {
	if skip() {
		return
	}
	mut kept := [][][]u8{}
	kept << hold(10)
	collect('growth: 10 MB held')
	assert gc_set_flat_budget_mb(64) == 0
	defer {
		gc_set_flat_budget_mb(0)
	}
	collect('growth: budget 64 MB')
	c0 := gc_cycles()
	steps := 8
	for _ in 0 .. steps {
		kept << hold(30)
		m, g := vgc_flat_budget_selftest_goal()
		eprintln('growth: ${gc_cycles() - c0} collections, marked ${m / mb} MB, goal ${g / mb} MB')
	}
	cycles := gc_cycles() - c0
	allocated := u64(steps * 30)
	eprintln('growth: ${allocated} MB allocated, ${cycles} collections at a 64 MB budget')
	assert cycles <= 2 * allocated / 64 + 1, '${cycles} collections for ${allocated} MB at a 64 MB budget'
	assert cycles >= allocated / 64 - 1, '${cycles} collections for ${allocated} MB: the budget paces'
	mut s := 0
	for k in kept {
		s += sum(k)
	}
	assert s == (10 + steps * 30) * 256
}
