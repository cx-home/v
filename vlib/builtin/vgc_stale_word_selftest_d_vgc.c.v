module builtin

// vgc_stale_word_selftest — white-box check of the verifier's shadow of the
// permanent objects (https://github.com/cx-home/v/issues/132, the second
// cause; vgc_cmv_shadow_of doc in vgc_d_vgc.c.v).
//
// -d vgc_cm_verify re-marks the heap from zero at each cycle's mark end and
// counts what that mark reaches and the cycle's did not (0x1910). A permanent
// object is traced there whole, while a cycle reads it again only after a
// gated store or while its young bit is set. So a word of a permanent object
// that named no object when the collector last scanned it, and names one now
// because the heap carved an object at that address since, was followed by the
// verifier alone: cx's fused_stmt_scratch_test aborted on 10 such objects (the
// addresses of statement scratch the program had unmapped, kept in a permanent
// 288-byte object). The verifier now leaves a word that still equals its value
// at the holder's last scan and named no young object then.
//
// The check, on a holder of its own size class, held by a data word:
//   1. a 1 MB noscan block is carved and freed; its address goes into the
//      holder's word 0 as an integer (no barrier: it is not a pointer store);
//   2. vgc_set_permanent and forced collections until the holder is permanent
//      and its span has been re-scanned once more (the shadow holds the word);
//   3. blocks of the same size are carved, none kept, until one lies at that
//      address: an allocated, dead object the stale word names;
//   4. a forced collection: the verifier must count no miss (rc 3 before the
//      fix: it followed the stale word);
//   5. the teeth: the address of a fresh dead block is written into word 1
//      with no gate — C.memcpy; a V store into the holder, an integer's too,
//      is gated (vgc_wb_gate), the stop re-scans the holder and the cycle
//      marks the block itself — after the holder's last scan, and the next
//      collection's verifier must count it (rc 4: the shadow would hide a
//      real miss). The block's address may linger in a dead stack slot a
//      later frame leaves unwritten (a root: no miss); the stack below is
//      scrubbed, and the step is tried up to four times.
// In a build without -d vgc_cm_verify there is no verifier: rc 0 after step 3.
//
// Driven by bench/parallel-alloc/vgc_stale_word_test.v through the fixture
// bench/parallel-alloc/permanent/stale_word.v (built with -d vgc_cm_verify).
// Only compiled under -d vgc / -gc e (the `_d_vgc` filename suffix).
//
// Return codes: 0 = ok
//   1 = precondition: main thread not vgc-registered
//   2 = precondition: the holder did not become permanent in 8 collections
//   5 = precondition: no block came back at the freed address in 64 carves
//   6 = precondition: a miss was counted before the stale word named an object
//   3 = the verifier counted the object a stale word names
//   4 = the verifier did not count the object an unbarriered store names

const vgc_stale_word_block = 1024 * 1024

// the holder: 3,000 words, a size class few other objects share, so no other
// object's store dirties its span; `p` (never set) makes it a scanned object —
// a struct of integers alone is allocated noscan and no mark reads its words
struct VgcStaleHolder {
mut:
	p voidptr
	w [3000]usize
}

__global vgc_stale_word_hold = voidptr(unsafe { nil })

@[noinline]
fn vgc_stale_word_build() {
	h := &VgcStaleHolder{}
	vgc_stale_word_hold = voidptr(h)
}

// the block's address is left in the holder's word `slot` alone
@[noinline]
fn vgc_stale_word_carve_free(slot int) {
	p := unsafe { malloc_noscan(vgc_stale_word_block) }
	mut h := unsafe { &VgcStaleHolder(vgc_stale_word_hold) }
	h.w[slot] = usize(p)
	unsafe { free(p) }
}

// carves blocks, none kept, until one lies at the address in the holder's
// word 0; true when one does
@[noinline]
fn vgc_stale_word_recarve() bool {
	h := unsafe { &VgcStaleHolder(vgc_stale_word_hold) }
	for _ in 0 .. 64 {
		p := unsafe { malloc_noscan(vgc_stale_word_block) }
		if usize(p) == h.w[0] {
			return true
		}
	}
	return false
}

// a fresh block, not kept, its address left in the holder's word `slot` alone,
// by a store no gate covers (C.memcpy: the cgen gates a V store, file header)
@[noinline]
fn vgc_stale_word_carve_keep_word(slot int) {
	p := unsafe { malloc_noscan(vgc_stale_word_block) }
	v := usize(p)
	h := unsafe { &VgcStaleHolder(vgc_stale_word_hold) }
	dst := usize(voidptr(&h.w[0])) + usize(slot) * sizeof(usize)
	unsafe { C.memcpy(voidptr(dst), voidptr(&v), sizeof(usize)) }
}

// overwrites the dead frames below the caller (a block's address left there
// would be a root at the next collection)
@[noinline]
fn vgc_stale_word_scrub() usize {
	mut a := [1024]usize{}
	mut s := usize(0)
	for i in 0 .. 1024 {
		a[i] = usize(i)
		s += a[i]
	}
	return s
}

fn vgc_stale_word_is_perm() bool {
	$if vgc_concurrent ? {
		a := usize(vgc_stale_word_hold)
		span := vgc_find_span(voidptr(a))
		if span == unsafe { nil } || span.perm == 0 || span.perm_bits == unsafe { nil }
			|| span.elem_size == 0 {
			return false
		}
		idx := u32((a - span.base) / usize(span.elem_size))
		return idx < span.nelems && C.vgc_bitmap_get(span.perm_bits, idx) != 0
	}
	return false
}

// vgc_stale_word_selftest returns 0 when the verifier leaves a stale word of a
// permanent object and still counts an unbarriered store into it, else the
// failed check's code (file header).
pub fn vgc_stale_word_selftest() u32 {
	if C.vgc_get_cache_idx() < 0 {
		return 1
	}
	vgc_stale_word_build()
	vgc_stale_word_carve_free(0)
	vgc_set_permanent()
	mut perm := false
	for _ in 0 .. 8 {
		vgc_force_collect()
		if vgc_stale_word_is_perm() {
			perm = true
			break
		}
	}
	if !perm {
		return 2
	}
	// the promotion dirtied the holder's span: the next stops re-scan it
	vgc_force_collect()
	vgc_force_collect()
	m0 := vgc_cm_verify_missed_count()
	if !vgc_stale_word_recarve() {
		return 5
	}
	if vgc_cm_verify_missed_count() != m0 {
		return 6
	}
	vgc_force_collect()
	m1 := vgc_cm_verify_missed_count()
	$if vgc_cm_verify ? {
		if m1 != m0 {
			return 3
		}
		mut counted := false
		for slot in 1 .. 5 {
			vgc_stale_word_carve_keep_word(slot)
			vgc_stale_word_scrub()
			vgc_force_collect()
			if vgc_cm_verify_missed_count() != m1 {
				counted = true
				break
			}
		}
		if !counted {
			return 4
		}
	}
	return 0
}
