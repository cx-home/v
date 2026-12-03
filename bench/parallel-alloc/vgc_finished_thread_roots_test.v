// vgc_finished_thread_roots_test.v — the first collection after a spawned
// thread's work keeps nothing that only the finished thread's stale words name
// (https://github.com/cx-home/cx-platform-store/issues/99, piece V1).
//
// A background worker builds a large graph, drops it, publishes a done flag and
// returns. The thread that waits on the flag collects at once (cx-platform-store's
// columnar merge: store_columnar_merge_run sets job.done, then
// store_columnar_merge_take runs and the next collection comes). The worker is
// then on its way out — the spawn wrapper's epilogue, pthread's exit, the key
// destructor (vgc_thread_exit_cb) — still registered, so the collection stops it
// and scans its stack from its current SP and its registers conservatively. The
// exit path's frames lie over the dead frames of the work, and their unwritten
// slots and the scratch registers still hold words of it: a word naming the
// graph's newest node kept the whole 360 k-node graph (~70 MB) marked for that
// one collection, and the pacer then set the next goal at ~4.6 x the marked
// bytes (store#99 10M native: 97-106 MB marked against 44 for a second
// collection right after; peak RSS 600-860 MB).
//
// Shape: per round, a worker builds a 360 k-node linked list (~70 MB, each node
// holding a string) and returns its length; the main thread spins on the done
// flag and collects twice. The FIRST collection must already free the graph:
// the live heap after it is within 4 MB of the baseline (two collections before
// the round). Also the joined form (t.wait(), then collect), which already read
// the baseline before the fix and must keep it.
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_finished_thread_roots_test.v
module main

import sync.stdatomic

const nodes = 360000
const slack_mb = u64(4)
const rounds = 4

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
fn build(n int) int {
	mut head := &Node(unsafe { nil })
	for i in 0 .. n {
		head = &Node{
			next: head
			key:  'k${i:010}xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
		}
	}
	mut c := 0
	for p := head; p != unsafe { nil }; p = p.next {
		c++
	}
	return c
}

fn work(mut j Job) {
	j.n = build(nodes)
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

fn test_the_first_collection_after_a_finished_worker_frees_its_graph() {
	mut worst := u64(0)
	for round in 0 .. rounds {
		base := baseline()
		mut j := &Job{}
		spawn work(mut j)
		for stdatomic.load_u64(&j.done) == 0 {
		}
		gc_collect()
		first := live_mb()
		gc_collect()
		second := live_mb()
		assert j.n == nodes
		up := if first > base { first - base } else { u64(0) }
		if up > worst {
			worst = up
		}
		eprintln('detached round ${round}: base ${base} MB, first ${first} MB, second ${second} MB (+${up})')
	}
	assert worst <= slack_mb, 'the first collection after a finished worker kept its dropped graph: +${worst} MB over the baseline (bar ${slack_mb} MB)'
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
