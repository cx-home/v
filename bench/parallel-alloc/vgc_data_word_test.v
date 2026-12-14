// A data-segment word the collector wrote between a cycle's root scan and the
// verifier's is not a reference (https://github.com/cx-home/v/issues/132, the
// class of its first and third causes: vgc_mtr_defer's byte tally, the
// permanent range's length): both scans run inside one stop, no mutator runs
// between them. -d vgc_cm_verify presented the word's new value and counted
// the object it named as one the cycle missed (0x1910). The verifier now keeps
// the bytes the cycle's scan read and leaves a word that changed since.
// Drives the white-box self-check in module builtin (vgc_data_word_selftest)
// through permanent/data_word.v, built with -d vgc_cm_verify.
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_data_word_test.v
//
// Requires -gc e (the vgc backend); the self-check is absent under -gc boehm/none.
module main

import os

fn test_the_verifier_leaves_a_data_word_the_collector_wrote_between_the_scans() {
	src := os.join_path(@DIR, 'permanent', 'data_word.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_data_word_${os.getpid()}')
	b :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -d vgc_cm_verify -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	defer {
		os.rm(exe) or {}
	}
	r := os.execute(os.quoted_path(exe))
	// 0 = ok; 1, 2 = a precondition; 3 = the verifier counted the object a
	// collector-written data word names.
	assert r.output.contains('data_word rc=0'), r.output
	assert r.exit_code == 0, r.output
}
