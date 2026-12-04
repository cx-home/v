// vgc_pool_cap_test.v — the collector's committed bytes on https://github.com/cx-home/cx-private/issues/2037's
// two memory rows, each lever behind its own switch (P7 vgc-pool of design-v107j; default = the head).
//
// W2, 64 writers: ce2037-s3 read the collector's regions at ~160 MB dirty for 19-28 MB marked —
// a pool left committed of 38-60 MB on top of the goal. VGC_POOL_CAP_PCT=<p> trims the committed
// pool, after the age-gated trim, down to p % of the marked set (oldest spans first, no age gate).
// W1, 1 writer + its checkpoint worker: 4-5 MB live; once a second thread allocates, the
// several-thread floor gives a fixed 8 MB of headroom (goal 12-13 MB) and the pool reads 16.7 MB
// with a second arena. VGC_HEADROOM_SMALL_LIVE_X=<x> holds the headroom floor at x times the marked
// set while it is under 16 MB.
//
// pool_cap/pool_cap.v runs the shape and prints the largest committed bytes sampled while the
// workers run (vgc_committed_probe: carved arena bytes less the trimmed pool) and ops/s; the arms
// run interleaved x3 in one test and are graded by their medians. Bars (the P7 brief):
//   W2 (64 threads, 25 MB live, bursts): head > 150 MB, switch on <= 90 MB, ops/s within 2 %.
//   W1 (3 threads, 4.5 MB live, 3,200 appends a thread): head >= 16 MB, switches on <= 9 MB.
// The head arm reading over its bar is the fixture's check that it has the row's shape.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_pool_cap_test.v
module main

import os

const pool_cap_pct = 25
const small_live_x = 1
const w2_head_min_kb = 150 * 1024
const w2_on_max_kb = 90 * 1024
const w1_head_min_kb = 16 * 1024
const w1_on_max_kb = 9 * 1024

fn build() string {
	src := os.join_path(@DIR, 'pool_cap', 'pool_cap.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_pool_cap_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -prod -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn field(line string, key string) f64 {
	return line.all_after(' ${key}=').all_before(' ').f64()
}

fn median(xs []f64) f64 {
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

struct Arm {
	name string
	env  string
mut:
	committed []f64
	ops       []f64
}

fn run_arms(exe string, shape string, mut arms []Arm) {
	for round in 0 .. 3 {
		for mut a in arms {
			r := os.execute('${a.env} ${shape} ${os.quoted_path(exe)}')
			assert r.exit_code == 0, r.output
			line := r.output.split_into_lines().filter(it.starts_with('result '))
			assert line.len == 1, r.output
			println('round ${round} ${a.name}: ${line[0]}')
			a.committed << field(line[0], 'max_committed_kb')
			a.ops << field(line[0], 'ops_per_s')
		}
	}
	for a in arms {
		println('${shape} ${a.name}: max committed median ${median(a.committed):.0f} KB, ops/s median ${median(a.ops):.0f}')
	}
}

fn test_w2_sixty_four_writers_pool_cap_holds_the_committed_bytes() {
	exe := build()
	mut arms := [Arm{
		name: 'head'
		env:  'VGC_POOL_CAP_PCT=0'
	}, Arm{
		name: 'on'
		env:  'VGC_POOL_CAP_PCT=${pool_cap_pct}'
	}]
	run_arms(exe, 'THREADS=64 LIVE_KB=25600 OPS=60000', mut arms)
	assert median(arms[0].committed) > w2_head_min_kb, 'the head arm is not the W2 shape: ${arms[0].committed}'
	assert median(arms[1].committed) <= w2_on_max_kb, 'VGC_POOL_CAP_PCT=${pool_cap_pct}: ${arms[1].committed} KB (bar ${w2_on_max_kb})'
	assert median(arms[1].ops) >= 0.98 * median(arms[0].ops), 'ops/s ${arms[1].ops} vs ${arms[0].ops}'
}

fn test_w1_small_heap_headroom_and_pool_hold_the_committed_bytes() {
	exe := build()
	mut arms := [Arm{
		name: 'head'
		env:  'VGC_POOL_CAP_PCT=0 VGC_HEADROOM_SMALL_LIVE_X=0'
	}, Arm{
		name: 'on'
		env:  'VGC_POOL_CAP_PCT=${pool_cap_pct} VGC_HEADROOM_SMALL_LIVE_X=${small_live_x}'
	}]
	run_arms(exe, 'THREADS=3 LIVE_KB=4608 OPS=3200', mut arms)
	assert median(arms[0].committed) >= w1_head_min_kb, 'the head arm is not the W1 shape: ${arms[0].committed}'
	assert median(arms[1].committed) <= w1_on_max_kb, 'switches on: ${arms[1].committed} KB (bar ${w1_on_max_kb})'
	assert median(arms[1].ops) >= 0.98 * median(arms[0].ops), 'ops/s ${arms[1].ops} vs ${arms[0].ops}'
}
