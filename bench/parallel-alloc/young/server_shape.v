// server_shape.v — https://github.com/cx-home/v/issues/155 slice 1: a server's heap (`-gc e`).
// T threads answer REQS requests between them. A request allocates ~240 KB of records of 64, 80
// and 112 bytes, each linked as it is made (a store into it while it is young), and keeps 2 KB of
// them in its thread's block list; the rest is garbage when the request ends. Old and young
// records share size classes, so new records land in the free slots of spans that hold kept ones.
// Prints kept= (the records kept), bad= (those that do not read as written: 0) and minors=.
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

__global (
	kept_heads []&Block
	kept_count []u64
)

fn request(wid int, id u64) {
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
		// 2 KB kept a request: 6 groups of (Kept 40 -> 48 B class, 64, 80, 112)
		if i % 157 == 0 {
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
		request(wid, (u64(wid) << 40) | u64(r))
	}
}

fn main() {
	t := strconv.atoi(os.getenv_opt('T') or { '31' }) or { 31 }
	reqs := strconv.atoi(os.getenv_opt('REQS') or { '25000' }) or { 25000 }
	kept_heads = []&Block{len: t, init: unsafe { nil }}
	for w in 0 .. t {
		kept_heads[w] = &Block{} // one a thread (an init: expression is made once)
	}
	kept_count = []u64{len: t}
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
	println('done t=${t} reqs=${reqs} kept=${kept} bad=${bad} minors=${vgc_minor_cycles_count()}')
}
