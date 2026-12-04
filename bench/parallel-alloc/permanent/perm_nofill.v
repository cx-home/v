// perm_nofill.v — https://github.com/cx-home/v/issues/107 lever L2
// (VGC_PERM_FILL): does an allocation made after the promotion land in a span
// that holds permanent objects? Before vgc_set_permanent the main thread
// builds KEEP records and drops as many of the same size between them, so the
// promotion cycle's sweep leaves every permanent span half free. Then T
// threads allocate records of the same size class in a rolling window (each
// keeps WINDOW alive, the rest dropped) while the main thread forces CYCLES
// collections; every new record's span is asked (vgc_perm_span_probe).
// Prints
//   perm_allocs=<records allocated into a permanent span> born_perm_spans=<
//   permanent spans a concurrent termination re-scan found flagged born>
//   free_kb=<free bytes in the permanent spans at the promotion / 1024>
//   perm_spans=.. allocs=.. cycles=.. bad=..
// and exits 1 when a kept record reads torn (bad > 0) or nothing was promoted.
// VGC_PERM_FILL=1 (the default): the permanent spans' free slots are filled
// (perm_allocs > 0; under VGC_CM=1 their spans are born at terminations);
// VGC_PERM_FILL=0: perm_allocs=0 born_perm_spans=0.
module main

import os
import time

@[heap]
struct Rec {
mut:
	a   u64
	b   u64
	p   &Rec = unsafe { nil }
	sum u64
}

fn mk(i u64) &Rec {
	return &Rec{
		a:   i
		b:   i ^ 0x9e3779b97f4a7c15
		sum: i + (i ^ 0x9e3779b97f4a7c15)
	}
}

@[inline]
fn whole(r &Rec, id u64) bool {
	return r != unsafe { nil } && r.a == id && r.sum == r.a + r.b
}

struct Shared {
mut:
	stop bool
}

const window = 512

fn worker(id u64, sh &Shared) (u64, u64, u64) {
	mut win := []&Rec{len: window, init: unsafe { nil }}
	mut ids := []u64{len: window}
	mut hits := u64(0)
	mut n := u64(0)
	mut bad := u64(0)
	for !sh.stop {
		k := int(n % window)
		i := id * 1000000000 + n
		r := mk(i)
		if vgc_perm_span_probe(r) {
			hits++
		}
		win[k] = r
		ids[k] = i
		n++
		if k == window - 1 {
			for q in 0 .. window {
				if !whole(win[q], ids[q]) {
					bad++
				}
			}
			// a short breath so the forced cycles find the threads allocating,
			// not only spinning on the window check
			time.sleep(20 * time.microsecond)
		}
	}
	return hits, n, bad
}

fn main() {
	t := if os.getenv('T').int() > 0 { os.getenv('T').int() } else { 4 }
	cycles := if os.getenv('CYCLES').int() > 0 { os.getenv('CYCLES').int() } else { 24 }
	nkeep := if os.getenv('KEEP').int() > 0 { os.getenv('KEEP').int() } else { 20000 }
	// the long-lived set, a dropped record of the same class between each two
	mut keep := []&Rec{cap: nkeep}
	mut drop := []&Rec{cap: nkeep}
	for i in 0 .. nkeep {
		keep << mk(u64(i))
		drop << mk(u64(i))
	}
	drop.clear()
	unsafe {
		drop.free()
	}
	vgc_set_permanent()
	gc_collect() // the promotion cycle (its sweep frees the dropped half)
	gc_collect()
	_, free_b, nsp := vgc_perm_fill_stats()
	mut sh := &Shared{}
	mut ts := []thread (u64, u64, u64){}
	for w in 0 .. t {
		ts << spawn worker(u64(w + 1), sh)
	}
	time.sleep(2 * time.millisecond)
	for _ in 0 .. cycles {
		gc_collect()
		time.sleep(3 * time.millisecond)
	}
	sh.stop = true
	mut hits := u64(0)
	mut allocs := u64(0)
	mut bad := u64(0)
	for th in ts {
		h, n, b := th.wait()
		hits += h
		allocs += n
		bad += b
	}
	for i, r in keep {
		if !whole(r, u64(i)) {
			bad++
		}
	}
	born, _, _ := vgc_perm_fill_stats()
	println('perm_allocs=${hits} born_perm_spans=${born} free_kb=${free_b / 1024} perm_spans=${nsp} allocs=${allocs} cycles=${cycles} bad=${bad}')
	if bad > 0 || nsp == 0 {
		exit(1)
	}
}
