// An explicit collection keeps nothing a returned call left at the depth of
// the collection's own entry frame (cx-home/v#102): vgc_force_collect's and
// gc_collect's frames are laid before their dead-stack clear runs, and a slot
// they write only after the collection held a sibling call's dead pointer —
// vgc_const_word_test's and vgc_slab_word_test's control rounds kept their
// 4 MB block that way in a plain `v` build (rc 2). Drives the white-box
// self-check in module builtin (vgc_force_collect_frame_selftest).
//
//   ../../v test bench/parallel-alloc/vgc_force_collect_frame_test.v
//   ../../v -gc e test bench/parallel-alloc/vgc_force_collect_frame_test.v
//
// Requires the vgc backend (the default, or -gc e); the self-check is absent
// under -gc boehm/none.
module main

fn test_an_explicit_collection_keeps_nothing_a_returned_frame_at_its_depth_named() {
	rc := vgc_force_collect_frame_selftest()
	// 0 = ok; 1 = setup precondition; 2 = vgc_force_collect kept the block;
	// 3 = gc_collect kept it.
	assert rc == 0
}
