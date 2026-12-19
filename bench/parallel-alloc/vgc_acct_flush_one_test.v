// One allocating thread's accounting flush follows the cycle's budget when
// vgc_acct_flush_one_div is set (https://github.com/cx-home/v/issues/140 slice S2): budget / d,
// at least 64 KB, at most 1 MB; the divisor 0 keeps the fixed 1 MB (VGC_ACCT_FLUSH_ONE_DIV).
// Drives the white-box self-check in module builtin (vgc_acct_flush_one_selftest).
//
//   ../../v -gc e -cc cc test bench/parallel-alloc/vgc_acct_flush_one_test.v
//
// Requires -gc e (the vgc backend).
module main

fn test_one_thread_flush_follows_the_budget_over_the_divisor_and_keeps_1_mb_at_0() {
	rc := vgc_acct_flush_one_selftest()
	// 0 = ok; 1 = no slot; 2 = the formula; 3 = d = 16 left 1 MB; 4 = under 64 KB; 5 = d = 0 scaled
	assert rc == 0
}
