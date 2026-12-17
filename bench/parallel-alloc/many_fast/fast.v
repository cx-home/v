// fast.v — vgc_many_fast_threads_test's fixture (https://github.com/cx-home/v/issues/136):
// one thread allocates slowly first, so the pacer rests at its one-thread headroom (256 KB);
// then THREADS threads start together and each allocates and drops ALLOCS small objects.
// Prints the process's CPU cycles per allocation of the THREADS phase (proc_pid_rusage,
// alloc_scale/cycles.h; 0 where not kept; THREADS=1 is the unit's cost). Run under VGC_GCTRACE=1:
// the test counts the collections at the 256 KB headroom from the trace.
//
//   VGC_GCTRACE=1 THREADS=28 ALLOCS=250000 ./fast
module main

import os
import time

#include "@DIR/../alloc_scale/cycles.h"

fn C.vgc_as_cycles() u64

struct Small {
	a u64
	b u64
	n &Small = unsafe { nil }
}

struct Gate {
mut:
	go u32
}

fn churn(n int, seed u64) u64 {
	mut acc := u64(seed)
	mut prev := &Small(unsafe { nil })
	for i in 0 .. n {
		mut s := &Small{
			a: acc
			b: u64(i)
			n: prev
		}
		acc += s.a ^ s.b
		// keep one object reachable from the next, then drop the chain
		prev = if i & 7 == 0 { &Small(unsafe { nil }) } else { s }
	}
	return acc
}

fn worker(n int, seed u64, gate &Gate) u64 {
	// a worker starts slowly (a [par] worker opens its connection first): a few KB, then
	// asleep, while the main thread's bytes bring the stops — so the stops count nobody among
	// 8 or more live threads, which is the state the rules under test were made for
	mut acc := u64(0)
	for C.vgc_atomic_load_u32(&gate.go) == 0 {
		acc += churn(16, seed)
		time.sleep(1 * time.millisecond)
	}
	return acc + churn(n, seed)
}

fn main() {
	threads := os.getenv_opt('THREADS') or { '28' }.int()
	allocs := os.getenv_opt('ALLOCS') or { '250000' }.int()
	mut sink := u64(0)
	// one slow thread: ~100 KB, then asleep, so every collection reads cheap and the
	// headroom stays at the one-thread clamp
	for r in 0 .. 12 {
		sink += churn(3000, u64(r))
		time.sleep(20 * time.millisecond)
	}
	mut gate := &Gate{}
	mut hs := []thread u64{cap: threads}
	for t in 0 .. threads {
		hs << spawn worker(allocs, u64(t), gate)
	}
	// three or more stops with the workers live and slow
	for r in 0 .. 12 {
		sink += churn(3000, u64(r))
		time.sleep(10 * time.millisecond)
	}
	eprintln('fast: workers start')
	c2 := C.vgc_as_cycles()
	C.vgc_atomic_store_u32(&gate.go, 1)
	for h in hs {
		sink += h.wait()
	}
	c3 := C.vgc_as_cycles()
	many := f64(c3 - c2) / (f64(allocs) * f64(threads))
	println('fast threads=${threads} allocs=${allocs} cyc/alloc=${many:.2f} sink=${sink}')
}
