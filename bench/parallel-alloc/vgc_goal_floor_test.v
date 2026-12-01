// vgc_goal_floor_test.v — a program keeps a floor under the collector's goal (the heap size the
// next collection starts at) for a stretch of its run and takes it back (gc_set_goal_floor_mb),
// where the pin (gc_pin_headroom_mb / VGC_NEXT_GC_MB) is for the life of the process
// (https://github.com/cx-home/cx-core-code/issues/324).
//
// The pacer's goal is the marked set plus the larger of the headroom and the GOGC term, and both
// follow the marked set: of two processes doing the same bulk load, the one that holds less
// collects more often. cx's columnar put-docs (a bulk session at GOGC 400, cx-platform-store#26)
// allocates the same bytes inside its calls for a cx build --native program's rows and for the
// walker's (3.09-3.11 GB against 3.02-3.10 GB at 500,000 rows), but the native process marks
// 5-45 MB there (goal 21-150 MB) and the walker's, which carries its interpreter's trees, 45-80 MB
// (goal 220-310 MB): 38-39 collections against 18-27, every one a stop inside the call, and the
// native program read 1.03-1.05x the walker's time at 10M rows. A floor under the GOAL gives both
// the same heap to fill before a collection; the process that holds less then has more of it to
// grow into, and collects no more often than the one that holds more. Bars:
//   - gc_goal_floor_mb() reads 0 before a call;
//   - over a ~1 MB live set a churn of 256 MB collects many times adaptively; with a 64 MB goal
//     floor set (the call answers the previous 0) it collects about every 63 MB (at most 7 times);
//   - the floor is under the goal, not under the growth: the same churn beside 32 MB the program
//     holds collects about every 32 MB — at least 2 collections more, at most 14;
//   - the floor is not a pin: gc_pinned_headroom_mb() still reads 0;
//   - a negative value answers the floor and leaves it;
//   - gc_set_goal_floor_mb(0) answers 64 and clears it: the same churn collects adaptively again
//     (at least twice the floored count).
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_goal_floor_test.v (VGC_NEXT_GC_MB unset)
module main

import os

// churn allocates `total` bytes in `chunk`s, each escaping into a ring of 16 (a ~1 MB live set
// at 64 KB): a buffer that never leaves its scope is freed at its end by the RC front and never
// reaches the pacer (vgc_pin_headroom_test.v)
@[noinline]
fn churn(total int, chunk int) int {
	mut ring := [][]u8{len: 16}
	mut sum := 0
	for i in 0 .. total / chunk {
		mut b := []u8{len: chunk}
		b[chunk - 1] = 1
		ring[i % 16] = b
		sum += ring[i % 16][chunk - 1]
	}
	return sum
}

fn churn_cycles() u64 {
	gc_collect()
	c0 := gc_cycles()
	assert churn(256 * 1024 * 1024, 64 * 1024) == 4096
	return gc_cycles() - c0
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

fn test_a_floor_under_the_goal_is_set_and_taken_back() {
	if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
		eprintln('skip: VGC_NEXT_GC_MB or VGC_GC_PERCENT is set')
		return
	}
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	assert gc_goal_floor_mb() == 0, 'no floor before a call'
	adaptive := churn_cycles()
	assert gc_set_goal_floor_mb(64) == 0
	assert gc_goal_floor_mb() == 64
	floored := churn_cycles()
	assert gc_pinned_headroom_mb() == 0, 'a floor is not a pin'
	assert gc_set_goal_floor_mb(-3) == 64
	assert gc_goal_floor_mb() == 64
	kept := hold(32)
	beside := churn_cycles()
	mut ksum := 0
	for b in kept {
		ksum += b[0]
	}
	assert ksum == 32 * 16
	assert gc_set_goal_floor_mb(0) == 64
	assert gc_goal_floor_mb() == 0
	unsafe { kept.free() }
	again := churn_cycles()
	eprintln('~1 MB live, 256 MB churned: ${adaptive} collections adaptive, ${floored} at a 64 MB goal floor, ${beside} at it beside 32 MB held, ${again} after it is cleared')
	assert floored <= 7, 'a 64 MB goal floor over 256 MB: ${floored} collections'
	assert adaptive >= floored * 2, 'adaptive ${adaptive}, floored ${floored}'
	assert beside >= floored + 2, 'beside 32 MB held ${beside}, floored ${floored}: the floor is under the goal'
	assert beside <= 14, 'beside 32 MB held: ${beside} collections'
	assert again >= floored * 2, 'cleared ${again}, floored ${floored}'
}
