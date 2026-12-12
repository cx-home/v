// vgc_one_hot_pool_rule_test.v — https://github.com/cx-home/v/issues/125: the marker plan of a
// HOT one-thread stop (paced as one allocating thread, its collections read expensive by the
// one-thread lift's own state). Such a stop takes the box's free CPUs whatever its mark's work
// reads against the pool's line, keeps the one-thread floor of markers (four, at most the free
// CPUs and the configured count) and keeps it through the mark's back-off; a one-thread stop
// that is not hot, a hot one on a busy box, and a stop paced as several plan as before. The
// rule is a self-check in module builtin (vgc_one_hot_pool_selftest); the program-level read
// is vgc_one_hot_pool_test.v.
//
//   ../../v -gc e test bench/parallel-alloc/vgc_one_hot_pool_rule_test.v
module main

fn test_a_hot_one_thread_stop_takes_the_pool() {
	rc := vgc_one_hot_pool_selftest()
	assert rc == 0, 'vgc_one_hot_pool_selftest check ${rc}'
}
