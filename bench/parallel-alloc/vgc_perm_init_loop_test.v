// vgc_perm_init_loop_test.v — https://github.com/cx-home/v/issues/113: the
// stores of an `init:` loop reach the write barrier. The loop's expression
// allocates, so a collection runs inside the fill: under VGC_PERM_CYCLE the
// half-filled buffer is promoted to the permanent generation, and an element
// stored after that stop is reached only through the barrier. (VGC_YOUNG=1, which
// ages the buffer the same way, is out of this test: the young regime is not a
// lever of this milestone and its aging of a half-built object is not handled —
// design-v107h 09:30 / 09:47 12-04.) Built WITHOUT -d vgc_cm_verify (its
// re-mark keeps a missed object alive and hides the loss): every element read
// back whole, bad=0.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_init_loop_test.v
module main

import os

fn test_init_loop_elements_survive_a_promotion() {
	src := os.join_path(@DIR, 'permanent', 'perm_init_loop.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_perm_init_loop_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	defer {
		os.rm(exe) or {}
	}
	for env in ['VGC_CM=0', 'VGC_PERM_CYCLE=3 VGC_CM=0', 'VGC_PERM_CYCLE=3 VGC_CM=1',
		'VGC_PERM_CYCLE=3 VGC_CM=2'] {
		o := os.execute('${env} ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code} ${o.output}'
		assert o.output.contains(' bad=0'), '${env}: ${o.output}'
	}
}
