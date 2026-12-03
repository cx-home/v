// gc_collect_keep() is an explicit full collection that merges the free-span
// pool's adjacent spans and keeps the pool committed — unlike gc_collect(),
// which returns the whole pool to the OS
// (https://github.com/cx-home/cx-core-code/issues/309 T11: cx's fused load
// collects once where it returns its table, so the statement after it starts
// with the whole goal headroom and a merged pool). Drives the white-box
// self-check in module builtin (vgc_collect_keep_selftest).
//
//   ../../v test bench/parallel-alloc/vgc_collect_keep_test.v
//   ../../v -prod test bench/parallel-alloc/vgc_collect_keep_test.v
//
// Requires the vgc backend (the default, or -gc e); the self-check is absent
// under -gc boehm/none.
module main

fn test_gc_collect_keep_merges_the_pool_and_keeps_it_committed() {
	rc := vgc_collect_keep_selftest()
	// 0 = ok; 1, 2 = setup preconditions; 3 = no merge (largest span under the
	// adjacent sum); 4 = pool bytes went back to the OS; 5 = the request that
	// fits the merged run started a collection; 6 = it carved arena bytes.
	assert rc == 0
}
