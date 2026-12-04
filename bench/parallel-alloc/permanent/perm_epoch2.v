// perm_epoch2.v — a SECOND vgc_set_permanent epoch (cx-home/v#107 L3): the
// embedder's start-up epoch is taken and promoted (as cx's interpreter does),
// then the program bulk-loads ~MB=300 MB of small records and calls
// vgc_set_permanent again. The second promotion must take the loaded records
// into the generation, so the next full collection pre-marks them instead of
// tracing them. After the measured full every record takes a fresh young record through
// a field (a store into a permanent object): it must survive the collections.
// ARM (cx-home/v#115) says where the loaded array lives at the second epoch:
//   local    (default) a local of main: main's frame names its buffer for the
//            rest of the run, so the promotion leaves the buffer young for good
//            (cx-home/v#113's rule) and every full scans it whole
//   returned the loader takes the epoch and its promotion, then returns the
//            array in a heap holder: the frame that named the buffer is gone
//            before the next full, so a deferred promotion can take it
//   heap     the array is held by a heap object before the epoch: no stack word
//            names the buffer at the promotion
// Prints one line:
//   first_mark_us=<full mark before the 2nd epoch> first_traced_kb=<marked - perm>
//   a1_mark_us / a2_mark_us=<the first / second full after the promotion>
//   next_mark_us=<the measured full: the second after the promotion (local, heap),
//   the third (returned)> next_traced_kb=<marked - perm>
//   perm_kb=<generation> boot_bitmap_b / load_bitmap_b=<the permanent range's page
//   bitmap after each promotion: the second replaces the first>
//   deferred=<objects left young and still remembered (cx-home/v#115)>
//   deferred_promoted=<objects the deferred passes promoted> bad=<records not intact>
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

struct Holder {
mut:
	xs []&Rec
}

struct Before {
mut:
	mark   u64
	traced u64
}

// the returned arm's loader: the full before the epoch is read here, the epoch
// is taken and promoted while this frame names the buffer, then the array
// leaves in a heap holder
@[noinline]
fn load_then_epoch(n int, mut b Before) &Holder {
	xs := build(n, 'load')
	full()
	b.mark, b.traced = full()
	vgc_set_permanent()
	gc_collect() // the promotion cycle
	return &Holder{
		xs: xs
	}
}

@[noinline]
fn load_held(n int) &Holder {
	return &Holder{
		xs: build(n, 'load')
	}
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
	arm := os.getenv_opt('ARM') or { 'local' }
	// the start-up epoch: a small set, promoted at the next stop-the-world cycle
	boot := build(2000, 'boot')
	vgc_set_permanent()
	gc_collect()
	boot_pages := vgc_perm_pages_bytes()
	// the bulk load: a record (~48 B) + its string (~16-32 B) ~ 80 B per record
	n := mb * 1024 * 1024 / 80
	mut first_mark := u64(0)
	mut first_traced := u64(0)
	mut a1 := u64(0)
	mut a2 := u64(0)
	mut next_mark := u64(0)
	mut next_traced := u64(0)
	mut h := &Holder{}
	if arm == 'returned' {
		mut b := Before{}
		h = load_then_epoch(n, mut b)
		// the loader's frame is dead, but the next call's frame lies over it and
		// its slots left unwritten still hold the buffer's address: the stack
		// scan is conservative, so such a stale word names the buffer and the
		// deferred promotion waits for it to be overwritten (it retries at every
		// full). Zero the dead frames once, as a program's later calls would.
		scrub_stack()
		first_mark, first_traced = b.mark, b.traced
		a1, _ = full()
		a2, _ = full()
		next_mark, next_traced = full()
	} else if arm == 'heap' {
		h = load_held(n)
		full()
		first_mark, first_traced = full()
		vgc_set_permanent()
		gc_collect() // the promotion cycle
		a1, _ = full()
		next_mark, next_traced = full()
		a2 = next_mark
	} else {
		mut load := build(n, 'load')
		full()
		first_mark, first_traced = full()
		// the second epoch: the load is done
		vgc_set_permanent()
		gc_collect() // the promotion cycle
		a1, _ = full()
		next_mark, next_traced = full()
		a2 = next_mark
		h = &Holder{
			xs: load
		}
	}
	bad := check(h, boot)
	_, _, perm := vgc_last_full_probe()
	println('arm=${arm} first_mark_us=${first_mark} first_traced_kb=${first_traced} a1_mark_us=${a1} a2_mark_us=${a2} next_mark_us=${next_mark} next_traced_kb=${next_traced} perm_kb=${perm / 1024} boot_bitmap_b=${boot_pages} load_bitmap_b=${vgc_perm_pages_bytes()} deferred=${vgc_perm_deferred_len()} deferred_promoted=${vgc_perm_deferred_promoted()} bad=${bad} missed=${vgc_cm_verify_missed_count()}')
}

// soundness: the only reference to each young record is stored into a
// permanent one, then read back after collections
@[noinline]
fn check(h &Holder, boot []&Rec) int {
	mut load := unsafe { h.xs }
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
	return bad
}
