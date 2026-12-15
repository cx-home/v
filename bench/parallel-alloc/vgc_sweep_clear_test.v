// vgc_sweep_clear_test.v — https://github.com/cx-home/v/issues/125 V1d: the clear touches only the
// spans the sweep did not already clear. A cycle's first act under the stop was a walk of every
// span in use to zero its mark bits (the row's clear: 6.0 ms over 711 cycles, 17 ns a span, each
// span's descriptor and bits read cold); the sweep had visited the same spans, with those lines in
// cache, at the end of the cycle before. The sweep now clears a non-permanent span's bits at its
// visit and notes it in vgc_clean_bits; the stop clears only the rest.
//
// sweep_clear/churn.v keeps 3,000 linked nodes live (24 B to 48 KB each, about a thousand spans),
// replaces a tenth before each of 120 collections and checks every node after each one. The test
// runs it at VGC_GCTRACE=2 with the sweep's clear (the default) and without (VGC_SWEEP_CLEAR=0)
// and reads cleared= on each '] fixed' line against spans_in_use= on the '] phases' line.
// With: the stop clears at most one span in twenty. Without: nearly all (the fixture has teeth).
// Both: every node reads back whole.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_sweep_clear_test.v
module main

import os

fn build_fixture() string {
	src := os.join_path(@DIR, 'sweep_clear', 'churn.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_sweep_clear_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

struct ClearRead {
	cycles  int
	cleared u64
	spans   u64
}

fn run_arm(exe string, on bool) ClearRead {
	sw := if on { '1' } else { '0' }
	e := '${exe}.${sw}.err'
	defer {
		os.rm(e) or {}
	}
	r :=
		os.execute("perl -e 'alarm 120; exec @ARGV' env VGC_GCTRACE=2 VGC_SWEEP_CLEAR=${sw} ${os.quoted_path(exe)} 2> ${os.quoted_path(e)}")
	assert r.exit_code == 0 && r.output.starts_with('ok'), 'VGC_SWEEP_CLEAR=${sw}: ${r.output}'
	err := os.read_file(e) or { '' }
	mut n := 0
	mut cleared := u64(0)
	mut spans := u64(0)
	for line in err.split_into_lines() {
		if !line.starts_with('[gc ') {
			continue
		}
		// the first ten cycles build the live set
		if line.all_after('[gc ').all_before(']').int() < 10 {
			continue
		}
		if line.contains('] fixed ') {
			n++
			cleared += line.all_after(' cleared=').all_before(' ').u64()
		} else if line.contains('] phases ') {
			spans += line.all_after(' spans_in_use=').all_before(' ').u64()
		}
	}
	return ClearRead{n, cleared, spans}
}

fn test_the_stop_clears_only_the_spans_the_sweep_did_not() {
	exe := build_fixture()
	defer {
		os.rm(exe) or {}
	}
	off := run_arm(exe, false)
	on := run_arm(exe, true)
	eprintln('sweep clear off: ${off.cycles} collections, the stop cleared ${off.cleared} spans of ${off.spans} in use')
	eprintln('sweep clear on:  ${on.cycles} collections, the stop cleared ${on.cleared} spans of ${on.spans} in use')
	assert off.cycles >= 100 && on.cycles >= 100, 'collections: ${off.cycles} / ${on.cycles}'
	assert off.cleared * 10 >= off.spans * 9, 'no teeth: with the sweep clear off the stop cleared ${off.cleared} of ${off.spans}'
	assert on.cleared * 20 <= on.spans, 'the stop cleared ${on.cleared} spans of ${on.spans} in use with the sweep clear on'
}
