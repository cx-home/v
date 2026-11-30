// vgc_server_threads_rss_test.v — a server's few allocating threads do not hold several
// times its goal resident (https://github.com/cx-home/cx-platform-fabric/issues/5, peak memory).
//
// cx's store-serve under the fabric rows' 3x1 load (native kit, dev2 arm64, VGC_GCTRACE=1/2)
// marks 4-5 MB, paces to an 11-13 MB goal with 3-7 threads allocating a cycle, and holds a
// 30.6 MB vgc heap resident (VM_ALLOCATE dirty) at its 42-47 MB peak: the free-span pool reads
// 15-21 MB at every cycle (pool=), trimmed 3-5 MB. fabric-serve marks under 1 MB and holds
// 10 MB (pool 5-6 MB). This test is that shape without the store: T threads serve requests (a
// request buffer, six parsed strings, a map, a reply) and keep a shared ring of replies live
// (about 4 MB). One thread reads 7 MB of peak RSS; eight read 28-47 MB (pool 13-21 MB at every
// cycle, goal 9 MB), 32 read 85-134 MB (pool 50-79 MB) — the resident heap grows with the
// allocating threads far past the goal they pace to.
//
// The bar: eight allocating threads hold at most 20 MB resident (the goal plus the program's
// floor, with room for the threads' stashes).
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_server_threads_rss_test.v
module main

import sync
import time
import rand

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

const threads = 8
const run_ms = 2500
const ring_cap = 4 * 1024 * 1024 / 1200
const bar_kb = 20 * 1024

struct Ring {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	items []string
	pos   int
}

fn worker(mut r Ring, id int) int {
	sw := time.new_stopwatch()
	mut n := 0
	for sw.elapsed().milliseconds() < run_ms {
		req := []u8{len: 512 + rand.intn(3584) or { 0 }}
		mut parts := []string{}
		for k in 0 .. 6 {
			parts << 'field-${k}-${id}-${n}-' + 'x'.repeat(40 + rand.intn(160) or { 0 })
		}
		mut m := map[string]string{}
		for p in parts {
			m[p[..8]] = p
		}
		reply := '[entry seq=${n} t=${id} ' + parts.join(' ') + ' len=${req.len} keys=${m.len}]'
		r.mu.lock()
		if r.items.len < ring_cap {
			r.items << reply
		} else {
			r.items[r.pos] = reply
			r.pos = (r.pos + 1) % ring_cap
		}
		r.mu.unlock()
		n++
		if n % 8 == 0 {
			time.sleep(200 * time.microsecond)
		}
	}
	return n
}

fn peak_rss_kb() i64 {
	mut ru := C.rusage{}
	C.getrusage(0, &ru)
	$if macos {
		return i64(ru.ru_maxrss) / 1024
	} $else {
		return i64(ru.ru_maxrss)
	}
}

fn test_eight_allocating_threads_hold_no_more_than_their_goal_resident() {
	mut r := &Ring{}
	mut hs := []thread int{}
	for i in 0 .. threads {
		hs << spawn worker(mut r, i)
	}
	ops := hs.wait()
	mut total := 0
	for o in ops {
		total += o
	}
	assert r.items.len == ring_cap
	assert total > 0
	peak := peak_rss_kb()
	println('threads=${threads} ops=${total} peak_rss_kb=${peak} bar_kb=${bar_kb}')
	assert peak <= bar_kb, 'peak RSS ${peak} KB for a ~4 MB live set on ${threads} allocating threads (bar ${bar_kb} KB; one thread reads ~7 MB)'
}
