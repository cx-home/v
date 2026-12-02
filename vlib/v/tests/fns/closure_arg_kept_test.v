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
	f  fn (int) int = unsafe { nil }
	fs []fn (int) int
	m  map[string]fn (int) int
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
