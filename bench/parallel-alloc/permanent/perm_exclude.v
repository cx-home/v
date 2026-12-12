// perm_exclude.v — https://github.com/cx-home/v/issues/124 (the judge's
// sequence, issuecomment-7644343598 item 1): a permanent object X, promoted by
// a first vgc_set_permanent epoch in a span that has settled since (alloc,
// perm and mark bits equal: the clear, count and sweep walks skip it), is named
// by a stack word at a SECOND epoch's promotion, which takes its permanent bit
// away (cx-home/v#113: an object a frame names stays young). From then on X is
// an ordinary young object: the young objects only it names — Y1 stored before
// that promotion's stop (born after the epoch: not a candidate, young), Y2
// stored after it — must survive every later collection with their bytes.
// A span that stayed settled with X's permanent bit gone would keep X's stale
// mark bit: the marker never scans an object already marked, the re-scan reads
// only permanent objects, and Y1 / Y2 would be swept while X names them.
// Prints one line:
//   settled_kb=<settled spans' marked bytes before the second epoch>
//   excluded=<objects the second promotion left young> bad=<X/Y not intact>
//   missed=<verifier misses (-d vgc_cm_verify)>
module main

import os

struct Rec {
mut:
	a &Rec = unsafe { nil }
	b &Rec = unsafe { nil }
	s string
	n int
}

struct Holder {
mut:
	xs []&Rec
}

const nx = 8

// the boot set, held by a heap object: no stack word names a record at the
// first promotion, so every record is promoted there
@[noinline]
fn load_held(n int) &Holder {
	mut xs := []&Rec{cap: n}
	for i in 0 .. n {
		xs << &Rec{
			s: 'boot-${i:08}'
			n: i
		}
	}
	return &Holder{
		xs: xs
	}
}

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

@[noinline]
fn full() {
	scrub_stack()
	gc_collect()
}

// garbage of X's size class: a slot a swept young object left is taken and
// written again
@[noinline]
fn churn(n int) int {
	mut t := 0
	for i in 0 .. n {
		r := &Rec{
			s: 'churn'
			n: 777 + i
		}
		t += r.n & 1
	}
	return t
}

@[noinline]
fn young(tag string, i int) &Rec {
	return &Rec{
		s: '${tag}-${i}'
		n: -i - 1
	}
}

fn main() {
	n := os.getenv_opt('N') or { '8192' }.int()
	h := load_held(n)
	scrub_stack()
	// the first epoch: the boot set is promoted at the next stop-the-world cycle
	vgc_set_permanent()
	gc_collect()
	// its spans settle at a later sweep (nothing to free in them)
	for _ in 0 .. 3 {
		full()
	}
	settled := vgc_perm_settled_bytes()
	// X: records in the middle of the boot set, named by this frame's words
	// from here on (a fixed array on the stack)
	mut xs := [nx]usize{}
	step := n / (nx + 1)
	for k in 0 .. nx {
		xs[k] = usize(voidptr(h.xs[(k + 1) * step]))
	}
	// the second epoch; Y1 is born after its snapshot (young), its only
	// reference stored into X (a barrier store into a permanent object)
	vgc_set_permanent()
	for k in 0 .. nx {
		mut x := unsafe { &Rec(voidptr(xs[k])) }
		x.a = young('y1', k)
	}
	gc_collect() // the second promotion: X is left young
	excluded := vgc_perm_excluded_last()
	for k in 0 .. nx {
		mut x := unsafe { &Rec(voidptr(xs[k])) }
		x.b = young('y2', k)
	}
	mut t := 0
	for _ in 0 .. 6 {
		t += churn(n * 2)
		full()
	}
	mut bad := 0
	for k in 0 .. nx {
		x := unsafe { &Rec(voidptr(xs[k])) }
		if x.n != (k + 1) * step || x.s != 'boot-${x.n:08}' {
			bad++
			continue
		}
		if x.a == unsafe { nil } || x.a.n != -k - 1 || x.a.s != 'y1-${k}' {
			bad++
		}
		if x.b == unsafe { nil } || x.b.n != -k - 1 || x.b.s != 'y2-${k}' {
			bad++
		}
	}
	for i, o in h.xs {
		if o.n != i {
			bad++
		}
	}
	println('settled_kb=${settled / 1024} excluded=${excluded} churn=${t & 1} bad=${bad} missed=${vgc_cm_verify_missed_count()}')
}
