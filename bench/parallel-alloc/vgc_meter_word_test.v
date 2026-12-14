// The collector's deferred-entry meter (vgc_mtr_defer, a [2]u64 byte and count
// tally) and the verifier's watch bound (vgc_cmv_watch_lo) are integers, not
// roots (https://github.com/cx-home/v/issues/132): the data-segment scan read
// them conservatively, and once the byte tally passed 4.3 GB it named a slot
// in the arenas — under -d vgc_cm_verify every one of 28 misses (0x1910) in
// four cx tests was that word, changed by the deferred pass between the
// cycle's root scan and the verifier's.
// Drives the white-box self-check in module builtin (vgc_meter_word_selftest).
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_meter_word_test.v
//
// Requires -gc e (the vgc backend); the self-check is absent under -gc boehm/none.
module main

fn test_the_collectors_meter_and_watch_words_naming_a_dropped_block_do_not_keep_it() {
	rc := vgc_meter_word_selftest()
	// 0 = ok; 1 = setup precondition; 2 = the control round kept the block;
	// 3 = vgc_mtr_defer[1] kept it; 4 = vgc_mtr_defer[0] kept it;
	// 5 = vgc_cmv_watch_lo kept it.
	assert rc == 0
}
