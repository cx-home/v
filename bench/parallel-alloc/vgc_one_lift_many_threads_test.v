// vgc_one_lift_many_threads_test.v — many slow threads do not take the one-thread lift
// (https://github.com/cx-home/cx-examples/issues/249, mandelbrot 16000's peak memory row).
//
// The pacer reads a program as one allocating thread when its stops count at most one thread
// past 64 KB (vgc_pace_one_thread), and an expensive one-thread program may lift its headroom
// from the quarter of its marked set to twice it (https://github.com/cx-home/v/issues/94, RULING
// 94-CARVE (b)). A program of many slow threads is counted as nobody, so it paced as one thread
// and took the lift: cx's mandelbrot starts 28 [par] workers a map, their first allocations
// pass a ~300 KB goal three times in 2 ms, and the lift carried the headroom 304 -> 609 ->
// 1,218 KB while the workers' start-up data was live — the run's peak fell there. With eight
// or more live mutators none of which the stop counted, the lift is not taken
// (vgc_one_lift_applies); five live threads (put-docs), one thread alone and a counted thread
// among idle ones keep it. VGC_ONE_LIFT_MANY=1 is the head. Drives the white-box self-check in
// module builtin (vgc_one_lift_many_selftest).
//
//   ../../v -gc e test bench/parallel-alloc/vgc_one_lift_many_threads_test.v
module main

fn test_many_slow_threads_do_not_take_the_one_thread_lift() {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	rc := vgc_one_lift_many_selftest()
	assert rc == 0, 'vgc_one_lift_many_selftest check ${rc}'
}
