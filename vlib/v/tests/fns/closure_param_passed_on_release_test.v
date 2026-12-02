// A capturing closure given to a function that passes its parameter on was kept
// for the life of the process (cx-home/v#104, shape 3), even when the function
// at the end of the chain only calls it — another V function, or C's qsort
// behind sort_with_compare, which keeps nothing once it has returned. Each
// function below is run 200 times, each run capturing a fresh 1 MB array.

const mb = 1 << 20
const rounds = 200
const bound_mb = 32

fn used_mb() u64 {
	gc_collect()
	u := gc_heap_usage()
	return u64(u.heap_size - u.free_bytes) >> 20
}

// run only calls f
fn run(t int, f fn (int) int) int {
	mut s := 0
	for i in 0 .. t {
		s += f(i)
	}
	return s
}

// pass_on hands f to run, and calls it
fn pass_on(t int, f fn (int) int) int {
	return run(t, f) + f(0)
}

// pass_on_twice hands f on through two functions
fn pass_on_twice(t int, f fn (int) int) int {
	if t > 100 {
		return 0
	}
	return pass_on(t, f)
}

struct Runner {
	base int
}

fn (r Runner) each(t int, f fn (int) int) int {
	return r.base + run(t, f)
}

@[noinline]
fn one_level() int {
	a := []u8{len: mb, init: u8(1)}
	pass_on(2, fn [a] (i int) int {
		return int(a[i])
	})
	return 3
}

@[noinline]
fn two_levels() int {
	a := []u8{len: mb, init: u8(1)}
	x := pass_on_twice(2, fn [a] (i int) int {
		return int(a[i])
	})
	return x
}

@[noinline]
fn through_a_method(r Runner) int {
	a := []u8{len: mb, init: u8(1)}
	return r.each(2, fn [a] (i int) int {
		return int(a[i])
	})
}

@[noinline]
fn local_passed_on() int {
	a := []u8{len: mb, init: u8(1)}
	f := fn [a] (i int) int {
		return int(a[i])
	}
	return pass_on(2, f)
}

@[noinline]
fn sort_comparator() int {
	a := []u8{len: mb, init: u8(1)}
	mut xs := [3, 1, 2]
	xs.sort_with_compare(fn [a] (x &int, y &int) int {
		return int(a[0]) * (*x - *y)
	})
	return xs[0]
}

@[noinline]
fn sort_comparator_local() int {
	a := []u8{len: mb, init: u8(1)}
	mut xs := [3, 1, 2]
	by_a := fn [a] (x &int, y &int) int {
		return int(a[0]) * (*y - *x)
	}
	xs.sort_with_compare(by_a)
	return xs[0]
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

fn test_closure_passed_on_to_a_function_that_only_calls_it_is_released() {
	check('pass_on(2, fn [a] …)', 3, one_level)
}

fn test_closure_passed_on_through_two_functions_is_released() {
	check('x := pass_on_twice(2, fn [a] …)', 3, two_levels)
}

fn test_closure_passed_on_by_a_method_is_released() {
	r := Runner{
		base: 1
	}
	check('return r.each(2, fn [a] …)', 3, fn [r] () int {
		return through_a_method(r)
	})
}

fn test_local_closure_passed_on_is_released() {
	check('f := fn [a] …; pass_on(2, f)', 3, local_passed_on)
}

fn test_sort_with_compare_comparator_is_released() {
	check('xs.sort_with_compare(fn [a] …)', 1, sort_comparator)
	check('xs.sort_with_compare(by_a)', 3, sort_comparator_local)
}
