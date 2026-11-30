// vgc_small_live_parked_test.v — the small-live floor counts the threads that allocate, not the
// parked ones (https://github.com/cx-home/cx-platform-fabric/issues/5, peak memory).
//
// cx fabric-serve under the fabric rows' 3x1 load marks under 1 MB with 15 live threads, a few of
// them allocating. The small-live rule (cx-examples#249: at most six threads over a live set under
// 2 MB get half the several-thread floor's low clamp) counted the larger of the live mutators and
// the allocating threads, so fabric-serve read 15 and paced to the full 4 MB clamp: 17 MB of peak
// RSS against 14 MB with the half clamp (dev2 arm64). A store-free model (three threads serving
// requests over a ~1 MB ring, twelve threads parked) reads 13-14 MB on V main, 9 MB with the stash
// batch bounded by the headroom, 7 MB with the parked threads left out of the small-live count
// (6 MB without the parked threads), at equal ops. The spec: vgc_small_live_parked_selftest.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_small_live_parked_test.v
module main

fn test_the_small_live_floor_counts_the_threads_that_allocate() {
	r := vgc_small_live_parked_selftest()
	assert r == 0, 'vgc_small_live_parked_selftest case ${r} (1: parked threads kept the full clamp; 2: seven allocating threads lost it; 3: the stash multiplier stopped counting the live mutators)'
}
