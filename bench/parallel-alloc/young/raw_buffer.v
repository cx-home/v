// raw_buffer.v — https://github.com/cx-home/v/issues/121 S1v's teeth (DESIGN-121 (5) ruling 7
// revised, step 3): the size rule leaves a buffer vlib/builtin allocated for an array out of a
// minor's age scan (2 KB or more, flagged by vgc_buf_note) because every store into it is
// gated and carries a card. This program breaks that on purpose: the array's buffer (4 KB of
// pointer words) is marked half-filled by a stop inside the fill, and every leaf after that
// is a fresh young object whose address is copied raw into a.data (vmemcpy: no store barrier,
// no card). No minor reads those words, so the leaves are swept — a real reference no
// barrier covered. Built with -d vgc_cm_verify the verifier's re-mark must count them
// (missed above 0): a rule that hides a skipped buffer's words from the re-mark (a shadow
// written at the skip as if it had been scanned) would read 0 here.
// Prints `raw_buffer: rounds=.. minors=.. large_skipped=.. bad=.. missed=..`; exits 0
// (bad above 0 is the expected loss).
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
fn check_ids(blk &u8, round int) int {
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

@[noinline]
fn one_round(round int) int {
	a := []&Leaf{len: words, init: unsafe { nil }}
	blk := unsafe { &u8(a.data) }
	fill(blk, round)
	churn(2)
	bad := check_ids(blk, round)
	if a.len != words {
		println('unreachable')
	}
	return bad
}

fn main() {
	rounds := os.getenv_opt('ROUNDS') or { '12' }.int()
	// the full cycle that arms the young regime
	gc_collect()
	m0 := vgc_minor_cycles_count()
	mut bad := 0
	for r in 0 .. rounds {
		bad += one_round(r + 1)
	}
	println('raw_buffer: rounds=${rounds} minors=${vgc_minor_cycles_count() - m0} bufs_noted=${vgc_buf_noted_count()} large_skipped=${vgc_young_large_skipped_count()} bad=${bad} missed=${vgc_cm_verify_missed_count()}')
}
