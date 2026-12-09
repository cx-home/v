// perm_handstore.v — the program vgc_perm_handstore_test.v builds (cx-home/v#120):
// a store made by a hand-written barrier site of vlib (map.set, array.set /
// push / insert) into a PERMANENT buffer, with a stop between the site's
// barrier call and its store. The site calls vgc_wb_store_into before the
// store; the stop takes and clears the card; the store then lands in a
// permanent object no later stop re-scans, and the young referent it names
// is swept while live. Built with -d vgc_cm_verify, which re-marks every
// cycle from zero and counts what the permanent scheme missed.
//
// ARM=map1  one thread: many permanent string-keyed maps with spare capacity,
//           ONE new 64 KB key into each, run at VGC_NEXT_GC_MB=1 — the key clone
//           allocates between the barrier call and the stores (a stop there).
// ARM=map2  two threads: the other thread collects while new keys go into
//           many permanent maps.
// ARM=arr   two threads: the other thread collects while set / push / insert
//           store fresh objects into many permanent arrays with spare capacity.
//
// ROUNDS=<r> repeats the arm r times (fresh holders and a new permanent epoch
// each round; the two-thread arms hit in most rounds, not in every one).
// Prints 'arm=<arm> perm=<bool> bad=<n> missed=<n> ' (bad summed over the
// rounds) and exits 1 when bad != 0.
module main

import os

struct Val {
mut:
	x   int
	pad [6]int
}

struct Node {
	a u64
	b u64
	p &Val = unsafe { nil }
}

struct Holder {
mut:
	m map[string]Node
}

struct ArrHolder {
mut:
	arr []&Val
}

struct Flag {
mut:
	stop bool
}

fn key(j int, pad string) string {
	if pad == '' {
		return 'a${j}'
	}
	return 'a${j}' + pad
}

fn mk(n int, pad string) []&Holder {
	mut hs := []&Holder{cap: n}
	for i in 0 .. n {
		mut h := &Holder{}
		for j in 0 .. 3 {
			h.m[key(j, pad)] = Node{
				p: &Val{
					x: i * 16 + j
				}
			}
		}
		hs << h
	}
	return hs
}

fn mk_arr(n int) []&ArrHolder {
	mut hs := []&ArrHolder{cap: n}
	for i in 0 .. n {
		mut h := &ArrHolder{
			arr: []&Val{cap: 259}
		}
		for j in 0 .. 3 {
			h.arr << &Val{
				x: i * 16 + j
			}
		}
		hs << h
	}
	return hs
}

@[noinline]
fn fill_map(mut hs []&Holder, from int, to int, pad string) {
	for i in 0 .. hs.len {
		for j in from .. to {
			hs[i].m[key(j, pad)] = Node{
				p: &Val{
					x: i * 16 + j
				}
			}
		}
	}
}

// fill_arr: ONE store into each permanent array — push_many of a fresh slice
// of 256 (a 2 KB copy after the barrier call; an object that takes a second
// carded store is re-scanned whole from then on, so one store each):
// arr = [i*16+0, i*16+1, i*16+2, 1000 + 0 .. 1000 + 255]
@[noinline]
fn fill_arr(mut hs []&ArrHolder) {
	for i in 0 .. hs.len {
		mut more := []&Val{cap: 256}
		for k in 0 .. 256 {
			more << &Val{
				x: 1000 + k
			}
		}
		hs[i].arr << more
	}
}

@[noinline]
fn junk(n int) int {
	mut s := 0
	for i in 0 .. n {
		v := &Val{
			x: -7
		}
		s += v.x + ('z${i}').len
	}
	return s
}

@[noinline]
fn check_map(hs []&Holder, to int, pad string) int {
	mut bad := 0
	for i in 0 .. hs.len {
		for j in 0 .. to {
			n := hs[i].m[key(j, pad)] or {
				bad++
				continue
			}
			if n.p == unsafe { nil } || n.p.x != i * 16 + j {
				bad++
			}
		}
	}
	return bad
}

@[noinline]
fn check_arr(hs []&ArrHolder) int {
	mut bad := 0
	for i in 0 .. hs.len {
		want := [i * 16, i * 16 + 1, i * 16 + 2]
		a := hs[i].arr
		if a.len != want.len + 256 {
			bad++
			continue
		}
		for k in 0 .. a.len {
			w := if k < want.len { want[k] } else { 1000 + k - want.len }
			if a[k] == unsafe { nil } || a[k].x != w {
				bad++
			}
		}
	}
	return bad
}

fn collector(mut f Flag) {
	for !f.stop {
		gc_collect()
	}
}

fn main() {
	arm := os.getenv_opt('ARM') or { 'map1' }
	n := (os.getenv_opt('N') or { '600' }).int()
	pad := if arm == 'map1' { 'x'.repeat(64000) } else { '' }
	mut bad := 0
	mut perm := false
	rounds := (os.getenv_opt('ROUNDS') or { '1' }).int()
	if arm == 'arr' {
		// each round: fresh arrays, a new permanent epoch, the stores under the
		// other thread's collections — a hit is likely, not certain, in one round
		for _ in 0 .. rounds {
			mut hs := mk_arr(n)
			vgc_set_permanent()
			gc_collect()
			gc_collect()
			perm = vgc_test_in_perm_span(voidptr(hs[n / 2].arr.data))
			mut f := &Flag{}
			t := spawn collector(mut f)
			fill_arr(mut hs)
			f.stop = true
			t.wait()
			gc_collect()
			junk(200000)
			gc_collect()
			junk(200000)
			bad += check_arr(hs)
			if !perm {
				break
			}
		}
	} else if arm == 'map1' || arm == 'map2' {
		for _ in 0 .. rounds {
			mut hs := mk(n, pad)
			vgc_set_permanent()
			gc_collect()
			gc_collect()
			perm = vgc_test_in_perm_span(voidptr(hs[n / 2]))
			to := if arm == 'map1' { 4 } else { 8 }
			if arm == 'map1' {
				fill_map(mut hs, 3, 4, pad)
				junk(2000)
			} else {
				mut f := &Flag{}
				t := spawn collector(mut f)
				fill_map(mut hs, 3, 8, pad)
				f.stop = true
				t.wait()
			}
			gc_collect()
			junk(200000)
			gc_collect()
			junk(200000)
			bad += check_map(hs, to, pad)
			if !perm {
				break
			}
		}
	} else {
		eprintln('unknown ARM ${arm}')
		exit(2)
	}
	println('arm=${arm} perm=${perm} bad=${bad} missed=${vgc_cm_verify_missed_count()} ')
	if bad != 0 {
		exit(1)
	}
}
