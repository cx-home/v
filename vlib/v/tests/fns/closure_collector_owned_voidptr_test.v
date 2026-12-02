// vtest vflags: -gc vgc -d vgc_closure_owned
// vtest build: !windows
// cx-home/v#105 R2: a capturing closure that reaches C as a voidptr — through
// a voidptr variable, or a V function's voidptr parameter — or that builtin's
// at_exit hands to C.atexit, is held only by memory the collector never scans,
// so its context stays pinned as a fn-typed C argument's is.
#include "@DIR/closure_collector_owned_voidptr_test.h"

const mb = 1 << 20

type V105PCb = fn (int) int

fn C.v105p_keep(f voidptr)
fn C.v105p_call(x int) int
fn C._exit(code int)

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
fn seeded_cb(seed u8) V105PCb {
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
fn keep_through_a_voidptr_variable(seed u8) {
	p := voidptr(seeded_cb(seed))
	C.v105p_keep(p)
}

fn test_a_closure_given_to_c_through_a_voidptr_variable_keeps_its_context() {
	for r in 0 .. 4 {
		seed := u8(r + 81)
		keep_through_a_voidptr_variable(seed)
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v105p_call(4)
		assert got == int(seed) + 4, 'round ${r}: the context of a closure given to C through a voidptr variable was freed (got ${got:x})'
	}
}

@[noinline]
fn hand_to_c(p voidptr) {
	C.v105p_keep(p)
}

@[noinline]
fn keep_through_a_voidptr_parameter(seed u8) {
	hand_to_c(voidptr(seeded_cb(seed)))
}

fn test_a_closure_given_to_c_through_a_v_voidptr_parameter_keeps_its_context() {
	for r in 0 .. 4 {
		seed := u8(r + 101)
		keep_through_a_voidptr_parameter(seed)
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v105p_call(6)
		assert got == int(seed) + 6, 'round ${r}: the context of a closure given to C through a V voidptr parameter was freed (got ${got:x})'
	}
}

// at_exit: the callback runs after every test; a freed context exits 3, so the
// test file fails on its exit code
@[noinline]
fn register_at_exit(seed u8) {
	a := []u8{len: mb, init: seed}
	at_exit(fn [a, seed] () {
		for b in a {
			if b != seed {
				eprintln('cx-home/v#105 R2: the context of an at_exit closure was freed')
				C._exit(3)
			}
		}
	}) or { panic(err) }
}

fn test_an_at_exit_closure_keeps_its_context() {
	register_at_exit(u8(121))
	for _ in 0 .. 10 {
		churn()
	}
	assert true
}
