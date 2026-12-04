// vgc_young_age_test.v — https://github.com/cx-home/v/issues/114: under the
// young regime a full or a minor cycle marks an object a thread's frame names
// while it is still being initialised; it is old from then on and its
// remaining initialising stores carry no card barrier. young/age_struct.v
// builds `&Pair{a: leaf(..), b: full_then_leaf(..)}` (the second field's
// expression forces a full cycle), then runs two minor cycles and reads the
// second field's referent back. Built WITHOUT -d vgc_cm_verify (its re-mark
// keeps a missed object alive and hides the loss): bad=0, every round with its
// minors, under VGC_CM=0/1/2. The regime off (VGC_YOUNG=0) reads bad=0 too.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_young_age_test.v
module main

import os

fn test_a_struct_literal_aged_mid_init_keeps_its_later_field() {
	src := os.join_path(@DIR, 'young', 'age_struct.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_young_age_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	defer {
		os.rm(exe) or {}
	}
	for env in ['VGC_YOUNG=1 VGC_CM=0', 'VGC_YOUNG=1 VGC_CM=1', 'VGC_YOUNG=1 VGC_CM=2', 'ROUNDS=40 VGC_YOUNG=0 VGC_CM=1'] {
		o := os.execute('${env} ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code} ${o.output}'
		assert o.output.contains(' bad=0'), '${env}: ${o.output}'
		if env.starts_with('VGC_YOUNG=1') {
			assert o.output.contains(' no_minor=0 '), '${env}: a round ran no minor cycle: ${o.output}'
		}
	}
	// ARM=two: half-built across two cycles (a full, then a minor, inside the
	// literal): the end of each notes the object again, so the third field's
	// store, after the minor, is scanned by the next minor
	for env in ['VGC_YOUNG=1 VGC_CM=0', 'VGC_YOUNG=1 VGC_CM=1', 'VGC_YOUNG=1 VGC_CM=2'] {
		o := os.execute('ARM=two ${env} ${os.quoted_path(exe)}')
		assert o.exit_code == 0, 'two ${env}: rc=${o.exit_code} ${o.output}'
		assert o.output.contains('age_struct two:'), 'two ${env}: ${o.output}'
		assert o.output.contains(' bad=0'), 'two ${env}: ${o.output}'
		assert o.output.contains(' no_minor=0 '), 'two ${env}: a round ran no minor cycle: ${o.output}'
	}
}
