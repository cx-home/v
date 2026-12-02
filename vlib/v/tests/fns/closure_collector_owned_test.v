// vtest vflags: -gc vgc -enable-globals -d vgc_closure_owned
// A capturing closure that no cgen proof reaches (cx-home/v#103, #104) lived
// until `closure.release`: its context was a pinned root (cx-home/v#105). With
// the collector owning closure contexts, a context lives while a word that
// points at its closure is reachable, and is freed once none is.
//
// Each shape below runs `rounds` times, each round capturing a fresh 1 MB
// array, and the live heap after gc_collect() must stay under `bound_mb`.
// The `kept_*` cases hold the closure through one kind of reference across
// collections, call it and check every captured byte, then drop it: the
// context must survive while held and come back once dropped.
import os

const mb = 1 << 20
const rounds = 200
const bound_mb = 32
const many = 200_000
const held_rounds = 100

fn used_mb() u64 {
	gc_collect()
	u := gc_heap_usage()
	return u64(u.heap_size - u.free_bytes) >> 20
}

fn churn() {
	// garbage of the same size class as the contexts, so a freed context's
	// memory is reused and a wrongly freed one is overwritten
	for _ in 0 .. 8 {
		mut g := []u8{len: mb, init: u8(0xee)}
		g[0] = 1
	}
	gc_collect()
}

fn capture(seed u8) IntFn {
	a := []u8{len: mb, init: seed}
	return fn [a] (i int) int {
		mut s := 0
		for j in 0 .. a.len {
			if a[j] != a[0] {
				return -1
			}
		}
		s = int(a[i % a.len]) + a.len - mb
		return s
	}
}

type IntFn = fn (int) int

type UnitFn = fn () int

struct Holder {
mut:
	f   IntFn = unsafe { nil }
	arr []IntFn
	m   map[int]IntFn
}

// ---- the done-when shapes: no closure.release anywhere --------------------

@[noinline]
fn stored_and_dropped(seed u8) int {
	mut h := &Holder{}
	h.f = capture(seed)
	return h.f(1)
}

@[noinline]
fn returned_and_dropped(seed u8) int {
	f := capture(seed)
	return f(2)
}

@[noinline]
fn spawned(seed u8) int {
	f := capture(seed)
	t := spawn f(3)
	return t.wait()
}

fn check_shape(name string, run fn (u8) int) {
	before := used_mb()
	for r in 0 .. rounds {
		seed := u8(r % 200 + 1)
		assert run(seed) == int(seed), '${name}: round ${r} read a wrong context'
	}
	after := used_mb()
	grew := if after > before { after - before } else { u64(0) }
	println('${name}: +${grew} MB after ${rounds} rounds (bound ${bound_mb} MB)')
	assert grew < bound_mb, '${name}: +${grew} MB kept after ${rounds} rounds of 1 MB (bound ${bound_mb} MB)'
}

fn test_stored_in_a_struct_and_dropped() {
	check_shape('stored_and_dropped', stored_and_dropped)
}

fn test_returned_called_once_and_dropped() {
	check_shape('returned_and_dropped', returned_and_dropped)
}

fn test_spawned() {
	check_shape('spawned', spawned)
}

// ---- part 1: the marker sees a closure pointer wherever it lives ----------

fn kept_then_dropped(name string, hold fn (IntFn), get fn () IntFn, drop fn ()) {
	before := used_mb()
	for r in 0 .. held_rounds {
		seed := u8(r + 1)
		hold(capture(seed))
		churn()
		churn()
		f := get()
		assert f(5) == int(seed), '${name}: round ${r}: the context was freed while it was reachable'
		drop()
	}
	churn()
	after := used_mb()
	grew := if after > before { after - before } else { u64(0) }
	println('${name}: +${grew} MB after ${held_rounds} held-then-dropped rounds (bound ${bound_mb} MB)')
	assert grew < bound_mb, '${name}: +${grew} MB kept after its references were dropped (bound ${bound_mb} MB)'
}

__global g_holder = Holder{}

fn test_kept_in_a_global() {
	kept_then_dropped('global', fn (f IntFn) {
		g_holder.f = f
	}, fn () IntFn {
		return g_holder.f
	}, fn () {
		g_holder.f = unsafe { nil }
	})
}

fn test_kept_in_a_heap_field() {
	mut h := &Holder{}
	kept_then_dropped('heap field', fn [mut h] (f IntFn) {
		h.f = f
	}, fn [h] () IntFn {
		return h.f
	}, fn [mut h] () {
		h.f = unsafe { nil }
	})
}

fn test_kept_in_an_array() {
	mut h := &Holder{}
	kept_then_dropped('array', fn [mut h] (f IntFn) {
		h.arr << f
	}, fn [h] () IntFn {
		return h.arr[0]
	}, fn [mut h] () {
		h.arr.clear()
	})
}

fn test_kept_in_a_map() {
	mut h := &Holder{}
	kept_then_dropped('map', fn [mut h] (f IntFn) {
		h.m[7] = f
	}, fn [h] () IntFn {
		return h.m[7] or { panic('gone') }
	}, fn [mut h] () {
		h.m.delete(7)
	})
}

fn test_kept_in_another_closures_context() {
	mut outer := &Holder{}
	kept_then_dropped('closure context', fn [mut outer] (f IntFn) {
		outer.f = fn [f] (i int) int {
			return f(i)
		}
	}, fn [outer] () IntFn {
		return outer.f
	}, fn [mut outer] () {
		outer.f = unsafe { nil }
	})
}

@[noinline]
fn stack_only(seed u8) int {
	// the only reference is this frame's local while collections run
	f := capture(seed)
	churn()
	churn()
	return f(5)
}

fn test_kept_on_the_stack_only() {
	check_shape('stack only', stack_only)
}

// ---- 200,000 live closures: the pin table is not their root --------------

fn testsuite_begin() {
	if os.getenv('V105_YOUNG_CHILD') == '1' {
		promoted_child()
	}
	if os.getenv('V105_MANY_CHILD') != '1' {
		return
	}
	mut fs := []UnitFn{cap: many}
	for i in 0 .. many {
		x := i
		fs << fn [x] () int {
			return x
		}
	}
	gc_collect()
	mut bad := 0
	for i, f in fs {
		if f() != i {
			bad++
		}
	}
	println('V105 many=${fs.len} bad=${bad}')
	exit(if bad == 0 { 0 } else { 3 })
}

fn test_many_live_closures_print_no_pinner_full() {
	os.setenv('V105_MANY_CHILD', '1', true)
	r := os.execute('${os.quoted_path(os.executable())} 2>&1')
	os.unsetenv('V105_MANY_CHILD')
	// vgc_say prints the pinner's overflow as '[vgc tag=9171 v=<addr>]' (PINNER FULL)
	full := r.output.count('PINNER FULL') + r.output.count('9171 v=')
	println('many live closures: rc ${r.exit_code}, PINNER FULL x${full}, ${r.output.split_into_lines().filter(it.starts_with('V105'))}')
	assert r.exit_code == 0, r.output#[-400..]
	assert full == 0, '${many} live closures printed PINNER FULL ${full} times'
}

// ---- part 4: a context behind a promoted object, across minor cycles -------

// run in a child under the young regime (VGC_YOUNG is read at start)
fn promoted_child() {
	mut h := &Holder{}
	h.f = capture(9)
	// h and the context survive collections: h is promoted, then 50 minor
	// cycles run while only h (an old object) reaches the closure
	gc_collect()
	gc_collect()
	start := vgc_minor_cycles_count()
	mut spins := 0
	for vgc_minor_cycles_count() < start + 50 && spins < 20_000_000 {
		mut g := []u8{len: 4096}
		g[0] = u8(spins)
		spins++
	}
	minors := vgc_minor_cycles_count() - start
	ok := h.f(5) == 9
	before := used_mb()
	h.f = unsafe { nil }
	after := used_mb()
	println('V105 minors=${minors} spins=${spins} ok=${ok} before=${before} after=${after}')
	exit(if ok && minors >= 50 && after + 1 <= before { 0 } else { 3 })
}

fn test_kept_in_a_promoted_object_across_minor_cycles() {
	os.setenv('V105_YOUNG_CHILD', '1', true)
	r :=
		os.execute('VGC_YOUNG=1 VGC_YOUNG_MINORS=50 VGC_YOUNG_LIVE_MB=0 ${os.quoted_path(os.executable())} 2>&1')
	os.unsetenv('V105_YOUNG_CHILD')
	line := r.output.split_into_lines().filter(it.starts_with('V105'))
	println('promoted holder under the young regime: rc ${r.exit_code} ${line}')
	assert r.exit_code == 0, 'a context behind a promoted object, 50 minor cycles: ${r.output#[-400..]}'
}

// ---- part 2: slots of collected contexts are reused ------------------------

fn test_slots_of_collected_contexts_are_reused() {
	// 300,000 closures stored and dropped (never released) in rounds with
	// collections between: without reuse each takes a new slot
	for round in 0 .. 30 {
		for i in 0 .. 10_000 {
			mut h := &Holder{}
			x := i + round
			h.f = fn [x] (j int) int {
				return x + j
			}
			assert h.f(1) == x + 1
		}
		gc_collect()
	}
	mut fs := []IntFn{}
	for i in 0 .. 1000 {
		x := i
		fs << fn [x] (j int) int {
			return x * 2 + j
		}
	}
	gc_collect()
	for i, f in fs {
		assert f(1) == i * 2 + 1, 'a reused slot ran the wrong closure at ${i}'
	}
	region := vgc_closure_region_bytes() >> 20
	println('closure range after 300,000 dropped closures: ${region} MB (bound 8 MB; about 19 MB without reuse)')
	assert region < 8, 'slots were not reused: the closure range is ${region} MB after 300,000 dropped closures'
}

// ---- part 2: threads create and drop closures while collections run --------

fn closure_churn_worker(id int, n int) int {
	mut bad := 0
	mut keep := []IntFn{}
	for i in 0 .. n {
		a := []u8{len: 64, init: u8(id)}
		x := i
		f := fn [a, x] (j int) int {
			return int(a[j % a.len]) * 1_000_000 + x
		}
		if i % 16 == 0 {
			keep << f
		}
		if f(i) != id * 1_000_000 + i {
			bad++
		}
	}
	for k, f in keep {
		if f(0) != id * 1_000_000 + k * 16 {
			bad++
		}
	}
	return bad
}

fn test_threads_create_closures_during_collections() {
	mut ts := []thread int{}
	for id in 1 .. 9 {
		ts << spawn closure_churn_worker(id, 60_000)
	}
	mut done := false
	mut cycles := 0
	for !done {
		gc_collect()
		cycles++
		done = cycles >= 40
	}
	mut bad := 0
	for t in ts {
		bad += t.wait()
	}
	println('8 threads x 60,000 closures, ${cycles} forced collections: ${bad} wrong answers')
	assert bad == 0, '${bad} closures ran with a wrong context while threads created closures during collections'
}

// ---- parked for worker threads: closures queued in a channel ----------------

struct Pool {
	ch  chan IntFn
	out chan int
}

fn closure_pool_worker(p &Pool) {
	for {
		f := <-p.ch or { break }
		p.out <- f(3)
	}
}

@[noinline]
fn run_parked_in_a_channel() int {
	p := &Pool{
		ch:  chan IntFn{cap: 512}
		out: chan int{cap: 512}
	}
	ch := p.ch
	out := p.out
	// queue every closure first, collect while only the channel holds them
	for r in 0 .. 400 {
		seed := u8(r % 200 + 1)
		ch <- capture(seed)
	}
	churn()
	churn()
	mut ws := []thread{}
	for _ in 0 .. 4 {
		ws << spawn closure_pool_worker(p)
	}
	mut sum := 0
	for _ in 0 .. 400 {
		sum += <-out
	}
	ch.close()
	ws.wait()
	return sum
}

fn test_parked_in_a_channel_for_workers() {
	before := used_mb()
	sum := run_parked_in_a_channel()
	mut want := 0
	for r in 0 .. 400 {
		want += r % 200 + 1
	}
	assert sum == want, 'closures parked in a channel ran with a wrong context: ${sum} != ${want}'
	churn()
	after := used_mb()
	grew := if after > before { after - before } else { u64(0) }
	println('400 closures of 1 MB parked in a channel and run: +${grew} MB after (bound ${bound_mb} MB)')
	assert grew < bound_mb, 'contexts of closures run from a channel were kept: +${grew} MB'
}
