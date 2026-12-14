// A permanent object's word that is older than the object it names is not a
// reference (https://github.com/cx-home/v/issues/132, the second cause): the
// address of memory the program mapped and gave back, left in an object it
// keeps, names whatever the heap carves there later. A cycle never reads the
// word (no store touched its holder); -d vgc_cm_verify, which re-marks every
// permanent object it reaches, followed it and counted the object as one the
// cycle missed (0x1910) — cx's fused_stmt_scratch_test aborted on it under
// VGC_VERIFY_FATAL=1. The verifier now keeps a shadow of the permanent
// objects' words and leaves a word unchanged since a scan at which it named no
// young object; a store no barrier covered is still counted.
// Drives the white-box self-check in module builtin (vgc_stale_word_selftest)
// through permanent/stale_word.v, built with -d vgc_cm_verify.
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_stale_word_test.v
//
// Requires -gc e (the vgc backend); the self-check is absent under -gc boehm/none.
module main

import os

fn test_the_verifier_leaves_a_stale_word_and_counts_an_unbarriered_store() {
	src := os.join_path(@DIR, 'permanent', 'stale_word.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_stale_word_${os.getpid()}')
	b :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -d vgc_cm_verify -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	defer {
		os.rm(exe) or {}
	}
	r := os.execute(os.quoted_path(exe))
	// 0 = ok; 1, 2, 5, 6 = a precondition; 3 = the verifier counted the object a
	// stale word names; 4 = it did not count an unbarriered store.
	assert r.output.contains('stale_word rc=0'), r.output
	assert r.exit_code == 0, r.output
}
