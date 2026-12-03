// teeth.v — https://github.com/cx-home/v/issues/107 S2's soundness arm: at the
// termination re-scan a span flagged only born has only its marked objects
// scanned. A middle's newborn is marked by the alloc-black hook and filled
// after it without a barrier, so its words are seen only through that scan:
// here a newborn Box holds the ONLY pointer to an old Item while the cycle
// marks. Run by ../vgc_stale_born_span_test.v, built with -d vgc_cm_verify
// (the termination re-marks the heap from zero and counts every object the
// concurrent mark missed) and VGC_CM=1.
//
// K Holders, each naming one Item, hang off the far end of a CHAIN_N-link
// chain (the markers reach them late in the middle); the worker finds each
// one through its own key in a C-allocated table the collector does not scan,
// so no root names the Tail and at most one Holder sits in its registers.
// While the main thread collects CYCLES times, the worker moves each Item from
// its Holder into a fresh Box (`h.f = nil`, then `&Box{item: w}`, filled with
// no barrier) and back. An Item whose Box was not scanned is reclaimed while
// the Box names it: `missed=` counts it, `bad=` reads it torn afterwards.
// The job-only knob -d vgc_s2_teeth skips every born-only span at the
// termination: missed > 0 there, else this arm tests nothing.
//
// Prints `teeth cycles= moves= bad= missed=`; exits 1 on bad > 0 or missed > 0.
module main

import os
import sync.stdatomic

fn C.vgc_clear_caller_dead_stack()

const key_mask = u64(0x5a5a_a5a5_5a5a_a5a5)

@[heap]
struct Item {
mut:
	id  u64
	pad [7]u64
}

@[heap]
struct Holder {
mut:
	f   &Item = unsafe { nil }
	pad [5]u64
}

@[heap]
struct Box {
mut:
	item &Item = unsafe { nil }
	pad  [5]u64
}

@[heap]
struct Tail {
mut:
	holders []&Holder
}

@[heap]
struct Link {
mut:
	next &Link = unsafe { nil }
	tail &Tail = unsafe { nil }
	pad  [14]u64
}

@[heap]
struct State {
mut:
	chain &Link = unsafe { nil }
	boxes []&Box
	keys  &u64 = unsafe { nil }
	stop  u64
	moves u64
}

fn item_ok(it &Item, i int) bool {
	if it == unsafe { nil } || it.id != u64(i) * 7919 {
		return false
	}
	for w in it.pad {
		if w != u64(i) {
			return false
		}
	}
	return true
}

// build hangs the holders off the chain's far end and fills the key table
@[noinline]
fn build(mut st State, k int, n int) {
	mut t := &Tail{}
	for i in 0 .. k {
		mut it := &Item{
			id: u64(i) * 7919
		}
		for w in 0 .. 7 {
			it.pad[w] = u64(i)
		}
		t.holders << &Holder{
			f: it
		}
	}
	mut l := &Link{
		tail: t
	}
	for _ in 0 .. n {
		l = &Link{
			next: l
		}
	}
	st.chain = l
	st.keys = unsafe { &u64(C.malloc(usize(k) * 8)) }
	for i in 0 .. k {
		unsafe {
			st.keys[i] = u64(usize(voidptr(t.holders[i]))) ^ key_mask
		}
	}
}

// step moves item i between its Holder and a fresh Box
@[noinline]
fn step(mut st State, i int) {
	mut h := unsafe { &Holder(voidptr(usize(st.keys[i] ^ key_mask))) }
	w := h.f
	if w != unsafe { nil } {
		h.f = unsafe { nil }
		st.boxes[i] = &Box{
			item: w
		}
	} else if st.boxes[i] != unsafe { nil } {
		h.f = st.boxes[i].item
		st.boxes[i] = unsafe { nil }
	}
}

@[noinline]
fn steps(mut st State) {
	k := st.boxes.len
	mut i := 0
	for stdatomic.load_u64(&st.stop) == 0 {
		step(mut st, i)
		i = (i + 1) % k
		st.moves++
	}
}

@[noinline]
fn work(mut st State) {
	C.vgc_clear_caller_dead_stack()
	steps(mut st)
}

fn main() {
	k := os.getenv_opt('K') or { '4096' }.int()
	n := os.getenv_opt('CHAIN_N') or { '400000' }.int()
	cycles := os.getenv_opt('CYCLES') or { '40' }.int()
	// no vgc_set_permanent: its promotion would make the holders and items
	// permanent (pre-marked at every cycle, never white), and this arm tests
	// nothing
	mut st := &State{
		boxes: []&Box{len: k, init: unsafe { nil }}
	}
	build(mut st, k, n)
	gc_collect()
	t := spawn work(mut st)
	for _ in 0 .. cycles {
		gc_collect()
	}
	stdatomic.store_u64(&st.stop, 1)
	t.wait()
	mut bad := 0
	for i in 0 .. k {
		h := unsafe { &Holder(voidptr(usize(st.keys[i] ^ key_mask))) }
		mut it := &Item(unsafe { nil })
		if h.f != unsafe { nil } {
			it = h.f
		} else if st.boxes[i] != unsafe { nil } {
			it = st.boxes[i].item
		}
		if !item_ok(it, i) {
			bad++
		}
	}
	missed := vgc_cm_verify_missed_count()
	println('teeth cycles=${cycles} moves=${st.moves} bad=${bad} missed=${missed}')
	if bad > 0 || missed > 0 {
		exit(1)
	}
}
