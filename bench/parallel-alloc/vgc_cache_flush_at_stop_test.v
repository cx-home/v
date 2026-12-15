// vgc_cache_flush_at_stop_test.v — at the stop before the sweep, the spans in
// the cache slots of a thread that is not inside a slot claim (the thread
// running the collection, a thread parked at a safepoint poll, a thread inside
// a safe region) leave the cache and are swept like any other span
// (https://github.com/cx-home/v/issues/125 V5).
//
// The sweep skips a span while it sits in a thread's cache slot (the stamp
// vgc_protect_cached_spans gives it, cx-private#58: a thread SUSPENDED at an
// arbitrary instruction may be half way through claiming a slot in it). Its
// dead objects then stay until the span fills and leaves the cache: for a class
// a program uses once in a while, a span of dead buffers sits in the slot for
// many collections. On the store's journal row at 768,000 records those spans
// were 1.3 to 2.4 MB of in-use span pages holding nothing live (V5a's split
// line: sk), against a 4 to 5 MB live set.
//
// Shape: one allocating thread (it runs every collection itself, so no thread
// is ever suspended), a 3 MB live set, then 200 intervals each allocating
// ~1.5 MB of transients in forty size classes (16 B to 4 KB) plus, once in
// fifty intervals, two large-class objects (9,472 B and 27,264 B). The child
// runs at VGC_GCTRACE=2; the parent reads the split line's sk (KB of in-use
// span bytes not marked in the spans the sweep skipped) after each collection
// from the tenth on.
//
// The bar: sk at most 64 KB at every collection (no thread was suspended, so
// nothing needs the skip but the tiny cursor's span and the classes' shared
// spans). VGC_STOP_FLUSH=0 restores the skip (the base).
//
// The second case runs two allocating threads, each with its own checksummed
// list, so one collects while the other parks at the poll (the parked branch:
// park_seq == gc_stop_seq, the quarantine over the parked thread's stack): over
// at least 200 collections, with the concurrent cycle off and on, both lists
// keep their checksums, and the split line's dpark= shows parked caches drained.
//
// Run: ./v test bench/parallel-alloc/vgc_cache_flush_at_stop_test.v
module main

import os

fn C.vgc_atomic_load_u32(p &u32) u32
fn C.vgc_atomic_store_u32(p &u32, v u32)

struct Node {
mut:
	next &Node = unsafe { nil }
	pad  [6]u64
}

const live_bytes = 3 * 1024 * 1024
const intervals = 200
const per_interval = 1536 * 1024
const sk_bound_kb = 64

fn child() {
	mut head := &Node(unsafe { nil })
	for i in 0 .. live_bytes / 56 {
		mut n := &Node{
			next: head
		}
		n.pad[0] = u64(i)
		head = n
	}
	// forty classes, 16 B to 4 KB (a byte array's payload; its header is a
	// separate allocation of one class)
	mut sizes := []int{}
	for k in 0 .. 40 {
		sizes << 16 + k * k * 2 + k * 8
	}
	mut ring := [][]u8{len: 64}
	mut sink := u64(0)
	for it in 0 .. intervals {
		mut done := 0
		mut j := 0
		for done < per_interval {
			sz := sizes[j % sizes.len]
			b := []u8{len: sz, init: u8(j)}
			ring[j % ring.len] = b
			sink += b[sz - 1]
			done += sz
			j++
		}
		if it % 50 == 0 {
			a := []u8{len: 9000, init: 1}
			c := []u8{len: 26000, init: 2}
			sink += a[100] + c[100]
		}
	}
	mut kept := 0
	for n := head; n != unsafe { nil }; n = n.next {
		kept++
	}
	println('CHILD-DONE kept=${kept} sink=${sink}')
}

@[heap]
struct CNode {
mut:
	next  &CNode = unsafe { nil }
	id    u64
	check u64
	pad   []u8
}

fn ck(id u64) u64 {
	return (id * 0x9e3779b97f4a7c15) ^ 0x5bd1e995
}

fn build_list(n int, seed u64) &CNode {
	mut head := &CNode(unsafe { nil })
	for i in 0 .. n {
		id := seed + u64(i)
		head = &CNode{
			next:  head
			id:    id
			check: ck(id)
			pad:   []u8{len: 24 + i % 40, init: u8(id)}
		}
	}
	return head
}

// verify answers the nodes whose checksum or payload is wrong
fn verify(head &CNode) int {
	mut bad := 0
	for n := unsafe { head }; n != unsafe { nil }; n = n.next {
		if n.check != ck(n.id) || n.pad.len < 24 || n.pad[n.pad.len - 1] != u8(n.id) {
			bad++
		}
	}
	return bad
}

fn churn(rounds int, seed int) u64 {
	mut ring := [][]u8{len: 64}
	mut sink := u64(0)
	for j in 0 .. rounds {
		sz := 16 + ((j + seed) % 40) * 24
		b := []u8{len: sz, init: u8(j)}
		ring[j % ring.len] = b
		sink += b[sz - 1]
	}
	return sink
}

@[heap]
struct Flag {
mut:
	stop int
	res  int
}

fn worker(mut f Flag) {
	head := build_list(20000, 1000000)
	mut bad := 0
	for C.vgc_atomic_load_u32(unsafe { &u32(voidptr(&f.stop)) }) == 0 {
		churn(20000, 7)
		bad += verify(head)
	}
	bad += verify(head)
	f.res = bad + 1 // 1 = done, clean
}

fn child2() {
	head := build_list(20000, 0)
	mut f := &Flag{}
	t := spawn worker(mut f)
	c0 := gc_cycles()
	mut bad := 0
	for gc_cycles() < c0 + 220 {
		churn(20000, 3)
		bad += verify(head)
	}
	C.vgc_atomic_store_u32(unsafe { &u32(voidptr(&f.stop)) }, 1)
	t.wait()
	bad += verify(head)
	println('CHILD2-DONE cycles=${gc_cycles() - c0} main_bad=${bad} worker_res=${f.res}')
}

fn sk_values(env string) ([]int, string) {
	r := os.execute('VGC_FLUSH_CHILD=1 VGC_GCTRACE=2 ${env} ${os.quoted_path(os.executable())}')
	assert r.exit_code == 0, r.output#[-2000..]
	assert r.output.contains('CHILD-DONE'), r.output#[-2000..]
	mut sks := []int{}
	mut n := 0
	for l in r.output.split_into_lines() {
		if !l.starts_with('[gc ') || !l.contains('] split ') {
			continue
		}
		n++
		if n < 10 {
			continue
		}
		sks << l.all_after(' sk=').all_before('KB').int()
	}
	return sks, r.output
}

fn test_a_collecting_thread_s_cache_spans_are_swept_at_its_own_stop() {
	if os.getenv('VGC_FLUSH_CHILD') == '1' {
		child()
		exit(0)
	}
	if os.getenv('VGC_FLUSH_CHILD') == '2' {
		child2()
		exit(0)
	}
	sks, _ := sk_values('')
	assert sks.len >= 20, 'only ${sks.len} collections past the tenth'
	mut top := 0
	mut over := 0
	for v in sks {
		if v > top {
			top = v
		}
		if v > sk_bound_kb {
			over++
		}
	}
	mut sorted := sks.clone()
	sorted.sort()
	println('vgc_cache_flush_at_stop: collections=${sks.len} sk_kb middle=${sorted[sorted.len / 2]} highest=${top} over_${sk_bound_kb}=${over}')
	assert top <= sk_bound_kb, 'the spans the sweep skipped held ${top} KB not marked (middle ${sorted[sorted.len / 2]} KB, ${over} of ${sks.len} collections over ${sk_bound_kb} KB) with no thread suspended: the collecting thread kept its cache spans out of the sweep'
}

fn test_a_parked_thread_s_cache_spans_are_swept_and_its_objects_stay_alive() {
	for cm in ['0', '1'] {
		r := os.execute('VGC_FLUSH_CHILD=2 VGC_GCTRACE=2 VGC_CM=${cm} ${os.quoted_path(os.executable())}')
		assert r.exit_code == 0, r.output#[-2000..]
		mut done := ''
		mut dpark := 0
		mut dself := 0
		mut n := 0
		for l in r.output.split_into_lines() {
			if l.starts_with('CHILD2-DONE') {
				done = l
			}
			if l.starts_with('[gc ') && l.contains('] split ') {
				n++
				dpark += l.all_after(' dpark=').all_before(' ').int()
				dself += l.all_after(' dself=').all_before(' ').int()
			}
		}
		println('vgc_cache_flush_at_stop two threads VGC_CM=${cm}: ${done} collections=${n} drained self=${dself} parked=${dpark}')
		assert done != '', 'no CHILD2-DONE line: ${r.output#[-1500..]}'
		assert done.contains(' main_bad=0 ') && done.ends_with(' worker_res=1'), 'a live list lost its checksum: ${done}'
		assert n >= 200, 'only ${n} collections'
		assert dpark > 0, 'no parked thread\'s cache was drained in ${n} collections (VGC_CM=${cm})'
	}
}
