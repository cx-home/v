// vtest vflags: -gc vgc
// cx-home/v#105 slice E: a capturing closure whose only reference sits in a
// buffered channel, a spawned thread's return value before wait, an option, a
// sum type, an interface box or a `shared` object must keep its context while
// held (2 collections with churn), answer right, and give it back once dropped.
// Each case holds a fresh 1 MB capture `rounds` times: kept < 32 MB, 0 wrong.
// Default build (the switch): owned contexts. Under -d vgc_closure_pinned (V
// main before the switch) the contexts stay pinned: +100 MB a case, red. On a
// target the switch leaves pinned (macOS x86-64) only wrong == 0 is asserted.
const mb = 1 << 20
const rounds = 100
const bound_mb = 32

// bounded: the kept-memory bound holds where the collector owns the contexts
// (the switch's targets, or -d vgc_closure_owned) and under -d vgc_closure_pinned
// (the red arm). A target the switch leaves pinned (macOS x86-64 until slice A;
// other unix) keeps every context by design: the bound is not asserted there.
fn bounded() bool {
	$if vgc_closure_owned ? {
		return true
	} $else $if vgc_closure_pinned ? {
		return true
	} $else {
		return false
	}
}

type IntFn = fn (int) int

type Held = IntFn | int

interface Caller {
	call(i int) int
}

struct FnBox {
	f IntFn = unsafe { nil }
}

fn (b FnBox) call(i int) int {
	return b.f(i)
}

struct Shared {
mut:
	f IntFn = unsafe { nil }
}

fn used_mb() u64 {
	gc_collect()
	u := gc_heap_usage()
	return u64(u.heap_size - u.free_bytes) >> 20
}

fn churn() {
	for _ in 0 .. 8 {
		mut g := []u8{len: mb, init: u8(0xee)}
		g[0] = 1
	}
	gc_collect()
}

fn churn2() {
	churn()
	churn()
}

@[noinline]
fn capture(seed u8) IntFn {
	a := []u8{len: mb, init: seed}
	return fn [a] (i int) int {
		for j in 0 .. a.len {
			if a[j] != a[0] {
				return -1
			}
		}
		return int(a[i % a.len]) + a.len - mb
	}
}

fn report(name string, before u64, wrong int) {
	churn()
	after := used_mb()
	grew := if after > before { after - before } else { u64(0) }
	println('${name}: +${grew} MB after ${rounds} held-then-dropped rounds, wrong ${wrong} (bound ${bound_mb} MB)')
	assert wrong == 0, '${name}: ${wrong} contexts answered wrong while held'
	if !bounded() {
		println('${name}: contexts pinned on this target: bound not asserted')
		return
	}
	assert grew < bound_mb, '${name}: +${grew} MB kept after the only reference was dropped'
}

@[noinline]
fn held_in_a_channel(seed u8) int {
	ch := chan IntFn{cap: 1}
	ch <- capture(seed)
	churn2()
	f := <-ch
	return f(5)
}

fn test_only_in_a_buffered_channel() {
	before := used_mb()
	mut wrong := 0
	for r in 0 .. rounds {
		if held_in_a_channel(u8(r + 1)) != r + 1 {
			wrong++
		}
	}
	report('buffered channel', before, wrong)
}

// a thread result of a fn type trips cgen's typedef order (thread IntFn: the
// fn typedef comes after the thread's result struct); a struct holding it is
// the same only reference
fn make_in_thread(seed u8) FnBox {
	return FnBox{
		f: capture(seed)
	}
}

@[noinline]
fn held_as_a_thread_result(seed u8) int {
	t := spawn make_in_thread(seed)
	churn2()
	churn2()
	b := t.wait()
	return b.f(5)
}

fn test_only_a_spawn_return_value_before_wait() {
	before := used_mb()
	mut wrong := 0
	for r in 0 .. rounds {
		if held_as_a_thread_result(u8(r + 1)) != r + 1 {
			wrong++
		}
	}
	report('spawn return value', before, wrong)
}

@[noinline]
fn held_in_an_option(seed u8) int {
	o := ?IntFn(capture(seed))
	churn2()
	f := o or { return -2 }
	return f(5)
}

fn test_only_in_an_option() {
	before := used_mb()
	mut wrong := 0
	for r in 0 .. rounds {
		if held_in_an_option(u8(r + 1)) != r + 1 {
			wrong++
		}
	}
	report('option', before, wrong)
}

@[noinline]
fn held_in_a_sum_type(seed u8) int {
	h := Held(capture(seed))
	churn2()
	if h is IntFn {
		return h(5)
	}
	return -2
}

fn test_only_in_a_sum_type() {
	before := used_mb()
	mut wrong := 0
	for r in 0 .. rounds {
		if held_in_a_sum_type(u8(r + 1)) != r + 1 {
			wrong++
		}
	}
	report('sum type', before, wrong)
}

@[noinline]
fn held_in_an_interface(seed u8) int {
	c := Caller(FnBox{
		f: capture(seed)
	})
	churn2()
	return c.call(5)
}

fn test_only_in_an_interface_box() {
	before := used_mb()
	mut wrong := 0
	for r in 0 .. rounds {
		if held_in_an_interface(u8(r + 1)) != r + 1 {
			wrong++
		}
	}
	report('interface box', before, wrong)
}

@[noinline]
fn held_in_a_shared(seed u8) int {
	shared s := Shared{}
	lock s {
		s.f = capture(seed)
	}
	churn2()
	mut f := IntFn(unsafe { nil })
	rlock s {
		f = s.f
	}
	return f(5)
}

fn test_only_in_a_shared_object() {
	before := used_mb()
	mut wrong := 0
	for r in 0 .. rounds {
		if held_in_a_shared(u8(r + 1)) != r + 1 {
			wrong++
		}
	}
	report('shared object', before, wrong)
}
