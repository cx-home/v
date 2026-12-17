// perm_word.v — https://github.com/cx-home/v/issues/134 slice V1
// (vgc_perm_word_test.v): what one word of a re-scanned permanent object costs.
// N objects (2 MB of them at the default N) whose every EVERY-th word points
// at another object of the set and whose other words are small integers, held
// from a global, promoted by vgc_set_permanent and left to settle. Two shapes:
// 128 B objects (16 words; EVERY=1: every word a pointer) and, with -d obj1k,
// 1 KB objects (128 words; EVERY=3: a third of the words, the mix the graded
// program of the issue re-reads in its tables). Then CYC cycles: one barrier
// store into EVERY object (a pointer to another permanent object), so the
// next stop's re-scan reads the whole set, and STORES stores of a fresh young
// node into a permanent object (the only reference to it): each is read back
// by its tag at the end, so a re-scan that dropped a word it should have
// followed is seen as bad != 0.
// HOLE=h (h >= 3) leaves every h-th object out of the set before the
// promotion, so the permanent spans settle with free slots; the young nodes
// are of the objects' own size class and scanned kind, so the allocator puts
// them in those slots (in_perm= counts the held ones that lie in a page of
// the set): a young object inside a span that WAS settled, named by a
// permanent object of another settled span.
// The numbers the test reads are the VGC_GCTRACE=2 lines: `rescan=` of the
// instr line over `rescan_dirt_KB=` of the drain line.
// Built with -enable-globals.
module main

import os

const words = $if obj1k ? { 128 } $else { 16 }

struct Wn {
mut:
	p [words]voidptr
}

const ypad = $if obj1k ? { 125 } $else { 13 }

// a young node: the objects' size and, with its pointer field, their kind
struct Yn {
mut:
	self &Yn = unsafe { nil }
	tag  u64
	ntag u64
	pad  [ypad]u64
}

struct Holder {
mut:
	xs []&Wn
}

__global hold = &Holder(unsafe { nil })

const tag_magic = u64(0x5eed_0000_0000)

// the index of an object that stays in the set (HOLE leaves out i % hole == 1)
@[inline]
fn kept(j int, hole int) int {
	return if hole > 0 && j % hole == 1 { j - 1 } else { j }
}

@[noinline]
fn build(n int, every int, hole int) []&Wn {
	mut xs := []&Wn{cap: n}
	for _ in 0 .. n {
		xs << &Wn{}
	}
	for i in 0 .. n {
		for k in 0 .. words {
			if k % every == 0 {
				xs[i].p[k] = voidptr(xs[kept((i * 31 + k * 977 + 1) % n, hole)])
			} else {
				// a small integer: below every arena
				xs[i].p[k] = voidptr(usize((i * 7 + k) & 0xffff))
			}
		}
	}
	return xs
}

@[noinline]
fn young(tag u64) &Yn {
	mut y := &Yn{
		tag:  tag
		ntag: ~tag
	}
	y.self = y
	return y
}

fn main() {
	every := (os.getenv_opt('EVERY') or {
		$if obj1k ? { '3' } $else { '1' }
	}).int()
	n := (os.getenv_opt('N') or { '${(2 << 20) / (words * 8)}' }).int()
	cyc := (os.getenv_opt('CYC') or { '24' }).int()
	st := (os.getenv_opt('STORES') or { '64' }).int()
	churn := (os.getenv_opt('CHURN') or { '2000' }).int()
	hole := (os.getenv_opt('HOLE') or { '0' }).int()
	assert hole == 0 || hole >= 3
	nslots := (words + every - 1) / every // the pointer words of an object
	assert nslots >= 3
	last_slot := (nslots - 1) * every
	hold = &Holder{
		xs: build(n, every, hole)
	}
	if hole > 0 {
		for i := 1; i < n; i += hole {
			hold.xs[i] = unsafe { nil }
		}
	}
	gc_collect()
	vgc_set_permanent()
	gc_collect()
	gc_collect()
	gc_collect()
	settled0 := vgc_perm_settled_bytes()
	mut ring := unsafe { []&Yn{len: 256} }
	mut where := []int{len: n, init: -1}
	mut tags := []u64{len: n}
	for c in 0 .. cyc {
		// every object takes one barrier store of a pointer to a permanent
		// object, into its pointer word number c % nslots
		ds := (c % nslots) * every
		for i in 0 .. n {
			if hold.xs[i] != unsafe { nil } {
				hold.xs[i].p[ds] = voidptr(hold.xs[kept((i + c * 7 + 3) % n, hole)])
			}
		}
		// a young node a permanent object alone holds (its last pointer word,
		// or the one before on the cycles that just wrote the last)
		for k in 0 .. st {
			idx := kept((c * 7919 + k * 131) % n, hole)
			w := if ds == last_slot { last_slot - every } else { last_slot }
			tag := tag_magic | (u64(c) << 24) | u64(idx)
			hold.xs[idx].p[w] = voidptr(young(tag))
			where[idx] = w
			tags[idx] = tag
		}
		for j in 0 .. churn {
			ring[j & 255] = young(u64(j))
		}
		gc_collect()
		// the next cycle's full-set store overwrites one pointer word: forget
		// a young node held there
		nw := ((c + 1) % nslots) * every
		for i in 0 .. n {
			if where[i] == nw {
				where[i] = -1
			}
		}
	}
	mut pages := map[u64]bool{}
	for x in hold.xs {
		if x != unsafe { nil } {
			pages[u64(voidptr(x)) >> 13] = true
		}
	}
	mut bad := 0
	mut held := 0
	mut in_perm := 0
	for i in 0 .. n {
		if where[i] >= 0 {
			held++
			y := unsafe { &Yn(hold.xs[i].p[where[i]]) }
			if y == unsafe { nil } || y.tag != tags[i] || y.ntag != ~tags[i] || y.self != y {
				bad++
			} else if u64(voidptr(y)) >> 13 in pages {
				in_perm++
			}
		}
	}
	println('PW n=${n} words=${words} every=${every} bytes=${u64(n) * u64(words) * 8} settled0=${settled0} settled1=${vgc_perm_settled_bytes()} held=${held} bad=${bad} in_perm=${in_perm} ring=${ring.len}')
}
