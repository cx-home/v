// store_regimes.v — the store shapes of https://github.com/cx-home/v/issues/151 and
// https://github.com/cx-home/v/issues/149 outside the young regime: does a store that
// carries no gate (or a gate on the wrong object) lose its object when the holder is
// PERMANENT, and when the store is made during a CONCURRENT MIDDLE?
//
// REGIME=perm    the holders are promoted (vgc_set_permanent + two collections), each
//                takes a fresh &Leaf through the shape, two full collections with
//                200,000 allocations between them run, every leaf is read back.
// REGIME=middle  another thread collects without a pause while the ONLY reference to
//                an old leaf is moved out of the far end of a chain (the markers reach
//                it last) into a holder the markers have scanned; then every leaf is
//                read back. Run with VGC_CM=1.
// REGIME=young   the young-regime arm of young/store_shapes.v, as a control.
//
// SHAPE=<name>: call call_inner call_index call_map index_call map_str last
// paren_deref if comptime (issue 151), ascast ascast_local param ifis nested for local
// holder iface ifacelocal (issue 149), direct ifacecast (controls, always gated).
// Prints 'regime=<r> shape=<s> n=<n> perm=<bool> cycles=<c> bad=<lost> missed=<m>'
// (missed: the count of -d vgc_cm_verify, 0 in other builds); exits 1 on bad > 0.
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
}

@[heap]
struct Nd {
mut:
	c   &Cold = unsafe { nil }
	pad u64
	cs  []&Cold
	mc  map[string]&Cold
	e   Expr
	// REGIME=middle: the chain hangs off one holder and off nothing else
	chain &Link = unsafe { nil }
}

struct Val {
mut:
	p &Leaf = unsafe { nil }
}

type Expr = Lit | Par

struct Par {
mut:
	inner &Leaf = unsafe { nil }
	pad   u64
	v     Val
}

struct Lit {
	v u64
}

interface Node {
mut:
	inner &Leaf
}

// the chain: the leaves of REGIME=middle hang off its far end
@[heap]
struct Link {
mut:
	next &Link = unsafe { nil }
	q    &Leaf = unsafe { nil }
}

struct Flag {
mut:
	stop bool
}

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

// --- issue 151: a base that is not a pure lvalue ---

@[noinline]
fn s_call(mut n Nd, v &Leaf) {
	n.cold().leaf = v
}

@[noinline]
fn s_call_inner(mut n Nd, v &Leaf) {
	n.cold().inn.leaf = v
}

@[noinline]
fn s_call_index(mut n Nd, v &Leaf) {
	n.cold().arr[0] = v
}

@[noinline]
fn s_call_map(mut n Nd, v &Leaf) {
	n.cold().m['k'] = v
}

@[noinline]
fn s_index_call(mut n Nd, v &Leaf) {
	n.cs[zero()].leaf = v
}

@[noinline]
fn s_map_str(mut n Nd, v &Leaf) {
	unsafe {
		n.mc['k'].leaf = v
	}
}

@[noinline]
fn s_last(mut n Nd, v &Leaf) {
	n.cs.last().leaf = v
}

@[noinline]
fn s_paren_deref(mut n Nd, v &Leaf) {
	p := n.c
	unsafe {
		(*p).leaf = v
	}
}

@[noinline]
fn s_if(mut n Nd, v &Leaf) {
	(if v.id > 1 {
		n.c
	} else {
		n.cs[0]
	}).leaf = v
}

@[noinline]
fn s_comptime[T](mut val T, v &Leaf) {
	$for field in T.fields {
		$if field.name == 'leaf' {
			val.$(field.name) = v
		}
	}
}

// the known-bad control: the store written as an integer, so no emitter gates it
@[noinline]
fn s_raw(mut n Nd, v &Leaf) {
	c := n.cold()
	unsafe {
		*(&u64(voidptr(&c.leaf))) = u64(voidptr(v))
	}
}

@[noinline]
fn s_direct(mut n Nd, v &Leaf) {
	mut c := n.cold()
	c.leaf = v
}

// --- issue 149: the store lands in a variant box or behind an interface ---

@[noinline]
fn s_ascast(mut n Nd, v &Leaf) {
	(n.e as Par).inner = v
}

@[noinline]
fn s_ascast_local(e0 Expr, v &Leaf) {
	mut e := e0
	(e as Par).inner = v
}

@[noinline]
fn s_param(mut e Expr, v &Leaf) {
	match mut e {
		Par { e.inner = v }
		Lit {}
	}
}

@[noinline]
fn s_ifis(mut e Expr, v &Leaf) {
	if mut e is Par {
		e.inner = v
	}
}

@[noinline]
fn s_nested(mut e Expr, v &Leaf) {
	if mut e is Par {
		e.v.p = v
	}
}

@[noinline]
fn s_local(e0 Expr, v &Leaf) {
	mut e := e0
	if mut e is Par {
		e.inner = v
	}
}

@[noinline]
fn s_holder(mut n Nd, v &Leaf) {
	if mut n.e is Par {
		n.e.inner = v
	}
}

@[noinline]
fn s_iface(mut n Node, v &Leaf) {
	n.inner = v
}

@[noinline]
fn s_ifacecast(mut n Node, v &Leaf) {
	if mut n is Par {
		n.inner = v
	}
}

@[noinline]
fn s_for(mut es []Expr, vs []&Leaf) {
	mut k := 0
	for mut e in es {
		if mut e is Par {
			e.inner = vs[k]
		}
		k++
	}
}

struct World {
mut:
	ns []&Nd
	es []Expr
	ps []&Par
	is []Node
}

@[noinline]
fn store(mut w World, shape string, i int, v &Leaf) {
	match shape {
		'call' {
			s_call(mut w.ns[i], v)
		}
		'call_inner' {
			s_call_inner(mut w.ns[i], v)
		}
		'call_index' {
			s_call_index(mut w.ns[i], v)
		}
		'call_map' {
			s_call_map(mut w.ns[i], v)
		}
		'index_call' {
			s_index_call(mut w.ns[i], v)
		}
		'map_str' {
			s_map_str(mut w.ns[i], v)
		}
		'last' {
			s_last(mut w.ns[i], v)
		}
		'paren_deref' {
			s_paren_deref(mut w.ns[i], v)
		}
		'if' {
			s_if(mut w.ns[i], v)
		}
		'comptime' {
			s_comptime(mut w.ns[i].c, v)
		}
		'direct' {
			s_direct(mut w.ns[i], v)
		}
		'raw' {
			s_raw(mut w.ns[i], v)
		}
		'ascast' {
			s_ascast(mut w.ns[i], v)
		}
		'ascast_local' {
			s_ascast_local(w.es[i], v)
		}
		'param' {
			s_param(mut w.es[i], v)
		}
		'ifis' {
			s_ifis(mut w.es[i], v)
		}
		'nested' {
			s_nested(mut w.es[i], v)
		}
		'local' {
			s_local(w.es[i], v)
		}
		'holder' {
			s_holder(mut w.ns[i], v)
		}
		'iface' {
			s_iface(mut w.is[i], v)
		}
		'ifacelocal' {
			mut nn := w.is[i]
			s_iface(mut nn, v)
		}
		'ifacecast' {
			s_ifacecast(mut w.is[i], v)
		}
		else {
			panic('unknown SHAPE ${shape}')
		}
	}
}

fn got(w &World, shape string, i int) &Leaf {
	return match shape {
		'call_inner' { w.ns[i].c.inn.leaf }
		'call_index' { w.ns[i].c.arr[0] }
		'call_map' { unsafe { w.ns[i].c.m['k'] } }
		'ascast', 'holder' { (w.ns[i].e as Par).inner }
		'ascast_local', 'param', 'ifis', 'local', 'for' { (w.es[i] as Par).inner }
		'nested' { (w.es[i] as Par).v.p }
		'iface', 'ifacelocal', 'ifacecast' { w.ps[i].inner }
		else { w.ns[i].c.leaf }
	}
}

// where the store of the shape lands, for the perm= column
fn landing(w &World, shape string, i int) voidptr {
	return match shape {
		'ascast', 'holder' { voidptr(w.ns[i]) }
		'ascast_local', 'param', 'ifis', 'local', 'for', 'nested' { voidptr(w.es.data) }
		'iface', 'ifacelocal', 'ifacecast' { voidptr(w.ps[i]) }
		else { voidptr(w.ns[i].c) }
	}
}

@[noinline]
fn mk_world(n int) &World {
	mut w := &World{
		ns: []&Nd{cap: n}
		es: []Expr{cap: n}
		ps: []&Par{cap: n}
		is: []Node{cap: n}
	}
	for i in 0 .. n {
		mut nd := &Nd{
			pad: u64(i)
			e:   Par{
				inner: leaf(0)
				v:     Val{leaf(0)}
			}
		}
		nd.cold().pad = u64(i)
		nd.c.arr << leaf(0)
		nd.c.m['k'] = leaf(0)
		nd.cs << nd.c
		nd.mc['k'] = nd.c
		w.ns << nd
		w.es << Expr(Par{
			inner: leaf(0)
			pad:   u64(i)
			v:     Val{leaf(0)}
		})
		w.ps << &Par{
			inner: leaf(0)
		}
	}
	for i in 0 .. n {
		w.is << Node(w.ps[i])
	}
	return w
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

@[noinline]
fn junk(n int) int {
	mut t := 0
	for k in 0 .. n {
		l := leaf(u64(k) + 7)
		t += int(l.sum & 1)
	}
	return t
}

@[noinline]
fn spin(n int) u64 {
	mut x := u64(88172645463325252)
	for _ in 0 .. n {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
	}
	return x
}

// no word of the address buffer reads as a heap address, whatever scans it
const hide = u64(0x5a5a5a5a5a5a5a5a)

// the chain: `ballast` links with no leaf, then n links with leaf i each. The
// address of every leaf-bearing link is kept as an integer in a pointer-free
// buffer, so a marker reaches link i only by walking the chain to it.
@[noinline]
fn mk_chain(mut w World, at_nd int, n int, ballast int) []u64 {
	mut head := &Link{}
	mut at := head
	for _ in 0 .. ballast {
		mut l := &Link{}
		at.next = l
		at = l
	}
	mut addrs := []u64{cap: n}
	for i in 0 .. n {
		mut l := &Link{
			q: leaf(u64(i) + 1000000)
		}
		at.next = l
		at = l
		addrs << u64(voidptr(l)) ^ hide
	}
	w.ns[at_nd].chain = head
	return addrs
}

// take: the only reference to leaf i leaves the chain
@[noinline]
fn take(addrs []u64, i int) &Leaf {
	mut l := unsafe { &Link(voidptr(addrs[i] ^ hide)) }
	v := l.q
	l.q = unsafe { nil }
	return v
}

fn collector(mut f Flag) u64 {
	mut c := u64(0)
	for !f.stop {
		gc_collect()
		c++
	}
	return c
}

@[noinline]
fn move_all(mut w World, shape string, addrs []u64, pause int) u64 {
	mut x := u64(0)
	n := addrs.len
	if shape == 'for' {
		mut vs := []&Leaf{cap: n}
		for i in 0 .. n {
			vs << take(addrs, i)
		}
		x += spin(pause * 64)
		s_for(mut w.es, vs)
		return x
	}
	// from the far end: the markers walk the chain from its head
	for k in 0 .. n {
		i := n - 1 - k
		store(mut w, shape, i, take(addrs, i))
		x += spin(pause)
	}
	return x
}

fn main() {
	n := os.getenv_opt('N') or { '20000' }.int()
	shape := os.getenv_opt('SHAPE') or { 'call' }
	regime := os.getenv_opt('REGIME') or { 'perm' }
	mut w := mk_world(n)
	mut perm := false
	mut cycles := u64(0)
	match regime {
		'perm' {
			vgc_set_permanent()
			gc_collect()
			gc_collect()
			perm = vgc_test_in_perm_span(landing(w, shape, n / 2))
			if shape == 'for' {
				mut vs := []&Leaf{cap: n}
				for i in 0 .. n {
					vs << leaf(u64(i) + 1000000)
				}
				s_for(mut w.es, vs)
			} else {
				for i in 0 .. n {
					store(mut w, shape, i, leaf(u64(i) + 1000000))
				}
			}
			gc_collect()
			junk(200000)
			gc_collect()
			cycles = 2
		}
		'middle' {
			ballast := os.getenv_opt('BALLAST') or { '400000' }.int()
			pause := os.getenv_opt('PAUSE') or { '300' }.int()
			// the holder the chain hangs off: HANG=<index>, the last one when not given
			hang := os.getenv_opt('HANG') or { '${n - 1}' }.int()
			addrs := mk_chain(mut w, hang, n, ballast)
			gc_collect()
			gc_collect()
			mut f := &Flag{}
			t := spawn collector(mut f)
			x := move_all(mut w, shape, addrs, pause)
			f.stop = true
			cycles = t.wait()
			gc_collect()
			junk(200000)
			gc_collect()
			if w.ns[hang].chain.next == unsafe { nil } || x == 1 {
				println('chain lost')
			}
		}
		'young' {
			gc_collect()
			churn(2)
			m0 := vgc_minor_cycles_count()
			if shape == 'for' {
				mut vs := []&Leaf{cap: n}
				for i in 0 .. n {
					vs << leaf(u64(i) + 1000000)
				}
				s_for(mut w.es, vs)
			} else {
				for i in 0 .. n {
					store(mut w, shape, i, leaf(u64(i) + 1000000))
				}
			}
			churn(3)
			cycles = vgc_minor_cycles_count() - m0
		}
		else {
			panic('unknown REGIME ${regime}')
		}
	}

	mut bad := 0
	for i in 0 .. n {
		id := u64(i) + 1000000
		l := got(w, shape, i)
		if l == unsafe { nil } || l.id != id || l.sum != id * 7 + 3 {
			bad++
		}
	}
	println('regime=${regime} shape=${shape} n=${n} perm=${perm} cycles=${cycles} bad=${bad} missed=${vgc_cm_verify_missed_count()}')
	if bad != 0 {
		exit(1)
	}
}
