// freed_word.v — https://github.com/cx-home/v/issues/121 S1's gate, the verifier's side
// (-d vgc_cm_verify, https://github.com/cx-home/v/issues/150's shadow): an OLD holder keeps
// a word that named an old object; the program frees that object itself
// (`unsafe { free() }`) and never reads the word again; a new YOUNG object takes the slot
// and dies; minors run. No store wrote the word after the holder's last scan, so no cycle
// owes the slot's new occupant a mark through it — yet the holder's shadow of the word is
// 1 (it named an allocated object at the scan), the word differs from it, and the
// verifier's re-mark followed it to the newcomer and counted it missed (eval_nest_test on
// the slice's head, 3 runs of 40; 0 of 40 with explicit frees doing nothing).
// ARM=freed (default): that shape. Every node also holds a `keep` child that is replaced
// by gated stores and read back at the end (bad=).
// The teeth — real references no barrier covered, which the verifier must still count
// (missed > 0):
// ARM=raw: the word is written again, as an integer no emitter gates, with the address of a
// fresh young object born before the free.
// ARM=rawafter: free, then at once (no cycle between) the address of an object born after
// the free into the same word, again as an integer.
// ARM=reuse: no holder — 2,000 children, each freed right after its birth and followed by a
// new one; reused= counts the new ones that sit in the slot just freed (the collector's own
// promise: a freed slot is taken again before any cycle; under -d vgc_cm_verify the slot is
// on hold instead, held=).
// Prints `freed_word: arm=.. bad=.. minors=.. missed=.. held=.. reused=..`; exits 1 on
// bad > 0.
module main

import os

@[heap]
struct Child {
mut:
	id  u64
	sum u64
	pad u64
}

@[heap]
struct Node {
mut:
	id   u64
	gone &Child = unsafe { nil } // freed by hand below, the word left as it is
	keep &Child = unsafe { nil }
}

@[noinline]
fn child(id u64) &Child {
	return &Child{
		id:  id
		sum: id * 7 + 3
	}
}

__global (
	nodes []&Node
)

const n_nodes = 20000
const rounds = 6

// junk of the children's size until `more` minors ran: the freed slots are taken again
@[noinline]
fn churn(more u64) int {
	start := vgc_minor_cycles_count()
	mut t := 0
	for k := u64(0); k < 8000000; k++ {
		c := child(0xdead)
		t += int(c.id & 1)
		if vgc_minor_cycles_count() >= start + more {
			break
		}
	}
	return t
}

// the address of a fresh young child written into the holder as an integer: no gate
@[noinline]
fn raw_store(mut n Node, c &Child) {
	unsafe {
		mut p := &u64(voidptr(&n.gone))
		*p = u64(voidptr(c))
	}
}

// n children, each freed right after its birth and followed by a new one: how many of the
// new ones sit in the slot just freed
@[noinline]
fn reuse(n int) int {
	mut news := []&Child{cap: n}
	m0 := gc_cycles()
	mut reused := 0
	for i in 0 .. n {
		c := child(u64(i))
		a := u64(voidptr(c)) ^ 0x5555555555555555
		unsafe { free(c) }
		d := child(u64(i) + 7)
		if (u64(voidptr(d)) ^ 0x5555555555555555) == a {
			reused++
		}
		news << d
	}
	if gc_cycles() != m0 || news.len != n {
		return -1 // a cycle ran between: the count says nothing
	}
	return reused
}

fn main() {
	arm := os.getenv_opt('ARM') or { 'freed' }
	if arm == 'reuse' {
		mut reused := -1
		for _ in 0 .. 8 {
			reused = reuse(2000)
			if reused >= 0 {
				break
			}
		}
		println('freed_word: arm=${arm} bad=0 minors=${vgc_minor_cycles_count()} missed=${vgc_cm_verify_missed_count()} held=${vgc_cm_verify_free_held_count()} reused=${reused} t=0')
		return
	}
	nodes = []&Node{len: n_nodes, init: &Node{
		id:   u64(index)
		gone: child(u64(index))
		keep: child(u64(index) + 1000000)
	}}
	mut t := churn(3) // holders and children are old, the holders scanned
	for r in 0 .. rounds {
		for k in 0 .. n_nodes {
			mut n := nodes[k]
			old := n.gone
			// the raw arm's newcomer is born before the free: another slot, another address
			fresh := if arm == 'raw' {
				child(u64(r) * 100000 + u64(k))
			} else {
				&Child(unsafe { nil })
			}
			unsafe { free(old) } // n.gone keeps the address; nothing reads it again
			if arm == 'raw' {
				raw_store(mut n, fresh)
			} else if arm == 'rawafter' {
				raw_store(mut n, child(u64(r) * 100000 + u64(k)))
			}
			if k % 4096 == 4095 {
				t += churn(1)
			}
		}
		t += churn(2)
		if arm != 'freed' {
			continue // the raw words stay
		}
		// a new target by a gated store, aged by the minors that follow
		for k in 0 .. n_nodes {
			mut n := nodes[k]
			n.gone = child(u64(r) * 100000 + u64(k))
			n.keep = child(u64(k) + 1000000)
		}
		t += churn(2)
	}
	mut bad := 0
	for k in 0 .. n_nodes {
		c := nodes[k].keep
		id := u64(k) + 1000000
		if c == unsafe { nil } || c.id != id || c.sum != id * 7 + 3 {
			bad++
		}
	}
	println('freed_word: arm=${arm} bad=${bad} minors=${vgc_minor_cycles_count()} missed=${vgc_cm_verify_missed_count()} held=${vgc_cm_verify_free_held_count()} reused=0 t=${t & 1}')
	if bad > 0 {
		exit(1)
	}
}
