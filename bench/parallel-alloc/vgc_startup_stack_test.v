// vgc_startup_stack_test.v — the program's frames are laid on zeroed stack
// (https://github.com/cx-home/v/issues/148).
//
// The stack scan is conservative, and a slot a frame reserves and does not
// write keeps the word an earlier call left at that depth. The collector
// zeroes the dead stack under a collection's entry for that reason. The one
// stretch it did not cover is the start of the process: main runs the module
// inits and the collector's start before the program, and every frame of the
// program is then laid on the stack those calls used. On Linux arm64 the test
// function of vgc_metadata_roots_test kept such a word just below its stack
// canary (`X_d61f0200`, a 4-byte constant beside the stale upper half of an
// address), and it named a node of the dropped 245 MB list in 7.6 % of runs.
//
// This file's module init, which runs before main, fills 48 KB of stack with
// a pattern. The test reads the dead stack from 8 KB to 40 KB below its own
// frame, a stretch no call between the start and the test reaches: main must
// have zeroed it (vgc_clear_startup_stack), so the pattern is nowhere in it.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_startup_stack_test.v
module main

fn C.vgc_real_sp() usize

const pattern = u64(0x5ee7_ab1e_0dd5_ba11)

@[noinline]
fn plant(depth int) u64 {
	mut a := [512]u64{}
	for i in 0 .. 512 {
		a[i] = pattern
	}
	mut s := u64(depth)
	if depth > 0 {
		s += plant(depth - 1)
	}
	for i in 0 .. 512 {
		s += a[i] & 1
	}
	return s
}

fn init() {
	_ := plant(11)
}

@[noinline]
fn pattern_words_below() int {
	sp := C.vgc_real_sp() & ~usize(7)
	mut n := 0
	mut p := sp - 40 * 1024
	for p < sp - 8 * 1024 {
		if unsafe { *(&u64(p)) } == pattern {
			n++
		}
		p += 8
	}
	return n
}

fn test_the_start_of_the_process_leaves_no_word_on_the_dead_stack() {
	n := pattern_words_below()
	println('vgc_startup_stack: a module init wrote a pattern on 48 KB of stack; ${n} words of it are left from 8 KB to 40 KB below the test')
	assert n == 0, '${n} words a module init left on the stack are still there when the program runs: a frame slot that is not written would hold one'
}
