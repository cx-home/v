module builtin

// vgc_young_stale_word_selftest — white-box check of the verifier's shadow of
// the old objects under the young regime
// (https://github.com/cx-home/v/issues/150; vgc_cmv_shadow_of doc in
// vgc_d_vgc.c.v). The twin of vgc_stale_word_selftest, whose holder is a
// permanent object.
//
// A minor cycle keeps the old objects' marks and reads an old object again
// only through a card, the age list or the birth list, while -d vgc_cm_verify
// re-marks from zero and traces every object whole. So a word of an old object
// that named no object when a cycle last scanned its holder, and names one now
// because the heap carved an object at that address since, was followed by the
// verifier alone and counted as a miss: cx's def_load_scrub_test aborted on a
// source position (offset, line) of an old LazyDef, two integers that read as
// a nursery address.
//
// The check, on a holder of its own size class, held by a data word (VGC_YOUNG=1):
//   1. a 1 MB noscan block is carved and freed; its address goes into the
//      holder's word 0 as an integer;
//   2. two full cycles (the holder is old, its card cleared) and one minor
//      that finds no card on it;
//   3. blocks of the same size are carved, none kept, until one lies at that
//      address: an allocated, dead object the stale word names;
//   4. one minor: the verifier must count no miss (rc 3 before the fix);
//   5. the teeth: the address of a fresh dead block is written into word 1
//      with no gate — C.memcpy — after the holder's last scan, and the next
//      minor's verifier must count it (rc 4: the shadow would hide a real
//      miss). Up to four tries: the address may linger in a dead stack slot;
//   6. a slot's shadow goes with the slot: zero after vgc_free (rc 8) and after
//      the sweep freed it (rc 9), so a new occupant starts with none.
// The holder's address is kept complemented: a stack or data word naming it at
// a cycle's end would put it on the age list and the next minor would scan it.
// In a build without -d vgc_cm_verify there is no verifier: rc 0 after step 3.
//
// Driven by bench/parallel-alloc/vgc_young_stale_word_test.v through the
// fixture bench/parallel-alloc/young/stale_word.v (built with -d vgc_cm_verify).
//
// Return codes: 0 = ok
//   1 = precondition: main thread not vgc-registered
//   2 = precondition: the cycle of step 2 was not a minor (VGC_YOUNG=1 unset?)
//   5 = precondition: no block came back at the freed address in 64 carves
//   6 = precondition: a miss was counted before the stale word named an object
//   7 = precondition: the cycle of step 4 or 5 was not a minor
//   3 = the verifier counted the object a stale word names
//   4 = the verifier did not count the object an unbarriered store names
//   8 = an explicit free left the slot's shadow
//   9 = the sweep left a freed slot's shadow (or freed none of the slots)

struct VgcYoungStaleSmall {
mut:
	p voidptr
	w [40]usize
}

const vgc_young_stale_small_n = 256

__global vgc_young_stale_hold = voidptr(unsafe { nil })
__global vgc_young_stale_inv = usize(0)
// ~the freed block's address

// one collection as the pacer starts it — the trigger put under the live bytes
// (vgc_pace_due), the run of minors not closing: minor when the plan says so.
// The cycle sets its own next trigger.
@[noinline]
fn vgc_young_stale_minor() bool {
	n0 := vgc_minor_cycles
	vgc_run_close = false
	C.vgc_atomic_store_u64(&vgc_heap.next_gc, 0)
	C.vgc_clear_caller_dead_stack()
	ci := C.vgc_get_cache_idx()
	unsafe {
		C.vgc_clear_dead_stack(vgc_cache(ci).stack_limit_lo, vgc_cache(ci).stack_limit_hi)
		C.vgc_run_gc_spilled(&vgc_cache(ci).stack_lo, &vgc_cache(ci).stack_hi,
			&vgc_cache(ci).spill_hi, vgc_cache(ci).stack_base)
		C.vgc_clear_dead_stack(vgc_cache(ci).stack_limit_lo, vgc_cache(ci).stack_limit_hi)
	}
	return vgc_minor_cycles == n0 + 1
}

@[noinline]
fn vgc_young_stale_build() {
	h := &VgcStaleHolder{}
	vgc_young_stale_hold = voidptr(h)
}

@[noinline]
fn vgc_young_stale_carve_free() {
	p := unsafe { malloc_noscan(vgc_stale_word_block) }
	mut h := unsafe { &VgcStaleHolder(vgc_young_stale_hold) }
	h.w[0] = usize(p)
	vgc_young_stale_inv = ~usize(p)
	unsafe { free(p) }
}

@[noinline]
fn vgc_young_stale_recarve() bool {
	for _ in 0 .. 64 {
		p := unsafe { malloc_noscan(vgc_stale_word_block) }
		if ~usize(p) == vgc_young_stale_inv {
			return true
		}
	}
	return false
}

@[noinline]
fn vgc_young_stale_keep_word(slot int) {
	p := unsafe { malloc_noscan(vgc_stale_word_block) }
	v := usize(p)
	h := unsafe { &VgcStaleHolder(vgc_young_stale_hold) }
	dst := usize(voidptr(&h.w[0])) + usize(slot) * sizeof(usize)
	unsafe { C.memcpy(voidptr(dst), voidptr(&v), sizeof(usize)) }
}

// the shadow of word 0 of the small holder at `a` (0 with no shadow)
fn vgc_young_stale_small_shadow(a usize) usize {
	span := vgc_find_span(voidptr(a))
	if span == unsafe { nil } {
		return 0
	}
	sh := vgc_cmv_shadow_of(span, a + sizeof(usize), false)
	return if sh == unsafe { nil } { usize(0) } else { unsafe { *sh } }
}

// step 6: small holders, every one kept by `rows` (a scanned buffer) and each
// with an odd integer in its word 0 (no address: the shadow holds it as read)
@[noinline]
fn vgc_young_stale_small_build(rows &usize) {
	for i in 0 .. vgc_young_stale_small_n {
		mut s := &VgcYoungStaleSmall{}
		s.w[0] = 77
		unsafe {
			rows[i] = usize(voidptr(s))
		}
		vgc_wb_store(voidptr(rows))
	}
}

@[noinline]
fn vgc_young_stale_forget() u32 {
	n := usize(vgc_young_stale_small_n)
	rows := unsafe { &usize(vcalloc(isize(n * sizeof(usize)))) }
	vgc_young_stale_hold = voidptr(rows)
	vgc_young_stale_small_build(rows)
	vgc_force_collect()
	a := unsafe { rows[1] }
	if vgc_young_stale_small_shadow(a) != 77 {
		return 8 // no shadow after a full cycle's own scan
	}
	unsafe {
		rows[1] = 0
	}
	vgc_free(voidptr(a))
	if vgc_young_stale_small_shadow(a) != 0 {
		return 8
	}
	// every second one from the third on is dropped: its complement is kept,
	// its span stays in use through its neighbours
	for i := 2; i < vgc_young_stale_small_n; i += 2 {
		unsafe {
			rows[i] = ~rows[i]
		}
	}
	vgc_force_collect()
	mut swept := 0
	for i := 2; i < vgc_young_stale_small_n; i += 2 {
		b := ~unsafe { rows[i] }
		if vgc_is_allocated(voidptr(b)) & 1 != 0 {
			continue // its span is resident in the thread's cache: not swept
		}
		swept++
		if vgc_young_stale_small_shadow(b) != 0 {
			return 9
		}
	}
	return if swept == 0 { u32(9) } else { u32(0) }
}

// vgc_young_stale_word_selftest returns the failed check's code (file header)
// and the words the re-mark of step 4 left.
pub fn vgc_young_stale_word_selftest() (u32, u64) {
	if C.vgc_get_cache_idx() < 0 {
		return 1, 0
	}
	vgc_young_stale_build()
	vgc_young_stale_carve_free()
	vgc_force_collect()
	vgc_force_collect()
	if !vgc_young_stale_minor() {
		return 2, 0
	}
	m0 := vgc_cm_verify_missed_count()
	if !vgc_young_stale_recarve() {
		return 5, 0
	}
	vgc_stale_word_scrub()
	if vgc_cm_verify_missed_count() != m0 {
		return 6, 0
	}
	if !vgc_young_stale_minor() {
		return 7, 0
	}
	$if vgc_cm_verify ? {
		left := vgc_cmv_stale
		m1 := vgc_cm_verify_missed_count()
		if m1 != m0 {
			return 3, left
		}
		mut counted := false
		for slot in 1 .. 5 {
			vgc_young_stale_keep_word(slot)
			vgc_stale_word_scrub()
			if !vgc_young_stale_minor() {
				return 7, left
			}
			if vgc_cm_verify_missed_count() != m1 {
				counted = true
				break
			}
		}
		if !counted {
			return 4, left
		}
		return vgc_young_stale_forget(), left
	}
	return 0, 0
}
