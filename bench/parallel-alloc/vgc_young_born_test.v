// vgc_young_born_test.v — https://github.com/cx-home/v/issues/114 step Y5:
// under the young regime an object born marked after a cycle's last stop (the
// alloc-black hook's window) is old at birth, and its initialising stores carry
// no card; young/born_window.v stores a fresh child's pad buffer that way, four
// workers at once, while garbage drives minor cycles. The -d vgc_cm_verify
// build counts every object a minor missed: missed=0 under VGC_YOUNG=1 x
// VGC_CM=0/1 with minors run; the build without the verifier reads every pad
// back whole (bad=0) under VGC_CM=0/1/2.
//
// Run: ./v -gc e -cc cc -enable-globals test bench/parallel-alloc/vgc_young_born_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'young', 'born_window.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_young_born_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn test_the_verifier_counts_no_minor_miss_of_a_born_marked_object() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for env in ['VGC_YOUNG=1 VGC_CM=0', 'VGC_YOUNG=1 VGC_CM=1'] {
		o := os.execute('${env} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code}'
		done := o.output.split_into_lines().filter(it.starts_with('born_window:'))
		assert done.len == 1, '${env}: no result line'
		assert done[0].all_after('minors=').all_before(' ').int() > 0, '${env}: no minor cycle ran: ${done[0]}'
		ml := o.output.split_into_lines().filter(it.contains('] minor n='))
		assert ml.len > 0, '${env}: no minor line'
		assert ml.last().ends_with(' missed=0'), '${env}: a minor missed objects: ${ml.last()}'
		assert done[0].contains(' bad=0 '), '${env}: ${done[0]}'
	}
}

fn test_every_pad_survives_without_the_verifier() {
	exe := build('')
	defer {
		os.rm(exe) or {}
	}
	for env in ['VGC_YOUNG=1 VGC_CM=0', 'VGC_YOUNG=1 VGC_CM=1', 'VGC_YOUNG=1 VGC_CM=2'] {
		o := os.execute('${env} ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code} ${o.output}'
		assert o.output.contains(' bad=0 '), '${env}: ${o.output}'
	}
}

// Y6: a birth in flight at a stop. Built with -d vgc_young_born_spin the
// alloc-black hook spins after it has marked and listed a pointer-bearing
// birth, before the allocation has the object's address, so the stops land
// inside it: a thread stopped there holds only the span and the slot index.
// The minors must still count no miss.
fn test_a_birth_in_flight_at_the_stop_is_not_missed() {
	exe := build('-d vgc_cm_verify -d vgc_young_born_spin')
	defer {
		os.rm(exe) or {}
	}
	for env in ['VGC_YOUNG=1 VGC_CM=0', 'VGC_YOUNG=1 VGC_CM=1'] {
		o := os.execute('${env} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code}'
		done := o.output.split_into_lines().filter(it.starts_with('born_window:'))
		assert done.len == 1, '${env}: no result line'
		assert done[0].all_after('minors=').all_before(' ').int() > 0, '${env}: no minor cycle ran: ${done[0]}'
		ml := o.output.split_into_lines().filter(it.contains('] minor n='))
		assert ml.len > 0, '${env}: no minor line'
		assert ml.last().ends_with(' missed=0'), '${env}: a minor missed objects with the birth in flight: ${ml.last()}'
		assert done[0].contains(' bad=0 '), '${env}: ${done[0]}'
	}
}
