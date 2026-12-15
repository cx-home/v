// vgc_stop_quarantine_log_test.v — the stop that empties a thread's cache slots
// does not read that thread's stack a second time
// (https://github.com/cx-home/v/issues/125 V5b).
//
// Before a stop takes the spans out of a thread's cache slots (V5), each free
// slot of those spans that a word of the thread's stack names is claimed
// (vgc_stop_quarantine_word), so no later object is rooted by a stale word. The
// mark read the same stack moments before, under the same stop, and logged each
// distinct word that names a slot of a span in use
// (https://github.com/cx-home/v/issues/130, vgc_srl). Reading the stack again cost
// 811,000 instructions a collection on the walk of
// https://github.com/cx-home/v/issues/124: +2.4 % instructions a page.
//
// Shape: a child collects at the bottom of a 2,000-frame recursion (over 16,000
// stack words), one allocating thread; then two allocating threads, so one parks
// while the other collects. It runs at VGC_GCTRACE=2 and the parent reads the
// split line: qw = stack and register words the quarantine read by itself, ql =
// log entries it read, dself / dpark = caches emptied.
//
// The bars: qw = 0 at every collection that emptied a cache, with ql > 0 at depth;
// every list keeps its checksum, with the concurrent cycle off and on. With
// VGC_STACK_REFS_LOG=0 (no log: the fallback) the quarantine walks the stack, so
// the counter reads the whole of it and the lists keep their checksums too. Under
// -d vgc_cm_verify the stacks are walked after the log was used, and a free slot
// the walk still finds aborts the child (VGC_VERIFY_FATAL=1).
//
// Run: ./v -gc e -cc cc test bench/parallel-alloc/vgc_stop_quarantine_log_test.v
module main

import os

fn C.vgc_atomic_load_u32(p &u32) u32
fn C.vgc_atomic_store_u32(p &u32, v u32)

@[heap]
struct CNode {
mut:
	next  &CNode = unsafe { nil }
	id    u64
	check u64
	pad   []u8
}

const depth = 2000
const deep_words = u64(16000) // at least 8 words a frame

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

// deep holds one checked node a frame and allocates until `cycles` more
// collections ran at the bottom; the answer counts damaged nodes
@[noinline]
fn deep(level int, cycles u64, head &CNode) int {
	mine := &CNode{
		id:    u64(level)
		check: ck(u64(level))
		pad:   []u8{len: 24 + level % 40, init: u8(level)}
	}
	mut bad := 0
	if level > 0 {
		bad = deep(level - 1, cycles, head)
	} else {
		c0 := gc_cycles()
		for gc_cycles() < c0 + cycles {
			churn(20000, 3)
			bad += verify(head)
		}
	}
	return bad + verify(mine)
}

fn worker(mut f Flag) {
	head := build_list(20000, 1000000)
	mut bad := 0
	for C.vgc_atomic_load_u32(unsafe { &u32(voidptr(&f.stop)) }) == 0 {
		churn(20000, 7)
		bad += verify(head)
	}
	f.res = bad + verify(head) + 1 // 1 = done, clean
}

fn child(two bool) {
	head := build_list(20000, 0)
	mut f := &Flag{}
	mut bad := 0
	if two {
		t := spawn worker(mut f)
		bad = deep(depth, 120, head)
		C.vgc_atomic_store_u32(unsafe { &u32(voidptr(&f.stop)) }, 1)
		t.wait()
	} else {
		f.res = 1
		bad = deep(depth, 40, head)
	}
	bad += verify(head)
	println('CHILD-DONE bad=${bad} worker=${f.res}')
}

struct Read {
mut:
	stops  int // collections that emptied a cache
	dpark  u64
	qw_top u64 // the most words read again at one stop
	qw_n   int // stops that read any
	ql_top u64
	qn     u64
}

fn field(l string, name string) u64 {
	return l.all_after(' ${name}=').all_before(' ').u64()
}

fn run(two bool, env string) Read {
	kind := if two { '2' } else { '1' }
	r :=
		os.execute('VGC_QLOG_CHILD=${kind} VGC_GCTRACE=2 VGC_VERIFY_FATAL=1 ${env} ${os.quoted_path(os.executable())}')
	assert r.exit_code == 0, '${env}: ${r.output#[-2000..]}'
	assert r.output.contains('CHILD-DONE bad=0 worker=1'), '${env}: ${r.output#[-2000..]}'
	mut a := Read{}
	for l in r.output.split_into_lines() {
		if !l.starts_with('[gc ') || !l.contains('] split ') {
			continue
		}
		assert l.contains(' qw='), 'no qw= on the split line: ${l}'
		dpark := field(l, 'dpark')
		if field(l, 'dself') + dpark == 0 {
			continue
		}
		a.stops++
		a.dpark += dpark
		qw := field(l, 'qw')
		if qw > 0 {
			a.qw_n++
		}
		if qw > a.qw_top {
			a.qw_top = qw
		}
		ql := field(l, 'ql')
		if ql > a.ql_top {
			a.ql_top = ql
		}
		a.qn += field(l, 'qn')
	}
	println('vgc_stop_quarantine_log two=${two} ${env}: stops=${a.stops} dpark=${a.dpark} words_read_again: stops=${a.qw_n} top=${a.qw_top} log_top=${a.ql_top} claimed=${a.qn}')
	return a
}

fn test_the_quarantine_reads_the_root_scan_s_log_and_no_stack_word_again() {
	match os.getenv('VGC_QLOG_CHILD') {
		'1' {
			child(false)
			exit(0)
		}
		'2' {
			child(true)
			exit(0)
		}
		else {}
	}

	for two in [false, true] {
		for cm in ['VGC_CM=0', 'VGC_CM=1'] {
			a := run(two, cm)
			assert a.stops >= 30, 'only ${a.stops} collections emptied a cache (${cm})'
			if two {
				assert a.dpark > 0, 'no parked thread\'s cache was emptied (${cm})'
			}
			assert a.qw_n == 0, '${a.qw_n} of ${a.stops} stops read the stack again, up to ${a.qw_top} words (${cm}, two=${two})'
			assert a.ql_top > 0, 'no log entry was read (${cm})'
		}
	}
}

fn test_without_the_log_the_quarantine_walks_the_stack() {
	for cm in ['VGC_CM=0', 'VGC_CM=1'] {
		a := run(false, '${cm} VGC_STACK_REFS_LOG=0')
		assert a.stops >= 30, 'only ${a.stops} collections emptied a cache (${cm})'
		assert a.qw_top >= deep_words, 'the walk read ${a.qw_top} words at a depth of ${depth} frames (${cm})'
		assert a.ql_top == 0
	}
}
