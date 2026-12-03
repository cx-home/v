// vtest vflags: -gc vgc -d vgc_closure_test_hooks
// cx-home/v#105 part 2 (slice D): a thread stopped inside closure_create, with
// the closure mutex held and its slot claimed and half written, must not hang a
// collection nor lose a context: the collection ends, the parked closure
// answers right once it is let go, and the 1 MB closures made and dropped
// around it come back (kept < 32 MB). Then 8 threads create and drop closures
// for 5 s under back-to-back collections: 0 wrong.
// Default build: the collector owns the contexts (the switch). Under
// -d vgc_closure_pinned (V main before the switch) the 200 dropped closures
// stay pinned: +200 MB, red. On a target the switch leaves pinned (macOS
// x86-64) the collection, the parked closure and 0 wrong are asserted, not the bound.
import builtin.closure
import time

const mb = 1 << 20
const rounds = 200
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

const timeout_s = 10

type IntFn = fn (int) int

fn used_mb() u64 {
	gc_collect()
	u := gc_heap_usage()
	return u64(u.heap_size - u.free_bytes) >> 20
}

@[noinline]
fn capture(seed u8) IntFn {
	a := []u8{len: mb, init: seed}
	return fn [a] (i int) int {
		mut s := 0
		for j in 0 .. a.len {
			s += int(a[j])
		}
		return s + i
	}
}

@[noinline]
fn make_and_drop(n int) int {
	mut s := 0
	for i in 0 .. n {
		f := capture(u8(i & 7))
		s += f(0) & 1
	}
	return s
}

struct Parked {
mut:
	f IntFn = unsafe { nil }
}

fn park_one(mut out Parked) {
	out.f = capture(3)
}

fn watchdog(what string, done &int) {
	for _ in 0 .. timeout_s * 100 {
		if unsafe { *done } != 0 {
			return
		}
		time.sleep(10 * time.millisecond)
	}
	eprintln('TIME-OUT: ${what} did not end inside ${timeout_s} s')
	exit(3)
}

fn test_a_thread_stopped_inside_closure_create() {
	base := used_mb()
	make_and_drop(rounds / 2)
	closure.test_park_arm()
	mut parked := &Parked{}
	t := spawn park_one(mut parked)
	for _ in 0 .. 5000 {
		if closure.test_park_parked() {
			break
		}
		time.sleep(time.millisecond)
	}
	assert closure.test_park_parked(), 'the closure_create did not park'
	mut done := 0
	w := spawn watchdog('2 collections around a parked closure_create', &done)
	t0 := time.now()
	gc_collect()
	gc_collect()
	took := time.since(t0)
	done = 1
	w.wait()
	println('2 collections with a closure_create parked: ${took.milliseconds()} ms')
	closure.test_park_release()
	t.wait()
	assert parked.f(5) == mb * 3 + 5, 'the parked closure answered wrong'
	make_and_drop(rounds / 2)
	gc_collect()
	assert parked.f(1) == mb * 3 + 1, 'the parked closure answered wrong after the churn'
	grown := i64(used_mb()) - i64(base)
	println('${rounds} x 1 MB closures made and dropped around it: +${grown} MB (bound ${bound_mb})')
	if !bounded() {
		println('contexts pinned on this target: bound not asserted')
		return
	}
	assert grown < bound_mb
}

fn churner(id int, stop &int, wrong &int) {
	mut i := 0
	for unsafe { *stop } == 0 {
		x := id * 1_000_000 + i
		a := []int{len: 8 + (i & 15), init: x}
		f := fn [a, x] (j int) int {
			return a[a.len - 1] - x + a.len + j
		}
		if f(1) != a.len + 1 {
			unsafe {
				(*wrong)++
			}
		}
		i++
	}
}

fn test_eight_threads_create_and_drop_under_collections() {
	mut stop := 0
	mut wrong := 0
	mut ts := []thread{}
	for id in 0 .. 8 {
		ts << spawn churner(id, &stop, &wrong)
	}
	mut done := 0
	w := spawn watchdog('8 creating threads under collections', &done)
	t0 := time.now()
	mut n := 0
	for time.since(t0) < 5 * time.second {
		gc_collect()
		n++
	}
	stop = 1
	ts.wait()
	done = 1
	w.wait()
	println('8 threads x 5 s under ${n} collections: wrong ${wrong}')
	assert wrong == 0
}
