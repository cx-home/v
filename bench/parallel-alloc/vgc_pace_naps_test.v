// vgc_pace_naps_test.v — threads that sleep between their steps go on reading as blocked
// (https://github.com/cx-home/cx-platform-agent/issues/117).
//
// The pacer counts threads that take turns as one (vgc_acct_awake), and leaves the parked ones out.
// The blocked rule (vgc_mutators_blocked) looks for exactly those: threads that allocate and
// mostly wait, beside which a dear collection says nothing about the program's own pace, so it
// must not raise the headroom. With the parked threads left out of its count too it saw one
// thread, was off, and four such threads over 8 MB took 27.7 MB of headroom for 8, 47 MB of peak
// RSS for 27.
// Bar: the largest headroom of the run is at most 1.5 times VGC_ACCT_PARKED=1's, the count that
// has every thread.
//
// Run: ./v test bench/parallel-alloc/vgc_pace_naps_test.v
module main

import os

fn headroom_max(exe string, env string) (int, int) {
	r := os.execute('${env} VGC_GCTRACE=1 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains('NAPS kept='), r.output
	mut top := 0
	mut n := 0
	for line in r.output.split_into_lines() {
		if line.starts_with('[gc ') && line.contains(' headroom=') {
			kb := line.all_after(' headroom=').all_before('KB').int()
			if kb > top {
				top = kb
			}
			n++
		}
	}
	return top, n
}

fn test_threads_that_sleep_between_steps_keep_their_headroom() {
	src := os.join_path(os.dir(@FILE), 'pace_naps', 'naps.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_pace_naps_${os.getpid()}')
	defer {
		os.rm(exe) or {}
	}
	b :=
		os.execute('${os.quoted_path(@VEXE)} -prod -gc e -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	now, n := headroom_max(exe, '')
	before, bn := headroom_max(exe, 'VGC_ACCT_PARKED=1')
	println('NAPS largest headroom ${now} KB over ${n} cycles (VGC_ACCT_PARKED=1: ${before} KB over ${bn})')
	assert n >= 40 && bn >= 40, 'only ${n} and ${bn} cycle lines: the run did not exercise the pacer'
	assert now * 2 <= before * 3, 'the headroom of threads that sleep between steps rose from ${before} to ${now} KB: the blocked rule no longer sees them'
}
