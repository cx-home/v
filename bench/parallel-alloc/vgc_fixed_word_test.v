// A V const or global whose type is a fixed array of a pointer-free element
// (a `[2]u64` tally, a `[4]u32` table, a const table of integers) is not a
// root (https://github.com/cx-home/v/issues/133): cgen's vnoscan section took
// scalars only, so the data-segment scan read such arrays as 8-byte words and
// a word in the arenas' address range rooted whatever was carved there. An
// address-sized array (`[2]usize`) stays a root.
// Drives the white-box self-check in module builtin (vgc_fixed_word_selftest).
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_fixed_word_test.v
//
// Requires -gc e (the vgc backend); the self-check is absent under -gc boehm/none.
module main

fn test_a_pointer_free_fixed_array_naming_a_dropped_block_does_not_keep_it() {
	rc := vgc_fixed_word_selftest()
	// 0 = ok; 1 = setup precondition; 2 = the control round kept the block;
	// 3 = the [2]u64 global kept it; 4 = the [4]u32 global kept it;
	// 5 = the const [2]u64 table kept it; 6 / 7 / 8 = that probe is not in an
	// excluded range; 9 = the [2]usize global did not keep it; 10 / 11 = a
	// const array's static data kept it / is not in an excluded range.
	assert rc == 0
}
