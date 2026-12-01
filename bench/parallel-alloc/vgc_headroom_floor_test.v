// vgc_headroom_floor_test.v — a program keeps a floor of growth between collections for a stretch
// of its run and puts the adaptive pacing back after it (gc_set_headroom_floor_mb), where the pin
// (gc_pin_headroom_mb / VGC_NEXT_GC_MB) is for the life of the process
// (https://github.com/cx-home/cx-core-code/issues/324).
//
// The pacer's goal is the marked set plus the larger of the headroom and the GOGC term, and both
// follow the marked set: a bulk load whose process marks little collects often. cx's columnar
// put-docs (a bulk session at GOGC 400, cx-platform-store#26) over 1,000,000 rows of a
// cx build --native program marked 5-45 MB inside the call (goal 20-200 MB, 121 collections) where
// the walker's process, whose marked set carries its interpreter's trees, marked 45-80 MB (goal
// 220-310 MB, 68 collections): the same writes, ~1.8x the stops, and the native program read
// 1.03-1.1x the walker's time at 1M and 10M (pbm1-n324s). Pinned at 256 MB for the run the native
// program collected 37 times — but a pin cannot be taken back, and the store's session ends at its
// close. Bars:
//   - gc_headroom_floor_mb() reads 0 before a call;
//   - over a ~2 MB live set a churn of 256 MB collects many times adaptively; with a 64 MB floor
//     set (the call answers the previous 0) it collects at most ~256/64 + 2 times;
//   - the floor is not a pin: gc_pinned_headroom_mb() still reads 0;
//   - gc_set_headroom_floor_mb(0) answers 64 and clears it: the same churn collects adaptively
//     again (at least twice the floored count);
//   - a negative value answers the floor and leaves it.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_headroom_floor_test.v (VGC_NEXT_GC_MB unset)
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

fn test_a_floor_of_growth_between_collections_is_set_and_taken_back() {
	if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
		eprintln('skip: VGC_NEXT_GC_MB or VGC_GC_PERCENT is set')
		return
	}
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	assert gc_headroom_floor_mb() == 0, 'no floor before a call'
	adaptive := churn_cycles()
	assert gc_set_headroom_floor_mb(64) == 0
	assert gc_headroom_floor_mb() == 64
	floored := churn_cycles()
	assert gc_pinned_headroom_mb() == 0, 'a floor is not a pin'
	assert gc_set_headroom_floor_mb(-3) == 64
	assert gc_headroom_floor_mb() == 64
	assert gc_set_headroom_floor_mb(0) == 64
	assert gc_headroom_floor_mb() == 0
	again := churn_cycles()
	eprintln('~2 MB live, 256 MB churned: ${adaptive} collections adaptive, ${floored} at a 64 MB floor, ${again} after it is cleared')
	assert floored <= 6, 'a 64 MB floor over 256 MB: ${floored} collections'
	assert adaptive >= floored * 2, 'adaptive ${adaptive}, floored ${floored}'
	assert again >= floored * 2, 'cleared ${again}, floored ${floored}'
}
