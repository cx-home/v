// https://github.com/cx-home/cx-core-code/issues/414 (https://github.com/cx-home/v/issues/123): a thread counts as an allocating thread only
// when its bytes since the last stop are at least a tenth of the largest thread's (shares 100/3,
// 100/9, 100/11, a tenth, 8 equal, 20 equal under the ~1 MB stamp, 87/2, a server's 2 busy of 87).
// Over two intervals: short after long, eight equal, a thread new this interval, an idle writer, div 0.
// Drives the white-box self-check in module builtin (vgc_acct_share_selftest); the run is
// vgc_pace_share_test.v.
//
//   ./v test bench/parallel-alloc/vgc_acct_share_test.v
module main

fn test_a_thread_counts_only_with_a_tenth_of_the_largest_threads_bytes() {
	rc := vgc_acct_share_selftest()
	assert rc == 0, 'vgc_acct_share_selftest check ${rc}'
}
