// survivor.v — the SURVIVOR epoch (cx-core-code#392 K3). After a start-up
// epoch (an 8 MB permanent filler), the program builds a set of long-lived
// records born after it and churns garbage, one full collection a step
// (gc_collect). No noted count moves, so no quiet epoch takes the set: today
// every collection traces it (marked - permanent stays at the set's size).
// Under K3, once marked - permanent has stood within 10 % for 16 fulls the
// collector snapshots, decides 16 collections later and promotes what is
// still marked, if it is at most a quarter of the permanent set.
// ARM:
//   stable (default) 1.5 MB of records held to the end; from step 70 every
//          step stores a fresh young record into a held one (the barrier's
//          path into a promoted object) and all are read back at the end
//   turn   a 1.5 MB window of records, an eighth of it replaced every step (a
//          record lives 8 collections): nothing of it may be promoted
//   big    40 MB of records held: marked over 32 MB, no epoch
//   free   inside the window every record is freed explicitly (vgc_free) and a
//          fresh one allocated in its place and held: the fresh ones, born
//          after the snapshot, must not be promoted
// Prints a `step=<i> traced_kb=<marked - permanent> perm_kb=<n> epochs=<n>`
// line per step and `done arm=.. bad=<records not intact> epochs=<n>
// promoted_kb=<n> perm0_kb=<permanent after the start-up epoch> perm_kb=<n>
// missed=<verifier misses>`.
module main

import os

struct Rec {
mut:
	next &Rec = unsafe { nil }
	kid  &Rec = unsafe { nil }
	n    int
	pad  [9]u64
}

struct Fill {
mut:
	w [30]u64
}

struct Holder {
mut:
	fill []&Fill
	recs []&Rec
}

__global g_h = &Holder(unsafe { nil })

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

@[noinline]
fn churn(k int) int {
	mut s := 0
	for i in 0 .. 20000 {
		r := &Rec{
			n: i + k
		}
		s += r.n & 1
	}
	return s
}

@[noinline]
fn step(i int) {
	churn(i)
	scrub_stack()
	gc_collect()
	_, marked, perm := vgc_last_full_probe()
	traced := if marked > perm { marked - perm } else { u64(0) }
	println('step=${i} traced_kb=${traced / 1024} perm_kb=${perm / 1024} epochs=${vgc_survivor_epochs()}')
}

@[noinline]
fn make(n int, tag int) {
	for i in 0 .. n {
		g_h.recs << &Rec{
			n: tag + i
		}
	}
}

fn main() {
	arm := os.getenv_opt('ARM') or { 'stable' }
	steps := (os.getenv_opt('STEPS') or { '110' }).int()
	g_h = &Holder{}
	for i in 0 .. 32_000 {
		mut f := &Fill{}
		f.w[0] = u64(i)
		g_h.fill << f
	}
	vgc_set_permanent()
	gc_collect()
	gc_collect()
	_, _, perm0 := vgc_last_full_probe()
	// records of ~104 B (the 112 B class): 1.5 MB ~ 14,000
	nrec := if arm == 'big' { 380_000 } else { 14_000 }
	make(nrec, 0)
	mut bad := 0
	mut kids := 0
	for i in 0 .. steps {
		if arm == 'turn' {
			// an eighth of the window replaced: each record lives 8 steps
			base := (i % 8) * (nrec / 8)
			for k in 0 .. nrec / 8 {
				g_h.recs[base + k] = &Rec{
					n: 1_000_000 + i * nrec + k
				}
			}
		}
		if arm == 'free' && i == 28 {
			// inside the window (the snapshot at ~step 20): every record freed
			// explicitly and a fresh one allocated (into the freed slots), held
			// to the end — born after the snapshot, it is no candidate
			for j in 0 .. nrec {
				unsafe { free(g_h.recs[j]) }
				g_h.recs[j] = &Rec{
					n: j
				}
			}
		}
		if arm == 'stable' && i >= 70 {
			for k in 0 .. 50 {
				j := (i * 50 + k) % nrec
				g_h.recs[j].kid = &Rec{
					n: 5_000_000 + j
				}
			}
			kids++
		}
		step(i)
	}
	if arm != 'turn' {
		for j, r in g_h.recs {
			if r.n != j {
				bad++
			}
			if r.kid != unsafe { nil } && r.kid.n != 5_000_000 + j {
				bad++
			}
		}
	}
	_, _, perm := vgc_last_full_probe()
	println('done arm=${arm} bad=${bad} epochs=${vgc_survivor_epochs()} promoted_kb=${vgc_survivor_promoted_kb()} perm0_kb=${perm0 / 1024} perm_kb=${perm / 1024} missed=${vgc_cm_verify_missed_count()}')
}
