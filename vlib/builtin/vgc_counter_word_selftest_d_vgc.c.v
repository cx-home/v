module builtin

// vgc_counter_word_selftest — white-box self-check that the collector's own C counters are not
// roots (https://github.com/cx-home/v/issues/142). vgc_dsc (vgc_platform.h, cx-home/v#125 V1)
// counts the bytes a root scan read, the pages it asked about and the nanoseconds of a stop; it
// was a plain C static, so it lay in the scanned data segment, and its words are sums that grow
// through the arenas' address range (4.5e9 is 4.5 s of stops or 4.5 GB of scanned data). The scan
// that reads such a word also moves it: two root scans under one stop then name two different
// objects, and -d vgc_cm_verify reported the second one (and what it reaches, 1 to 6 objects) as
// missed by the cycle's mark, with no edge left for its blame pass (0x194a = 0x194b = 0).
// The check: a 4 MB pointer-free block is carved in a frame of its own and its address is written
// to counter 20 (unused by the collector); after a forced collection the block is gone, and the
// counters lie in a range the root scan leaves out (vgc_noscan_word).
// Codes: 0 ok; 1 no collector thread; 2 the control round kept the block; 3 the counter kept it;
// 4 / 5 the first / last counter is not in an excluded range.
// Driven by bench/parallel-alloc/vgc_counter_word_test.v.

const vgc_counter_word_block = 4 * 1024 * 1024

fn C.vgc_dsc_word(k int) &u64

@[noinline]
fn vgc_counter_word_carve(named bool) {
	p := unsafe { malloc_noscan(vgc_counter_word_block) }
	if named {
		C.vgc_dsc_addk(20, u64(p) - C.vgc_dsc_get(20))
	}
}

// vgc_counter_word_live answers the live heap after one forced collection that follows a carve
// whose address only counter 20 names (named) or nothing names.
fn vgc_counter_word_live(named bool) u64 {
	vgc_force_collect()
	vgc_counter_word_carve(named)
	vgc_force_collect()
	return C.vgc_atomic_load_u64(&vgc_heap.heap_live)
}

pub fn vgc_counter_word_selftest() u32 {
	if C.vgc_get_cache_idx() < 0 {
		return 1
	}
	defer {
		C.vgc_dsc_addk(20, u64(0) - C.vgc_dsc_get(20))
	}
	half := u64(vgc_counter_word_block / 2)
	if vgc_counter_word_live(false) >= half {
		return 2
	}
	if vgc_counter_word_live(true) >= half {
		return 3
	}
	if !vgc_noscan_word(usize(voidptr(C.vgc_dsc_word(0)))) {
		return 4
	}
	if !vgc_noscan_word(usize(voidptr(C.vgc_dsc_word(23)))) {
		return 5
	}
	return 0
}
