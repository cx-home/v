// vtest vflags: -gc vgc -d vgc_closure_owned
// vtest build: !windows
// cx-home/v#105: a C argument the collector pins (a fn-typed or voidptr
// argument of a C function) whose V expression hoists a statement before the
// call — `f()!`, `f() or { ... }` — must compile and keep the closure's context.
// The pin wrapped the argument by cutting the C text back to where the argument
// began; the hoisted `_result_... _tN = ...;` moved that text, so the cut landed
// inside another line and the C did not compile (vlib/sync/tls_test.v under the
// default switch: `sync__convert_builtin__closure__closure_pin_c(...`).
#include "@DIR/closure_collector_owned_voidptr_test.h"
#include "@DIR/closure_collector_owned_c_test.h"

const mb = 1 << 20

type V105HCb = fn (int) int

fn C.v105p_keep(f voidptr)
fn C.v105p_call(x int) int
fn C.v105_register(f V105HCb)
fn C.v105_call_registered(x int) int

fn churn() {
	for _ in 0 .. 8 {
		mut g := []u8{len: mb, init: u8(0xee)}
		g[0] = 1
	}
	gc_collect()
}

// the closure answers seed + x while its 1 MB context is intact, 0xbad once it
// was freed and reused (churn fills freed blocks with 0xee)
@[noinline]
fn seeded_cb(seed u8) V105HCb {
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
fn cb_as_voidptr(seed u8, fail bool) !voidptr {
	if fail {
		return error('no callback')
	}
	return voidptr(seeded_cb(seed))
}

@[noinline]
fn cb_typed(seed u8, fail bool) !V105HCb {
	if fail {
		return error('no callback')
	}
	return seeded_cb(seed)
}

@[noinline]
fn keep_voidptr_propagated(seed u8) ! {
	C.v105p_keep(cb_as_voidptr(seed, false)!)
}

@[noinline]
fn keep_voidptr_or_block(seed u8) {
	C.v105p_keep(cb_as_voidptr(seed, false) or { panic(err) })
}

@[noinline]
fn keep_typed_propagated(seed u8) ! {
	C.v105_register(cb_typed(seed, false)!)
}

@[noinline]
fn keep_typed_or_block(seed u8) {
	C.v105_register(cb_typed(seed, false) or { panic(err) })
}

fn test_a_voidptr_c_argument_with_a_propagated_result_compiles_and_keeps_its_context() {
	for r in 0 .. 4 {
		seed := u8(r + 31)
		keep_voidptr_propagated(seed)!
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v105p_call(2)
		assert got == int(seed) + 2, 'round ${r}: freed context (got ${got:x})'
	}
}

fn test_a_voidptr_c_argument_with_an_or_block_compiles_and_keeps_its_context() {
	for r in 0 .. 4 {
		seed := u8(r + 41)
		keep_voidptr_or_block(seed)
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v105p_call(3)
		assert got == int(seed) + 3, 'round ${r}: freed context (got ${got:x})'
	}
}

fn test_a_fn_typed_c_argument_with_a_propagated_result_compiles_and_keeps_its_context() {
	for r in 0 .. 4 {
		seed := u8(r + 51)
		keep_typed_propagated(seed)!
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v105_call_registered(4)
		assert got == int(seed) + 4, 'round ${r}: freed context (got ${got:x})'
	}
}

fn test_a_fn_typed_c_argument_with_an_or_block_compiles_and_keeps_its_context() {
	for r in 0 .. 4 {
		seed := u8(r + 61)
		keep_typed_or_block(seed)
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v105_call_registered(5)
		assert got == int(seed) + 5, 'round ${r}: freed context (got ${got:x})'
	}
}

fn test_the_error_path_still_propagates() {
	if _ := cb_as_voidptr(1, true) {
		assert false
	}
	if _ := cb_typed(1, true) {
		assert false
	}
}
