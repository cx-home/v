// vgc_answer_bytes_test.v — a program tells the collector the bytes of an answer it is about to
// allocate (gc_answer_bytes), and the goal — the heap size the next collection starts at — and
// both arena gates' "allocated since the last cycle" move up by those bytes until the next cycle
// (https://github.com/cx-home/cx-core-code/issues/273, DESIGN-273 'S5, replaced').
//
// A grouped pass knows its answer's size before it allocates it (the group count is in hand).
// Counted as growth since the last cycle, an answer of N bytes allocated at a goal N/2 away is a
// collection that marks it all live and frees nothing: q21's statement builds 43 MB of maps and
// pays two stops for them (pbm1-dc273w). Told, the answer is not counted as possible garbage;
// work memory still is, and the lift ends at the next cycle. Bars:
//   - with the headroom pinned (a goal that does not adapt), N pointer-free bytes allocated at a
//     goal N/2 away run 1 collection untold (the control) and 0 told N first;
//   - the told bytes read N before the next cycle and 0 after it;
//   - the goal after the next cycle is today's to the byte: its extra over the marked set is the
//     untold arm's;
//   - a tell of 0 answers the bytes told and changes nothing.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_answer_bytes_test.v (VGC_NEXT_GC_MB unset)
module main

import os

// answer allocates `n` pointer-free bytes in eight parts the caller keeps, as a grouped pass
// builds its answer's arrays; each part's allocation is a pacer check (vgc_maybe_gc), so an
// untold answer crosses the goal at its fifth part
@[noinline]
fn answer(n int) [][]u8 {
	part := n / 8
	mut parts := [][]u8{cap: 8}
	for _ in 0 .. 8 {
		mut b := []u8{len: part}
		for i := 0; i < part; i += 4096 {
			b[i] = 1
		}
		parts << b
	}
	return parts
}

// build_answer allocates the answer of `n` bytes and answers the collections that ran while it
// did and the bytes told after it; the parts are dead when it returns
@[noinline]
fn build_answer(n u64) (u64, u64) {
	c0 := gc_cycles()
	parts := answer(int(n))
	ran := gc_cycles() - c0
	told := gc_answer_bytes(0)
	mut sum := 0
	for p in parts {
		sum += p[0]
	}
	assert sum == 8
	return ran, told
}

// cycles_for answers the collections that allocating an answer of twice the goal's distance
// runs, telling its bytes first when `tell` is set, the bytes told before the next cycle, and
// the goal's extra over the marked set that the next cycle leaves after it
fn cycles_for(tell bool) (u64, u64, u64, u64) {
	gc_collect()
	goal, live, _ := vgc_answer_bytes_selftest()
	assert goal > live
	n := (goal - live) * 2
	if tell {
		assert gc_answer_bytes(0) == 0
		assert gc_answer_bytes(n) == n
		assert gc_answer_bytes(0) == n
	}
	ran, told := build_answer(n)
	gc_collect()
	after, _, marked := vgc_answer_bytes_selftest()
	assert gc_answer_bytes(0) == 0, 'the next cycle ends the lift'
	eprintln('tell=${tell}: goal ${goal} live ${live} answer ${n}: ${ran} collections, told ${told} before the next cycle; after it goal ${after} over marked ${marked}')
	return ran, told, n, after - marked
}

fn test_an_answer_told_moves_the_goal_until_the_next_cycle() {
	if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
		eprintln('skip: VGC_NEXT_GC_MB or VGC_GC_PERCENT is set')
		return
	}
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	// a goal that does not adapt: marked + 16 MB over a small live set
	gc_pin_headroom_mb(16)
	untold, _, _, extra_untold := cycles_for(false)
	told, bytes_told, n, extra_told := cycles_for(true)
	assert untold == 1, 'control: an answer twice the goal away untold runs ${untold} collections'
	assert told == 0, 'an answer told runs ${told} collections'
	assert bytes_told == n, 'told ${bytes_told} of ${n} before the next cycle'
	assert extra_told == extra_untold, 'the goal over the marked set after the next cycle: ${extra_told} told, ${extra_untold} untold'
}
