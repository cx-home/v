// perm_epoch2.v — a SECOND vgc_set_permanent epoch (cx-home/v#107 L3): the
// embedder's start-up epoch is taken and promoted (as cx's interpreter does),
// then the program bulk-loads ~MB=300 MB of small records and calls
// vgc_set_permanent again. The second promotion must take the loaded records
// into the generation, so the next full collection pre-marks them instead of
// tracing them. After the measured full every record takes a fresh young record through
// a field (a store into a permanent object): it must survive the collections.
// Prints one line:
//   first_mark_us=<full mark before the 2nd epoch> first_traced_kb=<marked - perm>
//   next_mark_us=<the full after the promotion> next_traced_kb=<marked - perm>
//   perm_kb=<generation> boot_bitmap_b / load_bitmap_b=<the permanent range's page
//   bitmap after each promotion: the second replaces the first> bad=<records not intact>
module main

import os

struct Rec {
mut:
	a &Rec = unsafe { nil }
	s string
	n int
}

@[noinline]
fn build(n int, tag string) []&Rec {
	mut xs := []&Rec{cap: n}
	for i in 0 .. n {
		xs << &Rec{
			s: '${tag}-${i:08}'
			n: i
		}
	}
	return xs
}

@[noinline]
fn scrub_stack() {
	mut pad := [65536]u8{}
	unsafe { C.memset(&pad[0], 0, 65536) }
	if pad[32768] != 0 {
		println('')
	}
}

@[noinline]
fn full() (u64, u64) {
	scrub_stack()
	gc_collect()
	m, marked, perm := vgc_last_full_probe()
	traced := if marked > perm { marked - perm } else { u64(0) }
	return m / 1000, traced / 1024
}

fn main() {
	mb := os.getenv_opt('MB') or { '300' }.int()
	// the start-up epoch: a small set, promoted at the next stop-the-world cycle
	boot := build(2000, 'boot')
	vgc_set_permanent()
	gc_collect()
	boot_pages := vgc_perm_pages_bytes()
	// the bulk load: a record (~48 B) + its string (~16-32 B) ~ 80 B per record
	n := mb * 1024 * 1024 / 80
	mut load := build(n, 'load')
	full()
	first_mark, first_traced := full()
	// the second epoch: the load is done
	vgc_set_permanent()
	gc_collect() // the promotion cycle
	full()
	next_mark, next_traced := full()
	// soundness: the only reference to each young record is stored into a
	// permanent one, then read back after collections
	for i in 0 .. load.len {
		load[i].a = &Rec{
			s: 'young-${i}'
			n: -i
		}
	}
	full()
	full()
	mut bad := 0
	for i, o in load {
		if o.n != i || o.a == unsafe { nil } || o.a.n != -i || o.a.s != 'young-${i}' {
			bad++
		}
	}
	for i, o in boot {
		if o.n != i {
			bad++
		}
	}
	_, _, perm := vgc_last_full_probe()
	println('first_mark_us=${first_mark} first_traced_kb=${first_traced} next_mark_us=${next_mark} next_traced_kb=${next_traced} perm_kb=${perm / 1024} boot_bitmap_b=${boot_pages} load_bitmap_b=${vgc_perm_pages_bytes()} bad=${bad} missed=${vgc_cm_verify_missed_count()}')
}
