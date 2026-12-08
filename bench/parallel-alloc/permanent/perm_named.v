// perm_named.v — NAMED PERMANENT (cx-core-code#392 K2). A 100,000-pointer
// array is held by a local of a frame across the epoch, and 20,000 permanent
// nodes point at its buffer; a 10 MB permanent filler sizes the generation.
// The epoch leaves the buffer young (cx-home/v#113: a stack word names it) and
// remembers it (cx-home/v#115), and a frame naming it for good keeps it young:
// each of the 20,000 nodes is a young_bits holder re-scanned whole every cycle,
// and the drain traces the 800 KB buffer every cycle. Under K2 the buffer,
// named at 8 consecutive passes, becomes a named permanent: its bit is set
// (the holders go), it leaves the drain, and every stop scans it whole while a
// word names it.
// From the 12th collection on (the buffer a named permanent by then, every
// referent of it permanent, so it holds no young_bits bit), every cycle a
// fresh leaf is stored into the buffer with NO barrier (memcpy: the
// struct-init / memdup path) — the only reference to it — and every stored
// leaf is read back by its tag after each collection and at the end (built
// with -d vgc_perm_named_noscan, the named list's scan off, they are lost).
// ARM:
//   hold (default) 40 collections with the frame alive; then the frame returns
//        (the nodes keep the buffer alive) and 6 more collections: the entry
//        must leave the list and the buffer stay an ordinary permanent object
//   free a second named array (a 400 KB local) is freed explicitly while on the
//        list: the list drops it, its slot's next occupants are young
// Prints a `cyc=<i> holders=<n> named=<n> named_kb=<kb>` line per collection
// (holders: the permanent objects the last re-scan found pointing at a
// non-permanent one) and `done arm=.. bad=<lost leaves> named_after=<n>
// promoted=<n> missed=<verifier misses>`.
module main

import os

struct Leaf {
mut:
	tag u64
	pad u64
}

struct PNode {
mut:
	arr []&Leaf
	n   int
}

struct Fill {
mut:
	w [30]u64
}

struct Holder {
mut:
	nodes []&PNode
	fill  []&Fill
}

__global g_holder = &Holder(unsafe { nil })

const raw_from = 12

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

@[noinline]
fn churn(k int) int {
	mut s := 0
	for i in 0 .. 4000 {
		l := &Leaf{
			tag: u64(i + k)
		}
		s += int(l.tag & 1)
	}
	return s
}

@[noinline]
fn cycle(i int) {
	churn(i)
	gc_collect()
	println('cyc=${i} holders=${vgc_perm_young_objs_last()} named=${vgc_perm_named_len()} named_kb=${vgc_perm_named_kb()}')
}

// store_raw puts a fresh leaf at slot i of the buffer with no barrier
@[noinline]
fn store_raw(arr []&Leaf, i int, tag u64) {
	lf := &Leaf{
		tag: tag
	}
	p := voidptr(lf)
	unsafe { C.memcpy(voidptr(usize(arr.data) + usize(i) * sizeof(voidptr)), &p, sizeof(voidptr)) }
}

fn check(arr []&Leaf, upto int) int {
	mut bad := 0
	for i in 0 .. upto {
		if arr[i].tag != u64(1_000_000 + i) {
			bad++
		}
	}
	return bad
}

@[noinline]
fn hold_phase(cycles int) int {
	mut big := []&Leaf{len: 100_000, init: &Leaf{
		tag: u64(index)
	}}
	for _ in 0 .. 20_000 {
		g_holder.nodes << &PNode{
			arr: big
			n:   1
		}
	}
	vgc_set_permanent()
	gc_collect()
	mut bad := 0
	for i in 0 .. cycles {
		// the raw stores start once the buffer has been a named permanent
		// for a few stops: its young_bits bit is clear (every referent
		// permanent), so only the named list's whole scan finds the leaf
		if i >= raw_from {
			store_raw(big, i - raw_from, u64(1_000_000 + i - raw_from))
		}
		cycle(i)
		if i >= raw_from {
			bad += check(big, i - raw_from + 1)
		}
	}
	return bad
}

@[noinline]
fn free_phase(cycles int) int {
	mut big := []&Leaf{len: 100_000, init: &Leaf{
		tag: u64(index)
	}}
	for _ in 0 .. 20_000 {
		g_holder.nodes << &PNode{
			arr: big
			n:   1
		}
	}
	mut extra := []u64{len: 50_000, init: u64(index)}
	vgc_set_permanent()
	gc_collect()
	mut bad := 0
	for i in 0 .. cycles {
		// the raw stores start once the buffer has been a named permanent
		// for a few stops: its young_bits bit is clear (every referent
		// permanent), so only the named list's whole scan finds the leaf
		if i >= raw_from {
			store_raw(big, i - raw_from, u64(1_000_000 + i - raw_from))
		}
		cycle(i)
		if i >= raw_from {
			bad += check(big, i - raw_from + 1)
		}
	}
	before := vgc_perm_named_len()
	unsafe { extra.free() }
	// the slot's next occupants: young, traced, swept
	mut keep := []&Leaf{}
	for i in 0 .. 20 {
		keep << &Leaf{
			tag: u64(2_000_000 + i)
		}
		cycle(cycles + i)
	}
	for i, l in keep {
		if l.tag != u64(2_000_000 + i) {
			bad++
		}
	}
	bad += check(big, cycles - raw_from)
	println('free named_before=${before} named_after_free=${vgc_perm_named_len()}')
	return bad
}

fn main() {
	arm := os.getenv_opt('ARM') or { 'hold' }
	g_holder = &Holder{}
	for i in 0 .. 40_000 {
		mut f := &Fill{}
		unsafe {
			f.w[0] = u64(i)
		}
		g_holder.fill << f
	}
	vgc_set_permanent()
	gc_collect()
	mut bad := 0
	if arm == 'free' {
		bad += free_phase(30)
	} else {
		b := hold_phase(40)
		bad += b
		scrub_stack()
		for i in 0 .. 6 {
			scrub_stack()
			cycle(40 + i)
		}
		bad += check(g_holder.nodes[0].arr, 40 - raw_from)
	}
	println('done arm=${arm} bad=${bad} named_after=${vgc_perm_named_len()} promoted=${vgc_perm_named_promoted()} missed=${vgc_cm_verify_missed_count()}')
}
