// vgc_perm_struct_init_test.v — https://github.com/cx-home/v/issues/113: the
// field stores of a heap struct literal reach the write barrier when a
// collection ran after the literal's allocation (in a field's expression, or
// inside the allocation itself, which claims its slot before the pacer's
// check): the object is promoted (VGC_PERM_CYCLE) with stores still to land.
// (VGC_YOUNG=1 ages it the same way and is not handled: see
// vgc_perm_init_loop_test.v.) The epoch arm (perm_epoch_thread.v): the epoch of
// vgc_set_permanent taken while a second thread sits in an init: loop of struct
// literals, the promoting stop suspending it there — a guard (green on V main
// 53386211f4: the epoch's promotion leaves its spans dirty and its young_bits
// re-scan a permanent holder every cycle). Built WITHOUT -d vgc_cm_verify (its re-mark keeps a
// missed object alive and hides the loss): every leaf read back whole, bad=0.
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_perm_struct_init_test.v
module main

import os

fn test_struct_literal_fields_survive_a_promotion() {
	src := os.join_path(@DIR, 'permanent', 'perm_struct_init.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_perm_struct_init_${os.getpid()}')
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

fn test_epoch_taken_while_a_thread_fills_an_init_loop() {
	src := os.join_path(@DIR, 'permanent', 'perm_epoch_thread.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_perm_epoch_thread_${os.getpid()}')
	r :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert r.exit_code == 0, r.output
	defer {
		os.rm(exe) or {}
	}
	for env in ['VGC_CM=0', 'VGC_CM=1', 'VGC_CM=2'] {
		o := os.execute('${env} ${os.quoted_path(exe)}')
		assert o.exit_code == 0, '${env}: rc=${o.exit_code} ${o.output}'
		assert o.output.contains(' bad=0'), '${env}: ${o.output}'
	}
}
