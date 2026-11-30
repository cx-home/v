// vgc_pool_batch_headroom_test.v — a thread-scaled stash batch takes at most its share of the
// headroom (https://github.com/cx-home/cx-platform-fabric/issues/5, peak memory).
//
// cx-private#2040 scaled a stash refill's batch by x min(4 x T, 16), T the larger of the live
// mutators and the threads that allocated since the last stop. A server's parked threads count:
// cx store-serve under the fabric rows' 3x1 load (27-45 live threads, 3-7 allocating, marked 4-5
// MB, an 8 MB headroom) took 64 one-page spans a refill on each allocating thread and read 44 MB
// of peak RSS against 33 MB with the one-thread batch (VGC_POOL_BATCH_THREADS=0; dev2 arm64,
// native kit cx-f5j-P-8319cac, interleaved x3; fabric-serve 18 -> 16-17 MB). The spec
// (vgc_pool_batch_headroom_selftest): with T threads the batches together stay within a quarter
// of the headroom, never under the one-thread batch, and a headroom that holds the x16 keeps it.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_pool_batch_headroom_test.v
module main

fn test_a_thread_scaled_batch_takes_at_most_its_share_of_the_headroom() {
	r := vgc_pool_batch_headroom_selftest()
	assert r == 0, 'vgc_pool_batch_headroom_selftest case ${r} (1x: a batch under the one-thread batch; 2x: T threads\' batches past a quarter of the headroom; 3: a 64 MB headroom lost the x16)'
}
