// age_global.v — https://github.com/cx-home/v/issues/121 S1b (the age list's
// cut): a heap struct literal `&Triple{a: .., b: .., c: ..}` is allocated first
// and its fields are stored one by one. The second field's expression waits for
// a MINOR cycle while a word of the data segment names the half-built triple as
// well as this frame (ARM=global: a global holds its address; a stale global
// word that names the slot's last occupant does the same in a real program).
// A minor's root scan reads the data segments before the stacks, so the triple
// is marked when the stack scan reads its word: read there, "not marked" was
// the cut's test for "young at this minor's start", the triple read old, and
// the minor's end left it off the list although its initialisation had not
// ended — the second and third fields' stores carry no card, and the next
// minors never traced what they added.
// ARM=plain: the same literal with no global word (the stack scan is the first
// shade; the cut keeps the triple). PASS = bad=0 with hit > 0 (rounds in which
// the global did name the triple) and no_minor=0.
// Run: VGC_YOUNG=1 ARM=global ./age_global   (ROUNDS=<n>, default 200)
@[has_globals]
module main

import os

__global g_named = voidptr(0)

struct Leaf {
mut:
	id  u64
	sum u64
	buf []u8
}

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

// the half-built triple's address is the guess (the slot after the two probes
// of its size class); the global names it through the minor
@[noinline]
fn named_minor_then_leaf(id u64, guess usize) &Leaf {
	if guess != 0 {
		g_named = voidptr(guess)
	}
	churn_until_minors(1)
	return leaf(id)
}

@[noinline]
fn minor_then_leaf(id u64) &Leaf {
	churn_until_minors(1)
	return leaf(id)
}

@[noinline]
fn one_round(mut triples []&Triple, r int, guess usize) {
	triples << &Triple{
		a: leaf(u64(3 * r))
		b: named_minor_then_leaf(u64(3 * r + 1), guess)
		c: minor_then_leaf(u64(3 * r + 2))
	}
}

// two triples in a row give the size class's stride; the next one is expected
// one stride on (a fresh span's slots are handed out in address order)
@[noinline]
fn guess_next(mut probes []&Triple) usize {
	p1 := &Triple{}
	p2 := &Triple{}
	probes << p1
	probes << p2
	a1 := usize(voidptr(p1))
	a2 := usize(voidptr(p2))
	if a2 > a1 && a2 - a1 <= 64 {
		return a2 + (a2 - a1)
	}
	return 0
}

fn main() {
	rounds := os.getenv_opt('ROUNDS') or { '200' }.int()
	global := os.getenv('ARM') != 'plain'
	mut triples := []&Triple{cap: rounds}
	mut probes := []&Triple{cap: 2 * rounds}
	mut bad := 0
	mut hit := 0
	mut no_minor := 0
	mut junk := 0
	for r in 0 .. rounds {
		m0 := vgc_minor_cycles_count()
		g := guess_next(mut probes)
		one_round(mut triples, r, if global { g } else { usize(0) })
		t := triples[r]
		if g != 0 && usize(voidptr(t)) == g {
			hit++
		}
		g_named = unsafe { nil }
		// the literal's two waits saw two minors; two more follow its last store
		junk += churn_until_minors(2)
		if vgc_minor_cycles_count() < m0 + 4 {
			no_minor++
		}
		if !ok(t.a, u64(3 * r)) || !ok(t.b, u64(3 * r + 1)) || !ok(t.c, u64(3 * r + 2)) {
			bad++
		}
	}
	arm := if global { 'global' } else { 'plain' }
	println('age_global ${arm}: rounds=${rounds} hit=${hit} junk=${junk} minors=${vgc_minor_cycles_count()} no_minor=${no_minor} cut=${vgc_young_age_cut_count()} bad=${bad}')
}
