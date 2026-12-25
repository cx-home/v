// vgc_pace_naps_test.v — threads that sleep between their steps go on reading as blocked
// (https://github.com/cx-home/cx-platform-agent/issues/117).
//
// The pacer takes threads that run one at a time for one thread (vgc_apart_next). The
// blocked rule (vgc_mutators_blocked) must go on counting them all: threads that allocate and
// mostly wait, beside which a dear collection says nothing about the program's own pace, so it
// must not raise the headroom. Counted as one it was off, and four such threads over 8 MB took
// 27.7 MB of headroom for 8, 47 MB of peak RSS for 27.
// Bar: at most one cycle in twenty has more than 12 MB of headroom (the per-thread floor is 8).
// A loaded box can give a single cycle more, with the rule or without. And at most twice the
// collections of VGC_TURNS_PCT=0: such threads keep the pace of their number.
//
// Run: ./v test bench/parallel-alloc/vgc_pace_naps_test.v
module main

import os

const over_kb = 12 * 1024

// over_bar: the cycle lines with more headroom than the bar, and all of them
fn over_bar(exe string, env string) (int, int) {
	r := os.execute('${env} VGC_GCTRACE=1 ${os.quoted_path(exe)}')
	assert r.exit_code == 0, r.output
	assert r.output.contains('NAPS kept='), r.output
	mut over := 0
	mut n := 0
	for line in r.output.split_into_lines() {
		if line.starts_with('[gc ') && line.contains(' headroom=') {
			if line.all_after(' headroom=').all_before('KB').int() > over_kb {
				over++
			}
			n++
		}
	}
	return over, n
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
	over, n := over_bar(exe, '')
	bover, bn := over_bar(exe, 'VGC_TURNS_PCT=0')
	println('NAPS ${over} of ${n} cycles over ${over_kb} KB of headroom (VGC_TURNS_PCT=0: ${bover} of ${bn})')
	assert n >= 40, 'only ${n} cycle lines: the run did not exercise the pacer'
	assert over * 20 <= n, '${over} of ${n} cycles have over ${over_kb} KB of headroom: the blocked rule no longer sees threads that sleep between steps'
	assert n <= bn * 2, '${n} collections against ${bn}: threads that sleep between steps pace as one'
}
