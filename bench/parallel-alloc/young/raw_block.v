// raw_block.v — https://github.com/cx-home/v/issues/121 S1c as narrowed (DESIGN-121 (4)
// ruling 3): the size rule holds only for a buffer vlib/builtin allocated for an array or a
// map. A block a program allocates itself (vcalloc, 4 KB) and fills with raw copies of
// pointer words (vmemcpy: no store barrier, no vgc_fill_done) is marked half-filled by a
// stop inside the fill; every leaf stored after that is young and named by the block alone.
// The age note must keep such a block (a stack word names it) and the next minor reads it
// whole. With the rule as it was before the narrowing (VGC_AGE_SKIP_UNFLAGGED=1: any object
// of 2 KB or more left out) the leaves are swept and their slots taken by junk.
// ARM=raw: the blocks are fresh. ARM=reuse: pointer arrays of the same size class (flagged
// buffers) are allocated and dropped first, so the blocks take slots whose last occupant
// carried the flag — a claimed slot must start without it.
// Prints `arm=.. bad=..`, exits 1 on bad > 0.
module main

import os

@[heap]
struct Leaf {
	id  u64
	sum u64
}

@[noinline]
fn leaf(id u64) &Leaf {
	return &Leaf{
		id:  id
		sum: id * 7 + 3
	}
}

// junk of the leaves' size until `more` minors ran
@[noinline]
fn churn(more u64) int {
	start := vgc_minor_cycles_count()
	mut t := 0
	for k := u64(0); k < 4000000; k++ {
		l := leaf(0xdead)
		a := []u64{len: 2, init: 0xdeaddeaddeaddead}
		t += int(l.id & 1) + a.len
		if vgc_minor_cycles_count() >= start + more {
			break
		}
	}
	return t
}

const words = 512 // a 4 KB block

// fills blk's words with fresh leaves by raw copies; a minor runs every 32 words
@[noinline]
fn fill(blk &u8, round int) {
	for i in 0 .. words {
		l := leaf(u64(round) * 1000 + u64(i))
		unsafe { vmemcpy(blk + i * 8, &l, 8) }
		if i % 32 == 31 {
			churn(1)
		}
	}
}

@[noinline]
fn check(blk &u8, round int) int {
	mut bad := 0
	for i in 0 .. words {
		mut l := &Leaf(unsafe { nil })
		unsafe { vmemcpy(&l, blk + i * 8, 8) }
		id := u64(round) * 1000 + u64(i)
		if l.id != id || l.sum != id * 7 + 3 {
			bad++
		}
	}
	return bad
}

// pointer arrays of the block's size class, dropped: their slots carried the buffer flag
@[noinline]
fn flagged_then_dropped(n int) int {
	mut t := 0
	for _ in 0 .. n {
		a := []&Leaf{len: words - 1, init: unsafe { nil }}
		t += a.len
	}
	return t
}

@[noinline]
fn one_round(round int, reuse bool) int {
	if reuse {
		flagged_then_dropped(64)
		gc_collect()
	}
	blk := unsafe { &u8(vcalloc(words * 8)) }
	fill(blk, round)
	churn(2)
	return check(blk, round)
}

fn main() {
	arm := os.getenv_opt('ARM') or { 'raw' }
	rounds := os.getenv_opt('ROUNDS') or { '40' }.int()
	// the full cycle that arms the young regime
	gc_collect()
	m0 := vgc_minor_cycles_count()
	mut bad := 0
	for r in 0 .. rounds {
		bad += one_round(r + 1, arm == 'reuse')
	}
	println('arm=${arm} rounds=${rounds} minors=${vgc_minor_cycles_count() - m0} bufs_noted=${vgc_buf_noted_count()} large_skipped=${vgc_young_large_skipped_count()} bad=${bad}')
	if bad != 0 {
		exit(1)
	}
}
