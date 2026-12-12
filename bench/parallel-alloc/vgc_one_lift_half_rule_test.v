// https://github.com/cx-home/v/issues/124 (DECIDE-1 of its judge): a lifted one-thread pacer's bound
// is at least the whole marked set (RULING (OPERATOR) 08:02 ET 12-12 (A); it was half), its
// quarter-equivalent reading scales by that bound, and
// VGC_ONE_LIFT_HALF=0 is the lift's ramp alone. Drives the white-box self-check in module builtin
// (vgc_one_lift_half_selftest); the run is vgc_one_lift_half_test.v.
//
//   ./v -gc e test bench/parallel-alloc/vgc_one_lift_half_rule_test.v
module main

fn test_the_lift_paces_at_the_whole_marked_set() {
	rc := vgc_one_lift_half_selftest()
	assert rc == 0, 'vgc_one_lift_half_selftest check ${rc}'
}
