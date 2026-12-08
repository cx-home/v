// obj_dirty.v — cx-core-code#392 K1 (vgc_perm_obj_dirty_test.v): a permanent
// set of N 96 B (or 128 B) nodes (every HOLE-th slot left free when HOLE > 0) promoted
// by vgc_set_permanent, then CYC cycles of Y young nodes allocated (into the
// permanent spans' free slots when HOLE > 0) with a barrier store into each,
// and STORES true stores a cycle of a fresh young node into a permanent one.
// Every interior arm stores too: a young node into a slot past the first 64 B
// of a permanent pointer buffer (an array element) and into a pointer field
// at offset 96 of a permanent record. The arrays are held from a global, so
// they are promoted with the nodes (a local would leave them deferred
// candidates, cx-home/v#115, drained whole every cycle). At the end every
// young node a permanent object holds is read back: its tag must be the one
// stored with it (a node the re-scan missed is swept and its slot reused by
// the churn).
// Built with -enable-globals.
module main

import os

// the node's class: 96 B (not a multiple of the 64 B granule: every second
// base lies at 32 mod 64, so a young node's base granule also covers its
// permanent neighbour's tail) or, with -d obj128, 128 B (exact)
const pad_n = $if obj128 ? { 14 } $else { 10 }

struct Node {
mut:
	a   &Node = unsafe { nil }
	b   &Node = unsafe { nil }
	pad [pad_n]u64
}

// a record whose pointer field lies at offset 96 (past the first granule)
struct Far {
mut:
	pad [12]u64
	p   &Node = unsafe { nil }
}

struct Holder {
mut:
	xs   []&Node
	buf  []&Node
	fars []&Far
}

__global hold = &Holder(unsafe { nil })

const tag_magic = u64(0x5eed_0000_0000)

@[noinline]
fn build(n int) []&Node {
	mut xs := []&Node{cap: n}
	for i in 0 .. n {
		mut nd := &Node{}
		nd.pad[0] = u64(i)
		xs << nd
	}
	// permanent objects name each other, as a library's nodes do
	for i in 1 .. n {
		xs[i].a = xs[i - 1]
	}
	return xs
}

@[noinline]
fn young(tag u64) &Node {
	mut nd := &Node{}
	nd.pad[2] = tag
	nd.pad[3] = ~tag
	return nd
}

@[noinline]
fn ok(nd &Node, tag u64) bool {
	return nd != unsafe { nil } && nd.pad[2] == tag && nd.pad[3] == ~tag
}

fn main() {
	n := (os.getenv_opt('N') or { '100000' }).int()
	hole := (os.getenv_opt('HOLE') or { '0' }).int()
	cyc := (os.getenv_opt('CYC') or { '40' }).int()
	y := (os.getenv_opt('Y') or { '40000' }).int()
	st := (os.getenv_opt('STORES') or { '0' }).int()
	hold = &Holder{
		xs:   build(n)
		buf:  unsafe { []&Node{len: 4096} }
		fars: []&Far{}
	}
	for _ in 0 .. 64 {
		hold.fars << &Far{}
	}
	if hole > 0 {
		for i := 1; i < n; i += hole {
			if i + 1 < n {
				hold.xs[i + 1].a = unsafe { nil }
			}
			hold.xs[i] = unsafe { nil }
		}
	}
	gc_collect()
	vgc_set_permanent()
	gc_collect()
	mut ring := unsafe { []&Node{len: 4096} }
	mut last := &Node{}
	mut ring_bad := 0
	for c in 0 .. cyc {
		for i in 0 .. y {
			mut nd := &Node{}
			nd.a = nd // a barrier store into a young object
			nd.pad[1] = u64(i)
			ring[i & 4095] = nd
			last = nd
		}
		for k in 0 .. st {
			idx := (c * 7919 + k * 31) % n
			if hold.xs[idx] != unsafe { nil } {
				// a true store into a permanent object: the only reference
				hold.xs[idx].b = young(tag_magic | u64(idx))
			}
		}
		// interior stores: an element slot of a permanent buffer (offsets
		// 8 * (64 + c % 3000), past its first granule) and a field at offset 96
		bi := 64 + (c * 37) % 3000
		hold.buf[bi] = young(tag_magic | u64(1 << 20) | u64(bi))
		fi := c % hold.fars.len
		hold.fars[fi].p = young(tag_magic | u64(2 << 20) | u64(fi))
		gc_collect()
		// the churn the ring holds: each node intact (a node the mark missed
		// is swept and its slot taken by a later one)
		for j in 0 .. 4096 {
			r := ring[j]
			if r != unsafe { nil } && (r.a != r || int(r.pad[1] & 4095) != j) {
				ring_bad++
			}
		}
	}
	mut bad := ring_bad
	mut held := 0
	for i, x in hold.xs {
		if x != unsafe { nil } && x.b != unsafe { nil } {
			held++
			if !ok(x.b, tag_magic | u64(i)) {
				bad++
			}
		}
	}
	for i, b in hold.buf {
		if b != unsafe { nil } {
			held++
			if !ok(b, tag_magic | u64(1 << 20) | u64(i)) {
				bad++
			}
		}
	}
	for i, f in hold.fars {
		if f.p != unsafe { nil } {
			held++
			if !ok(f.p, tag_magic | u64(2 << 20) | u64(i)) {
				bad++
			}
		}
	}
	// the young nodes of the last cycle (the ring's) that the allocator put in
	// a page of a permanent node: the free-slot arms read nothing unless it
	// did (the allocator does not always reuse a permanent span's free slots)
	mut pages := map[u64]bool{}
	for x in hold.xs {
		if x != unsafe { nil } {
			pages[u64(voidptr(x)) >> 13] = true
		}
	}
	mut in_perm := 0
	for r in ring {
		if r != unsafe { nil } && u64(voidptr(r)) >> 13 in pages {
			in_perm++
		}
	}
	println('done size=${sizeof(Node)} n=${n} hole=${hole} cyc=${cyc} y=${y} stores=${st} held=${held} bad=${bad} ring_bad=${ring_bad} in_perm=${in_perm} last=${last.pad[1]} ring=${ring.len}')
}
