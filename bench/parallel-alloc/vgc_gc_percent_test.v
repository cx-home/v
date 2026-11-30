// vgc_gc_percent_test.v — a program sets its collector's GOGC term through a public call
// (gc_set_percent) or VGC_GC_PERCENT at start, as Go's debug.SetGCPercent / GOGC
// (https://github.com/cx-home/cx-platform-fabric/issues/5).
//
// The pacer's goal is the marked set plus the larger of the headroom and marked x gc_percent /
// 100; several allocating threads keep Go's 100 (vgc_one_thread_pct is the one-thread rule). cx
// fabric-serve hosting its store daemon (one process a node) marks 4-6 MB with 3-7 allocating
// threads among ~50: with its headroom pinned at 2 MB the goal is still twice the marked set
// (gctrace: marked=6MB goal=12-13MB headroom=2048KB) and its peak RSS 32-33 MB a node at the
// fabric rows' 3x1 against JetStream's 28 (bar 29.4); a goal near 1.25-1.5x the marked set
// (soft-limit proxy VGC_MEMLIMIT_MB=8 / 9, dev2 arm64, x2) read 28-30. There was no call to set
// the term: gc_percent is the collector's private field. Bars:
//   - gc_gc_percent() reads 100 with VGC_GC_PERCENT unset;
//   - gc_set_percent(25) answers the previous 100 and gc_gc_percent() reads 25;
//   - pinned at 1 MB over a 16 MB live set, a churn of 256 MB collects about every 16 MB at 100
//     (goal 32 MB) and about every 4 MB at 25 (goal 20 MB): at 25 at least 2.5x the collections;
//   - gc_set_percent(0) or a negative value answers the current term and leaves it;
//   - VGC_GC_PERCENT=37 at start reads 37 (the test re-runs its own binary with it).
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_gc_percent_test.v (VGC_NEXT_GC_MB unset)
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

// hold makes a live set of `mb` MB in 256-byte buffers: small objects, paced at the GOGC term
// (a large pointer-free span counts at vgc_large_noscan_pct instead — with a 16 MB live set of
// 64 KB buffers the goal was marked + 4 MB at 100 and at 25 alike, 59 collections each, x86)
@[noinline]
fn hold(mb int) [][]u8 {
	mut keep := [][]u8{cap: mb * 4096}
	for _ in 0 .. mb * 4096 {
		mut b := []u8{len: 256}
		b[0] = 1
		keep << b
	}
	return keep
}

fn test_a_program_sets_its_gogc_term_through_the_public_call() {
	if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
		eprintln('skip: VGC_NEXT_GC_MB or VGC_GC_PERCENT is set')
		return
	}
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	assert gc_gc_percent() == 100, "Go's GOGC=100 before a call"
	keep := hold(16)
	assert gc_pin_headroom_mb(1) == 1
	gc_collect()
	c0 := gc_cycles()
	assert churn(256 * 1024 * 1024, 64 * 1024) == 4096
	at100 := gc_cycles() - c0
	assert gc_set_percent(25) == 100
	assert gc_gc_percent() == 25
	gc_collect()
	c1 := gc_cycles()
	assert churn(256 * 1024 * 1024, 64 * 1024) == 4096
	at25 := gc_cycles() - c1
	eprintln('16 MB live, pinned 1 MB: ${at100} collections over 256 MB at 100, ${at25} at 25')
	assert at25 * 10 >= at100 * 25, 'at 25: ${at25} collections, at 100: ${at100}'
	assert gc_set_percent(0) == 25
	assert gc_set_percent(-4) == 25
	assert gc_gc_percent() == 25, 'a zero or negative value leaves the term'
	assert keep.len == 65536 && keep[65535][0] == 1
}

fn test_vgc_gc_percent_at_start() {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	e := os.getenv('VGC_GC_PERCENT')
	if e != '' {
		assert gc_gc_percent() == e.int(), 'VGC_GC_PERCENT=${e} reads ${gc_gc_percent()}'
		return
	}
	r := os.execute('VGC_GC_PERCENT=37 ${os.quoted_path(os.executable())}')
	assert r.exit_code == 0, r.output
}
