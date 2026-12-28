// The counters of a thread's allocator record are not roots: `cold`, two bits a size class, once read
// as an address inside a dropped 24 MB list and kept it marked for the rest of the run.
// Drives the white-box self-check in module builtin (vgc_cache_word_selftest).
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_cache_word_test.v
//
// Requires -gc e (the vgc backend); the self-check is absent under -gc boehm/none.
module main

fn test_a_count_in_a_threads_record_does_not_keep_a_dropped_block() {
	rc := vgc_cache_word_selftest()
	// 0 = ok; 1 = setup precondition; 2 = the control round kept the block; 3 = a saved register did
	// not keep it (the check sees nothing); 4 = a byte count kept it; 5 = the cold counts kept it.
	assert rc == 0
}
