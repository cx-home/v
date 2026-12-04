// age_struct.v — https://github.com/cx-home/v/issues/114: under VGC_YOUNG=1 a
// heap struct literal `&Pair{a: leaf(..), b: full_then_leaf(..)}` is allocated
// first and its fields are stored one by one; the second field's expression
// forces a full cycle (gc_collect), which marks the half-built pair — named by
// this frame — so it is old, and the second field's store, an initialising
// store, carries no card barrier. Garbage then drives minor cycles (sticky
// marks, the roots, the cards) until two have run, so a leaf no cycle traced is
// swept and its slot reused, and the second field's referent is read back.
// The pair goes into `pairs` by push (a barriered store), so only the literal's
// own store is under test. PASS = bad=0 with minors > 0 every round.
// Run: VGC_YOUNG=1 ./age_struct   (ROUNDS=<n>, default 200)
module main

import os

struct Leaf {
mut:
	id  u64
	sum u64
	buf []u8
}

struct Pair {
mut:
	a &Leaf = unsafe { nil }
	b &Leaf = unsafe { nil }
}

// ARM=two: the literal stays half-built across two cycles — the second
// field's expression forces a full cycle, the third's waits for a minor
struct Triple {
mut:
	a &Leaf = unsafe { nil }
	b &Leaf = unsafe { nil }
	c &Leaf = unsafe { nil }
}

fn leaf(id u64) &Leaf {
	return &Leaf{
		id:  id
		sum: id * 7 + 3
		buf: []u8{len: 40, init: u8(id & 0xff)}
	}
}

@[noinline]
fn full_then_leaf(id u64) &Leaf {
	gc_collect()
	return leaf(id)
}

fn ok(l &Leaf, id u64) bool {
	return l != unsafe { nil } && l.id == id && l.sum == id * 7 + 3 && l.buf.len == 40
		&& l.buf[0] == u8(id & 0xff) && l.buf[39] == u8(id & 0xff)
}

@[noinline]
fn churn_until_minors(n u64) int {
	start := vgc_minor_cycles_count()
	mut junk := 0
	for k := 0; k < 4000; k++ {
		mut g := []&Leaf{}
		for j in 0 .. 64 {
			g << leaf(u64(1000000 + j))
		}
		junk += g.len
		if vgc_minor_cycles_count() >= start + n {
			break
		}
	}
	return junk
}

@[noinline]
fn minor_then_leaf(id u64) &Leaf {
	churn_until_minors(1)
	return leaf(id)
}

@[noinline]
fn one_round_two(mut triples []&Triple, r int) {
	triples << &Triple{
		a: leaf(u64(3 * r))
		b: full_then_leaf(u64(3 * r + 1))
		c: minor_then_leaf(u64(3 * r + 2))
	}
}

@[noinline]
fn one_round(mut pairs []&Pair, r int) {
	pairs << &Pair{
		a: leaf(u64(2 * r))
		b: full_then_leaf(u64(2 * r + 1))
	}
}

fn main() {
	rounds := os.getenv_opt('ROUNDS') or { '200' }.int()
	if os.getenv('ARM') == 'two' {
		main_two(rounds)
		return
	}
	mut pairs := []&Pair{cap: rounds}
	mut bad := 0
	mut no_minor := 0
	mut junk := 0
	for r in 0 .. rounds {
		m0 := vgc_minor_cycles_count()
		one_round(mut pairs, r)
		junk += churn_until_minors(2)
		if vgc_minor_cycles_count() < m0 + 2 {
			no_minor++
		}
		p := pairs[r]
		if !ok(p.a, u64(2 * r)) || !ok(p.b, u64(2 * r + 1)) {
			bad++
		}
	}
	println('age_struct: rounds=${rounds} junk=${junk} minors=${vgc_minor_cycles_count()} no_minor=${no_minor} bad=${bad}')
}

fn main_two(rounds int) {
	mut triples := []&Triple{cap: rounds}
	mut bad := 0
	mut no_minor := 0
	mut junk := 0
	for r in 0 .. rounds {
		m0 := vgc_minor_cycles_count()
		one_round_two(mut triples, r)
		// the literal's own wait saw one minor; two more follow its last store
		junk += churn_until_minors(2)
		if vgc_minor_cycles_count() < m0 + 3 {
			no_minor++
		}
		t := triples[r]
		if !ok(t.a, u64(3 * r)) || !ok(t.b, u64(3 * r + 1)) || !ok(t.c, u64(3 * r + 2)) {
			bad++
		}
	}
	println('age_struct two: rounds=${rounds} junk=${junk} minors=${vgc_minor_cycles_count()} no_minor=${no_minor} bad=${bad}')
}
