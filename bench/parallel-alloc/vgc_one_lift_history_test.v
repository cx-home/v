// vgc_one_lift_history_test.v — the one-thread lift's state is a function of the program's
// reading, not of its start (https://github.com/cx-home/cx-core-code/issues/396, DESIGN-396).
//
// The lift is entered after vgc_one_lift_after readings over the band's grow line (a tenth)
// taken at the quarter, and was left only on a reading under the shrink line (a fiftieth) taken
// at the lifted headroom, which reads the quarter's reading over the lift factor k. A program
// whose quarter reading r lay between 0.02 x k and 0.1 never entered from the quarter and never
// left once lifted: its start-up picked the mode (k = 2: 0.04-0.1, two collection counts 2x
// apart on the a-std kit walker); at k = 8 the lines cross the other way and r between 0.1 and
// 0.16 flapped. For r in 0.03 / 0.05 / 0.09 / 0.12 / 0.2 and k in 2 / 4 / 8, driven 20 readings
// from both start states, both must end in the same state and keep it over the last 10. Drives
// the white-box self-check in module builtin (vgc_one_lift_history_selftest).
//
//   ../../v -gc e test bench/parallel-alloc/vgc_one_lift_history_test.v
module main

fn test_the_one_thread_lift_has_one_state_a_reading() {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	rc := vgc_one_lift_history_selftest()
	assert rc == 0, 'vgc_one_lift_history_selftest check ${rc} (100 x r case + 10 x k case + the start that moved, 9 = two different ends)'
}
