// vtest vflags: -gc vgc -d vgc_closure_owned
// vtest build: macos
// cx-home/v#105 part 5: C memory is not scanned, so a capturing closure handed
// to a C function keeps its context pinned until `closure.release` — the rule
// before the collector owned closure contexts. A thread C starts (not a V
// `spawn`) is not registered with the collector: its stack is never scanned.
#include <pthread.h>
#include <stdlib.h>
#include "@DIR/closure_collector_owned_c_test.h"

const mb = 1 << 20

// pthread_t is a pointer on macOS
fn C.pthread_create(thread &voidptr, attr voidptr, start voidptr, arg voidptr) int
fn C.pthread_join(thread voidptr, ret &voidptr) int
fn C.usleep(us u32) int
fn C.qsort(base voidptr, n usize, size usize, cmp voidptr)

type V105Cb = fn (int) int

@[typedef]
struct C.V105Holder {
mut:
	cb  V105Cb
	pad int
}

fn C.v105_register(f V105Cb)
fn C.v105_call_registered(x int) int
fn C.v105_holder_new() &C.V105Holder
fn C.v105_holder_set(h &C.V105Holder, v C.V105Holder)
fn C.v105_holder_call(h &C.V105Holder, x int) int

fn churn() {
	for _ in 0 .. 8 {
		mut g := []u8{len: mb, init: u8(0xee)}
		g[0] = 1
	}
	gc_collect()
}

type StartFn = fn (voidptr) voidptr

@[noinline]
fn start_c_thread(seed u8, t &voidptr) {
	a := []u8{len: mb, init: seed}
	f := StartFn(fn [a] (_ voidptr) voidptr {
		// the collector runs while this thread sleeps; nothing reaches the
		// context but this thread's own (unscanned) frames and C's
		C.usleep(150_000)
		for b in a {
			if b != a[0] {
				return voidptr(usize(0xbad))
			}
		}
		return voidptr(usize(a[0]))
	})
	C.pthread_create(t, unsafe { nil }, voidptr(f), unsafe { nil })
}

fn test_a_closure_c_runs_on_its_own_thread_keeps_its_context() {
	for r in 0 .. 6 {
		seed := u8(r + 7)
		mut t := unsafe { nil }
		start_c_thread(seed, &t)
		for _ in 0 .. 6 {
			churn()
		}
		mut ret := unsafe { nil }
		C.pthread_join(t, &ret)
		assert usize(ret) == usize(seed), 'round ${r}: the context of a closure C started a thread with was freed (got ${usize(ret):x})'
	}
}

fn test_a_comparator_given_to_qsort_keeps_its_context() {
	mut xs := []int{len: 4000, init: (index * 7919) % 4001}
	salt := []u8{len: mb, init: u8(3)}
	mut calls := 0
	mut pc := &calls
	cmp := fn [salt, mut pc] (a &int, b &int) int {
		unsafe {
			*pc += 1
			if *pc == 1000 {
				churn()
				churn()
			}
		}
		if salt[salt.len - 1] != 3 {
			return 0
		}
		return if *a < *b {
			-1
		} else if *a > *b {
			1
		} else {
			0
		}
	}
	C.qsort(xs.data, usize(xs.len), sizeof(int), voidptr(cmp))
	for i in 1 .. xs.len {
		assert xs[i - 1] <= xs[i], 'qsort with a closure comparator left ${xs[i - 1]} before ${xs[i]}'
	}
}

// the closure answers seed + x while its 1 MB context is intact, 0xbad once it
// was freed and reused (churn fills freed blocks with 0xee)
@[noinline]
fn seeded_cb(seed u8) V105Cb {
	a := []u8{len: mb, init: seed}
	return fn [a] (x int) int {
		for b in a {
			if b != a[0] {
				return 0xbad
			}
		}
		return int(a[0]) + x
	}
}

@[noinline]
fn register_with_c(seed u8) {
	C.v105_register(seeded_cb(seed))
}

fn test_a_callback_a_c_library_keeps_is_called_after_10_cycles() {
	for r in 0 .. 4 {
		seed := u8(r + 21)
		register_with_c(seed)
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v105_call_registered(5)
		assert got == int(seed) + 5, 'round ${r}: the context of a callback C keeps was freed (got ${got:x})'
	}
}

@[noinline]
fn store_in_c_struct_field(h &C.V105Holder, seed u8) {
	unsafe {
		h.cb = seeded_cb(seed)
	}
}

@[noinline]
fn store_c_struct_value(h &C.V105Holder, seed u8) {
	C.v105_holder_set(h, C.V105Holder{
		cb: seeded_cb(seed)
	})
}

fn test_a_closure_stored_in_a_c_struct_keeps_its_context() {
	for r in 0 .. 4 {
		seed := u8(r + 41)
		h := C.v105_holder_new()
		store_in_c_struct_field(h, seed)
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v105_holder_call(h, 3)
		assert got == int(seed) + 3, 'round ${r}: the context of a closure assigned to a C struct field was freed (got ${got:x})'
	}
	for r in 0 .. 4 {
		seed := u8(r + 61)
		h := C.v105_holder_new()
		store_c_struct_value(h, seed)
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v105_holder_call(h, 3)
		assert got == int(seed) + 3, 'round ${r}: the context of a closure in a C struct value handed to C was freed (got ${got:x})'
	}
}
