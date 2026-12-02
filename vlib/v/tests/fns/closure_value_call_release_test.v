// A capturing closure written as an argument of a call whose VALUE is used was
// kept for the life of the process (cx-home/v#104, shape 1): closure_arg_release_test
// covers only a call that is the whole statement. Each function below is run 200
// times, each run capturing a fresh 1 MB array.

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

fn twice(x int) int {
	return 2 * x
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

fn try_run(t int, f fn (int) int) !int {
	if t < 0 {
		return error('negative')
	}
	return f(t)
}

@[noinline]
fn decl_assign() int {
	a := []u8{len: mb, init: u8(1)}
	x := run(2, fn [a] (i int) int {
		return int(a[i])
	})
	return x
}

@[noinline]
fn plain_assign() int {
	a := []u8{len: mb, init: u8(1)}
	mut x := 0
	x = run(2, fn [a] (i int) int {
		return int(a[i])
	})
	x += run(2, fn [a] (i int) int {
		return int(a[i])
	})
	return x
}

@[noinline]
fn returned() int {
	a := []u8{len: mb, init: u8(1)}
	return run(2, fn [a] (i int) int {
		return int(a[i])
	})
}

@[noinline]
fn in_an_expression() int {
	a := []u8{len: mb, init: u8(1)}
	x := 1 + run(2, fn [a] (i int) int {
		return int(a[i])
	}) * 3
	return x - 1
}

@[noinline]
fn returned_in_an_expression() int {
	a := []u8{len: mb, init: u8(1)}
	return 1 + run(2, fn [a] (i int) int {
		return int(a[i])
	})
}

@[noinline]
fn as_an_argument() int {
	a := []u8{len: mb, init: u8(1)}
	return twice(run(2, fn [a] (i int) int {
		return int(a[i])
	}))
}

@[noinline]
fn method_value(r Runner) int {
	a := []u8{len: mb, init: u8(1)}
	x := r.each(2, fn [a] (i int) int {
		return int(a[i])
	})
	return x
}

@[noinline]
fn result_value() int {
	a := []u8{len: mb, init: u8(1)}
	x := try_run(1, fn [a] (i int) int {
		return int(a[i])
	}) or { -1 }
	return x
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

fn test_closure_argument_of_a_call_assigned_to_a_new_variable_is_released() {
	check('x := run(…)', 2, decl_assign)
}

fn test_closure_argument_of_a_call_assigned_to_a_variable_is_released() {
	check('x = run(…); x += run(…)', 4, plain_assign)
}

fn test_closure_argument_of_a_returned_call_is_released() {
	check('return run(…)', 2, returned)
}

fn test_closure_argument_of_a_call_inside_an_expression_is_released() {
	check('x := 1 + run(…) * 3', 6, in_an_expression)
	check('return 1 + run(…)', 3, returned_in_an_expression)
}

fn test_closure_argument_of_a_call_that_is_an_argument_is_released() {
	check('return twice(run(…))', 4, as_an_argument)
}

fn test_closure_argument_of_a_method_call_whose_value_is_used_is_released() {
	r := Runner{
		base: 1
	}
	check('x := r.each(…)', 3, fn [r] () int {
		return method_value(r)
	})
}

fn test_closure_argument_of_a_result_call_with_an_or_block_is_released() {
	check('x := try_run(…) or { -1 }', 1, result_value)
}
