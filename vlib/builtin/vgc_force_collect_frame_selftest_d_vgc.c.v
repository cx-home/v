module builtin

// vgc_force_collect_frame_selftest — white-box check that an explicit
// collection keeps nothing a returned call left at the depth of the
// collection's own entry frame (cx-home/v#102).
//
// gc_collect and vgc_force_collect zero the dead stack below them before the
// collection's frames are laid (cx-home/v#51, vgc_clear_dead_stack), but the
// entry function's OWN frame is laid before that clear runs: a slot it reserves
// and writes only later still holds what a returned call put at that depth, and
// the conservative scan of the collecting thread's stack reads it as a root.
// Without -d vgc_concurrent (a plain `v` build: pref adds that define only for
// an explicit `-gc e` / `-gc vgc`) vgc_force_collect's frame is 0x40 bytes and
// its slot fp-0x10 is first written after vgc_run_gc_spilled returns (clang
// -O0, macOS arm64): vgc_const_word_test's and vgc_slab_word_test's control
// rounds read 2 there — the carve's `p`, a sibling call at the same depth —
// (-d vgc_rootdiag: root=stack frame=builtin__vgc_force_collect fp_off=16).
// vgc_dead_stack_test kept its plant one frame down for the same reason.
//
// The check: a 4 MB noscan block is allocated in a frame of its own that also
// writes the block's address over its frame and 256 bytes below, the frame
// returns, and the caller collects from the same depth — through vgc_force_collect, then
// (a second plant) through gc_collect. The live heap must have dropped the
// block each time. Any slot the entry frames reserve at that depth reads the
// block's address unless the collection zeroed it first.
//
// Driven by bench/parallel-alloc/vgc_force_collect_frame_test.v (module main).
// Only compiled under -d vgc / -gc e (the `_d_vgc` filename suffix).
//
// Return codes: 0 = ok
//   1 = precondition: main thread not vgc-registered
//   2 = vgc_force_collect kept the block a returned frame named
//   3 = gc_collect kept the block a returned frame named

const vgc_fcf_block = 4 * 1024 * 1024

const vgc_fcf_words = 32

// vgc_fcf_spray writes v over 256 bytes of its own frame (w1-w3 are v: the
// copies the caller keeps in its frame's top slots)
@[noinline]
fn vgc_fcf_spray(v u64, w1 u64, w2 u64, w3 u64) {
	if w1 != v || w2 != v || w3 != v {
		return
	}
	mut a := [32]u64{}
	for i in 0 .. vgc_fcf_words {
		a[i] = v
	}
}

// vgc_fcf_plant carves the block, keeps its address in the four slots under
// its frame record (one of them is where vgc_const_word_carve keeps its `p`)
// and sprays it over the 256 bytes below: every slot a later frame at this
// depth could reserve names it.
@[noinline]
fn vgc_fcf_plant() {
	p := u64(unsafe { malloc_noscan(vgc_fcf_block) })
	p1 := p
	p2 := p
	p3 := p
	vgc_fcf_spray(p, p1, p2, p3)
}

// vgc_fcf_grown answers how far the live heap grew across a plant and an
// explicit collection made from the plant's own depth (which: 0
// vgc_force_collect, 1 gc_collect).
@[noinline]
fn vgc_fcf_grown(which int) u64 {
	vgc_force_collect()
	before := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
	vgc_fcf_plant()
	if which == 0 {
		vgc_force_collect()
	} else {
		gc_collect()
	}
	after := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
	return if after > before { after - before } else { u64(0) }
}

// vgc_force_collect_frame_selftest returns 0 when neither explicit collection
// keeps the block a returned frame at its depth named, else the failed
// check's code (file header).
pub fn vgc_force_collect_frame_selftest() u32 {
	if C.vgc_get_cache_idx() < 0 {
		return 1
	}
	half := u64(vgc_fcf_block / 2)
	if vgc_fcf_grown(0) >= half {
		return 2
	}
	if vgc_fcf_grown(1) >= half {
		return 3
	}
	return 0
}
