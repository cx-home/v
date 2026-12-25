// An old object's word that is older than the object it names is not a
// reference (https://github.com/cx-home/v/issues/150): under the young regime a
// minor cycle reads an old object again only after a gated store, and
// -d vgc_cm_verify, which traces every object whole, followed two integers of
// an old object (cx's LazyDef.body_at, a source position) to a slot carved at
// that address since and counted it as missed (0x1910): def_load_scrub_test
// aborted under VGC_VERIFY_FATAL=1. The verifier's shadow of the permanent
// objects (vgc_stale_word_test.v) now covers the old objects too; a store no
// barrier covered is still counted.
// Drives vgc_young_stale_word_selftest in module builtin through
// young/stale_word.v, built with -d vgc_cm_verify.
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_young_stale_word_test.v
//
// Requires -gc e (the vgc backend); the self-check is absent under -gc boehm/none.
module main

import os

fn test_the_verifier_leaves_an_old_objects_stale_word_and_counts_an_unbarriered_store() {
	src := os.join_path(@DIR, 'young', 'stale_word.v')
	exe := os.join_path(os.vtmp_dir(), 'vgc_young_stale_word_${os.getpid()}')
	b :=
		os.execute('${os.quoted_path(@VEXE)} -gc e -cc cc -d vgc_cm_verify -o ${os.quoted_path(exe)} ${os.quoted_path(src)}')
	assert b.exit_code == 0, b.output
	defer {
		os.rm(exe) or {}
	}
	// VGC_CM=0: every cycle here is stop-the-world, so each full one ends
	// before the next step
	r := os.execute('VGC_YOUNG=1 VGC_CM=0 ${os.quoted_path(exe)}')
	// 0 = ok; 1, 2, 5, 6, 7 = a precondition; 3 = the verifier counted the object
	// a stale word names; 4 = it did not count an unbarriered store; 8, 9 = a
	// freed slot kept its shadow. left = the words the re-mark left: the one.
	assert r.output.contains('young_stale_word rc=0 left=1'), r.output
	assert r.exit_code == 0, r.output
}
