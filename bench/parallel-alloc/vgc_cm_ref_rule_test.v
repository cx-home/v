// vgc_cm_ref_rule_test.v — the pause a concurrent cycle's stops are judged by
// (https://github.com/cx-home/v/issues/119, design
// https://github.com/cx-home/v/issues/119#issuecomment-7570970507), as a pure function of
// P (the last stop-the-world full's pause), M0 (its marked set), M (this cycle's marked set)
// and own (this cycle's two stops plus its own mark):
//   ref = P                              when M <= M0 or M0 == 0
//   ref = max(P, own)                    when M > M0 (https://github.com/cx-home/v/issues/141;
//                                        #119 had max(P, min(P x M / M0, own)))
// The back-off's rule is unchanged: back off when 2 x (stop1 + stop2) >= ref.
// Rows (vgc_cm_ref_selftest, module builtin; 0 = ok, else the first failed row):
//   1. pbm1's red run (pv119c/red-1.out): P 1,570 us over 879 KB, a 38 MB concurrent cycle
//      whose stops + mark read 37,008 us -> 37,008 us (the pause scaled by the marked sets
//      alone reads about 69 ms: half the pause becomes about a quarter, a weaker bound)
//   2. M <= M0 -> P
//   3. a grown heap whose scaled pause is under own -> own (#119 read the scaled pause)
//   4. own under P -> P
//   5. M0 0 -> P
//   6. https://github.com/cx-home/v/issues/141: pbm1 ds222b/a1 trace4's gc 56 (P 446 us over
//      8 MB, an 81 MB cycle with stops 2,690 us and own 12,216 us; the stop-the-world fulls
//      its back-off sent paused 11.8-16.0 ms) -> own, so 2 x stops does not back off
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_cm_ref_rule_test.v
module main

fn test_the_back_off_reference_is_bounded_by_the_cycles_own_measurement() {
	rc := vgc_cm_ref_selftest()
	assert rc == 0, 'vgc_cm_ref_selftest: row ${rc} failed'
}
