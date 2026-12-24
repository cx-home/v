// The stores of https://github.com/cx-home/v/issues/149, one MODE an arm: a field
// store whose owner is smartcast (or `as`-cast) from a sum type to a variant
// lands in the variant's box, a heap object of its own; a field store on an
// interface value lands in the object behind it. 20,000 old boxes take a fresh
// &Leaf through the mode, three minors run, every leaf is read back.
// MODE=<name>; prints bad=<lost>, exits 1 on bad > 0. PERM=1 puts the boxes in
// the permanent generation first; BG=1 runs an allocating thread beside the
// stores so that a concurrent middle is open while they are made.
// (vlib/v/tests/vgc_smartcast_store_test.v)
module main

import os

@[heap]
struct Leaf {
	id  u64
	sum u64
}

struct Val {
mut:
	p &Leaf = unsafe { nil }
}

struct Par {
mut:
	inner &Leaf = unsafe { nil }
	pad   u64
	v     Val
	arr   []&Leaf
	m     map[string]&Leaf
}

struct Lit {
	v u64
}

type Expr = Lit | Par

@[heap]
struct Holder {
mut:
	e Expr
	o ?Val
}

interface Node {
mut:
	inner &Leaf
}

// the leaves a BG=1 round stores: made before the round, named by this pool
// alone, taken out of it by leaf() as the store's value
@[heap]
struct Pool {
mut:
	on    bool
	stop  bool
	base  u64
	slots []&Leaf
}

const kept = &Pool{}

@[noinline]
fn fresh(id u64) &Leaf {
	return &Leaf{
		id:  id
		sum: id * 7 + 3
	}
}

@[noinline]
fn leaf(id u64) &Leaf {
	if kept.on {
		mut p := unsafe { kept }
		l := p.slots[id - p.base]
		// the pool's word is cleared as plain memory: a gated store would
		// hand the leaf to the open cycle, and the mode's store is the one
		// gate this arm reads
		unsafe {
			mut words := &u64(p.slots.data)
			words[id - p.base] = 0
		}
		return l
	}
	return fresh(id)
}

// the thread beside the stores: garbage of a leaf's size, so that cycles run
// and a swept leaf's slot is taken again
fn background() {
	mut t := u64(0)
	for !kept.stop {
		for k in 0 .. 20000 {
			l := &Leaf{
				id:  0xdead
				sum: u64(k)
			}
			t += l.sum & 1
		}
	}
	if t == 1 {
		println('')
	}
}

@[noinline]
fn set_param(mut e Expr, id u64) {
	match mut e {
		Par { e.inner = leaf(id) }
		Lit {}
	}
}

@[noinline]
fn set_ifis(mut e Expr, id u64) {
	if mut e is Par {
		e.inner = leaf(id)
	}
}

@[noinline]
fn set_nested(mut e Expr, id u64) {
	if mut e is Par {
		e.v.p = leaf(id)
	}
}

@[noinline]
fn set_holder(mut h Holder, id u64) {
	if mut h.e is Par {
		h.e.inner = leaf(id)
	}
}

@[noinline]
fn set_local(e0 Expr, id u64) {
	mut e := e0
	if mut e is Par {
		e.inner = leaf(id)
	}
}

@[noinline]
fn set_iface(mut n Node, id u64) {
	n.inner = leaf(id)
}

@[noinline]
fn set_iface_cast(mut n Node, id u64) {
	if mut n is Par {
		n.inner = leaf(id)
	}
}

@[noinline]
fn set_ascast(mut h Holder, id u64) {
	(h.e as Par).inner = leaf(id)
}

@[noinline]
fn set_ascast_local(e0 Expr, id u64) {
	mut e := e0
	(e as Par).inner = leaf(id)
}

// the whole variant is replaced under the smartcast (V refuses this on a
// `mut e Expr` parameter: mismatched types)
@[noinline]
fn set_whole(mut h Holder, id u64) {
	if mut h.e is Par {
		h.e = Par{
			inner: leaf(id)
		}
	}
}

@[noinline]
fn set_push(mut e Expr, id u64) {
	if mut e is Par {
		e.arr << leaf(id)
	}
}

@[noinline]
fn set_map(mut e Expr, id u64) {
	if mut e is Par {
		e.m['k'] = leaf(id)
	}
}

@[noinline]
fn set_option(mut h Holder, id u64) {
	if mut h.o != none {
		h.o.p = leaf(id)
	}
}

@[noinline]
fn set_direct(mut p Par, id u64) {
	p.inner = leaf(id)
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

fn stores(mode string, base u64, mut es []Expr, mut hs []&Holder, mut ps []&Par, mut ns []Node) {
	n := es.len
	for i in 0 .. n {
		id := u64(i) + base
		match mode {
			'param' {
				set_param(mut es[i], id)
			}
			'ifis' {
				set_ifis(mut es[i], id)
			}
			'nested' {
				set_nested(mut es[i], id)
			}
			'holder' {
				set_holder(mut hs[i], id)
			}
			'local' {
				set_local(es[i], id)
			}
			'for' {}
			'iface' {
				set_iface(mut ns[i], id)
			}
			'ifacelocal' {
				mut nn := ns[i]
				set_iface(mut nn, id)
			}
			'ifacecast' {
				set_iface_cast(mut ns[i], id)
			}
			'ascast' {
				set_ascast(mut hs[i], id)
			}
			'ascast_local' {
				set_ascast_local(es[i], id)
			}
			'whole' {
				set_whole(mut hs[i], id)
			}
			'array_push' {
				set_push(mut es[i], id)
			}
			'map_set' {
				set_map(mut es[i], id)
			}
			'option' {
				set_option(mut hs[i], id)
			}
			'direct' {
				set_direct(mut ps[i], id)
			}
			else {
				panic('mode')
			}
		}
	}
	if mode == 'for' {
		mut k := 0
		for mut e in es {
			if mut e is Par {
				e.inner = leaf(u64(k) + base)
			}
			k++
		}
	}
}

fn lost(mode string, base u64, es []Expr, hs []&Holder, ps []&Par) int {
	n := es.len
	mut bad := 0
	for i in 0 .. n {
		id := u64(i) + base
		got := match mode {
			'nested' { (es[i] as Par).v.p }
			'iface', 'ifacelocal', 'ifacecast', 'direct' { ps[i].inner }
			'whole' { (hs[i].e as Par).inner }
			'array_push' { (es[i] as Par).arr.last() }
			'map_set' { unsafe { (es[i] as Par).m['k'] } }
			'option' { hs[i].o or { Val{} }.p }
			else { (es[i] as Par).inner }
		}

		if got.id != id || got.sum != id * 7 + 3 {
			bad++
		}
	}
	return bad
}

fn main() {
	n := os.getenv_opt('N') or { '20000' }.int()
	mode := os.getenv_opt('MODE') or { 'param' }
	mut es := []Expr{cap: n}
	mut hs := []&Holder{cap: n}
	mut ps := []&Par{cap: n}
	mut ns := []Node{cap: n}
	for i in 0 .. n {
		es << Expr(Par{
			inner: leaf(u64(i))
			pad:   u64(i)
			v:     Val{leaf(u64(i))}
		})
	}
	for i in 0 .. n {
		hs << &Holder{
			e: es[i]
			o: Val{leaf(u64(i))}
		}
	}
	for i in 0 .. n {
		ps << &Par{
			inner: leaf(u64(i))
		}
	}
	for i in 0 .. n {
		ns << Node(ps[i])
	}
	gc_collect()
	if os.getenv('PERM') == '1' {
		// the holders, the boxes and the interface objects are permanent from here
		vgc_set_permanent()
		gc_collect()
	}
	churn(2)
	m0 := vgc_minor_cycles_count()
	mut bad := 0
	mut rounds := 1
	if os.getenv('BG') == '1' {
		// each round stores leaves that are already old and named by the pool
		// alone, while the other thread keeps cycles running: a holder the open
		// cycle marked before its store reaches the leaf only through the gate
		rounds = os.getenv_opt('ROUNDS') or { '40' }.int()
		mut p := unsafe { kept }
		p.slots = []&Leaf{len: n, init: unsafe { nil }}
		th := spawn background()
		for r in 0 .. rounds {
			base := u64(r + 1) * 1000000
			p.on = false
			for i in 0 .. n {
				p.slots[i] = fresh(u64(i) + base)
			}
			p.base = base
			p.on = true
			stores(mode, base, mut es, mut hs, mut ps, mut ns)
			p.on = false
			if r + 1 == rounds {
				gc_collect()
				gc_collect()
			}
			bad += lost(mode, base, es, hs, ps)
		}
		p.stop = true
		th.wait()
	} else {
		stores(mode, 1000000, mut es, mut hs, mut ps, mut ns)
		churn(3)
		if os.getenv('PERM') == '1' {
			gc_collect()
			gc_collect()
			churn(1)
		}
		bad = lost(mode, 1000000, es, hs, ps)
	}
	println('mode=${mode} n=${n} minors=${vgc_minor_cycles_count() - m0} rounds=${rounds} bad=${bad}')
	if bad != 0 {
		exit(1)
	}
}
