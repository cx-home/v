// stale_born.v — https://github.com/cx-home/v/issues/107: a span flagged born
// (or dirty) between two cycles makes the next full cycle scan the span's
// objects, dead ones too, as roots, so a dropped graph one of them reaches is
// kept for that cycle. Run by ../vgc_stale_born_span_test.v under VGC_CM=1.
//
// ARM=A  the permanent regime on (vgc_set_permanent; cx calls it at start-up):
//        a 360,000-node list (~80 MB), each node naming the one built before
//        it; the head's span is flagged born through the test hook (the flag
//        the alloc-black hook sets for an allocation between a cycle's resume
//        and its phase-off store); the list is dropped; two collections.
// ARM=A2 the same with the regime off: the first stop runs no re-scan, so the
//        flag lives into the middle and the termination re-scan reads it.
// ARM=B  the regime on, the real window: a cycle's start (the phase CAS to
//        mark, before the thread is suspended) meets a worker allocating from
//        the span that holds the last nodes of a list it has dropped (cx's merge
//        worker drops its graph and allocates on its way out). The worker
//        builds the list, drops it, clears its dead stack, signals, and
//        allocates Node-sized garbage at a steady rate until the stop word; the main thread, on the signal,
//        collects once (the first collection), sets the stop word, joins, and
//        collects twice (the base); 5 rounds.
//
// ARM=C  the regime on, a DIRTY span (S3): the worker builds the list with one
//        keeper Node (same size class, so the same spans) after every 16th
//        node, keeps the keepers, drops the list, clears its dead stack,
//        signals, and then stores a pointer into every keeper, pass after
//        pass, until the stop word (barrier stores in each middle: the spans
//        that hold the dropped list's nodes are dirtied), allocates 20,000
//        Nodes of garbage and returns. The main thread, on the signal, collects
//        24 times (first= the most live MB of them, term_spans= / term_objs=
//        that collection's termination re-scan of non-permanent spans,
//        vgc_cm_term_rescan; term_max= the most objects any of the 24
//        termination re-scans scanned), sets the stop word, joins, and
//        collects twice with the keepers still held (the base); 5 rounds.
//
// Prints one 'ROUND <arm> <k> base=<MB> first=<MB> second=<MB> stop1_spans=
// stop1_objs=' line a round (stop1_*: the first collection's first-stop
// re-scan of non-permanent spans, vgc_cm_stop1_rescan).
module main

import os
import sync.stdatomic

fn C.vgc_clear_caller_dead_stack()

const nodes = 360000

@[heap]
struct Node {
mut:
	next &Node = unsafe { nil }
	key  string
	pad  [16]u64
}

@[heap]
struct Job {
mut:
	dropped u64
	stop    u64
	n       int
	added   int
	spin    u64
}

@[noinline]
fn build_list(n int) &Node {
	mut head := &Node(unsafe { nil })
	for i in 0 .. n {
		head = &Node{
			next: head
			key:  'k${i:010}xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
		}
	}
	return head
}

@[noinline]
fn count(head &Node) int {
	mut c := 0
	for p := head; p != unsafe { nil }; p = p.next {
		c++
	}
	return c
}

// arm_a builds the list, flags its head's span born and drops it: no stack
// word of the caller names the list after it returns
@[noinline]
fn arm_a() int {
	head := build_list(nodes)
	n := count(head)
	vgc_test_span_born(head)
	return n
}

// build_drop builds the list and drops it: no word of the caller names it
@[noinline]
fn build_drop(n int) int {
	return count(build_list(n))
}

// garbage allocates one Node naming nothing, then spins ~a microsecond
@[noinline]
fn garbage(mut j Job) {
	g := &Node{}
	mut x := j.spin + u64(usize(g) & 1)
	for i in 0 .. 2000 {
		x = x * 6364136223846793005 + u64(i)
	}
	j.spin = x
}

// garbage_loop signals the drop, then allocates garbage (first from the span
// that holds the list's last nodes) until the stop word
@[noinline]
fn garbage_loop(mut j Job) {
	stdatomic.store_u64(&j.dropped, 1)
	mut added := 0
	for stdatomic.load_u64(&j.stop) == 0 {
		garbage(mut j)
		added++
	}
	j.added = added
}

// scrub_sink reads one word of the scrubbed buffer, so the zeroing is kept
@[noinline]
fn scrub_sink(p &u64, i int) u64 {
	return unsafe { p[i] }
}

// scrub zeroes 512 KB of the dead stack under its caller: build_list's
// allocation slow paths ran whole collections on this thread, and their
// frames there named fresh nodes; the second stop's scan of this thread's
// stack read them when it was stopped deep in an allocation, a retention apart
// from the one this test reads (cx-home/v#51's class)
@[noinline]
fn scrub(i int) u64 {
	mut a := [65536]u64{}
	unsafe { C.memset(&a[0], 0, sizeof(a)) }
	return scrub_sink(&a[0], i)
}

// after_drop zeroes the dead stack under it first, then runs the loop on it
@[noinline]
fn after_drop(mut j Job) {
	C.vgc_clear_caller_dead_stack()
	j.spin += scrub(int(j.spin & 1023))
	garbage_loop(mut j)
}

// work builds and drops the list, then allocates garbage on a cleared stack
fn work(mut j Job) {
	j.n = build_drop(nodes)
	after_drop(mut j)
}

@[heap]
struct JobC {
mut:
	keep    []&Node
	dropped u64
	stop    u64
	n       int
	passes  u64
	added   int
	spin    u64
}

// build_mixed builds the list with one keeper after every 16th node (the
// same size class: the keepers sit in the list's spans), keeps the keepers
// and drops the list: no word of the caller names it
@[noinline]
fn build_mixed(mut j JobC) int {
	mut head := &Node(unsafe { nil })
	for i in 0 .. nodes {
		head = &Node{
			next: head
			key:  'k${i:010}xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
		}
		if i % 16 == 15 {
			j.keep << &Node{}
		}
	}
	return count(head)
}

// store_pass stores a pointer into every keeper: in a cycle's middle each
// store dirties the keeper's span (vgc_wb_store)
@[noinline]
fn store_pass(mut j JobC) {
	n := j.keep.len
	for i in 0 .. n {
		j.keep[i].next = j.keep[(i + 1) % n]
	}
	j.passes++
}

// store_loop signals the drop, then stores into the keepers (and spins ~20
// us) until the stop word; then allocates 20,000 Nodes of garbage
@[noinline]
fn store_loop(mut j JobC) {
	stdatomic.store_u64(&j.dropped, 1)
	for stdatomic.load_u64(&j.stop) == 0 {
		store_pass(mut j)
		mut x := j.spin
		for i in 0 .. 20000 {
			x = x * 6364136223846793005 + u64(i)
		}
		j.spin = x
	}
	mut added := 0
	for _ in 0 .. 20000 {
		g := &Node{}
		j.spin += u64(usize(g) & 1)
		added++
	}
	j.added = added
}

// after_drop_c zeroes the dead stack under it first, then runs the loop on it
@[noinline]
fn after_drop_c(mut j JobC) {
	C.vgc_clear_caller_dead_stack()
	j.spin += scrub(int(j.spin & 1023))
	store_loop(mut j)
}

fn work_c(mut j JobC) {
	j.n = build_mixed(mut j)
	after_drop_c(mut j)
}

fn live_mb() u64 {
	return u64(gc_heap_usage().total_bytes) / (1024 * 1024)
}

fn baseline() u64 {
	gc_collect()
	gc_collect()
	return live_mb()
}

// round_b answers the list's length, the first collection's live MB and its
// first-stop re-scan, and the live MB after the worker left (two collections)
@[noinline]
fn round_b() (int, u64, u64, u64, u64, int, u64) {
	mut j := &Job{}
	t := spawn work(mut j)
	for stdatomic.load_u64(&j.dropped) == 0 {
	}
	gc_collect()
	first := live_mb()
	s1, o1 := vgc_cm_stop1_rescan()
	_, to := vgc_cm_term_rescan()
	stdatomic.store_u64(&j.stop, 1)
	t.wait()
	return j.n, first, s1, o1, to, j.added, baseline()
}

// round_c answers the list's length, the keepers, the store passes, the
// most live MB of 24 collections while the worker stores into the keepers and
// that collection's termination re-scan (non-permanent spans, objects), and
// the live MB after the worker left (two collections, the keepers still held)
@[noinline]
fn round_c() (int, int, u64, u64, u64, u64, u64, u64) {
	mut j := &JobC{}
	t := spawn work_c(mut j)
	for stdatomic.load_u64(&j.dropped) == 0 {
	}
	mut most := u64(0)
	mut ts := u64(0)
	mut to := u64(0)
	mut tmax := u64(0)
	for _ in 0 .. 24 {
		gc_collect()
		mb := live_mb()
		s, o := vgc_cm_term_rescan()
		if mb > most {
			most, ts, to = mb, s, o
		}
		if o > tmax {
			tmax = o
		}
	}
	stdatomic.store_u64(&j.stop, 1)
	t.wait()
	base := baseline()
	return j.n, j.keep.len, j.passes, most, ts, to, tmax, base
}

fn main() {
	arm := os.getenv('ARM')
	rounds := if arm in ['B', 'C'] { 5 } else { 1 }
	if arm != 'A2' {
		vgc_set_permanent()
	}
	for k in 0 .. rounds {
		if arm == 'C' {
			before := baseline()
			n, kept, passes, most, ts, to, tmax, after := round_c()
			println('ROUND C ${k} n=${n} keep=${kept} passes=${passes} before=${before} base=${after} first=${most} second=${after} term_spans=${ts} term_objs=${to} term_max=${tmax}')
			continue
		}
		if arm == 'B' {
			before := baseline()
			n, first, s1, o1, to, added, after := round_b()
			println('ROUND B ${k} n=${n} added=${added} before=${before} base=${after} first=${first} second=${after} stop1_spans=${s1} stop1_objs=${o1} term_objs=${to}')
			continue
		}
		base := baseline()
		n := arm_a()
		gc_collect()
		first := live_mb()
		s1, o1 := vgc_cm_stop1_rescan()
		gc_collect()
		second := live_mb()
		println('ROUND ${arm} ${k} n=${n} base=${base} first=${first} second=${second} stop1_spans=${s1} stop1_objs=${o1}')
	}
}
