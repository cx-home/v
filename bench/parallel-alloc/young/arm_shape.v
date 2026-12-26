// arm_shape.v — https://github.com/cx-home/v/issues/155 slice 2: the server's heap of server_shape.v
// beside a pool that mostly waits (`-gc e`). PARK threads block on a channel for the whole run; T
// threads answer REQS requests between them, each ~240 KB of linked records of which it keeps 2 KB.
// WARM_MB of kept records are made first, on T threads as well. From request KEEP_FROM of a thread on
// a request keeps a third of its records (0: never), the shape the young regime must leave again.
// PBORN bodies are born permanent before the requests (vgc_malloc_permanent), each holding a young
// leaf, and every request hangs a fresh leaf on one of them.
// RING children a thread are kept live and replaced round by round, each made by a literal whose
// second field allocates after the child itself (born_window.v's shape): the births a stop finds in
// flight. Prints kept=, bad= (records, leaves or children that do not read as
// written: 0), minors=, missed= (-d vgc_cm_verify), and the arming rule's mode=, on=, arms=,
// disarms= and tail_calls=; and of the minors: the KB their two scans outside the drain read, by the
// collecting thread (scan_own_kb=) and in all (scan_kb=), the spans their counts and sweeps read
// (counted=, swept=), the heap's spans in use now (in_use=), and the spans -d vgc_cm_verify found
// passed by in error (oq_bad=). HALVED sets the walks' back-off when the requests begin; backoff= is
// what is left of it. MHALVED does the same to the mark's (one marker until it is over).
module main

import os
import strconv

@[heap]
struct R64 {
mut:
	next &R64 = unsafe { nil }
	v    u64
	pad  [6]u64
}

@[heap]
struct R80 {
mut:
	next &R64 = unsafe { nil }
	v    u64
	pad  [8]u64
}

@[heap]
struct R112 {
mut:
	next &R64 = unsafe { nil }
	peer &R80 = unsafe { nil }
	v    u64
	pad  [11]u64
}

// a thread's kept records hang on blocks of 64, so the list is not one serial chain
@[heap]
struct Block {
mut:
	next  &Block = unsafe { nil }
	n     int
	slots [64]&Kept
}

@[heap]
struct Kept {
mut:
	a  &R64  = unsafe { nil }
	b  &R80  = unsafe { nil }
	c  &R112 = unsafe { nil }
	id u64
}

// a body born permanent, and what it holds
struct Body {
mut:
	leaf &R64 = unsafe { nil }
	id   u64
	pad  [6]u64
}

@[heap]
struct Child {
mut:
	id  u64
	pad []u8
}

__global (
	rings      [][]&Child
	kept_heads []&Block
	kept_count []u64
	bodies     []&Body
	keep_from  int
)

fn make_child(id u64) &Child {
	return &Child{
		id:  id
		pad: []u8{len: 24, init: u8(id & 0xff)}
	}
}

fn request(wid int, id u64, every int) {
	mut head := &R64(unsafe { nil })
	mut last80 := &R80(unsafe { nil })
	mut last112 := &R112(unsafe { nil })
	// ~240 KB: 940 rounds of 64 + 80 + 112 = 256 bytes
	for i in 0 .. 940 {
		mut a := &R64{
			v: id + u64(i)
		}
		a.next = head
		head = a
		mut b := &R80{
			v: id
		}
		b.next = a
		last80 = b
		mut c := &R112{
			v: id
		}
		c.next = a
		c.peer = b
		last112 = c
		if rings.len > 0 {
			rings[wid][int((id * 940 + u64(i)) % u64(rings[wid].len))] = make_child(id + u64(i))
		}
		// 2 KB kept a request: 6 groups of (Kept 40 -> 48 B class, 64, 80, 112)
		if i % every == 0 {
			mut k := &Kept{
				id: id
				a:  a
				b:  last80
				c:  last112
			}
			a.next = unsafe { nil }
			head = unsafe { nil }
			mut h := kept_heads[wid]
			if h.n == 64 {
				h = &Block{
					next: h
				}
				kept_heads[wid] = h
			}
			h.slots[h.n] = k
			h.n++
			kept_count[wid]++
		}
	}
}

fn worker(wid int, n int) {
	for r in 0 .. n {
		id := (u64(wid) << 40) | u64(r)
		request(wid, id, if keep_from > 0 && r >= keep_from { 3 } else { 157 })
		if bodies.len > 0 {
			// one thread a body: the bodies are dealt by thread
			k := (r * kept_heads.len + wid) % (bodies.len / kept_heads.len * kept_heads.len)
			mut b := bodies[k]
			b.leaf = &R64{
				v: b.id
			}
		}
	}
}

fn warm(wid int, rounds int) {
	for r in 0 .. rounds {
		request(wid, (u64(wid) << 40) | (u64(1) << 32) | u64(r), 1)
	}
}

fn park(gate chan int) {
	_ := <-gate or { 0 }
}

fn env_int(name string, dflt int) int {
	return strconv.atoi(os.getenv_opt(name) or { return dflt }) or { dflt }
}

fn main() {
	t := env_int('T', 4)
	reqs := env_int('REQS', 6000)
	npark := env_int('PARK', 27)
	npborn := env_int('PBORN', 0)
	keep_from = env_int('KEEP_FROM', 0)
	gate := chan int{}
	mut parked := []thread{}
	for _ in 0 .. npark {
		parked << spawn park(gate)
	}
	for i in 0 .. npborn {
		mut b := unsafe { &Body(vgc_malloc_permanent(sizeof(Body))) }
		unsafe { vmemset(b, 0, int(sizeof(Body))) }
		b.id = u64(i)
		b.leaf = &R64{
			v: u64(i)
		}
		bodies << b
	}
	kept_heads = []&Block{len: t, init: unsafe { nil }}
	for w in 0 .. t {
		kept_heads[w] = &Block{} // one a thread (an init: expression is made once)
	}
	kept_count = []u64{len: t}
	ring := env_int('RING', 0)
	if ring > 0 {
		for _ in 0 .. t {
			mut kids := []&Child{cap: ring}
			for i in 0 .. ring {
				kids << make_child(u64(i))
			}
			rings << kids
		}
	}
	mut warms := []thread{}
	for w in 0 .. t {
		// a warm request keeps ~280 KB
		warms << spawn warm(w, env_int('WARM_MB', 24) * 1024 / 280 / t + 1)
	}
	warms.wait()
	// HALVED cycles of the walks' back-off are owed when the requests begin (vgc_walk_adapt)
	halved := env_int('HALVED', 0)
	if halved > 0 {
		vgc_walk_n_target = 1
		vgc_walk_backoff = halved
	}
	// MHALVED cycles of the mark's, as a full cycle's lost probe leaves them (vgc_mark_adapt)
	mhalved := env_int('MHALVED', 0)
	if mhalved > 0 {
		vgc_mark_n_target = 1
		vgc_mark_backoff = mhalved
	}
	mut ths := []thread{}
	for w in 0 .. t {
		ths << spawn worker(w, reqs / t)
	}
	ths.wait()
	mut kept := u64(0)
	mut bad := u64(0)
	for w in 0 .. t {
		kept += kept_count[w]
		mut h := kept_heads[w]
		mut n := u64(0)
		for h != unsafe { nil } {
			for x in 0 .. h.n {
				k := h.slots[x]
				if k.a.v >> 40 != u64(w) || k.b.v != k.id || k.c.v != k.id || k.c.peer != k.b {
					bad++
				}
				n++
			}
			h = h.next
		}
		if n != kept_count[w] {
			bad++
		}
	}
	for b in bodies {
		if b.leaf == unsafe { nil } || b.leaf.v != b.id {
			bad++
		}
	}
	for kids in rings {
		for c in kids {
			if c.pad.len != 24 || c.pad.any(it != u8(c.id & 0xff)) {
				bad++
			}
		}
	}
	gate.close()
	parked.wait()
	// TAIL more requests a thread once the pool is gone and the kept records are dropped: what a
	// process that left the regime pays from then on (-d vgc_wb_count: tail_calls=)
	tail := env_int('TAIL', 0)
	mut calls := vgc_wb_calls_count()
	if tail > 0 {
		keep_from = 0
		for w in 0 .. t {
			kept_heads[w] = &Block{}
		}
		mut tails := []thread{}
		for w in 0 .. t {
			tails << spawn worker(w, tail)
		}
		tails.wait()
	}
	calls = vgc_wb_calls_count() - calls
	mode, on, arms, disarms := vgc_young_arm_state()
	own, all := vgc_minor_scan_share()
	counted, swept, oq_bad := vgc_minor_walk_spans()
	println('done t=${t} reqs=${reqs} kept=${kept} bad=${bad} minors=${vgc_minor_cycles_count()} missed=${vgc_cm_verify_missed_count()} mode=${mode} on=${int(on)} arms=${arms} disarms=${disarms} hr_arm=${vgc_young_arm_headroom / 1024} hr_left=${vgc_young_left_headroom / 1024} tail_calls=${calls} scan_own_kb=${own / 1024} scan_kb=${all / 1024} counted=${counted} swept=${swept} in_use=${vgc_spans_in_use()} oq_bad=${oq_bad} backoff=${vgc_walk_backoff}')
}
