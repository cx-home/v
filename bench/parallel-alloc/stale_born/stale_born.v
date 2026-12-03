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
// ARM=B  the regime on, the real window: a worker builds the list and then
//        allocates garbage nodes naming its head while the main thread
//        collects (20 collections); the worker drops the list and returns, is
//        joined, two collections; 5 rounds.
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
	collections u64
	n           int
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

// work builds the list, then allocates garbage nodes naming its head until the
// main thread has collected min_collections times, then drops the list
fn work(mut j Job) {
	head := build_list(nodes)
	j.n = count(head)
	mut g := &Node(unsafe { nil })
	for stdatomic.load_u64(&j.collections) < min_collections {
		g = &Node{
			next: head
		}
	}
	_ = g
	stdatomic.store_u64(&j.built, 1)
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
fn round_b() (int, u64) {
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
	t.wait()
	return j.n, c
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
		if arm == 'B' {
			n, c = round_b()
		} else {
			n = arm_a()
		}
		gc_collect()
		first := live_mb()
		s1, o1 := vgc_cm_stop1_rescan()
		gc_collect()
		second := live_mb()
		println('ROUND ${arm} ${k} n=${n} collections=${c} base=${base} first=${first} second=${second} stop1_spans=${s1} stop1_objs=${o1}')
	}
}
