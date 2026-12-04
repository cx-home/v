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
// TEETH=P (https://github.com/cx-home/v/issues/107 S4): the same move into a
// MARKED non-permanent Box that sits in a PERMANENT span's free slot. Keeper
// Boxes are allocated among fillers before vgc_set_permanent and promoted by
// one collection (the fillers dropped: their slots free); then K Boxes are
// taken from those free slots (in_perm=, vgc_test_in_perm_span), held live
// (marked by every cycle: black when the worker stores into them), and only
// after them the chain, the Holders and the Items (young). The worker moves
// each Item from its Holder into its Box (`h.f = nil`, then `b.item = w`: a
// barrier store into a black object of a permanent span, which dirties the
// span) and back. At the termination a dirty permanent span scans its
// permanent and MARKED objects (S4): the Box is marked, so its Item is kept.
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
	chain  &Link = unsafe { nil }
	boxes  []&Box
	pboxes []&Box
	keep   []&Box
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

// step_p moves item i between its Holder and its Box in a permanent span
@[noinline]
fn step_p(mut st State, i int) {
	mut h := unsafe { &Holder(voidptr(usize(st.keys[i] ^ key_mask))) }
	mut b := st.pboxes[i]
	w := h.f
	if w != unsafe { nil } {
		h.f = unsafe { nil }
		b.item = w
	} else if b.item != unsafe { nil } {
		h.f = b.item
		b.item = unsafe { nil }
	}
}

@[noinline]
fn steps(mut st State) {
	k := st.boxes.len
	perm := st.pboxes.len > 0
	mut i := 0
	for stdatomic.load_u64(&st.stop) == 0 {
		if perm {
			step_p(mut st, i)
		} else {
			step(mut st, i)
		}
		i = (i + 1) % k
		st.moves++
	}
}

// keepers_p allocates k keeper Boxes, each after 7 fillers of the same size
// class, before the epoch; the fillers are dropped on return
@[noinline]
fn keepers_p(k int) []&Box {
	mut keep := []&Box{cap: k}
	mut fill := []&Box{cap: k * 7}
	for i in 0 .. k * 8 {
		x := &Box{}
		if i % 8 == 7 {
			keep << x
		} else {
			fill << x
		}
	}
	return keep
}

@[noinline]
fn promote_p() {
	C.vgc_clear_caller_dead_stack()
	gc_collect()
	gc_collect()
}

// boxes_p takes k Boxes from the permanent spans' free slots (a Box that
// lands elsewhere is dropped), at most 64 k tries; answers how many landed
@[noinline]
fn boxes_p(mut st State, k int) int {
	mut n := 0
	for _ in 0 .. k * 64 {
		b := &Box{}
		if vgc_test_in_perm_span(b) {
			st.pboxes << b
			n++
			if n == k {
				break
			}
		}
	}
	return n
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
	// no vgc_set_permanent before the holders (arm P takes its epoch and
	// promotion before them): its promotion would make the holders and items
	// permanent (pre-marked at every cycle, never white), and this arm tests
	// nothing
	arm_p := os.getenv('TEETH') == 'P'
	mut st := &State{
		boxes: []&Box{len: k, init: unsafe { nil }}
	}
	if arm_p {
		st.keep = keepers_p(k)
		vgc_set_permanent()
		promote_p()
		got := boxes_p(mut st, k)
		ps, pf := vgc_test_perm_spans()
		println('teeth P perm_spans=${ps} perm_free=${pf} in_perm=${got} of ${k}')
		if got < k {
			println('teeth P: only ${got} of ${k} Boxes landed in permanent spans')
			exit(2)
		}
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
		} else if arm_p {
			it = st.pboxes[i].item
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
