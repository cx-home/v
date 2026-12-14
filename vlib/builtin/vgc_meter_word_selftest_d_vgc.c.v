module builtin

// vgc_meter_word_selftest — white-box check that the collector's deferred-entry
// meter and the verifier's watch bounds are not roots
// (https://github.com/cx-home/v/issues/132).
//
// vgc_mtr_defer is a [2]u64 the deferred promotion pass adds to (the count and
// the bytes of the entries it keeps, cx-core-code#392 M0), zeroed only where
// the VGC_GCTRACE=2 line prints it: without the trace the byte tally grows for
// the life of the process, and past 4.3 GB it lies in the macOS arenas'
// address range (0x1_0000_0000-0x2_0000_0000). It is a fixed array, so cgen's
// vnoscan section (scalars only) does not hold it, and the data-segment root
// scan read it conservatively: whatever slot the tally named was kept. Under
// -d vgc_cm_verify the pass changes it between the cycle's stop-2 root scan
// and the verifier's, and the verifier counted the slot the new value named as
// an object the cycle missed (0x1910): 28 of 28 misses in four cx tests.
// vgc_cmv_watch_lo is the verifier's watch, set at a miss to the missed span's
// base, which is its first object's address. The three words now sit in
// vgc_scan_data_range's own list.
// vgc_perm_len is the permanent range's length, hi - lo, and vgc_wb_len the
// barrier gate's copy of it. With permanent spans in a low arena and in the
// high ones the length is itself a value inside the high arenas' addresses:
// scanned, the two words kept whatever object lay there, and a deferred
// promotion that widened the range between a cycle's root scan and the
// verifier's made the verifier count that object as missed (0x1910, one edge
// from a data word: cx's fused_stmt_scratch_test, 1 run in 8). Their
// neighbours vgc_perm_lo, vgc_perm_hi and vgc_wb_lo were out of the scan
// already (cx-home/v#15); the two lengths now are too.
//
// The check: a 4 MB noscan block is allocated in a frame of its own, its
// address written into each probe word in turn (the value saved and restored),
// the frame returns, a forced collection runs, and the live heap must have
// dropped the block. A control round with no word naming it first proves the
// block is otherwise unreachable. vgc_cmv_watch_hi stays 0, so the watch stays
// off in a verifier build.
//
// Driven by bench/parallel-alloc/vgc_meter_word_test.v (module main). Only
// compiled under -d vgc / -gc e (the `_d_vgc` filename suffix).
//
// Return codes: 0 = ok
//   1 = precondition: main thread not vgc-registered
//   2 = the control round kept the block (something else roots it)
//   3 = vgc_mtr_defer[1] naming the block kept it alive
//   4 = vgc_mtr_defer[0] naming the block kept it alive
//   5 = vgc_cmv_watch_lo naming the block kept it alive
//   6 = vgc_perm_len naming the block kept it alive
//   7 = vgc_wb_len naming the block kept it alive

const vgc_meter_word_block = 4 * 1024 * 1024

@[noinline]
fn vgc_meter_word_carve(which int) {
	p := unsafe { malloc_noscan(vgc_meter_word_block) }
	match which {
		1 { vgc_mtr_defer[1] = u64(p) }
		2 { vgc_mtr_defer[0] = u64(p) }
		3 { vgc_cmv_watch_lo = usize(p) }
		4 { vgc_perm_len = usize(p) }
		5 { vgc_wb_len = usize(p) }
		else {}
	}
}

// vgc_meter_word_live answers the live heap after one forced collection that
// follows a carve whose address only `which` names (0: nothing names it).
fn vgc_meter_word_live(which int) u64 {
	vgc_force_collect()
	vgc_meter_word_carve(which)
	vgc_force_collect()
	return C.vgc_atomic_load_u64(&vgc_heap.heap_live)
}

// vgc_meter_word_selftest returns 0 when no probe word roots the block it
// names, else the failed check's code (file header).
pub fn vgc_meter_word_selftest() u32 {
	if C.vgc_get_cache_idx() < 0 {
		return 1
	}
	d0 := vgc_mtr_defer[0]
	d1 := vgc_mtr_defer[1]
	wlo := vgc_cmv_watch_lo
	plen := vgc_perm_len
	wlen := vgc_wb_len
	defer {
		vgc_mtr_defer[0] = d0
		vgc_mtr_defer[1] = d1
		vgc_cmv_watch_lo = wlo
		vgc_perm_len = plen
		vgc_wb_len = wlen
	}
	half := u64(vgc_meter_word_block / 2)
	if vgc_meter_word_live(0) >= half {
		return 2
	}
	if vgc_meter_word_live(1) >= half {
		return 3
	}
	vgc_mtr_defer[1] = d1
	if vgc_meter_word_live(2) >= half {
		return 4
	}
	vgc_mtr_defer[0] = d0
	if vgc_meter_word_live(3) >= half {
		return 5
	}
	vgc_cmv_watch_lo = wlo
	// the two lengths: a stop's end stores the gate's length again
	// (vgc_wb_set), from vgc_perm_len in the permanent regime — both are put
	// back here and once more by the defer, and a last collection lets the
	// stop write the gate's own value
	if vgc_meter_word_live(4) >= half {
		return 6
	}
	vgc_perm_len = plen
	if vgc_meter_word_live(5) >= half {
		return 7
	}
	vgc_perm_len = plen
	vgc_wb_len = wlen
	vgc_force_collect()
	return 0
}
