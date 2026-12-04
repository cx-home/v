// vgc_perm_struct_init_test.v — https://github.com/cx-home/v/issues/113: the
// field stores of a heap struct literal reach the write barrier when a
// collection ran after the literal's allocation (in a field's expression, or
// inside the allocation itself, which claims its slot before the pacer's
// check): the object is promoted (VGC_PERM_CYCLE) or aged (VGC_YOUNG=1) with
// stores still to land. Built WITHOUT -d vgc_cm_verify (its re-mark keeps a
// missed object alive and hides the loss): every leaf read back whole, bad=0.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_struct_init_test.v
module main

import os

fn test_struct_literal_fields_survive_promotion_and_aging() {
	src := os.join_path(@DIR, 'permanent', 'perm_struct_init.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_perm_struct_init_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	defer {
		os.rm(exe) or {}
	}
	for env in ['VGC_CM=0', 'VGC_PERM_CYCLE=3 VGC_CM=0', 'VGC_PERM_CYCLE=3 VGC_CM=1',
		'VGC_PERM_CYCLE=3 VGC_CM=2', 'VGC_YOUNG=1 VGC_CM=0', 'VGC_YOUNG=1 VGC_CM=1'] {
		o := os.execute('${env} ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code} ${o.output}'
		assert o.output.contains(' bad=0'), '${env}: ${o.output}'
	}
}
