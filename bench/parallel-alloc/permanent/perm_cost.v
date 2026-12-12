// perm_cost.v — https://github.com/cx-home/v/issues/124: a collection's cost on
// a heap that is almost all permanent. MB megabytes of linked records (a
// pointer, a small array, a string each) are built, made permanent
// (vgc_set_permanent + the promotion cycle), then ROUNDS rounds each allocate
// about 300 KB of short-lived records and end with a collection. The
// collector's own work for those cycles is read from VGC_GCTRACE=2's `instr`
// line by the test (vgc_perm_cost_test.v); the program checks that the
// permanent records read back whole (`bad=`).
module main

import os

@[heap]
struct Node {
mut:
	id   u64
	next &Node = unsafe { nil }
	arr  []u64
	name string
	sum  u64
}

fn mk(i u64, next &Node) &Node {
	return &Node{
		id:   i
		next: next
		arr:  [i, i + 1, i + 2]
		name: 'n${i}'
		sum:  i * 3 + 3
	}
}

fn check(head &Node) u64 {
	mut bad := u64(0)
	mut p := unsafe { head }
	for p != unsafe { nil } {
		if p.arr.len != 3 || p.arr[0] + p.arr[1] + p.arr[2] != p.sum || p.name != 'n${p.id}' {
			bad++
		}
		p = p.next
	}
	return bad
}

fn churn(r u64) u64 {
	// about 300 KB of records nothing keeps past the round
	mut head := &Node(unsafe { nil })
	mut s := u64(0)
	for i in 0 .. 2500 {
		head = mk(r * 100000 + u64(i), if i % 64 == 0 { unsafe { nil } } else { head })
		s += head.id
	}
	return s
}

fn main() {
	mb := if os.getenv('MB').int() > 0 { os.getenv('MB').int() } else { 10 }
	rounds := if os.getenv('ROUNDS').int() > 0 { os.getenv('ROUNDS').int() } else { 40 }
	// one record is about 120 B with its array and string: MB * 8,500 records
	n := u64(mb) * 8500
	mut heads := []&Node{}
	mut head := &Node(unsafe { nil })
	for i in u64(0) .. n {
		head = mk(i, head)
		if i % 1000 == 999 {
			heads << head
			head = unsafe { nil }
		}
	}
	vgc_set_permanent()
	gc_collect() // the promotion cycle
	gc_collect()
	println('built mb=${mb} records=${n}')
	mut s := u64(0)
	for r in 0 .. rounds {
		s += churn(u64(r))
		gc_collect()
	}
	mut bad := u64(0)
	for h in heads {
		bad += check(h)
	}
	println('mb=${mb} rounds=${rounds} s=${s % 1000} bad=${bad}')
	if bad > 0 {
		exit(1)
	}
}
