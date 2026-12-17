// vgc_many_fast_state_test.v — the rule of the many-fast-threads state
// (https://github.com/cx-home/v/issues/136; vgc_many_fast_min doc, vlib/builtin/vgc_d_vgc.c.v).
//
// Eight or more live threads, at most one counted past 64 KB, and eight of the last twelve
// unforced collections expensive: the one-thread lift applies and no class is held on its
// shared span. The table (vgc_many_fast_selftest) reads the history's rule: eight expensive
// readings enter the state and not seven; one reading under the line does not restart the
// count; mandelbrot's three expensive readings a map never pass four of twelve; stops that
// counted the workers leave the history; fewer than eight live threads clear it. The program
// that needs the state is vgc_many_fast_threads_test.v.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_many_fast_state_test.v
module main

fn test_the_rule() {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	assert vgc_many_fast_selftest() == 0
}

fn test_a_one_thread_program_never_enters_the_state() {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	mut keep := [][]u8{}
	for i in 0 .. 20000 {
		keep << []u8{len: 256}
		if keep.len > 64 {
			keep = [][]u8{}
		}
		_ = i
	}
	on, entered, most := vgc_many_fast_probe()
	eprintln('one thread: state ${on}, entered ${entered}, most expensive readings among twelve ${most}')
	assert !on && entered == 0 && most == 0
}
