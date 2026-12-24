// minor_cost.v — https://github.com/cx-home/v/issues/121 S1: what a minor
// cycle scans outside the roots follows what was stored into. main's frame
// holds an old array of TABLE pointers (grown by pushes; 800 KB of them at
// the default, in a 1 MB buffer) for the whole run, as an interpreter's frame
// holds the document it walks. Each round
// stores one young leaf into ONE old object, drives one minor cycle with
// garbage, and reads what that minor scanned (vgc_minor_last_scan: the card
// walk's old objects and the age scan's, in bytes).
//   ARM=small (default): the store goes into a 16-byte old holder; the table
//                        is named by the frame and not stored into.
//   ARM=big:             the store goes into one slot of the table.
// Prints the largest scan of a round's minor and reads every stored leaf
// back (bad=0). Run: VGC_YOUNG=1 ./minor_cost   (ROUNDS=<n>, TABLE=<n>)
module main

import os

struct Leaf {
mut:
	id  u64
	sum u64
}

struct Holder {
mut:
	a &Leaf = unsafe { nil }
}

@[noinline]
fn leaf(id u64) &Leaf {
	return &Leaf{
		id:  id
		sum: id * 7 + 3
	}
}

fn ok(l &Leaf, id u64) bool {
	return l != unsafe { nil } && l.id == id && l.sum == id * 7 + 3
}

@[noinline]
fn churn_until_minor() int {
	start := vgc_minor_cycles_count()
	mut junk := 0
	for k := 0; k < 400000; k++ {
		mut g := []&Leaf{cap: 64}
		for j in 0 .. 64 {
			g << leaf(u64(1000000 + j))
		}
		junk += g.len
		if vgc_minor_cycles_count() > start {
			break
		}
	}
	return junk
}

// 1,536 bytes: under the size rule's 2 KB, so only the age list's cut keeps a
// minor from scanning it whole while the frame names it
@[heap]
struct Blob {
mut:
	id   u64
	next &Blob = unsafe { nil }
	pad  [190]u64
}

@[heap]
struct Shelf {
mut:
	blobs []&Blob
}

@[noinline]
fn shelf(n int) &Shelf {
	mut sh := &Shelf{}
	for i in 0 .. n {
		sh.blobs << &Blob{
			id: u64(7000 + i)
		}
	}
	return sh
}

// overwrites the dead frames below, so no stale word names a blob at the full cycle
@[noinline]
fn scrub() u64 {
	mut a := [512]u64{}
	mut t := u64(0)
	for i in 0 .. 512 {
		a[i] = u64(i)
		t += a[i]
	}
	return t
}

// ARM=named: old, finished objects of 1,536 bytes that the frame starts to
// name after the full cycle, 100 other ones each round: old at the round's
// minor's start and on no list it read, so its end does not note them (S1b).
// A full cycle's end notes every named object as before, so the one minor after
// a full reads that round's 100; `over` counts the minors that scanned more
// than 64 KB for the age list.
@[noinline]
fn run_named(rounds int) {
	sh := shelf(100 * rounds)
	mut junk := int(scrub() & 1)
	gc_collect()
	mut held := unsafe { [100]&Blob{} }
	mut minors := 0
	mut over := 0
	mut age_max := u64(0)
	for r in 0 .. rounds {
		for i in 0 .. 100 {
			held[i] = sh.blobs[r * 100 + i]
		}
		m0 := vgc_minor_cycles_count()
		junk += churn_until_minor()
		if vgc_minor_cycles_count() == m0 + 1 {
			minors++
			_, _, _, ab := vgc_minor_last_scan()
			if ab > age_max {
				age_max = ab
			}
			if ab > 65536 {
				over++
			}
		}
		for i in 0 .. 100 {
			junk += int(held[i].id & 1)
		}
	}
	mut bad := 0
	for i in 0 .. 100 * rounds {
		if sh.blobs[i].id != u64(7000 + i) {
			bad++
		}
	}
	println('minor_cost named: rounds=${rounds} blob_bytes=${100 * sizeof(Blob)} junk=${junk} minors=${minors} over=${over} age_max=${age_max} cut=${vgc_young_age_cut_count()} bad=${bad}')
}

@[noinline]
fn store_small(mut h Holder, id u64) {
	h.a = leaf(id)
}

@[noinline]
fn store_big(mut table []&Leaf, at int, id u64) {
	table[at] = leaf(id)
}

fn main() {
	rounds := os.getenv_opt('ROUNDS') or { '24' }.int()
	n := os.getenv_opt('TABLE') or { '100000' }.int()
	big := os.getenv('ARM') == 'big'
	if os.getenv('ARM') == 'named' {
		run_named(rounds)
		return
	}
	// the table grows by pushes, as a document does while it is read in
	mut table := []&Leaf{}
	for i in 0 .. n {
		table << leaf(u64(i))
	}
	mut holders := []&Holder{len: rounds, init: &Holder{}}
	// the full cycle that makes the table, its leaves and the holders old
	gc_collect()
	mut junk := 0
	mut bad := 0
	mut minors := 0
	mut scan_max := u64(0)
	mut card_max := u64(0)
	mut age_max := u64(0)
	for r in 0 .. rounds {
		id := u64(5000000 + r)
		at := (r * 4099 + 17) % n
		if big {
			store_big(mut table, at, id)
		} else {
			store_small(mut holders[r], id)
		}
		m0 := vgc_minor_cycles_count()
		junk += churn_until_minor()
		if vgc_minor_cycles_count() == m0 + 1 {
			minors++
			_, cb, _, ab := vgc_minor_last_scan()
			if cb + ab > scan_max {
				scan_max = cb + ab
			}
			if cb > card_max {
				card_max = cb
			}
			if ab > age_max {
				age_max = ab
			}
		}
		// one more minor, so a leaf the first did not trace is swept and its
		// slot taken again before the read
		junk += churn_until_minor()
		got := if big { table[at] } else { holders[r].a }
		if !ok(got, id) {
			bad++
		}
	}
	for i in 0 .. n {
		if big && i % 4099 == 17 % 4099 {
			continue
		}
		if table[i].id != u64(i) && table[i].id < 5000000 {
			bad++
		}
	}
	arm := if big { 'big' } else { 'small' }
	println('minor_cost ${arm}: rounds=${rounds} table_bytes=${u64(n) * 8} junk=${junk} minors=${minors} card_max=${card_max} age_max=${age_max} scan_max=${scan_max} large_skipped=${vgc_young_large_skipped_count()} bad=${bad}')
}
