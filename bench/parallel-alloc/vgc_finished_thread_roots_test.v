// vgc_finished_thread_roots_test.v — a spawned thread whose function has returned
// keeps nothing alive: the collection that meets it on its way out frees the graph
// its work dropped (https://github.com/cx-home/cx-platform-store/issues/99, piece V1).
//
// cx-platform-store's columnar merge: store_columnar_merge_run sets job.done and
// returns; the waiting thread runs store_columnar_merge_take and the next collection
// comes while the worker is on its way out — the spawn wrapper's tail, pthread's exit,
// the key destructors (vgc's own, vgc_thread_exit_cb, waits for a running cycle). The
// worker is still registered, so that collection stopped it and scanned its stack from
// its current SP and its registers conservatively; the exit path's frames lie over the
// dead frames of the work, and a word in them that named the graph kept the whole
// graph for that collection. The pacer then set the next goal at ~4.6 x the marked
// bytes (store#99 10M native: 97-106 MB marked against 44 for a second collection
// right after it; peak RSS 600-860 MB). The thread is now marked finished at
// the wrapper's first call after the function returned (vgc_spawn_root_remove ->
// vgc_thread_finish), and the collector skips a finished thread's stack and registers.
//
// Shape (deterministic): a key destructor that runs before vgc's (vgc_finished_thread_hold.h)
// holds the worker in its exit path with a stack word naming the head of the
// 360 k-node list (~80 MB) the worker built and dropped. The main thread waits until
// the worker is in it (and still registered), then collects: that collection must
// free the graph — the live heap within 4 MB of the live set after the worker has
// left (released, joined, two collections). The bound is not taken from the heap
// before the round: an unrelated stale root kept a 26 MB suffix of one round's list
// through every later round on x86 (ardec-dev3, 1 run of 3), so the round compares
// against what stays live without the worker. Also the joined form (t.wait(), then
// collect), which kept the baseline before the fix and must keep it.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_finished_thread_roots_test.v
module main

import sync.stdatomic

#include "@DIR/vgc_finished_thread_hold.h"

fn C.vgc_fth_arm(p voidptr)
fn C.vgc_fth_state() i32
fn C.vgc_fth_reset()
fn C.vgc_fth_let_go()

const nodes = 360000
const slack_mb = u64(4)
const rounds = 4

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
	done u64
	n    int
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

@[noinline]
fn build(n int) int {
	return count(build_list(n))
}

// work builds the list, arms the exit holder with its head, drops it and returns
fn work(mut j Job) {
	head := build_list(nodes)
	j.n = count(head)
	C.vgc_fth_arm(head)
	stdatomic.store_u64(&j.done, 1)
}

fn live_mb() u64 {
	return u64(gc_heap_usage().total_bytes) / (1024 * 1024)
}

fn baseline() u64 {
	gc_collect()
	gc_collect()
	return live_mb()
}

fn test_the_first_collection_meeting_a_finished_worker_frees_its_graph() {
	mut worst := u64(0)
	for round in 0 .. rounds {
		base := baseline()
		C.vgc_fth_reset()
		mut j := &Job{}
		t := spawn work(mut j)
		for C.vgc_fth_state() == 0 {
		}
		state := C.vgc_fth_state()
		gc_collect()
		first := live_mb()
		C.vgc_fth_let_go()
		t.wait()
		// the live set without the worker: what the first collection may keep
		after := baseline()
		assert j.n == nodes
		assert state == 1, 'the holder ran after the worker left the collector (state ${state}): the test reads nothing'
		up := if first > after { first - after } else { u64(0) }
		if up > worst {
			worst = up
		}
		eprintln('exiting round ${round}: before ${base} MB, first ${first} MB, after ${after} MB (+${up})')
	}
	assert worst <= slack_mb, 'the first collection meeting a finished worker kept its dropped graph: +${worst} MB over the live set after it left (bar ${slack_mb} MB)'
}

fn test_the_first_collection_after_a_joined_worker_frees_its_graph() {
	mut worst := u64(0)
	for round in 0 .. rounds {
		base := baseline()
		t := spawn build(nodes)
		n := t.wait()
		gc_collect()
		first := live_mb()
		gc_collect()
		second := live_mb()
		assert n == nodes
		up := if first > base { first - base } else { u64(0) }
		if up > worst {
			worst = up
		}
		eprintln('joined round ${round}: base ${base} MB, first ${first} MB, second ${second} MB (+${up})')
	}
	assert worst <= slack_mb, 'the first collection after a joined worker kept its dropped graph: +${worst} MB over the baseline (bar ${slack_mb} MB)'
}
