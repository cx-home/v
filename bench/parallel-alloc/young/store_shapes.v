// Every store shape gen_cm_write_barrier leaves without a gate on V main (DESIGN-151), one arm each:
// 20,000 old holders take a fresh &Leaf through the shape, three minors run, every leaf is read back.
// SHAPE=<name>; prints bad=<lost>, exits 1 on bad > 0. SHAPE=direct is the gated control.
// PERM=1 puts the holders in the permanent generation before the stores.
module main

import os

@[heap]
struct Leaf {
	id  u64
	sum u64
}

struct Inner {
mut:
	leaf &Leaf = unsafe { nil }
	pad  u64
}

@[heap]
struct Cold {
mut:
	leaf &Leaf = unsafe { nil }
	pad  u64
	arr  []&Leaf
	m    map[string]&Leaf
	inn  Inner
	e    Expr = Lit{}
}

@[heap]
struct Nd {
mut:
	c   &Cold = unsafe { nil }
	pad u64
	cs  []&Cold
	mc  map[string]&Cold
	e   Expr
}

type Expr = Lit | Par

struct Par {
mut:
	inner &Leaf = unsafe { nil }
}

struct Lit {}

@[noinline]
fn (mut n Nd) cold() &Cold {
	if n.c == unsafe { nil } {
		n.c = &Cold{}
	}
	return n.c
}

@[noinline]
fn leaf(id u64) &Leaf {
	return &Leaf{
		id:  id
		sum: id * 7 + 3
	}
}

@[noinline]
fn zero() int {
	return 0
}

@[noinline]
fn s_call(mut n Nd, id u64) {
	n.cold().leaf = leaf(id)
}

@[noinline]
fn s_call_inner(mut n Nd, id u64) {
	n.cold().inn.leaf = leaf(id)
}

@[noinline]
fn s_call_index(mut n Nd, id u64) {
	n.cold().arr[0] = leaf(id)
}

@[noinline]
fn s_call_map(mut n Nd, id u64) {
	n.cold().m['k'] = leaf(id)
}

@[noinline]
fn s_index_call(mut n Nd, id u64) {
	n.cs[zero()].leaf = leaf(id)
}

@[noinline]
fn s_map_str(mut n Nd, id u64) {
	unsafe {
		n.mc['k'].leaf = leaf(id)
	}
}

@[noinline]
fn s_last(mut n Nd, id u64) {
	n.cs.last().leaf = leaf(id)
}

@[noinline]
fn s_paren_deref(mut n Nd, id u64) {
	p := n.c
	unsafe {
		(*p).leaf = leaf(id)
	}
}

@[noinline]
fn s_if(mut n Nd, id u64) {
	(if id > 1 {
		n.c
	} else {
		n.cs[0]
	}).leaf = leaf(id)
}

@[noinline]
fn s_ascast(mut n Nd, id u64) {
	(n.e as Par).inner = leaf(id)
}

// the box is reached through a base that is evaluated once
@[noinline]
fn s_ascast_call(mut n Nd, id u64) {
	(n.cold().e as Par).inner = leaf(id)
}

@[noinline]
fn s_smart(mut e Expr, id u64) {
	match mut e {
		Par { e.inner = leaf(id) }
		Lit {}
	}
}

@[noinline]
fn s_comptime[T](mut val T, id u64) {
	$for field in T.fields {
		$if field.name == 'leaf' {
			val.$(field.name) = leaf(id)
		}
	}
}

@[noinline]
fn s_direct(mut n Nd, id u64) {
	mut c := n.cold()
	c.leaf = leaf(id)
}

@[noinline]
fn churn(more u64) int {
	start := vgc_minor_cycles_count()
	mut t := 0
	for k := u64(0); k < 4000000; k++ {
		l := leaf(k)
		t += int(l.sum & 1)
		if vgc_minor_cycles_count() - start >= more {
			break
		}
	}
	return t
}

fn got(n &Nd, shape string) &Leaf {
	return match shape {
		'call_inner' { n.c.inn.leaf }
		'call_index' { n.c.arr[0] }
		'call_map' { unsafe { n.c.m['k'] } }
		'ascast', 'smart' { (n.e as Par).inner }
		'ascast_call' { (n.c.e as Par).inner }
		else { n.c.leaf }
	}
}

fn main() {
	n := os.getenv_opt('N') or { '20000' }.int()
	shape := os.getenv_opt('SHAPE') or { 'call' }
	mut ns := []&Nd{cap: n}
	for i in 0 .. n {
		mut nd := &Nd{
			pad: u64(i)
			e:   Par{}
		}
		nd.cold().pad = u64(i)
		nd.c.e = Par{}
		nd.c.arr << leaf(0)
		nd.c.m['k'] = leaf(0)
		nd.cs << nd.c
		nd.mc['k'] = nd.c
		ns << nd
	}
	gc_collect()
	if os.getenv('PERM') == '1' {
		// the holders are permanent from here: a store the gate does not see
		// is never re-read, with or without the young regime
		vgc_set_permanent()
		gc_collect()
	}
	churn(2)
	m0 := vgc_minor_cycles_count()
	for i in 0 .. n {
		id := u64(i) + 1000000
		match shape {
			'call' { s_call(mut ns[i], id) }
			'call_inner' { s_call_inner(mut ns[i], id) }
			'call_index' { s_call_index(mut ns[i], id) }
			'call_map' { s_call_map(mut ns[i], id) }
			'index_call' { s_index_call(mut ns[i], id) }
			'map_str' { s_map_str(mut ns[i], id) }
			'last' { s_last(mut ns[i], id) }
			'paren_deref' { s_paren_deref(mut ns[i], id) }
			'if' { s_if(mut ns[i], id) }
			'ascast' { s_ascast(mut ns[i], id) }
			'ascast_call' { s_ascast_call(mut ns[i], id) }
			'smart' { s_smart(mut ns[i].e, id) }
			'comptime' { s_comptime(mut ns[i].c, id) }
			'direct' { s_direct(mut ns[i], id) }
			else { panic('unknown SHAPE') }
		}
	}
	churn(3)
	if os.getenv('PERM') == '1' {
		gc_collect()
		gc_collect()
		churn(1)
	}
	mut bad := 0
	for i in 0 .. n {
		id := u64(i) + 1000000
		l := got(ns[i], shape)
		if l.id != id || l.sum != id * 7 + 3 {
			bad++
		}
	}
	println('shape=${shape} n=${n} minors=${vgc_minor_cycles_count() - m0} bad=${bad}')
	if bad != 0 {
		exit(1)
	}
}
