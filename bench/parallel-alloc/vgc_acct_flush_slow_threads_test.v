// vgc_acct_flush_slow_threads_test.v — many threads that each allocate a little still reach the
// pacer (https://github.com/cx-home/cx-examples/issues/249, mandelbrot 16000's peak memory row).
//
// The per-thread accounting flush is set at each stop: a sixteenth of the budget (at least
// 64 KB) when the stop counted more than one thread that allocated 64 KB since the stop before
// (cx-home/v#56), else 1 MB — one allocating thread hides one flush. A stop that counted NO
// such thread left 1 MB in force for every live thread: n threads that each allocate under
// 64 KB between two stops are counted by no stop, and each holds up to 1 MB the trigger never
// sees. cx's [par] map over mandelbrot's rows is that program (28 workers, acct=0 at every
// stop): its collections were triggered by the rows' 48 KB lists alone (a large object is
// counted at once), and the workers' small objects piled up unseen whenever few rows began.
//
// The spec (vgc_acct_flush_slow_for): at a stop with eight or more live mutators none of which
// allocated 64 KB since the stop before, every thread flushes at budget / (2 x live), at least
// 4 KB — together the threads hide half the budget at most. VGC_ACCT_FLUSH_SLOW=0 is the head.
//
// Shape: 32 workers start and park; two collections see them idle; then twelve rounds in which
// each worker allocates 32 KB of 64 B garbage and sleeps 3 ms (384 KB in all: under the 1 MB
// flush), then parks again, alive, so nothing is flushed at an exit. Bars:
//   - the rule's table (vgc_acct_flush_slow_selftest);
//   - at least four collections ran over the rounds (32 x 384 KB = 12 MB against a sub-MB
//     budget; the head runs none);
//   - a collection right after finds less unflushed than a quarter of what the workers
//     allocated (the head finds all of it).
//
// Run: ./v -gc vgc test bench/parallel-alloc/vgc_acct_flush_slow_threads_test.v
module main

import os
import time

const nworkers = 32
const rounds = 12
const per_round = 32 * 1024
const obj = 64

struct Node {
	next &Node = unsafe { nil }
	pad  [6]u64
}

// churn parks, then in each round allocates per_round bytes of 64 B nodes in chains of 256 that
// it drops (garbage the collector must find; nothing is freed explicitly) and sleeps 3 ms; then
// it parks again
fn churn(ready chan int, start chan int, done chan int, release chan int) {
	mut warm := &Node{}
	ready <- int(warm.pad[0])
	_ := <-start
	mut sink := 0
	for _ in 0 .. rounds {
		for _ in 0 .. per_round / obj / 256 {
			mut head := &Node(unsafe { nil })
			for _ in 0 .. 256 {
				head = &Node{
					next: head
				}
			}
			sink += int(head.pad[0])
		}
		time.sleep(3 * time.millisecond)
	}
	done <- (sink & 1)
	_ := <-release
}

fn test_the_rule() {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	assert vgc_acct_flush_slow_selftest() == 0
}

fn test_idle_threads_that_allocate_a_little_reach_the_pacer() {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	if os.getenv('VGC_ACCT_FLUSH_SLOW') == '0' || os.getenv('VGC_NEXT_GC_MB') != ''
		|| os.getenv('VGC_HEADROOM_MB') != '' {
		eprintln('skip: the head or a pinned pacer')
		return
	}
	ready := chan int{cap: nworkers}
	start := chan int{cap: nworkers}
	done := chan int{cap: nworkers}
	release := chan int{cap: nworkers}
	mut threads := []thread{cap: nworkers}
	for _ in 0 .. nworkers {
		threads << spawn churn(ready, start, done, release)
	}
	for _ in 0 .. nworkers {
		_ := <-ready
	}
	// two stops that see every worker alive and idle
	gc_collect()
	gc_collect()
	c0 := gc_cycles()
	for _ in 0 .. nworkers {
		start <- 1
	}
	for _ in 0 .. nworkers {
		_ := <-done
	}
	during := gc_cycles() - c0
	gc_collect()
	unseen, most := vgc_acct_unseen_probe()
	for _ in 0 .. nworkers {
		release <- 1
	}
	threads.wait()
	total := u64(nworkers) * u64(rounds) * u64(per_round)
	eprintln('${nworkers} idle workers, then ${rounds} rounds of ${per_round / 1024} KB each: ${during} collections over the rounds; the stop after found ${unseen / 1024} KB unflushed (most on one thread ${most / 1024} KB)')
	assert during >= 4, '${nworkers} workers allocated ${total / 1024} KB of garbage and the pacer ran ${during} collections (each held it under the 1 MB flush)'
	assert unseen * 4 < total, 'the stop found ${unseen / 1024} KB of ${total / 1024} KB unflushed'
}
