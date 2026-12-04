// vgc_pool_cap_test.v — P7 vgc-pool of design-v107j for https://github.com/cx-home/cx-private/issues/2037's
// two memory rows: two switches, each default 0 = the head.
//
// W2, 64 writers: ce2037-s3 read the collector's regions at ~160 MB dirty for 19-28 MB marked, a
// committed pool of 38-60 MB among them. VGC_POOL_CAP_PCT=<p> trims the committed pool after the
// aged trim down to p % of the marked set (vgc_pool_cap). W1, 1 writer + its checkpoint worker:
// 4-5 MB live; once a second thread allocates, the several-thread floor gives a fixed 8 MB of
// headroom (goal 12-13 MB). VGC_HEADROOM_SMALL_LIVE_X=<x> holds the floor at x times a marked
// set under 16 MB (vgc_small_live_floor).
//
// pool_cap/pool_cap.v runs each shape paced to the kit's (W2: 64 threads, 25 MB live, goal ~49 MB,
// 8 MB headroom; W1: 3 threads, 4.4 MB live, goal 12 MB, 8 MB headroom) and prints the collector's
// split once every worker has finished and still holds its live set, the pacer's least headroom
// over the run's second half, and the largest committed bytes sampled while the workers ran
// (vgc_committed_probe). The tests check what each switch does, against the head arm in the same
// run (red on the head: the switch is not read, the head arm and the switch arm read the same):
//   VGC_POOL_CAP_PCT=25 on W2: the committed pool at the split <= 25 % of the marked set + 1 MB
//   (the head's reads 13-25 MB for 25 MB marked).
//   VGC_HEADROOM_SMALL_LIVE_X=1 on W1: the least headroom <= the marked set + 512 KB.
// The rows' memory bars (W2 peak <= 90 MB, W1 <= 9 MB) are graded on the kit by the same-run read,
// which takes each switch as an arm; this test prints the fixture's peak beside each arm and does
// not assert it (ardec-dev3 x86, 12-04: neither switch lowers the fixture's peak — W2 head 120 MB,
// cap 50 113-126 MB at 0.76x ops; W1 head 16.7-25 MB, x=1 20-21.5 MB — the peak is the goal plus
// the in-use spans' free slots, not the pool left at a stop; pv107-p7b's claims NOTE 12:59 ET).
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_pool_cap_test.v
module main

import os

const w2_shape = 'THREADS=64 LIVE_KB=25600 OPS=1500 BURST_EVERY=1 BURST_KB=16 PACE_US=1000'
const w1_shape = 'THREADS=3 LIVE_KB=4608 OPS=1200 BURST_EVERY=1 BURST_KB=256 PACE_US=2000'

fn build() string {
	src := os.join_path(@DIR, 'pool_cap', 'pool_cap.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_pool_cap_${os.getpid()}')
	if os.exists(exe) {
		return exe
	}
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -prod -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(line string, key string) f64 {
	return line.all_after(' ${key}=').all_before(' ').f64()
}

fn run(exe string, env string, shape string) string {
	r := os.execute('${env} ${shape} ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	line := r.output.split_into_lines().filter(it.starts_with('result '))
	assert line.len == 1, r.output
	println('${env}: ${line[0]}')
	return line[0]
}

fn test_the_small_live_floor_holds_x_times_the_marked_set() {
	r := vgc_small_live_floor_selftest()
	assert r == 0, 'vgc_small_live_floor_selftest case ${r}'
}

fn test_w2_pool_cap_bounds_the_committed_pool_at_a_stop() {
	exe := build()
	head := run(exe, 'VGC_POOL_CAP_PCT=0', w2_shape)
	on := run(exe, 'VGC_POOL_CAP_PCT=25', w2_shape)
	for line in [head, on] {
		assert field(line, 'max_marked_kb') > 20 * 1024, 'not the W2 shape (marked): ${line}'
	}
	on_bound := field(on, 'marked_kb') * 0.25 + 1024
	println('W2 pool at the split: head ${field(head, 'pool_kb'):.0f} KB, cap 25 ${field(on,
		'pool_kb'):.0f} KB (bound ${on_bound:.0f}); peak committed head ${field(head, 'max_committed_kb'):.0f} KB, cap 25 ${field(on,
		'max_committed_kb'):.0f} KB')
	assert field(on, 'pool_kb') <= on_bound, 'VGC_POOL_CAP_PCT=25 left ${field(on, 'pool_kb')} KB pooled for ${field(on,
		'marked_kb')} KB marked'
}

fn test_w1_small_live_x_holds_the_headroom_at_the_marked_set() {
	exe := build()
	head := run(exe, 'VGC_HEADROOM_SMALL_LIVE_X=0', w1_shape)
	on := run(exe, 'VGC_HEADROOM_SMALL_LIVE_X=1', w1_shape)
	assert field(head, 'headroom_min_kb') >= 8000, 'not the W1 shape (the 8 MB floor): ${head}'
	bound := field(on, 'max_marked_kb') + 512
	println('W1 least headroom: head ${field(head, 'headroom_min_kb'):.0f} KB, x=1 ${field(on,
		'headroom_min_kb'):.0f} KB (bound ${bound:.0f}); peak committed head ${field(head, 'max_committed_kb'):.0f} KB, x=1 ${field(on,
		'max_committed_kb'):.0f} KB')
	assert field(on, 'headroom_min_kb') <= bound, 'VGC_HEADROOM_SMALL_LIVE_X=1: headroom ${field(on,
		'headroom_min_kb')} KB for ${field(on, 'max_marked_kb')} KB marked'
}
