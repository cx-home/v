// vgc_young_free_test.v — https://github.com/cx-home/v/issues/114 step Y5b:
// under the young regime a freed old object's mark bit leaves with the free,
// so the slot's next occupant is born young; young/free_reuse.v frees every
// replaced child, four workers at once, while garbage drives minor cycles, so
// freed slots are taken again while a cycle runs and between cycles. The -d vgc_cm_verify
// build counts every object a minor missed: missed=0 under VGC_YOUNG=1 x
// VGC_CM=0/1 with minors run; the build without the verifier reads every pad
// back whole (bad=0) under VGC_CM=0/1/2.
//
// Run: ./v -gc e -cc cc -enable-globals test bench/parallel-alloc/vgc_young_free_test.v
module main

import os

fn build(extra string) string {
	src := os.join_path(@DIR, 'young', 'free_reuse.v')
	exe := os.join_path(os.vtmp_dir(),
		'vgc_young_free_${os.getpid()}${extra.replace(' ', '_').replace('-', '')}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -enable-globals ${extra} -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	return exe
}

fn test_the_verifier_counts_no_minor_miss_after_a_freed_slot_is_taken_again() {
	exe := build('-d vgc_cm_verify')
	defer {
		os.rm(exe) or {}
	}
	for env in ['VGC_YOUNG=1 VGC_CM=0', 'VGC_YOUNG=1 VGC_CM=1'] {
		o := os.execute('${env} VGC_GCTRACE=2 ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code}'
		done := o.output.split_into_lines().filter(it.starts_with('free_reuse:'))
		assert done.len == 1, '${env}: no result line'
		assert done[0].all_after('minors=').all_before(' ').int() > 0, '${env}: no minor cycle ran: ${done[0]}'
		ml := o.output.split_into_lines().filter(it.contains('] minor n='))
		assert ml.len > 0, '${env}: no minor line'
		assert ml.last().ends_with(' missed=0'), '${env}: a minor missed objects: ${ml.last()}'
		assert done[0].contains(' bad=0 '), '${env}: ${done[0]}'
	}
}

fn test_every_pad_survives_a_freed_slot_taken_again() {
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
