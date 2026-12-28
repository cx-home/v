module builtin

// vgc_cache_word_selftest — white-box self-check that the counters of a thread's allocator record
// (VGC_Cache, live_delta to its end) are not roots. The root scan read the whole record as
// addresses: `cold` holds two bits a size class, and in a program of 1,000,000-item lists the bytes
// 11 22 00 20 01 were 0x120002211, inside a dropped 24 MB list. The list, and what the later
// collections added to it, stayed marked for the rest of the run, in about 1 run of 30.
// The check: a 4 MB pointer-free block is carved in a frame of its own and the address of its middle
// is written to one word of this thread's record; after a forced collection the block is gone. The
// middle, because the allocator may add to a counter in between.
// Codes: 0 ok; 1 no collector thread; 2 the control round kept the block; 3 a saved register did not
// keep it (the record is not scanned at all, or this check sees nothing); 4 a byte count kept it;
// 5 `cold` kept it.
// Driven by bench/parallel-alloc/vgc_cache_word_test.v.

const vgc_cache_word_block = 4 * 1024 * 1024

@[noinline]
fn vgc_cache_word_carve(word &u64) {
	p := unsafe { malloc_noscan(vgc_cache_word_block) }
	if word != unsafe { nil } {
		unsafe {
			*word = u64(p) + u64(vgc_cache_word_block / 2)
		}
	}
}

// vgc_cache_word_live answers the live heap after one forced collection that follows a carve
// whose address only `word` names (nil: nothing does). `word` is put back.
fn vgc_cache_word_live(word &u64) u64 {
	vgc_force_collect()
	was := if word == unsafe { nil } { u64(0) } else { unsafe { *word } }
	vgc_cache_word_carve(word)
	vgc_force_collect()
	live := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
	if word != unsafe { nil } {
		unsafe {
			*word = was
		}
	}
	return live
}

pub fn vgc_cache_word_selftest() u32 {
	idx := C.vgc_get_cache_idx()
	if idx < 0 {
		return 1
	}
	c := vgc_cache(idx)
	half := u64(vgc_cache_word_block / 2)
	if vgc_cache_word_live(unsafe { nil }) >= half {
		return 2
	}
	// a word before live_delta that stays scanned: the last saved register of this record, which
	// no stop of this thread's own collection writes
	if vgc_cache_word_live(unsafe { &u64(voidptr(&c.safe_regs[vgc_safe_spill_words - 1])) }) < half {
		return 3
	}
	if vgc_cache_word_live(unsafe { &u64(voidptr(&c.pool_lock_takes)) }) >= half {
		return 4
	}
	// the first whole word inside cold
	cw := (usize(voidptr(&c.cold[0])) + 7) & ~usize(7)
	if vgc_cache_word_live(unsafe { &u64(voidptr(cw)) }) >= half {
		return 5
	}
	return 0
}
