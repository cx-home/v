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
// ARM=B  the regime on, the real window in cx's order: a worker builds the
//        list and keeps appending nodes to it while the main thread collects
//        (20 collections); on 'built' the main thread runs one more collection,
//        which ends while the worker still allocates, then sets the stop word;
//        the worker drops the list and returns, is joined, two collections;
//        5 rounds.
//
// Prints one 'ROUND <arm> <k> base=<MB> first=<MB> second=<MB> stop1_spans=
// stop1_objs=' line a round (stop1_*: the first collection's first-stop
// re-scan of non-permanent spans, vgc_cm_stop1_rescan).
module main

import os
import sync.stdatomic

const nodes = 360000
const min_collections = 20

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
	built       u64
	stop        u64
	collections u64
	n           int
	added       int
	spin        u64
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

// append puts one node in front of the list, then spins ~a microsecond, so the
// list grows by tens of MB, not GB, over the round's collections
@[noinline]
fn append(head &Node, mut j Job) &Node {
	n := &Node{
		next: head
	}
	mut x := j.spin
	for i in 0 .. 2000 {
		x = x * 6364136223846793005 + u64(i)
	}
	j.spin = x
	return n
}

// work builds the list and keeps appending to it — through the main thread's
// min_collections collections, then (built) until the main thread's stop word,
// which comes after one more collection ended inside this allocation — then
// drops the list and returns
fn work(mut j Job) {
	mut head := build_list(nodes)
	j.n = count(head)
	mut added := 0
	for stdatomic.load_u64(&j.collections) < min_collections {
		head = append(head, mut j)
		added++
	}
	stdatomic.store_u64(&j.built, 1)
	for stdatomic.load_u64(&j.stop) == 0 {
		head = append(head, mut j)
		added++
	}
	j.added = added
}

fn live_mb() u64 {
	return u64(gc_heap_usage().total_bytes) / (1024 * 1024)
}

fn baseline() u64 {
	gc_collect()
	gc_collect()
	return live_mb()
}

@[noinline]
fn round_b() (int, u64, int) {
	mut j := &Job{}
	t := spawn work(mut j)
	mut c := u64(0)
	for stdatomic.load_u64(&j.built) == 0 {
		if c < min_collections {
			gc_collect()
			c++
			stdatomic.store_u64(&j.collections, c)
		}
	}
	// cx's order: a collection ends while the worker still allocates, then the
	// worker finishes and drops its graph
	gc_collect()
	c++
	stdatomic.store_u64(&j.stop, 1)
	t.wait()
	return j.n, c, j.added
}

fn main() {
	arm := os.getenv('ARM')
	rounds := if arm == 'B' { 5 } else { 1 }
	if arm != 'A2' {
		vgc_set_permanent()
	}
	for k in 0 .. rounds {
		base := baseline()
		mut n := 0
		mut c := u64(0)
		mut added := 0
		if arm == 'B' {
			n, c, added = round_b()
		} else {
			n = arm_a()
		}
		gc_collect()
		first := live_mb()
		s1, o1 := vgc_cm_stop1_rescan()
		gc_collect()
		second := live_mb()
		println('ROUND ${arm} ${k} n=${n} added=${added} collections=${c} base=${base} first=${first} second=${second} stop1_spans=${s1} stop1_objs=${o1}')
	}
}
