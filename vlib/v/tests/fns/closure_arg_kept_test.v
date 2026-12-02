// The other side of closure_arg_release_test (cx-home/v#103): a capturing closure
// written as an argument is destroyed after the call only when the callee's
// parameter is only ever called. Every callee below that keeps its parameter
// (returns it, stores it, passes it on, captures it, reads it as a value in an
// `or`, `if`, `match`, cast, `dump`, array or struct literal, spawns it) must
// find it alive after 200 other closures have reused any slot freed by mistake.
// The `only_*` callees call it under an `if`, `match`, loop header, `defer`,
// string interpolation, `or` and `unsafe`: their closures may go.

type Cb = fn (int) int

struct Box {
mut:
	f   fn (int) int = unsafe { nil }
	fs  []fn (int) int
	m   map[string]fn (int) int
	cmp fn (&int, &int) int = unsafe { nil }
}

fn only_if(c bool, f fn (int) int) int {
	if c {
		return f(1)
	} else if f(2) > 100 {
		return 3
	}
	return 0
}

fn only_match(k int, f fn (int) int) int {
	return match k {
		0 { f(0) }
		1 { f(1) + f(2) }
		else { 0 }
	}
}

fn only_forcond(f fn (int) int) int {
	mut i := 0
	for f(i) < 1 && i < 3 {
		i++
	}
	for j := f(0); j < f(1); j++ {
		i++
	}
	for x in [f(1), f(2)] {
		i += x
	}
	return i
}

fn only_defer(f fn (int) int) int {
	mut r := 0
	defer {
		r += f(1)
	}
	return r
}

fn only_interp(f fn (int) int) string {
	return 'v=${f(3)}'
}

fn only_or(m map[string]int, f fn (int) int) int {
	return m['x'] or { f(4) }
}

fn only_unsafe_lock(f fn (int) int) int {
	return unsafe { f(5) }
}

fn keep_return(f fn (int) int) fn (int) int {
	return f
}

fn keep_field(mut b Box, f fn (int) int) {
	b.f = f
}

fn keep_array(mut b Box, f fn (int) int) {
	b.fs << f
}

fn keep_map(mut b Box, f fn (int) int) {
	b.m['k'] = f
}

fn keep_pass_on(mut b Box, f fn (int) int) {
	keep_field(mut b, f)
}

fn keep_capture(mut b Box, f fn (int) int) {
	b.f = fn [f] (i int) int {
		return f(i) + 1
	}
}

fn keep_or_value(mut b Box, o ?fn (int) int, f fn (int) int) {
	b.f = o or { f }
}

fn keep_struct_init(f fn (int) int) Box {
	return Box{
		f: f
	}
}

fn keep_if_value(mut b Box, c bool, f fn (int) int) {
	g := if c { f } else { f }
	b.f = g
}

fn keep_voidptr(mut b Box, f fn (int) int) {
	p := voidptr(f)
	b.f = unsafe { p }
}

fn keep_spawn(f fn (int) int) thread int {
	return spawn f(7)
}

fn keep_spawn_wrapped(f fn (int) int) thread int {
	return spawn fn [f] () int {
		return f(8)
	}()
}

fn keep_array_init(mut b Box, f fn (int) int) {
	b.fs = [f, f]
}

fn keep_dump(mut b Box, f fn (int) int) {
	b.f = dump(f)
}

fn keep_match_value(mut b Box, k int, f fn (int) int) {
	b.f = match k {
		0 { f }
		else { f }
	}
}

fn keep_comment_only_called(f fn (int) int) int {
	// f is only called here; the comment keeps it (conservative)
	return f(1)
}

fn mk(n int) []u8 {
	return []u8{len: 64, init: u8(n)}
}

fn churn() {
	for k in 0 .. 200 {
		z := mk(255)
		only_if(true, fn [z, k] (i int) int {
			return int(z[i]) + k
		})
	}
}

fn test_a_closure_the_callee_keeps_is_not_destroyed_by_the_call() {
	mut b := Box{}
	a := mk(9)
	only_if(true, fn [a] (i int) int {
		return int(a[i])
	})
	only_match(1, fn [a] (i int) int {
		return int(a[i])
	})
	only_forcond(fn [a] (i int) int {
		return int(a[i])
	})
	only_defer(fn [a] (i int) int {
		return int(a[i])
	})
	only_interp(fn [a] (i int) int {
		return int(a[i])
	})
	only_or({
		'y': 1
	}, fn [a] (i int) int {
		return int(a[i])
	})
	only_unsafe_lock(fn [a] (i int) int {
		return int(a[i])
	})
	keep_comment_only_called(fn [a] (i int) int {
		return int(a[i])
	})
	// kept shapes: each must still answer 9 after churn
	mut kept := []Cb{}
	kept << keep_return(fn [a] (i int) int {
		return int(a[i])
	})
	keep_field(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.f
	keep_array(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.fs[0]
	keep_map(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.m['k']
	keep_pass_on(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.f
	keep_capture(mut b, fn [a] (i int) int {
		return int(a[i]) - 1
	})
	kept << b.f
	keep_or_value(mut b, none, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.f
	keep_struct_init(fn [a] (i int) int {
		return int(a[i])
	})
	keep_if_value(mut b, true, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.f
	keep_voidptr(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.f
	keep_array_init(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.fs[1]
	keep_dump(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.f
	keep_match_value(mut b, 0, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.f
	t1 := keep_spawn(fn [a] (i int) int {
		return int(a[i])
	})
	t2 := keep_spawn_wrapped(fn [a] (i int) int {
		return int(a[i])
	})
	churn()
	assert t1.wait() == 9
	assert t2.wait() == 9
	for i, f in kept {
		assert f(3) == 9, 'kept shape ${i}'
	}
	assert kept.len == 12
}

// cx-home/v#104: a closure is also destroyed when the call's value is used, when
// it is a local handed to a parameter that is only called, and when the callee
// hands it on to such a parameter. The shapes below look like those and are not:
// each closure must still answer after churn, or the statement must still read
// its variables in the order it was written.

fn run_it(t int, f fn (int) int) int {
	mut s := 0
	for i in 0 .. t {
		s += f(i)
	}
	return s
}

// keep_and_count keeps f and answers a value
fn keep_and_count(mut b Box, f fn (int) int) int {
	b.f = f
	return f(0)
}

// keep_pass_on2 hands f on twice; the end of the chain keeps it
fn keep_pass_on2(mut b Box, f fn (int) int) {
	keep_pass_on(mut b, f)
}

// ping and pong only call f and hand it to each other: neither is borrowed on
// the other's word
fn ping(n int, f fn (int) int) int {
	if n == 0 {
		return f(0)
	}
	return pong(n - 1, f)
}

fn pong(n int, f fn (int) int) int {
	if n == 0 {
		return f(1)
	}
	return ping(n - 1, f)
}

// spawn_on hands f to a thread
fn spawn_on(f fn (int) int) thread int {
	return spawn run_it(2, f)
}

fn pass_to_spawn_on(f fn (int) int) thread int {
	return spawn_on(f)
}

fn bump(mut n []int) int {
	n[0]++
	n << 5
	return 0
}

fn local_to_keeper(mut b Box, a []u8) {
	f := fn [a] (i int) int {
		return int(a[i])
	}
	keep_field(mut b, f)
}

fn local_run_then_stored(mut b Box, a []u8) int {
	f := fn [a] (i int) int {
		return int(a[i])
	}
	x := run_it(1, f)
	b.f = f
	return x
}

fn local_run_then_returned(a []u8) fn (int) int {
	f := fn [a] (i int) int {
		return int(a[i])
	}
	if run_it(1, f) < 0 {
		return f
	}
	return f
}

fn local_run_then_captured(a []u8) fn (int) int {
	f := fn [a] (i int) int {
		return int(a[i])
	}
	run_it(1, f)
	return fn [f] (i int) int {
		return run_it(1, f) + f(i) - f(0)
	}
}

fn local_run_then_spawned(a []u8) thread int {
	f := fn [a] (i int) int {
		return int(a[i])
	}
	run_it(1, f)
	return spawn run_it(1, f)
}

fn local_run_then_in_array(mut b Box, a []u8) {
	f := fn [a] (i int) int {
		return int(a[i])
	}
	run_it(1, f)
	b.fs = [f]
}

fn local_cmp_then_stored(mut b Box, a []u8) []int {
	by_a := fn [a] (x &int, y &int) int {
		return int(a[0]) * (*x - *y)
	}
	mut xs := [3, 1, 2]
	xs.sort_with_compare(by_a)
	b.cmp = by_a
	return xs
}

fn test_v104_shapes_that_keep_the_closure() {
	mut b := Box{}
	a := mk(9)
	mut kept := []Cb{}
	// the call's value is used and the callee keeps the closure
	x := keep_and_count(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	assert x == 9
	kept << b.f
	y := 1 + keep_and_count(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	assert y == 10
	kept << b.f
	kept << keep_return(fn [a] (i int) int {
		return int(a[i])
	})
	// handed on twice to a function that keeps it
	keep_pass_on2(mut b, fn [a] (i int) int {
		return int(a[i])
	})
	kept << b.f
	// a local closure that goes to a keeper, or is run and then kept
	local_to_keeper(mut b, a)
	kept << b.f
	assert local_run_then_stored(mut b, a) == 9
	kept << b.f
	kept << local_run_then_returned(a)
	kept << local_run_then_captured(a)
	local_run_then_in_array(mut b, a)
	kept << b.fs[0]
	t1 := local_run_then_spawned(a)
	t2 := pass_to_spawn_on(fn [a] (i int) int {
		return int(a[i])
	})
	xs := local_cmp_then_stored(mut b, a)
	assert xs == [1, 2, 3]
	churn()
	assert t1.wait() == 9
	assert t2.wait() == 18
	for i, f in kept {
		assert f(3) == 9, 'kept shape ${i}'
	}
	assert kept.len == 9
	mut zs := [2, 3, 1]
	zs.sort_with_compare(b.cmp)
	assert zs == [1, 2, 3]
}

fn test_v104_a_cycle_of_functions_handing_a_closure_on_still_works() {
	a := mk(9)
	for n in 0 .. 5 {
		assert ping(n, fn [a] (i int) int {
			return int(a[i]) + i
		}) == 9 + n % 2
	}
	v := pong(3, fn [a] (i int) int {
		return int(a[i]) + i
	})
	assert v == 9
}

fn test_v104_a_value_used_call_reads_its_variables_in_the_order_written() {
	// the closure captures n as it is AFTER bump ran: the capture is not moved
	// in front of the statement
	mut n := [1]
	x := bump(mut n) + run_it(1, fn [n] (i int) int {
		return n[0] * 100 + n.len
	})
	assert x == 202
	// under a condition: not evaluated, and evaluated once
	mut calls := [0]
	never := false && run_it(1, fn [mut calls] (i int) int {
		calls[0]++
		return 1
	}) > 0
	assert !never
	once := true && run_it(1, fn [mut calls] (i int) int {
		calls[0]++
		return 1
	}) > 0
	assert once
	assert calls[0] == 1
	// as an `if` value, a `match` value and a loop condition
	a := mk(9)
	p := if x > 0 {
		run_it(1, fn [a] (i int) int {
			return int(a[i])
		})
	} else {
		0
	}
	assert p == 9
	q := match x {
		202 {
			run_it(2, fn [a] (i int) int {
				return int(a[i])
			})
		}
		else {
			0
		}
	}

	assert q == 18
	mut loops := 0
	for run_it(1, fn [a, loops] (i int) int {
		return int(a[i]) + loops
	}) < 12 {
		loops++
	}
	assert loops == 3
	// with an `or` block, on both paths
	r1 := try_it(1, fn [a] (i int) int {
		return int(a[i])
	}) or { -1 }
	r2 := try_it(-1, fn [a] (i int) int {
		return int(a[i])
	}) or { -1 }
	assert r1 == 9 && r2 == -1
	// as an argument, twice in one statement, and of a sorted copy
	s := run_it(1, fn [a] (i int) int {
		return int(a[i])
	}) + run_it(2, fn [a] (i int) int {
		return int(a[i])
	})
	assert s == 27
	ys := [3, 1, 2].sorted_with_compare(fn [a] (x &int, y &int) int {
		return int(a[0]) * (*x - *y)
	})
	assert ys == [1, 2, 3]
	churn()
	assert '${run_it(1, fn [a] (i int) int {
		return int(a[i])
	})}' == '9'
}

fn try_it(t int, f fn (int) int) !int {
	if t < 0 {
		return error('negative')
	}
	return f(t)
}
