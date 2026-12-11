// https://github.com/cx-home/cx-core-code/issues/417 (DESIGN-417, the 10/10 rule): a lifted
// one-thread pacer's bound is the lift's marked-set bound plus a tenth of the heap's footprint read
// without the headroom it raised (no ratchet); two readings over a tenth lift, one under a fiftieth
// ends it. Drives the white-box self-check in module builtin (vgc_one_lift_tenth_selftest); the
// run is vgc_one_lift_tenth_test.v.
//
//   ./v test bench/parallel-alloc/vgc_one_lift_tenth_rule_test.v
module main

fn test_the_lift_spends_at_most_a_tenth_of_the_heap() {
	rc := vgc_one_lift_tenth_selftest()
	assert rc == 0, 'vgc_one_lift_tenth_selftest check ${rc}'
}
