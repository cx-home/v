// perm_promote_scan.v — https://github.com/cx-home/v/issues/134 slice V2: a
// promotion leaves no span to re-read. STEPS steps (default 4) each build
// STEP_MB megabytes (default 2) of linked records (a pointer, a small array, a
// string each; step k's chains end in step k-1's), make them permanent
// (vgc_set_permanent + the promotion cycle) and store the new chain into a
// record of step 0 (a pointer store into an old permanent object: the
// barrier's way, not the promotion's); from step 1 on a word of main's frame
// names a step-0 record (an earlier promotion's object, which the later
// promotions' stack exclusion leaves permanent; VGC_PERM_EXCL_OLD=1 takes it
// back as before https://github.com/cx-home/v/issues/134 V2). Then ROUNDS rounds each allocate and
// drop CHURN_MB megabytes (default 2) and end with a collection. The test
// (vgc_perm_promote_scan_test.v) reads VGC_GCTRACE=2: what the collector
// re-reads of the permanent set after each promotion, against the bytes it
// promoted, and a settled cycle's mark work; the program checks that every
// record reads back whole (`bad=`).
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

@[heap]
struct Reg {
mut:
	last &Node = unsafe { nil }
	n    u64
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

fn ok(p &Node) bool {
	return p.arr.len == 3 && p.arr[0] + p.arr[1] + p.arr[2] == p.sum && p.name == 'n${p.id}'
}

fn check(head &Node) u64 {
	mut bad := u64(0)
	mut p := unsafe { head }
	for p != unsafe { nil } {
		if !ok(p) {
			bad++
		}
		p = p.next
	}
	return bad
}

fn churn(r u64, n int) u64 {
	mut head := &Node(unsafe { nil })
	mut s := u64(0)
	for i in 0 .. n {
		head = mk(r * 1000000 + u64(i), if i % 64 == 0 { unsafe { nil } } else { head })
		s += head.id
	}
	return s
}

fn env_int(k string, d int) int {
	v := os.getenv(k).int()
	return if v > 0 { v } else { d }
}

fn main() {
	steps := env_int('STEPS', 4)
	step_mb := env_int('STEP_MB', 2)
	churn_mb := env_int('CHURN_MB', 2)
	rounds := env_int('ROUNDS', 30)
	// one record is about 120 B with its array and string
	per_step := u64(step_mb) * 8500
	mut heads := []&Node{}
	mut regs := []&Reg{}
	mut tail := &Node(unsafe { nil }) // the last chain of the step before
	mut anchor := &Node(unsafe { nil })
	mut id := u64(0)
	for k in 0 .. steps {
		mut head := tail
		for i in u64(0) .. per_step {
			head = mk(id, head)
			id++
			if i % 1000 == 999 {
				heads << head
				tail = head
				head = unsafe { nil }
			}
		}
		if k == 0 {
			for _ in 0 .. 64 {
				regs << &Reg{}
			}
		}
		if k == 1 {
			// a word of this frame names a step-0 record (a permanent object of
			// an earlier promotion) at the promotions of steps 1 to 3
			anchor = heads[0]
		}
		vgc_set_permanent()
		gc_collect() // step k's promotion
		// a pointer store into old permanent objects (step 0's registers)
		for r in regs {
			unsafe {
				r.last = tail
				r.n++
			}
		}
		println('step ${k} built records=${id}')
	}
	gc_collect()
	mut s := u64(0)
	n_churn := churn_mb * 8500
	for r in 0 .. rounds {
		s += churn(u64(r), n_churn)
		gc_collect()
	}
	mut bad := u64(0)
	mut seen := u64(0)
	for h in heads {
		mut p := unsafe { h }
		// a chain's own 1000 records (it ends in the step before's)
		for _ in 0 .. 1000 {
			if p == unsafe { nil } {
				break
			}
			if !ok(p) {
				bad++
			}
			seen++
			p = p.next
		}
	}
	for r in regs {
		if r.last == unsafe { nil } || r.n != u64(steps) {
			bad++
		} else if !ok(r.last) {
			bad++
		}
	}
	if anchor == unsafe { nil } || !ok(anchor) {
		bad++
	}
	println('steps=${steps} rounds=${rounds} seen=${seen} s=${s % 1000} bad=${bad}')
	if bad > 0 {
		exit(1)
	}
}
