// vgc_headroom_floor_test.v — a program keeps a floor under the growth the collector waits for
// between two collections for a stretch of its run and takes it back (gc_set_headroom_floor_mb,
// https://github.com/cx-home/v/issues/125).
//
// One thread that allocates fast over a small live set collects at the one-thread lift's bound,
// 2 MB of growth for a ~5 MB live set. cx's journal append is that shape (2 KB a record, ~4 MB a
// millisecond): 805 collections over 768,000 records, 521.6 ms against Python's 409.7; at a fixed
// 6 MB of headroom 256 collections and 411.5 ms inside its peak bar (pbm1 cell p4j-t1). The goal
// floor does not fit (it is under the goal: a process that marks more grows less) nor the flat
// budget (it replaces every term: a process that marks much would collect every 6 MB). Bars:
//   - gc_headroom_floor_mb() reads 0 before a call;
//   - ~5 MB live in 2 KB pieces, 384 MB churned: adaptively one collection per ~2 MB or less;
//     with the floor at 6 MB (the call answers the previous 0) one per 6 MB allocated, within
//     15 %, and at most half the adaptive count;
//   - it is a floor, not a budget: the same churn beside 32 MB the program holds keeps its own
//     term and collects at most as often as at the floor, never once per 6 MB;
//   - it is not a pin: gc_pinned_headroom_mb() still reads 0;
//   - a negative value answers the floor and leaves it;
//   - gc_set_headroom_floor_mb(0) answers 6 and clears it: the same churn collects adaptively
//     again (at least twice the floored count);
//   - the pure rule (an operator's pin is left as set): vgc_headroom_floor_selftest() == 0;
//   - the floor's cap (gc_set_headroom_floor_cap_mb): the floor never lifts the goal over the cap.
//     cx's connector row marks 14 to 15 MB; the flat floor bought it 3 to 5 collections of 89 for
//     2.25 MB of peak (https://github.com/cx-home/cx-platform-store/issues/212, cell
//     pbm1-ps212p3c-t). With the floor at 6 MB under a cap of 12 MB the ~5 MB live set still
//     collects once per 6 MB allocated; beside 6 MB the program holds (~11 MB marked) it collects
//     as it does with no floor, within 15 %; the cap is answered, left by a negative value and
//     cleared by 0.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_headroom_floor_test.v (VGC_NEXT_GC_MB unset)
module main

import os

const piece = 2048
const ring_n = 2400 // ~4.9 MB live

// churn allocates `total` bytes in 2 KB pieces, each escaping into a ring of 2,400: a buffer that
// never leaves its scope is freed at its end by the RC front and never reaches the pacer
// (vgc_pin_headroom_test.v)
@[noinline]
fn churn(mut ring [][]u8, total int) int {
	mut sum := 0
	for i in 0 .. total / piece {
		mut b := []u8{len: piece}
		b[piece - 1] = 1
		ring[i % ring_n] = b
		sum += ring[i % ring_n][piece - 1]
	}
	return sum
}

// churn_cycles answers the collections of a 384 MB churn and the bytes it allocated
fn churn_cycles(mut ring [][]u8) (u64, u64) {
	gc_collect()
	c0 := gc_cycles()
	a0 := gc_total_allocated()
	assert churn(mut ring, 384 * 1024 * 1024) == 384 * 1024 * 1024 / piece
	return gc_cycles() - c0, gc_total_allocated() - a0
}

// hold answers `mb` MB the caller keeps: 64 KB buffers, each written
@[noinline]
fn hold(mb int) [][]u8 {
	mut kept := [][]u8{cap: mb * 16}
	for _ in 0 .. mb * 16 {
		mut b := []u8{len: 64 * 1024}
		b[0] = 1
		kept << b
	}
	return kept
}

fn test_a_floor_under_the_headroom_is_set_and_taken_back() {
	if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
		eprintln('skip: VGC_NEXT_GC_MB or VGC_GC_PERCENT is set')
		return
	}
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	assert vgc_headroom_floor_selftest() == 0
	mb := u64(1024 * 1024)
	mut ring := [][]u8{len: ring_n}
	assert gc_headroom_floor_mb() == 0, 'no floor before a call'
	adaptive, a_bytes := churn_cycles(mut ring)
	assert gc_set_headroom_floor_mb(6) == 0
	assert gc_headroom_floor_mb() == 6
	floored, f_bytes := churn_cycles(mut ring)
	assert gc_pinned_headroom_mb() == 0, 'a floor is not a pin'
	assert gc_set_headroom_floor_mb(-3) == 6
	assert gc_headroom_floor_mb() == 6
	kept := hold(32)
	beside, _ := churn_cycles(mut ring)
	mut ksum := 0
	for b in kept {
		ksum += b[0]
	}
	assert ksum == 32 * 16
	assert gc_set_headroom_floor_mb(0) == 6
	assert gc_headroom_floor_mb() == 0
	unsafe { kept.free() }
	again, _ := churn_cycles(mut ring)
	per := f_bytes / (floored + 1)
	eprintln('~5 MB live, 384 MB churned in 2 KB pieces: ${adaptive} collections adaptive (${a_bytes / mb} MB allocated), ${floored} at a 6 MB headroom floor (${f_bytes / mb} MB allocated, ${per / 1024} KB a collection), ${beside} at it beside 32 MB held, ${again} after it is cleared')
	assert adaptive >= floored * 2, 'adaptive ${adaptive}, floored ${floored}'
	assert per * 100 >= 6 * mb * 85 && per * 100 <= 6 * mb * 115, 'a 6 MB floor: ${per / 1024} KB allocated a collection'
	assert beside <= floored, 'beside 32 MB held ${beside}, floored ${floored}: a floor, not a budget'
	assert again >= floored * 2, 'cleared ${again}, floored ${floored}'
}

fn test_the_floor_does_not_lift_the_goal_over_its_cap() {
	if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
		eprintln('skip: VGC_NEXT_GC_MB or VGC_GC_PERCENT is set')
		return
	}
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	mb := u64(1024 * 1024)
	mut ring := [][]u8{len: ring_n}
	assert gc_headroom_floor_cap_mb() == 0, 'no cap before a call'
	assert gc_set_headroom_floor_mb(6) == 0
	assert gc_set_headroom_floor_cap_mb(12) == 0
	assert gc_set_headroom_floor_cap_mb(-1) == 12
	assert gc_headroom_floor_cap_mb() == 12
	small, s_bytes := churn_cycles(mut ring)
	kept := hold(6)
	capped, _ := churn_cycles(mut ring)
	assert gc_set_headroom_floor_cap_mb(0) == 12
	flat, _ := churn_cycles(mut ring)
	assert gc_set_headroom_floor_mb(0) == 6
	plain, _ := churn_cycles(mut ring)
	mut ksum := 0
	for b in kept {
		ksum += b[0]
	}
	assert ksum == 6 * 16
	unsafe { kept.free() }
	per := s_bytes / (small + 1)
	eprintln('floor 6 MB under a 12 MB cap, 384 MB churned: ${small} collections at ~5 MB live (${per / 1024} KB a collection); beside 6 MB held ${capped} under the cap, ${flat} at the floor with no cap, ${plain} with no floor')
	assert per * 100 >= 6 * mb * 85 && per * 100 <= 6 * mb * 115, 'under the cap at ~5 MB live: ${per / 1024} KB allocated a collection'
	assert capped * 100 >= plain * 85 && capped * 100 <= plain * 115, 'beside 6 MB held: ${capped} under the cap, ${plain} with no floor'
	assert capped * 2 >= flat * 3, 'beside 6 MB held: ${capped} under the cap, ${flat} at the flat floor'
}
