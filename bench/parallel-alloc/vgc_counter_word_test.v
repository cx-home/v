// The collector's own C counters are not roots (https://github.com/cx-home/v/issues/142):
// vgc_dsc counts scanned bytes, asked pages and stop nanoseconds, lay in the scanned data
// segment, and a root scan moves the very words it reads — two scans under one stop named two
// different objects, which -d vgc_cm_verify reported as 1 to 6 objects missed by the cycle's mark.
// Drives the white-box self-check in module builtin (vgc_counter_word_selftest).
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_counter_word_test.v
//
// Requires -gc e (the vgc backend); the self-check is absent under -gc boehm/none.
module main

fn test_a_collector_counter_naming_a_dropped_block_does_not_keep_it() {
	rc := vgc_counter_word_selftest()
	// 0 = ok; 1 = setup precondition; 2 = the control round kept the block; 3 = counter 20
	// kept it; 4 / 5 = the first / last counter is not in an excluded range.
	assert rc == 0
}
