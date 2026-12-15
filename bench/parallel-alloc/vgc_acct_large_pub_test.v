// vgc_acct_large_pub_test.v — the trigger sees what the allocating thread holds
// whenever that thread allocates a large object
// (https://github.com/cx-home/v/issues/125 V9).
//
// A thread's small allocations wait in its own cache slot and reach the shared
// account in steps (1 MB while one allocating thread is counted); a large
// object's bytes reach it at once. With a 2 MB headroom a run of large blocks
// carries the account over the goal while the thread still holds most of a
// step: on the store's journal row the collections at its flushes started with
// 397 to 978 KB the trigger had not seen, up to 1 MB past the headroom.
//
// Shape: one allocating thread, a 4 MB live set, small objects with a 200 KB
// block after every 300 KB of them. The child runs at VGC_GCTRACE=2; the parent
// reads the unseen line (KB allocated and not published when the stop came) of
// every collection from the tenth on.
//
// The bar: at most 64 KB unseen at every one of them. VGC_ACCT_LARGE_PUB=0
// restores the step (the base).
//
// The second case allocates no large object: collections, and the bytes each
// interval allocated, are the same with the switch on and off.
//
// Run: ./v test bench/parallel-alloc/vgc_acct_large_pub_test.v
module main

import os

struct Node {
mut:
	next &Node = unsafe { nil }
	pad  [6]u64
}

const live_bytes = 4 * 1024 * 1024
const small_run = 300 * 1024
const large_block = 200 * 1024
const unseen_bound_kb = 64
const rounds = 600

fn child(with_large bool) {
	mut head := &Node(unsafe { nil })
	for i in 0 .. live_bytes / 56 {
		mut n := &Node{
			next: head
		}
		n.pad[0] = u64(i)
		head = n
	}
	mut ring := [][]u8{len: 64}
	mut sink := u64(0)
	mut j := 0
	for _ in 0 .. rounds {
		mut done := 0
		for done < small_run {
			sz := 16 + (j % 40) * 24
			b := []u8{len: sz, init: u8(j)}
			ring[j % ring.len] = b
			sink += b[sz - 1]
			done += sz
			j++
		}
		if with_large {
			c := []u8{len: large_block}
			sink += c[j % large_block]
		}
	}
	mut kept := 0
	for n := head; n != unsafe { nil }; n = n.next {
		kept++
	}
	println('CHILD-DONE kept=${kept} sink=${sink}')
}

struct Cycle {
mut:
	unseen int = -1
	since  int = -1
	goal   int
	marked int
}

// kb answers the number after `key` in `line`, or -1
fn kb(line string, key string) int {
	if !line.contains(key) {
		return -1
	}
	return line.all_after(key).int()
}

fn run(mode string, env string) []Cycle {
	r :=
		os.execute('VGC_ACCT_PUB_CHILD=${mode} VGC_GCTRACE=2 ${env} ${os.quoted_path(os.executable())}')
	assert r.exit_code == 0, r.output#[-2000..]
	assert r.output.contains('CHILD-DONE kept=${live_bytes / 56} '), r.output#[-2000..]
	mut cs := []Cycle{}
	for l in r.output.split_into_lines() {
		if l.contains('] unseen KB=') {
			cs << Cycle{
				unseen: kb(l, 'unseen KB=')
			}
		} else if l.contains('] mem inuse0=') && cs.len > 0 {
			cs[cs.len - 1].since = kb(l, ' since0=')
			cs[cs.len - 1].goal = kb(l, ' goal=')
			cs[cs.len - 1].marked = kb(l, 'marked=')
		}
	}
	return cs
}

fn test_the_trigger_sees_the_allocating_thread_at_a_large_allocation() {
	if os.getenv('VGC_ACCT_PUB_CHILD') != '' {
		child(os.getenv('VGC_ACCT_PUB_CHILD') == 'large')
		exit(0)
	}
	cs := run('large', '')
	assert cs.len > 40, 'only ${cs.len} collections'
	mut top := 0
	mut over := 0
	mut late := 0
	for i in 10 .. cs.len {
		if cs[i].unseen > top {
			top = cs[i].unseen
		}
		if cs[i].unseen > unseen_bound_kb {
			over++
		}
		if cs[i].since > cs[i - 1].goal - cs[i - 1].marked + 256 {
			late++
		}
	}
	println('large: ${cs.len} collections, unseen at most ${top} KB, over ${unseen_bound_kb} KB at ${over}, past the headroom + 256 KB at ${late}')
	assert top <= unseen_bound_kb, 'the trigger did not see ${top} KB the allocating thread held (${over} of ${cs.len - 10} collections over ${unseen_bound_kb} KB, ${late} past the headroom + 256 KB)'
}

fn test_without_a_large_object_nothing_changes() {
	on := run('small', 'VGC_ACCT_LARGE_PUB=1')
	off := run('small', 'VGC_ACCT_LARGE_PUB=0')
	println('small: ${on.len} collections on, ${off.len} off')
	assert on.len > 40
	assert on.map(it.since) == off.map(it.since)
}
