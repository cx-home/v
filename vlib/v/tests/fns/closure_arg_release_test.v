import builtin.closure

// A capturing closure keeps its captured values in a block the collector never
// frees; the block goes back only when the closure is destroyed (cx-home/v#103).
// A closure written as an argument was never destroyed: every call left its
// captures live for the life of the process.

const mb = 1 << 20
const rounds = 200
// 200 calls capturing 1 MB each leave 200 MB when nothing is released
const bound_mb = 32

fn used_mb() u64 {
	gc_collect()
	u := gc_heap_usage()
	return u64(u.heap_size - u.free_bytes) >> 20
}

// run only calls f: the closure cannot outlive the call
fn run(t int, f fn (int) int) int {
	mut s := 0
	for i in 0 .. t {
		s += f(i)
	}
	return s
}

struct Runner {
	base int
}

fn (r Runner) each(t int, f fn (int) int) int {
	mut s := r.base
	for i in 0 .. t {
		s += f(i)
	}
	return s
}

struct Parked {
mut:
	f ?fn (int) int
}

// park keeps f: the caller releases it when the work is done
fn (mut p Parked) park(f fn (int) int) {
	p.f = f
}

fn (mut p Parked) drain(t int) int {
	mut s := 0
	if f := p.f {
		for i in 0 .. t {
			s += f(i)
		}
		closure.release(f)
	}
	p.f = none
	return s
}

@[noinline]
fn stmt_call() {
	a := []u8{len: mb, init: u8(1)}
	run(2, fn [a] (i int) int {
		return int(a[i])
	})
}

@[noinline]
fn method_stmt_call(r Runner) {
	a := []u8{len: mb, init: u8(1)}
	r.each(2, fn [a] (i int) int {
		return int(a[i])
	})
}

@[noinline]
fn parked_call(mut p Parked) int {
	a := []u8{len: mb, init: u8(1)}
	p.park(fn [a] (i int) int {
		return int(a[i])
	})
	return p.drain(3)
}

@[noinline]
fn kept_call(mut p Parked) {
	a := []u8{len: 64, init: u8(index)}
	p.park(fn [a] (i int) int {
		return int(a[i])
	})
}

fn test_closure_argument_of_a_call_statement_is_released() {
	b0 := used_mb()
	for _ in 0 .. rounds {
		stmt_call()
	}
	grown := used_mb() - b0
	println('fn call statement x${rounds}: +${grown} MB')
	assert grown < bound_mb
}

fn test_closure_argument_of_a_method_call_statement_is_released() {
	b0 := used_mb()
	r := Runner{
		base: 1
	}
	for _ in 0 .. rounds {
		method_stmt_call(r)
	}
	grown := used_mb() - b0
	println('method call statement x${rounds}: +${grown} MB')
	assert grown < bound_mb
}

fn test_closure_release_ends_a_closure_the_callee_parked() {
	b0 := used_mb()
	mut p := Parked{}
	mut s := 0
	for _ in 0 .. rounds {
		s += parked_call(mut p)
	}
	grown := used_mb() - b0
	println('parked, then closure.release x${rounds}: +${grown} MB (sum ${s})')
	assert s == 3 * rounds
	assert grown < bound_mb
}

fn test_a_parked_closure_stays_callable_after_the_call() {
	mut p := Parked{}
	kept_call(mut p)
	// churn closures so a slot wrongly freed by the call above is reused
	for k in 0 .. 64 {
		b := []u8{len: 64, init: u8(200)}
		run(1, fn [b, k] (i int) int {
			return int(b[i]) + k
		})
	}
	if f := p.f {
		assert f(5) == 5
		assert f(63) == 63
	} else {
		assert false
	}
}

fn test_release_of_a_plain_function_and_a_second_release_are_no_ops() {
	plain := fn (i int) int {
		return i + 1
	}
	closure.release(plain)
	assert plain(1) == 2
	a := [7]
	c := fn [a] (i int) int {
		return a[0] + i
	}
	assert c(1) == 8
	closure.release(c)
	closure.release(c)
}
