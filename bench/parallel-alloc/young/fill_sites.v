// fill_sites.v — https://github.com/cx-home/v/issues/121 S1c, the size rule: an object of
// 2 KB or more never takes a pointer store without a card. SITE names one place in
// vlib/builtin or the generated C that fills a large buffer without the store barrier while
// its own loop allocates: minors run inside the fill, the first one marks the half-built
// buffer (old), and each element stored after that is young and named by the buffer alone.
// The age note leaves an object of 2 KB or more out, so only the card set after the store
// shows the element to the next minor; without it the element is swept and its slot is taken
// by the junk allocated after the fill. Prints `site=.. bad=..`, exits 1 on bad > 0.
// SITE: adefault ([][]u64{len: n, init: a}), mdefault ([]map{len: n, init: m}), repeat
// ([[..]].repeat(n)), keys (map.keys(), string keys), mclone (map.clone(), string keys),
// conv ([]Iface from []T through an array conversion), irepeat ([]Iface.repeat(n)),
// sdefault ([]Rec{len: n}, Rec's field defaults allocate: cgen fills a malloc'd temp in a loop),
// small (the array default on buffers under 2 KB: the age list's part, no card).
// VGC_FILL_CARDS=0: no card after a fill (the red arm). VGC_AGE_SCAN_LARGE=1: the age scan
// reads large objects whole again.
module main

import os

@[noinline]
fn mk(i u64) string {
	return 'key-' + i.hex_full() + i.hex_full()
}

@[heap]
struct Leaf {
	id  u64
	sum u64
}

interface Named {
	name() u64
}

fn (l Leaf) name() u64 {
	return l.id
}

struct Tag {
	id u64
	s  string
}

fn (t Tag) name() u64 {
	return t.id
}

@[noinline]
fn leaf(id u64) &Leaf {
	return &Leaf{
		id:  id
		sum: id * 7 + 3
	}
}

// junk of the sizes the sites' elements have, until `more` minors ran
@[noinline]
fn churn(more u64) int {
	start := vgc_minor_cycles_count()
	mut t := 0
	for k := u64(0); k < 4000000; k++ {
		a := []u64{len: 4, init: 0xdeaddeaddeaddead}
		s := mk(0xdead0000 + k)
		l := leaf(0xdead)
		g := &Tag{
			id: 0xdead
			s:  s
		}
		mut m := map[string]int{}
		m['zz'] = 9
		t += a.len + s.len + int(l.id & 1) + m.len + int(g.id & 1)
		if vgc_minor_cycles_count() >= start + more {
			break
		}
	}
	return t
}

// a field default that allocates: the kept array, and junk so that minors run inside the fill
@[noinline]
fn recdef() []u64 {
	mut t := 0
	for k in 0 .. 6 {
		j := mk(0xdead0000 + u64(k))
		t += j.len
	}
	return [u64(11), 22, 33, u64(44 + t - t)]
}

struct Rec {
mut:
	a []u64 = recdef()
	m map[string]int
	k u64
}

@[noinline]
fn site_sdefault(n int) int {
	a := []Rec{len: n}
	churn(2)
	mut bad := 0
	for k in 0 .. n {
		if a[k].a.len != 4 || a[k].a[0] != 11 || a[k].a[3] != 44 || a[k].m.len != 0 {
			bad++
		}
	}
	return bad
}

@[noinline]
fn site_adefault(n int) int {
	proto := [u64(11), 22, 33, 44]
	a := [][]u64{len: n, init: proto}
	churn(2)
	mut bad := 0
	for k in 0 .. n {
		if a[k].len != 4 || a[k][0] != 11 || a[k][3] != 44 {
			bad++
		}
	}
	return bad
}

@[noinline]
fn site_mdefault(n int) int {
	proto := {
		'a': 1
		'b': 2
	}
	a := []map[string]int{len: n, init: proto}
	churn(2)
	mut bad := 0
	for k in 0 .. n {
		if a[k].len != 2 || a[k]['a'] != 1 || a[k]['b'] != 2 {
			bad++
		}
	}
	return bad
}

@[noinline]
fn site_repeat(n int) int {
	one := [[u64(11), 22, 33, 44]]
	a := one.repeat(n)
	churn(2)
	mut bad := 0
	for k in 0 .. n {
		if a[k].len != 4 || a[k][0] != 11 || a[k][3] != 44 {
			bad++
		}
	}
	return bad
}

@[noinline]
fn mkmap(n int) map[string]u64 {
	mut m := map[string]u64{}
	for i in 0 .. n {
		m[mk(u64(i))] = u64(i)
	}
	return m
}

@[noinline]
fn site_keys(n int) int {
	m := mkmap(n)
	gc_collect()
	ks := m.keys()
	churn(2)
	mut bad := 0
	for k in 0 .. n {
		if ks[k] != mk(u64(k)) {
			bad++
		}
	}
	return bad
}

@[noinline]
fn site_mclone(n int) int {
	m := mkmap(n)
	gc_collect()
	m2 := m.clone()
	churn(2)
	mut bad := 0
	for k in 0 .. n {
		if m2[mk(u64(k))] != u64(k) {
			bad++
		}
	}
	return bad
}

@[noinline]
fn as_named(a []Named) []Named {
	return a
}

@[noinline]
fn site_conv(n int) int {
	mut ls := []Tag{cap: n}
	for i in 0 .. n {
		ls << Tag{
			id: u64(i)
			s:  mk(u64(i))
		}
	}
	// each element is boxed into a fresh interface value
	a := as_named(ls)
	churn(2)
	mut bad := 0
	for k in 0 .. n {
		if a[k].name() != u64(k) {
			bad++
		}
	}
	return bad
}

@[noinline]
fn site_irepeat(n int) int {
	one := [Named(Leaf{
		id:  7
		sum: 52
	})]
	a := one.repeat(n)
	churn(2)
	mut bad := 0
	for k in 0 .. n {
		if a[k].name() != 7 {
			bad++
		}
	}
	return bad
}

// SITE=small: the array default's fill on a buffer UNDER 2 KB (40 elements of
// 32 bytes), many times, a ring of 256 of them kept and checked when one leaves
// it: such a buffer has no card after its stores — the age list keeps it while
// it is half-built (young at a minor's start, or on the list that minor read),
// and the list's cut (S1b) must not drop it then.
@[noinline]
fn small_one(proto []u64) [][]u64 {
	return [][]u64{len: 40, init: proto}
}

@[noinline]
fn small_bad(a [][]u64) int {
	mut bad := 0
	for k in 0 .. a.len {
		if a[k].len != 4 || a[k][0] != 11 || a[k][3] != 44 {
			bad++
		}
	}
	return bad
}

@[noinline]
fn site_small(n int) int {
	proto := [u64(11), 22, 33, 44]
	mut ring := [][][]u64{len: 256}
	mut bad := 0
	for i in 0 .. n {
		at := i & 255
		bad += small_bad(ring[at])
		ring[at] = small_one(proto)
	}
	churn(2)
	for at in 0 .. 256 {
		bad += small_bad(ring[at])
	}
	return bad
}

fn main() {
	site := os.getenv_opt('SITE') or { 'adefault' }
	n := os.getenv_opt('N') or { '200000' }.int()
	// the full cycle that arms the young regime
	gc_collect()
	m0 := vgc_minor_cycles_count()
	c0 := vgc_fill_cards_count()
	bad := match site {
		'adefault' { site_adefault(n) }
		'mdefault' { site_mdefault(n / 4) }
		'repeat' { site_repeat(n) }
		'keys' { site_keys(n) }
		'mclone' { site_mclone(n) }
		'conv' { site_conv(n) }
		'irepeat' { site_irepeat(n) }
		'sdefault' { site_sdefault(n / 4) }
		'small' { site_small(n / 2) }
		else { -1 }
	}

	println('site=${site} n=${n} minors=${vgc_minor_cycles_count() - m0} fill_cards=${vgc_fill_cards_count() - c0} large_skipped=${vgc_young_large_skipped_count()} cut=${vgc_young_age_cut_count()} bad=${bad}')
	if bad != 0 {
		exit(1)
	}
}
