// vgc_pin_headroom_test.v — a program pins its collector's headroom through a public call, not by
// writing the pacer's globals (https://github.com/cx-home/cx-platform-store/issues/59).
//
// cx store-serve pins its daemon's pacer at its start ([workers collector-headroom-mb=N], default
// 32): under the adaptive pacing its one-writer row read p99 0.5 ms (bar 0.4), pinned at 24-64 MB
// 0.1-0.2 ms at the same rate and resident memory (pbm1-swf1h). Its svc_collector_pin wrote
// vgc_base_floor / vgc_headroom / vgc_headroom_min / vgc_headroom_pinned as the run time's start
// does for VGC_NEXT_GC_MB. Bars:
//   - gc_pinned_headroom_mb() is 0 while the pacer adapts;
//   - gc_pin_headroom_mb(24) answers 24 and gc_pinned_headroom_mb() reads 24 back;
//   - pinned, a churn of 192 MB over a ~1 MB live set collects about every 24 MB (4 to 12
//     collections; read 7 at 64 KB and 9 at 4 KB chunks on dev1 arm64), where the adaptive pacing
//     over this live set collects at a ~2 MB headroom (96-97 collections);
//   - gc_pin_headroom_mb(0) or a negative value answers 0 and leaves the pin as it was.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_pin_headroom_test.v (VGC_NEXT_GC_MB unset)
module main

import os

// churn allocates `total` bytes in `chunk`s, each escaping into a ring of 16 (a ~1 MB live set
// at 64 KB): a buffer that never leaves its scope is freed at its end by the RC front and never
// reaches the pacer (192 MB of such churn read 0 collections, adaptive or pinned; dev1 arm64)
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

fn test_a_program_pins_its_headroom_through_the_public_call() {
	if os.getenv('VGC_NEXT_GC_MB') != '' {
		eprintln('skip: VGC_NEXT_GC_MB is set')
		return
	}
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	assert gc_pinned_headroom_mb() == 0, 'the pacer adapts before a pin'
	assert gc_pin_headroom_mb(24) == 24
	assert gc_pinned_headroom_mb() == 24
	gc_collect()
	c0 := gc_cycles()
	n := churn(192 * 1024 * 1024, 64 * 1024)
	assert n == 3072
	cycles := gc_cycles() - c0
	eprintln('pinned 24 MB: ${cycles} collections over 192 MB of churn')
	assert cycles >= 4 && cycles <= 12, 'pinned at 24 MB: ${cycles} collections over 192 MB'
	assert gc_pin_headroom_mb(0) == 0
	assert gc_pin_headroom_mb(-3) == 0
	assert gc_pinned_headroom_mb() == 24, 'a zero or negative value leaves the pin'
}
