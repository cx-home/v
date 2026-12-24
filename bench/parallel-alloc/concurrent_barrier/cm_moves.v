// cm_moves.v — the builtin functions that move pointers inside a buffer, under the concurrent
// mark (cx-home/v#145): the only reference to each string is its slot in the list (or map),
// and OP moves the slots while a second thread collects every 2 ms. An element moved from a
// slot the mark has not read into one it has is seen by no scan unless the move marks the
// buffer; its string is then swept and reads back as other bytes. The delete is not followed
// by a push: a push marks the buffer itself and hides the loss. Prints `op=.. bad=..`, exits 1
// on bad > 0. OP: delete, insert, reverse, sort, rotate, map, big (reverse of 256-byte rows).
module main

import arrays
import os
import time

@[heap]
struct Node {
mut:
	next &Node = unsafe { nil }
	pad  [6]u64
}

struct Row {
	s   string
	pad [30]u64
}

@[heap]
struct Hold {
mut:
	l       []string
	ids     []u64 // pointer-free: which id each slot must hold
	m       map[u64]string
	big     []Row
	ballast &Node = unsafe { nil }
}

@[noinline]
fn mk(i u64) string {
	return 'sha2-256:' + i.hex_full() + i.hex_full() + i.hex_full() + i.hex_full()
}

@[noinline]
fn check(h &Hold) int {
	mut bad := 0
	for k in 0 .. h.l.len {
		if h.l[k] != mk(h.ids[k]) {
			if bad == 0 {
				println('slot ${k} of ${h.l.len}: want id ${h.ids[k]}, reads ${h.l[k].bytes().hex()}')
			}
			bad++
		}
	}
	for id, v in h.m {
		if v != mk(id) {
			bad++
		}
	}
	for k in 0 .. h.big.len {
		if h.big[k].s != mk(h.ids[k]) {
			bad++
		}
	}
	return bad
}

fn collector(n int) {
	for _ in 0 .. n {
		gc_collect()
		time.sleep(2 * time.millisecond)
	}
}

@[noinline]
fn fill(mut h Hold, op string, n int, first u64) u64 {
	mut next := first
	if op == 'map' {
		for _ in 0 .. n {
			h.m[next] = mk(next)
			next++
		}
		return next
	}
	for _ in 0 .. n {
		if op == 'big' {
			h.big << Row{
				s: mk(next)
			}
		} else {
			h.l << mk(next)
		}
		h.ids << next
		next++
	}
	return next
}

@[noinline]
fn churn(n int) int {
	mut t := 0
	for i in 0 .. n {
		s := 'SELECT ${i} FROM products WHERE id = ${i} AND price = ${i * 3} AND cust = ${i % 7} -- text'
		t += s.len
	}
	return t
}

fn step(mut h Hold, op string, s int, mut next &u64) {
	n := h.l.len
	match op {
		'delete' {
			// the delete alone: a push after it would mark the buffer itself
			i := int((u64(s) * 7919) % u64(n / 8))
			h.l.delete(i)
			h.ids.delete(i)
		}
		'insert' {
			h.l.insert(0, mk(*next))
			h.ids.insert(0, *next)
			unsafe {
				*next = *next + 1
			}
			h.l.pop()
			h.ids.pop()
		}
		'rotate' {
			arrays.rotate_left(mut h.l, 7)
			arrays.rotate_left(mut h.ids, 7)
		}
		'map' {
			// the oldest id: the map compacts when half its slots are deleted
			h.m.delete(u64(s) + 1)
		}
		'big' {
			h.big.reverse_in_place()
			h.ids.reverse_in_place()
		}
		'reverse' {
			h.l.reverse_in_place()
			h.ids.reverse_in_place()
		}
		'sort' {
			if s % 2 == 0 {
				h.l.sort(a < b)
				h.ids.sort(a < b)
			} else {
				h.l.sort(a > b)
				h.ids.sort(a > b)
			}
		}
		else {
			panic('OP')
		}
	}
}

fn main() {
	op := os.getenv_opt('OP') or { 'delete' }
	steps := (os.getenv_opt('STEPS') or { '4000' }).int()
	n := (os.getenv_opt('N') or { '20000' }).int()
	mut h := &Hold{}
	mut next := fill(mut h, op, n, 1)
	for _ in 0 .. 100000 {
		h.ballast = &Node{
			next: h.ballast
		}
	}
	if os.getenv('COLLECT') != '0' {
		spawn collector(1000000)
	}
	mut bad := 0
	mut t := 0
	for s in 0 .. steps {
		step(mut h, op, s, mut &next)
		t += churn(10)
		if s % 200 == 199 {
			bad += check(h)
			if bad > 0 {
				println('at step ${s}, cycles ${gc_cycles()}')
				break
			}
			if op == 'map' || op == 'delete' {
				next = fill(mut h, op, 200, next)
			}
		}
	}
	println('op=${op} n=${n} steps=${steps} cycles=${gc_cycles()} churned=${t} bad=${bad}')
	if bad > 0 {
		exit(1)
	}
}
