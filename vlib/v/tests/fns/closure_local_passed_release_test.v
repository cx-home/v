// A capturing closure bound to a local and then passed on as an argument was
// kept for the life of the process (cx-home/v#104, shape 2), even when every
// callee it went to only calls it. Each function below is run 200 times, each
// run capturing a fresh 1 MB array.

const mb = 1 << 20
const rounds = 200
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

@[noinline]
fn passed_once() int {
	a := []u8{len: mb, init: u8(1)}
	f := fn [a] (i int) int {
		return int(a[i])
	}
	run(2, f)
	return 2
}

@[noinline]
fn passed_and_value_used() int {
	a := []u8{len: mb, init: u8(1)}
	f := fn [a] (i int) int {
		return int(a[i])
	}
	x := run(2, f)
	return x
}

@[noinline]
fn passed_twice_and_called() int {
	a := []u8{len: mb, init: u8(1)}
	f := fn [a] (i int) int {
		return int(a[i])
	}
	mut x := run(2, f)
	x += run(1, f) + f(0)
	return x
}

@[noinline]
fn passed_to_a_method(r Runner) int {
	a := []u8{len: mb, init: u8(1)}
	f := fn [a] (i int) int {
		return int(a[i])
	}
	return r.each(2, f)
}

@[noinline]
fn passed_in_a_loop_and_a_branch(n int) int {
	a := []u8{len: mb, init: u8(1)}
	f := fn [a] (i int) int {
		return int(a[i])
	}
	mut x := 0
	for k in 0 .. n {
		if k % 2 == 0 {
			x += run(1, f)
		} else {
			x += f(k)
		}
	}
	return x
}

@[noinline]
fn early_return(c bool) int {
	a := []u8{len: mb, init: u8(1)}
	f := fn [a] (i int) int {
		return int(a[i])
	}
	if c {
		return run(3, f)
	}
	return run(1, f)
}

fn check(name string, want int, f fn () int) {
	b0 := used_mb()
	mut s := 0
	for _ in 0 .. rounds {
		s += f()
	}
	grown := used_mb() - b0
	println('${name} x${rounds}: +${grown} MB')
	assert s == want * rounds, name
	assert grown < bound_mb, name
}

fn test_local_closure_passed_to_a_function_that_only_calls_it_is_released() {
	check('f := fn [a] …; run(2, f)', 2, passed_once)
}

fn test_local_closure_passed_in_a_call_whose_value_is_used_is_released() {
	check('x := run(2, f)', 2, passed_and_value_used)
}

fn test_local_closure_passed_twice_and_called_is_released() {
	check('run(2, f); run(1, f) + f(0)', 4, passed_twice_and_called)
}

fn test_local_closure_passed_to_a_method_is_released() {
	r := Runner{
		base: 1
	}
	check('return r.each(2, f)', 3, fn [r] () int {
		return passed_to_a_method(r)
	})
}

fn test_local_closure_passed_in_a_loop_and_a_branch_is_released() {
	check('for … { if … { run(1, f) } else { f(k) } }', 4, fn () int {
		return passed_in_a_loop_and_a_branch(4)
	})
}

fn test_local_closure_passed_before_an_early_return_is_released() {
	check('if c { return run(3, f) }', 3, fn () int {
		return early_return(true)
	})
}
