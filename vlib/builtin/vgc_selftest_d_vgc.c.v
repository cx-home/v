module builtin

// vgc_residual4_selftest — deterministic, self-contained white-box self-check for the
// two load-bearing fixes to the multi-threaded-churn allocator bug (vgc_malloc returning
// NULL under heavy concurrent alloc/free -> `&T{}` null -> caller null-deref). It lives
// inside module builtin so it can reach the private span allocator + the mcache-protection
// pass; it is driven by bench/parallel-alloc/vgc_residual4_test.v (a module-main test —
// an in-builtin _test.v that references vgc symbols trips a `v test` double-compile of
// builtin). NOT @[markused]: no ordinary program calls it, so -skip-unused prunes it from
// production binaries; the test runner references it so it survives there. Only compiled
// under -d vgc / -gc e (the `_d_vgc` filename suffix). Returns 0 on success, else the id
// of the first failed check.
pub fn vgc_residual4_selftest() u32 {
	// ── Bug C ── vgc_span_alloc_obj's two-pass scan must cover the START byte's LOW
	// bits. The wrap pass used to re-apply the free_index start_bit offset to the start
	// byte, so a span with a free LOW slot but a high free_index (the fill-then-stale-
	// cross-thread-free state) reported "full" -> nil. Single-byte-bitmap spans hit it
	// whenever free_index == nelems.
	mut s := VGC_Span{
		base:      usize(0x100000)
		npages:    1
		elem_size: 16
		nelems:    4
		in_use:    true
	}
	s.alloc_bits = unsafe { &s.alloc_buf[0] }
	s.alloc_buf[0] = u8(0b00001101) // slots 0,2,3 allocated; slot 1 FREE
	s.alloc_count = 3
	s.free_index = 4 // past the free low slot
	p := unsafe { vgc_span_alloc_obj(mut s) }
	if p != unsafe { voidptr(s.base + usize(1) * usize(s.elem_size)) } {
		return 1 // pre-fix: returns nil (scan skipped bits [0,4) in both passes)
	}
	if s.alloc_count != 4 {
		return 2
	}
	// A genuinely full single-byte span must still report nil (no false positive).
	mut f := VGC_Span{
		base:      usize(0x200000)
		npages:    1
		elem_size: 16
		nelems:    4
		in_use:    true
	}
	f.alloc_bits = unsafe { &f.alloc_buf[0] }
	f.alloc_buf[0] = u8(0b00001111)
	f.alloc_count = 4
	f.free_index = 4
	if unsafe { vgc_span_alloc_obj(mut f) } != unsafe { nil } {
		return 3
	}

	// ── Bug B ── vgc_protect_cached_spans must stamp every mcache-RESIDENT span's
	// sweep_gen with the current gc_cycle so this cycle's sweep skips it (else an empty
	// cached span is reclaimed + zeroed by vgc_put_free_span while a suspended owner
	// still references it -> nelems=0 -> nil -> null-deref). A span NOT in any cache
	// must be left alone (so genuinely-dead spans still reclaim).
	idx := C.vgc_get_cache_idx()
	if idx < 0 {
		return 4 // self-check thread must be vgc-registered
	}
	// No allocation happens between vgc_span_alloc and vgc_put_free_span below, and
	// vgc_span_alloc never triggers a collection, so single-threaded no real GC fires
	// in this window to race our scratch spans — no collector-pin needed.
	class_idx := u8(C.vgc_size_class(u32(64)))
	sc := int(class_idx) * 2 // scan variant
	np := u32(C.vgc_get_class_npages(int(class_idx)))
	mut span := vgc_span_alloc(np)
	if span == unsafe { nil } {
		return 5
	}
	unsafe { vgc_span_init(mut span, class_idx, false) }
	old_gen := u32(vgc_heap.gc_cycle)
	span.alloc_count = 0 // empty -> reclaim-eligible
	span.sweep_gen = old_gen - 1 // stale -> WOULD be reclaimed without the stamp
	// install in THIS thread's mcache slot (save + restore; no allocation in the window)
	saved_slot := unsafe { vgc_cache(idx).alloc[sc] }
	unsafe {
		vgc_cache(idx).alloc[sc] = vgc_cache_span_id(span)
	}
	vgc_protect_cached_spans()
	stamped := span.sweep_gen
	unsafe {
		vgc_cache(idx).alloc[sc] = saved_slot
	}
	mut rc := u32(0)
	if stamped != u32(vgc_heap.gc_cycle) {
		rc = 6 // resident span was NOT protected (pre-fix)
	}
	// negative control: a span referenced by no cache slot must NOT be stamped
	mut span2 := vgc_span_alloc(np)
	if span2 != unsafe { nil } {
		unsafe { vgc_span_init(mut span2, class_idx, false) }
		span2.sweep_gen = old_gen - 7
		vgc_protect_cached_spans()
		if rc == 0 && span2.sweep_gen != old_gen - 7 {
			rc = 7
		}
		unsafe { vgc_put_free_span(mut span2) }
	}
	unsafe { vgc_put_free_span(mut span) }
	return rc
}

// vgc_rtmem_compensation_stats — white-box readings for
// bench/parallel-alloc/vgc_monotone_retention_test.v (RTMEM-1): the page-map
// slots vgc_pool_compensate has visited so far, the collection count, and the
// pages the arenas have carved now. Same posture as vgc_residual4_selftest: no
// ordinary program calls it, so -skip-unused prunes it.
pub fn vgc_rtmem_compensation_stats() (u64, u64, u64) {
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	scanned := vgc_compensate_scanned
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	mut pages := u64(0)
	for i in 0 .. vgc_heap.narenas {
		pages += u64(vgc_heap.arenas[i].used / vgc_page_size)
	}
	return scanned, vgc_heap.gc_cycle, pages
}

// vgc_pool_aged_selftest — white-box check of vgc_pool_push_aged for
// bench/parallel-alloc/vgc_pool_push_aged_test.v (cx-home/v#11). On one
// otherwise unused hot chain (npages 8191, saved and restored around the run,
// under free_spans_lock, gc_cycle pinned at 100) it files `n` descriptors in
// the churn shape of pi-digits: each round a plain push (this cycle's span),
// an aged push of the previous cycle's gen, and one of an old-enough gen. It
// answers (rc, ns): rc 0 when the chain then reads, head to tail, as the
// trim needs it — the young spans (cyc - gen < vgc_pool_trim_age) in
// non-increasing gen order, then only old-enough spans, prev/next and the
// tail consistent and every span on it; ns is the filing time alone.
// vgc_pool_aged_selftest_steps answers the walk steps the last
// vgc_pool_aged_selftest run took (cx-home/v#54).
pub fn vgc_pool_aged_selftest_steps() u64 {
	return vgc_pool_aged_steps
}

pub fn vgc_pool_aged_selftest(n int) (u32, u64) {
	np := u32(8191)
	descs := unsafe { &VGC_Span(C.calloc(usize(n), sizeof(VGC_Span))) }
	if descs == unsafe { nil } {
		return 1, 0
	}
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	saved_head := vgc_heap.free_spans[np]
	saved_tail := vgc_heap.free_spans_tail[np]
	saved_mark0 := vgc_heap.free_spans_aged_mark[int(np) * 2]
	saved_mark1 := vgc_heap.free_spans_aged_mark[int(np) * 2 + 1]
	saved_bytes := vgc_heap.pool_bytes
	saved_cycle := vgc_heap.gc_cycle
	saved_k := vgc_pool_kind_save(np)
	vgc_heap.free_spans[np] = unsafe { nil }
	vgc_heap.free_spans_tail[np] = unsafe { nil }
	vgc_heap.free_spans_aged_mark[int(np) * 2] = unsafe { nil }
	vgc_heap.free_spans_aged_mark[int(np) * 2 + 1] = unsafe { nil }
	vgc_pool_kind_clear(np)
	vgc_heap.gc_cycle = 100
	cyc := u32(100)
	vgc_pool_aged_steps = 0
	t0 := C.vgc_now_ns()
	for i in 0 .. n {
		mut d := unsafe { &descs[i] }
		d.npages = np
		match i % 4 {
			0 { vgc_pool_push(mut d) }
			1 { vgc_pool_push_aged(mut d, cyc - 1) }
			2 { vgc_pool_push_aged(mut d, cyc) }
			else { vgc_pool_push_aged(mut d, cyc - 2 - u32(i % 5)) }
		}
	}
	elapsed := C.vgc_now_ns() - t0
	mut rc := u32(0)
	mut seen := 0
	mut prev := unsafe { &VGC_Span(nil) }
	mut last_young_gen := cyc
	mut in_old := false
	mut s := vgc_heap.free_spans[np]
	for s != unsafe { nil } {
		if voidptr(s.prev) != voidptr(prev) {
			rc = 2
			break
		}
		young := cyc - s.pool_gen < vgc_pool_trim_age
		if young {
			if in_old {
				rc = 3 // a young span tailward of an old-enough one: the trim stops short
				break
			}
			if s.pool_gen > last_young_gen {
				rc = 4 // young spans out of age order
				break
			}
			last_young_gen = s.pool_gen
		} else {
			in_old = true
		}
		seen++
		prev = s
		s = s.next
	}
	if rc == 0 && voidptr(vgc_heap.free_spans_tail[np]) != voidptr(prev) {
		rc = 5
	}
	if rc == 0 && seen != n {
		rc = 6
	}
	// cx-home/v#108: the plain kind's own list holds every span once, links
	// consistent, its tail the last, and the old-enough spans after the young
	if rc == 0 {
		ki := vgc_pool_kind_row(vgc_kind_plain, false) * 8193 + int(np)
		mut kseen := 0
		mut kprev := unsafe { &VGC_Span(nil) }
		mut kin_old := false
		mut k := unsafe { &VGC_Span(vgc_pool_kind_head[ki]) }
		for k != unsafe { nil } && kseen <= n {
			if voidptr(k.kprev) != voidptr(kprev) {
				rc = 7
				break
			}
			if cyc - k.pool_gen < vgc_pool_trim_age {
				if kin_old {
					rc = 8
					break
				}
			} else {
				kin_old = true
			}
			kseen++
			kprev = k
			k = k.knext
		}
		if rc == 0 && (kseen != n || vgc_pool_kind_tail[ki] != voidptr(kprev)) {
			rc = 9
		}
	}
	vgc_heap.free_spans[np] = saved_head
	vgc_heap.free_spans_tail[np] = saved_tail
	vgc_heap.free_spans_aged_mark[int(np) * 2] = saved_mark0
	vgc_heap.free_spans_aged_mark[int(np) * 2 + 1] = saved_mark1
	vgc_heap.pool_bytes = saved_bytes
	vgc_heap.gc_cycle = saved_cycle
	vgc_pool_kind_restore(np, saved_k)
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	unsafe { C.free(descs) }
	return rc, elapsed
}

// vgc_inflight_selftest — cx-home/v#37: a span IN FLIGHT to its owner — popped
// from central.partial, or fresh from the pool, and not yet stored into the
// owner's mcache slot (the line after vgc_central_get_span returns in
// vgc_cache_get_span) — is referenced by nothing the collector reads. The
// acquisition stamp (sweep_gen = gc_cycle) covered exactly one sweep, so an
// owner off-CPU across a whole cycle (a 4-vCPU runner, 25 runnable threads, a
// forced cycle every 2 ms) came back to a span the next sweep had RELINKED
// onto central.partial (a partial span: a second thread popped it, the owner
// filled it, the second thread's vgc_span_alloc_obj answered nil — the
// walks-forced 'malloc_noscan(0x10) V panic: memory allocation failure') or
// RECYCLED to the pool (a fresh span: its pages handed out twice — the bad=1
// checksum mismatches). This drives exactly that window on the calling
// thread, with no load lottery: the span is held in a local across two
// collections and must still be off every list and in use afterwards. The
// in-flight claim bit (VGC_Span.inflight) is what keeps it so. Driven by
// bench/parallel-alloc/vgc_inflight_span_test.v. Returns 0, else the id of the
// first failed check (1-4, 7 = setup preconditions).
pub fn vgc_inflight_selftest() u32 {
	idx := C.vgc_get_cache_idx()
	if idx < 0 {
		return 1 // the calling thread must be vgc-registered
	}
	class_idx := u8(C.vgc_size_class(u32(24)))
	sc := int(class_idx) * 2 + 1 // noscan variant: the fixture's dying class
	np := u32(C.vgc_get_class_npages(int(class_idx)))
	mut rc := u32(0)
	// (a) a PARTIAL span: one object carved, listed on central.partial the way
	// the sweep lists it, popped as vgc_cache_get_span pops it, and held here
	// — not in any mcache slot — across two collections.
	mut s := vgc_span_alloc(np)
	if s == unsafe { nil } {
		return 2
	}
	unsafe { vgc_span_init(mut s, class_idx, true) }
	p := unsafe { vgc_span_alloc_obj(mut s) }
	if p == unsafe { nil } {
		return 3
	}
	vgc_inflight_keep = usize(p) // a data-segment root: the object stays live
	central := unsafe { &vgc_heap.central[sc] }
	C.vgc_mutex_lock(&central.lock)
	unsafe {
		s.next = central.partial
		s.prev = nil
		if s.next != nil {
			s.next.prev = s
		}
		vgc_heap.central[sc].partial = s
		s.on_central = 1
	}
	C.vgc_mutex_unlock(&central.lock)
	got := vgc_central_get_span(sc)
	if unsafe { voidptr(got) } != unsafe { voidptr(s) } {
		return 4 // another thread took it: no verdict
	}
	gc_collect()
	gc_collect()
	if s.on_central != 0 {
		rc = 5 // relinked while in flight (3b3fd54ba1: the second sweep)
	} else if !s.in_use {
		rc = 6 // recycled while in flight
	}
	if rc == 0 {
		// the owner's side of the hand-over, as vgc_cache_get_span does it:
		// the slot store, then the stamp and the claim bit released
		saved := unsafe { vgc_cache(idx).alloc[sc] }
		unsafe {
			vgc_cache(idx).alloc[sc] = vgc_cache_span_id(s)
		}
		vgc_span_release_acquisition(s)
		unsafe {
			vgc_cache(idx).alloc[sc] = saved
		}
	}
	vgc_inflight_keep = 0
	// (b) a FRESH span (alloc_count 0) held across two collections.
	mut f := vgc_span_alloc(np)
	if f == unsafe { nil } {
		return 7
	}
	unsafe { vgc_span_init(mut f, class_idx, true) }
	gc_collect()
	gc_collect()
	if !f.in_use {
		if rc == 0 {
			rc = 8 // recycled while in flight (3b3fd54ba1: the second sweep)
		}
	} else {
		vgc_span_release_acquisition(f)
		C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
		unsafe { vgc_put_free_span(mut f) }
		C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	}
	return rc
}

// vgc_mark_backoff_selftest — cx-home/v#52: the marker plan's back-off
// (vgc_mark_adapt) must end. It counted down only on parallel cycles, so a
// probe halved to ONE marker never ran another parallel cycle and stayed on
// one marker for the rest of the process (the stores-mt driver at eight
// threads in three runs of five: 570 ms against 220). The adapt function is
// driven with synthetic cycles of the concurrent kind on the calling thread
// (the caller runs no collection meanwhile) and every global it touches is
// restored. Driven by bench/parallel-alloc/vgc_mark_backoff_test.v. Returns 0,
// else the id of the first failed check.
pub fn vgc_mark_backoff_selftest() u32 {
	$if !vgc_concurrent ? {
		return 0
	} $else {
		s_ncur := vgc_mark_nworkers_cur
		s_last := vgc_mark_last_ns
		s_r1 := vgc_mark_rate1
		s_r1cm := vgc_mark_rate1_cm
		s_tgt := vgc_mark_n_target
		s_bo := vgc_mark_backoff
		s_lost := vgc_mark_lost_rate
		s_lostcm := vgc_mark_lost_cm
		s_cm := vgc_cm_this_cycle
		mut rc := u32(0)
		kb := u64(20000) // marked = 20000 KB less a byte: kb = marked / 1024 + 1
		marked := (kb - 1) * 1024
		vgc_cm_this_cycle = true
		// (1) a two-marker probe at 160 ns/KB against a 145 baseline loses:
		// one marker, a 32-cycle back-off
		vgc_mark_rate1_cm = 145
		vgc_mark_n_target = 0
		vgc_mark_backoff = 0
		vgc_mark_lost_rate = 0
		vgc_mark_nworkers_cur = 2
		vgc_mark_last_ns = 160 * kb
		vgc_mark_adapt(marked)
		if vgc_mark_n_target != 1 || vgc_mark_backoff != 32 {
			rc = 1
		}
		// (2) the one-marker cycles of the back-off read 290 ns/KB: the
		// baseline passes the probe's rate within a few cycles and the
		// back-off ends (the probe won after all)
		if rc == 0 {
			vgc_mark_nworkers_cur = 1
			vgc_mark_last_ns = 290 * kb
			mut ended := 0
			for i in 0 .. 8 {
				vgc_mark_adapt(marked)
				if vgc_mark_n_target == 0 && vgc_mark_backoff == 0 {
					ended = i + 1
					break
				}
			}
			if ended == 0 {
				rc = 2
			}
		}
		// (3) a probe that truly lost (the one-marker rate stays at the
		// baseline): the back-off still ends after its 32 cycles, not never
		if rc == 0 {
			vgc_mark_rate1_cm = 145
			vgc_mark_n_target = 0
			vgc_mark_backoff = 0
			vgc_mark_nworkers_cur = 2
			vgc_mark_last_ns = 160 * kb
			vgc_mark_adapt(marked)
			vgc_mark_nworkers_cur = 1
			vgc_mark_last_ns = 145 * kb
			for _ in 0 .. 31 {
				vgc_mark_adapt(marked)
			}
			if vgc_mark_n_target != 1 || vgc_mark_backoff != 1 {
				rc = 3 // ended early on a probe that lost, or counted no cycle
			} else {
				vgc_mark_adapt(marked)
				if vgc_mark_n_target != 0 || vgc_mark_backoff != 0 {
					rc = 4 // the 32nd one-marker cycle did not end it
				}
			}
		}
		vgc_mark_nworkers_cur = s_ncur
		vgc_mark_last_ns = s_last
		vgc_mark_rate1 = s_r1
		vgc_mark_rate1_cm = s_r1cm
		vgc_mark_n_target = s_tgt
		vgc_mark_backoff = s_bo
		vgc_mark_lost_rate = s_lost
		vgc_mark_lost_cm = s_lostcm
		vgc_cm_this_cycle = s_cm
		return rc
	}
}

// vgc_mark_cpu_plan_selftest — cx-home/v#55: a one-marker mark the box slowed
// down (5 ms of wall, 0.5 ms of the collecting thread's CPU) plans on its CPU
// time, so the next cycle stays on one marker; a mark whose CPU matches its
// wall (a large single process) still reaches the pool; a parallel mark keeps
// its n x wall estimate. Globals restored. Driven by
// bench/parallel-alloc/vgc_mark_cpu_plan_test.v. 0, else the failed check.
pub fn vgc_mark_cpu_plan_selftest() u32 {
	s_ncur := vgc_mark_nworkers_cur
	s_work := vgc_mark_last_work_ns
	s_cpu := vgc_mark_last_cpu_ns
	mut rc := u32(0)
	ms := u64(1000000)
	vgc_mark_nworkers_cur = 1
	vgc_mark_last_work_ns = 5 * ms
	vgc_mark_work_from_cpu_at(1000, 0, 1000 + ms / 2, 0)
	if vgc_mark_last_work_ns != ms / 2 {
		rc = 1
	}
	if rc == 0 {
		// the waits the cycle spun are not work
		vgc_mark_last_work_ns = 5 * ms
		vgc_mark_work_from_cpu_at(1000, 0, 1000 + 3 * ms, 2 * ms)
		if vgc_mark_last_work_ns != ms {
			rc = 2
		}
	}
	if rc == 0 {
		// CPU close to wall: the wall stays the estimate
		vgc_mark_last_work_ns = 5 * ms
		vgc_mark_work_from_cpu_at(1000, 0, 1000 + 6 * ms, 0)
		if vgc_mark_last_work_ns != 5 * ms {
			rc = 3
		}
	}
	if rc == 0 {
		// a parallel mark is untouched
		vgc_mark_nworkers_cur = 4
		vgc_mark_last_work_ns = 8 * ms
		vgc_mark_work_from_cpu_at(1000, 0, 1000 + ms / 2, 0)
		if vgc_mark_last_work_ns != 8 * ms {
			rc = 4
		}
	}
	vgc_mark_nworkers_cur = s_ncur
	vgc_mark_last_work_ns = s_work
	vgc_mark_last_cpu_ns = s_cpu
	return rc
}

// vgc_arena_owner_selftest — cx-examples#403. A new span comes off the tail of
// an arena no other live thread carves (vgc_arena_pick), on a table of four
// 64-page arenas: one thread carves first fit; a live thread's arena is passed
// over and a free one claimed (the claimer's previous arena released); an
// exited thread's arena is claimed; only another live thread's tail left maps
// a new arena below the ceiling and is carved at it; the rule off is first fit;
// an owner that carved none of its tail in this completed cycle or the last
// holds it no more (cases 10-15).
// Driven by bench/parallel-alloc/vgc_arena_owner_test.v. 0 = ok; n = the case.
__global vgc_arena_selftest_exited = int(0)

fn vgc_arena_selftest_live(o int) bool {
	return o >= 1 && o <= 4 && o != vgc_arena_selftest_exited
}

pub fn vgc_arena_owner_selftest() u32 {
	sz := usize(64) * vgc_page_size
	vgc_arena_selftest_exited = 0
	mut t := [4]VGC_Arena{}
	for i in 0 .. 4 {
		t[i].base = usize(i + 1) * sz
		t[i].size = sz
	}
	pg := usize(vgc_page_size)
	// one thread (owner 1 or none everywhere): first fit, as before
	t[0].used = sz
	if vgc_arena_pick(pg, 1, 4, &t[0], 1024, vgc_arena_selftest_live, 10, vgc_kind_plain) != 1
		|| t[1].owner != 1 {
		return 1
	}
	// thread 2 (live) passes over thread 1's arena 1 and claims arena 2
	if vgc_arena_pick(pg, 2, 4, &t[0], 1024, vgc_arena_selftest_live, 10, vgc_kind_plain) != 2
		|| t[2].owner != 2 {
		return 2
	}
	// thread 2's next carve stays in its own arena even with arena 1 first
	if vgc_arena_pick(pg, 2, 4, &t[0], 1024, vgc_arena_selftest_live, 10, vgc_kind_plain) != 2 {
		return 3
	}
	// thread 2 claims arena 3 once arena 2 is full, releasing arena 2
	t[2].used = sz
	if vgc_arena_pick(pg, 2, 4, &t[0], 1024, vgc_arena_selftest_live, 10, vgc_kind_plain) != 3
		|| t[3].owner != 2 || t[2].owner != 0 {
		return 4
	}
	// thread 1 exits; thread 3 claims its arena 1
	vgc_arena_selftest_exited = 1
	if vgc_arena_pick(pg, 3, 4, &t[0], 1024, vgc_arena_selftest_live, 10, vgc_kind_plain) != 1
		|| t[1].owner != 3 {
		return 5
	}
	// thread 4: every tail left is a live thread's (1: thread 3, 3: thread 2) — map a new arena
	if vgc_arena_pick(pg, 4, 4, &t[0], 1024, vgc_arena_selftest_live, 10, vgc_kind_plain) != -1 {
		return 6
	}
	// ... unless the table is at the ceiling: the first tail with room
	if vgc_arena_pick(pg, 4, 4, &t[0], 5, vgc_arena_selftest_live, 10, vgc_kind_plain) != 1
		|| t[1].owner != 3 {
		return 7
	}
	// the rule off (me 0): first fit across owners
	if vgc_arena_pick(pg, 0, 4, &t[0], 1024, vgc_arena_selftest_live, 10, vgc_kind_plain) != 1 {
		return 8
	}
	// a request no tail holds
	if vgc_arena_pick(sz + pg, 0, 4, &t[0], 1024, vgc_arena_selftest_live, 10, vgc_kind_plain) != -1 {
		return 9
	}
	// an owner holds its tail only while it carves (vgc_arena_owner_cycles = 1):
	// thread 1 carved arena 0 at start-up (cycle 0) and waits; thread 2 works
	mut u := [2]VGC_Arena{}
	for i in 0 .. 2 {
		u[i].base = usize(i + 1) * sz
		u[i].size = sz
	}
	vgc_arena_selftest_exited = 0
	u[0].owner = 1
	u[0].used = pg
	u[0].carve_cycle = 0
	u[1].owner = 2
	u[1].used = sz
	u[1].carve_cycle = 1
	// in the next cycle thread 1's carve is the last cycle's: a new arena
	if vgc_arena_pick(pg, 2, 2, &u[0], 1024, vgc_arena_selftest_live, 1, vgc_kind_plain) != -1
		|| u[0].owner != 1 {
		return 10
	}
	// a cycle later thread 1 carves no more: thread 2 claims arena 0
	if vgc_arena_pick(pg, 2, 2, &u[0], 1024, vgc_arena_selftest_live, 2, vgc_kind_plain) != 0
		|| u[0].owner != 2 || u[0].carve_cycle != 2 || u[1].owner != 0 {
		return 11
	}
	// thread 1 wakes in the same cycle: thread 2 carved there now
	if vgc_arena_pick(pg, 1, 2, &u[0], 1024, vgc_arena_selftest_live, 2, vgc_kind_plain) != -1
		|| u[0].owner != 2 {
		return 12
	}
	// thread 2's own carve keeps it: carving at cycle 5 holds it through cycle 6
	if vgc_arena_pick(pg, 2, 2, &u[0], 1024, vgc_arena_selftest_live, 5, vgc_kind_plain) != 0
		|| u[0].carve_cycle != 5 {
		return 13
	}
	if vgc_arena_pick(pg, 1, 2, &u[0], 1024, vgc_arena_selftest_live, 6, vgc_kind_plain) != -1 {
		return 14
	}
	// the rule off (me 0) is first fit and stamps no carve
	if vgc_arena_pick(pg, 0, 2, &u[0], 1024, vgc_arena_selftest_live, 9, vgc_kind_plain) != 0
		|| u[0].carve_cycle != 5 {
		return 15
	}
	return 0
}

// vgc_mark_wide_selftest — cx-examples#403. A stop that holds more mutators
// than the configured markers fields one marker per CPU the box leaves free, up
// to one per held mutator plus the collector and at most vgc_max_markers; a
// busy box (0 free), a stop of few mutators and a box of few CPUs keep the
// configured count. Driven by bench/parallel-alloc/vgc_mark_wide_test.v.
// 0 = ok; n = the failed case.
pub fn vgc_mark_wide_selftest() u32 {
	// 28 parses on 28 free CPUs: 28 markers, not the configured 8
	if vgc_mark_wide_total(8, 28, 28, u64(8192) * 1024 * 1024) != 28 {
		return 1
	}
	// one per held mutator plus the collector
	if vgc_mark_wide_total(8, 12, 28, u64(8192) * 1024 * 1024) != 13 {
		return 2
	}
	// the box's other load takes CPUs away
	if vgc_mark_wide_total(8, 28, 20, u64(8192) * 1024 * 1024) != 20 {
		return 3
	}
	// a busy box, or under the line: the configured count
	if vgc_mark_wide_total(8, 28, 0, u64(8192) * 1024 * 1024) != 8 {
		return 4
	}
	// a stop of four mutators keeps eight
	if vgc_mark_wide_total(8, 4, 28, u64(8192) * 1024 * 1024) != 8 {
		return 5
	}
	// never past vgc_max_markers
	if vgc_mark_wide_total(8, 100, 128, u64(8192) * 1024 * 1024) != vgc_max_markers {
		return 6
	}
	// the per-worker sums hold every marker
	if vgc_walk_sum_len < vgc_max_markers * 16 {
		return 7
	}
	// cx-private#1923: the widening is bounded by the marked set, one marker per
	// vgc_mark_wide_per_marker (64 MB) of it. json-codec 1 MB at k=56 marks
	// 170-511 MB per cycle and fielded 28 markers from 56 held parses: a 10 ms mark
	// of 28 threads, each mostly idle on an emptied grey set, read k=56's CPU per
	// unit 12,400 us against 9,100 with the configured eight at the same wall
	// (0.64-0.70 s). 28 xlsx parses' 8 GB still widens to the free CPUs.
	mb := u64(1024) * 1024
	if vgc_mark_plan_count(8, 80 * u64(1000) * 1000, u64(1000) * 1000, 56, 28, true, 0, 263 * mb, true) != 8 {
		return 8
	}
	if vgc_mark_plan_count(8, 80 * u64(1000) * 1000, u64(1000) * 1000, 56, 28, true, 0, 1024 * mb, true) != 16 {
		return 9
	}
	if vgc_mark_plan_count(8, 800 * u64(1000) * 1000, u64(1000) * 1000, 28, 28, true, 0, 8192 * mb, true) != 28 {
		return 10
	}
	return 0
}

// vgc_one_hot_pool_selftest checks the marker plan of a hot one-thread stop
// (https://github.com/cx-home/v/issues/125, vgc_one_hot_pool doc; bench/parallel-alloc/
// vgc_one_hot_pool_rule_test.v): 0 = ok, else the number of the first failed case. The numbers
// are the store's journal append row on pbm1: one held thread, 4 MB marked, a 600 us mark
// against the pool's 5 ms line (under half of it: the weigh stays shut).
pub fn vgc_one_hot_pool_selftest() u32 {
	us := u64(1000)
	line := 5000 * us
	mb := u64(1024 * 1024)
	// 1: hot, the weigh shut, eight free CPUs on a quiet box: the free CPUs, and the row's
	// 592 us mark fields four markers
	if vgc_stop_weighs(592 * us, line, 1) || vgc_stop_hot_cpus(true, 0, false, 8) != 8
		|| vgc_mark_plan_hot_count(8, 592 * us, line, 1, 8, true, 0, 4 * mb, false, true, false) != 4 {
		return 1
	}
	// 2: not hot (a one-thread program whose collections are cheap): no CPU, one marker
	if vgc_stop_hot_cpus(false, 0, false, 8) != 0
		|| vgc_mark_plan_hot_count(8, 592 * us, line, 1, 0, true, 0, 4 * mb, false, false, false) != 1 {
		return 2
	}
	// 3: hot on a busy box: no CPU, one marker
	if vgc_stop_hot_cpus(true, 0, true, 8) != 0
		|| vgc_mark_plan_hot_count(8, 592 * us, line, 1, 0, true, 0, 4 * mb, false, true, false) != 1 {
		return 3
	}
	// 4: the free CPUs bound the count: three free, three markers; one free, one marker
	if vgc_mark_plan_hot_count(8, 592 * us, line, 1, 3, true, 0, 4 * mb, false, true, false) != 3
		|| vgc_mark_plan_hot_count(8, 592 * us, line, 1, 1, true, 0, 4 * mb, false, true, false) != 1 {
		return 4
	}
	// 5: the back-off's target does not cut a hot stop's count; a stop that is not hot keeps
	// the target, as before
	if vgc_mark_plan_hot_count(8, 592 * us, line, 1, 8, true, 1, 4 * mb, false, true, false) != 4
		|| vgc_mark_plan_hot_count(8, 592 * us, line, 1, 8, true, 2, 4 * mb, false, false, true) != 2 {
		return 5
	}
	// 6: a stop paced as several is unchanged, hot or not (the readings vgc_mark_held_selftest takes)
	big := vgc_headroom_floor_lo * 2
	ms := u64(1000) * 1000
	if vgc_mark_plan_hot_count(8, 1300 * us, ms, 20, 28, true, 0, big, true, true, true) != 5
		|| vgc_mark_plan_hot_count(8, 1300 * us, ms, 20, 28, true, 2, big, true, true, true) != 2 {
		return 6
	}
	// 7: hot is the switch AND paced as one AND the lift's state
	if !vgc_one_hot_stop(true, true, true) || vgc_one_hot_stop(false, true, true)
		|| vgc_one_hot_stop(true, false, true) || vgc_one_hot_stop(true, true, false) {
		return 7
	}
	// 8: a hot stop whose weigh opened (its work reached half the line) plans at least as a
	// weighed one-thread stop does (cx-core-code#324): 12 ms four markers, 30 ms six
	if vgc_mark_plan_hot_count(8, 12000 * us, line, 1, 8, true, 0, 4 * mb, false, true, true) != 4
		|| vgc_mark_plan_hot_count(8, 30000 * us, line, 1, 8, true, 0, 4 * mb, false, true, true) != 6 {
		return 8
	}
	// 9: the configured count bounds the count: two configured, two markers; one, one
	if vgc_mark_plan_hot_count(2, 592 * us, line, 1, 8, true, 1, 4 * mb, false, true, false) != 2
		|| vgc_mark_plan_hot_count(1, 592 * us, line, 1, 8, true, 0, 4 * mb, false, true, false) != 1 {
		return 9
	}
	// 10: a weighed stop keeps its weighed CPUs, hot or not
	if vgc_stop_hot_cpus(true, 6, true, 8) != 6 || vgc_stop_hot_cpus(false, 6, false, 8) != 6 {
		return 10
	}
	// 11 (G1a): one marker for every vgc_hot_marker_slice_ns (150 us) of one-marker work, the
	// nearest whole number: the https://github.com/cx-home/v/issues/124 walk's 139 us mark
	// stays on one marker
	if vgc_mark_plan_hot_count(8, 139 * us, line, 1, 8, true, 0, 4 * mb, false, true, false) != 1
		|| vgc_mark_plan_hot_count(8, 224 * us, line, 1, 8, true, 0, 4 * mb, false, true, false) != 1 {
		return 11
	}
	// 12 (G1a): two from 225 us, three from 375
	if vgc_mark_plan_hot_count(8, 225 * us, line, 1, 8, true, 0, 4 * mb, false, true, false) != 2
		|| vgc_mark_plan_hot_count(8, 374 * us, line, 1, 8, true, 0, 4 * mb, false, true, false) != 2
		|| vgc_mark_plan_hot_count(8, 375 * us, line, 1, 8, true, 0, 4 * mb, false, true, false) != 3 {
		return 12
	}
	// 13 (G1a): four is the cap: 592 us four, 900 us four
	if vgc_hot_markers(592 * us, 8, 8) != 4 || vgc_hot_markers(900 * us, 8, 8) != 4
		|| vgc_mark_plan_hot_count(8, 900 * us, line, 1, 8, true, 0, 4 * mb, false, true, false) != 4 {
		return 13
	}
	// 14 (G1a): the slice is 150 us
	if vgc_hot_marker_slice_ns != 150 * us {
		return 14
	}
	// 15: a hot stop the weigh left shut plans at least as the stop did before the pool (the
	// plan with no free CPU): on a busy box a 12 ms mark keeps its one marker per line of
	// work (two), and line 0 (VGC_MARK_PAR_MIN_US=0) keeps the configured count —
	// vgc_mark_balance_test's forced cycles read one marker for two and for four at load 14
	// on dev1, the first forced cycle after a lifted start
	if vgc_mark_plan_count(8, 12000 * us, line, 1, 0, true, 0, 4 * mb, false) != 2
		|| vgc_mark_plan_hot_count(8, 12000 * us, line, 1, 0, true, 0, 4 * mb, false, true, false) != 2
		|| vgc_mark_plan_hot_count(4, 12000 * us, 0, 1, 0, true, 0, 4 * mb, false, true, false) != 4 {
		return 15
	}
	// 16: the mark after a hot stop's pool reads its work as one marker would have run it.
	// The cheap child of vgc_one_hot_pool_test on pbm1: lifted by its start-up, its first
	// concurrent mark ran on the hot rule's four markers (986 us of wall, recorded as
	// 3,808 us) before any one-marker concurrent mark had set that kind's rate, so the plan
	// read the recorded work, 3,808 us x 2 reached the 5 ms line, the weigh opened and the
	// stop kept the weighed floor of four for the whole run (22 of 24 collections, a
	// collection every 77 ms; with VGC_ONE_HOT_POOL=0 26 of 26 on one marker, a 1.8 ms
	// mark). After a pool the hot rule fielded, a kind with no rate of its own reads the
	// other kind's (604 ns per KB x 2,774 KB = 1.68 ms: the weigh stays shut)
	if vgc_hot_rate1(0, 604, 0, true) != 604 || vgc_hot_rate1(0, 0, 650, true) != 650
		|| vgc_hot_rate1(0, 604, 0, false) != 0 || vgc_hot_rate1(700, 604, 700, true) != 700 {
		return 16
	}
	raw := 3808 * us
	w16 := vgc_mark_plan_work(raw, 4, vgc_hot_rate1(0, 604, 0, true), 2774 * 1024, line)
	if !vgc_stop_weighs(raw, line, 1) || vgc_stop_weighs(w16, line, 1) || w16 >= 1700 * us
		|| vgc_mark_plan_work(raw, 4, vgc_hot_rate1(0, 604, 0, false), 2774 * 1024, line) != raw {
		return 16
	}
	return 0
}

// vgc_mark_held_selftest — cx-home/v#62. A stop that holds many mutators
// engages the mark pool on both sides of the pool's line (1 ms of the previous
// mark's work), a quarter of the held mutators and at least four, at most the
// free CPUs; a small heap (its work times the held mutators under the line), a
// busy box and a one-mutator program plan as before. template-render on 20
// mutators ran two cycles in three of its 1.3 ms marks on one marker while the
// 20 waited. A marked set under the several-thread floor plans as the head did
// (a server's small marks). Driven by bench/parallel-alloc/vgc_mark_held_test.v. 0 = ok;
// n = the failed case.
pub fn vgc_mark_held_selftest() u32 {
	ms := u64(1000) * 1000
	us := u64(1000)
	// a marked set over the several-thread floor (the batch rows' 5-14 MB)
	big := vgc_headroom_floor_lo * 2
	// a marked set the widening fields every free CPU for (cx-private#1923: one marker per 64 MB)
	huge := u64(8192) * 1024 * 1024
	// 20 held, a 1.3 ms mark (over the line), 28 free CPUs: five markers, not one
	if vgc_mark_plan_count(8, 1300 * us, ms, 20, 28, true, 0, big, true) != 5 {
		return 1
	}
	// 20 held, a 0.5 ms mark (under the line): the same five
	if vgc_mark_plan_count(8, 500 * us, ms, 20, 28, true, 0, big, true) != 5 {
		return 2
	}
	// 16 held: four; 28 held: seven
	if vgc_mark_plan_count(8, 1300 * us, ms, 16, 28, true, 0, big, true) != 4
		|| vgc_mark_plan_count(8, 1300 * us, ms, 28, 28, true, 0, big, true) != 7 {
		return 3
	}
	// a small heap: 30 us of work times 20 held is under the line, the stop
	// does not weigh (free 0) and the mark stays on one marker
	if vgc_stop_weighs(30 * us, ms, 20) || vgc_mark_plan_count(8, 30 * us, ms, 20, 0, true, 0, big, true) != 1 {
		return 4
	}
	// the stop weighs once the work times the held mutators reaches the line; one held
	// thread weighs as two (https://github.com/cx-home/cx-core-code/issues/324, case 19)
	if !vgc_stop_weighs(50 * us, ms, 20) || !vgc_stop_weighs(5 * ms, ms, 1)
		|| vgc_stop_weighs(400 * us, ms, 1) {
		return 5
	}
	// one mutator (free 0): one marker per ms of work, as before
	if vgc_mark_plan_count(8, 3 * ms, ms, 1, 0, true, 0, big, true) != 3
		|| vgc_mark_plan_count(8, 1300 * us, ms, 1, 0, true, 0, big, true) != 1 {
		return 6
	}
	// a busy box (free 0) with 20 held: one marker for a 1.3 ms mark, as before
	if vgc_mark_plan_count(8, 1300 * us, ms, 20, 0, true, 0, big, true) != 1 {
		return 7
	}
	// the free CPUs bound the floor: three free, three markers
	if vgc_mark_plan_count(8, 1300 * us, ms, 20, 3, true, 0, big, true) != 3 {
		return 8
	}
	// a long mark keeps one marker per ms: 10 ms on 20 held, ten markers
	if vgc_mark_plan_count(8, 10 * ms, ms, 20, 28, true, 0, huge, true) != 10
		|| vgc_mark_plan_count(8, 10 * ms, ms, 20, 28, true, 0, big, true) != 8 {
		return 9
	}
	// the back-off's target still caps the plan
	if vgc_mark_plan_count(8, 1300 * us, ms, 20, 28, true, 2, big, true) != 2 {
		return 10
	}
	// VGC_MARK_PAR_MIN_US=0 (line 0): the configured count, widened by the held
	if vgc_mark_plan_count(8, 0, 0, 20, 28, true, 0, huge, true) != 21
		|| vgc_mark_plan_count(8, 0, 0, 20, 28, true, 0, big, true) != 8
		|| vgc_mark_plan_count(8, 0, 0, 20, 28, false, 0, big, true) != 8 {
		return 11
	}
	// a configured single marker stays single
	if vgc_mark_plan_count(1, 10 * ms, ms, 20, 28, true, 0, big, true) != 1 {
		return 12
	}
	// cx-home/v#62: a marked set under the several-thread floor (a server's sub-MB mark)
	// plans as the head did UNDER the line: four markers at most (cx-home/v#56's
	// floor) — not a quarter of the held mutators. hello-http k=28 held ~29 threads
	// over ~60 us marks, so the quarter fielded seven markers where four did, and
	// every stop grew and woke them (misc-epic-62/-65/-66)
	small := vgc_headroom_floor_lo / 5
	if vgc_mark_plan_count(8, 60 * us, ms, 29, 28, true, 0, small, true) != 4
		|| vgc_mark_plan_count(8, 60 * us, ms, 29, 3, true, 0, small, true) != 3
		|| vgc_mark_plan_count(8, 60 * us, ms, 29, 0, true, 0, small, true) != 1 {
		return 13
	}
	// https://github.com/cx-home/cx-core-code/issues/297: OVER the line the held floor
	// holds at any marked size (vgc_mark_held_over_line): 20 held, a 1.3 ms mark of a
	// sub-4 MB set, five markers — one per ms of work (the head's plan) is one marker
	// while the held cores idle (fannkuch-redux 11 [par 28]: one marker on 424 of 880
	// stops, stack scan + mark 2.4 ms against 0.97 ms on four); and the back-off's
	// target does not take it under the floor. VGC_MARK_HELD_OVER_LINE=0: as the head.
	saved_over := vgc_mark_held_over_line
	vgc_mark_held_over_line = true
	over_on := vgc_mark_plan_count(8, 1300 * us, ms, 20, 28, true, 0, small, true)
	over_target := vgc_mark_plan_count(8, 1300 * us, ms, 20, 28, true, 2, small, true)
	vgc_mark_held_over_line = false
	over_off := vgc_mark_plan_count(8, 1300 * us, ms, 20, 28, true, 0, small, true)
	vgc_mark_held_over_line = saved_over
	if over_on != 5 || over_target != 5 || over_off != 1 {
		return 16
	}
	// at the floor the quarter holds: 28 held, a 60 us mark, seven
	if vgc_mark_plan_count(8, 60 * us, ms, 28, 28, true, 0, vgc_headroom_floor_lo, true) != 7 {
		return 14
	}
	// a cycle paced as one thread does not take the quarter over the floor: a server
	// whose 3-4 MB marked set crosses 4 MB (87 held at http-json-echo k=28) gets four
	// markers under the line, not 21 (misc-epic-70).
	// https://github.com/cx-home/cx-core-code/issues/324: and the same four OVER the
	// line (it was one per ms: one marker for a 1.3 ms mark) — misc-epic-70 measured
	// the quarter's 21 markers against four, never one against four, and one marker
	// just over the line beside four just under it is the trap case 21 states.
	if vgc_mark_plan_count(8, 60 * us, ms, 87, 28, true, 0, big, false) != 4
		|| vgc_mark_plan_count(8, 1300 * us, ms, 87, 28, true, 0, big, false) != 4
		|| vgc_mark_plan_count(8, 1300 * us, ms, 87, 28, true, 0, huge, true) != 21 {
		return 15
	}
	// https://github.com/cx-home/cx-private/issues/2040: a stop that holds more mutators
	// than the free CPUs (every free core is a held mutator's) keeps its markers through
	// the back-off — up to the plan before the target, never past it. json-codec 1 MB
	// [par 56] on dev2 (28 cores, 58 held, 380-410 MB marked) marked each stop on two
	// markers (the target of a lost probe from the start-up's small cycles, 32 cycles
	// long: the whole run) — 56-69 ms of mark per stop, 12 stops, while the held cores
	// idled. 20 held on 28 free still takes the target (case 10).
	mb := u64(1024) * 1024
	if vgc_mark_plan_count(8, 60 * ms, ms, 58, 28, true, 2, 380 * mb, true) != 8
		|| vgc_mark_plan_count(8, 60 * ms, ms, 58, 28, true, 0, 380 * mb, true) != 8 {
		return 17
	}
	// the floor bounds it: 30 held on 28 free over a 5 ms mark — the quarter (7)
	if vgc_mark_plan_count(8, 5 * ms, ms, 30, 28, true, 2, big, true) != 7 {
		return 18
	}
	// https://github.com/cx-home/cx-core-code/issues/324: a stop that holds ONE program
	// thread plans as a stop that holds two. The lone thread waits out its own mark
	// as a second one would, and cx runs the same program both ways: a built
	// executable on the main thread alone, the plain run on a second thread its main
	// thread waits for. Held one, the plan gave the built executable one marker for
	// its 1.9-2.05 ms mark until a mark crossed 2 ms (63-155 collections, about a
	// million rows of w26 gen), where the plain run took the under-the-line floor from
	// its early marks and stayed parallel: gen 1M 2,181-2,193 ms against 2,130-2,135
	// (pbm1, release 1e648c2b7), 2,141-2,152 with a second marker; the plain run on
	// one marker (VGC_MARK_WORKERS=1) 2,197-2,207. A one-paced stop (several false),
	// a marked set over the floor, a free box (the weighed stop is offered 8 CPUs):
	// the same count for one held thread as for two at every step of a growing mark.
	for w in [u64(300), 400, 600, 900, 1200, 1900] {
		work := w * us
		free1 := if vgc_stop_weighs(work, ms, 1) { 8 } else { 0 }
		free2 := if vgc_stop_weighs(work, ms, 2) { 8 } else { 0 }
		if vgc_mark_plan_count(8, work, ms, 1, free1, true, 0, big, false) != vgc_mark_plan_count(8,
			work, ms, 2, free2, true, 0, big, false) {
			return 19
		}
	}
	// a 600 us mark on one held thread: the under-the-line floor, four markers; a
	// 400 us one (twice it is under the line) and a busy box (free 0): one
	free600 := if vgc_stop_weighs(600 * us, ms, 1) { 8 } else { 0 }
	free400 := if vgc_stop_weighs(400 * us, ms, 1) { 8 } else { 0 }
	if vgc_mark_plan_count(8, 600 * us, ms, 1, free600, true, 0, big, false) != 4
		|| vgc_mark_plan_count(8, 400 * us, ms, 1, free400, true, 0, big, false) != 1
		|| vgc_mark_plan_count(8, 600 * us, ms, 1, 0, true, 0, big, false) != 1 {
		return 20
	}
	// https://github.com/cx-home/cx-core-code/issues/324: a stop that weighs its work
	// (free CPUs) and is paced as one thread keeps the under-the-line floor on BOTH
	// sides of the line, as cx-home/v#62 gave a stop paced as several. The floor held
	// only under the line: 600 us of work fielded four markers and 1.9 ms one. cx's
	// built w26 (pbm1-n324m1, release 3977a22a8 on the collector of case 19): gc 4
	// marked 627 us on one marker, gc 5 344 us on four — recorded 4 x 344 = 1,376 us,
	// over the line, under two — and gc 6 to the end (155 of 156 collections of 2M
	// rows) ran one marker on a 1.6-1.9 ms mark; the plain run's four-marker mark
	// took 518 us (2,072 us, two lines) and it kept two to four: gen 1M built 2,177-
	// 2,199 ms against 2,131-2,133, 1.0215. Four markers on every collection
	// (VGC_MARK_PAR_MIN_US=500 as a stand-in, pbm1-n324gz): 2,093-2,096 ms at 2.25 s
	// of CPU against 2.17 s on one marker.
	// one held thread, four free CPUs, 11 MB marked, paced as one:
	m11 := u64(11) * 1024 * 1024
	if vgc_mark_plan_count(8, 1376 * us, ms, 1, 4, true, 0, m11, false) != 4
		|| vgc_mark_plan_count(8, 1900 * us, ms, 1, 4, true, 0, m11, false) != 4 {
		return 21
	}
	// the count never drops as the work grows from 600 us to 8 ms, and from four
	// lines up it is one marker per line as before (5 ms: five, 8 ms: the eight)
	mut last := 0
	for w in [u64(600), 999, 1000, 1376, 1900, 2072, 3000, 3999, 4000, 5000, 8000] {
		n := vgc_mark_plan_count(8, w * us, ms, 1, 4, true, 0, m11, false)
		if n < last || n < 4 {
			return 22
		}
		last = n
	}
	if vgc_mark_plan_count(8, 5 * ms, ms, 1, 4, true, 0, m11, false) != 5
		|| vgc_mark_plan_count(8, 8 * ms, ms, 1, 4, true, 0, m11, false) != 8 {
		return 22
	}
	// three free CPUs: three; a stop that does not weigh (free 0: a busy box, or work
	// under half the line on one thread) plans as before — one per ms over the line
	if vgc_mark_plan_count(8, 1900 * us, ms, 1, 3, true, 0, m11, false) != 3
		|| vgc_mark_plan_count(8, 1900 * us, ms, 1, 0, true, 0, m11, false) != 1
		|| vgc_mark_plan_count(8, 3 * ms, ms, 1, 0, true, 0, m11, false) != 3
		|| vgc_mark_plan_count(8, 400 * us, ms, 1, 0, true, 0, m11, false) != 1 {
		return 23
	}
	// two held (the plain cx run) plan the same as one at every step, over the line too
	for w in [u64(600), 1376, 1900, 3000, 5000] {
		if vgc_mark_plan_count(8, w * us, ms, 1, 4, true, 0, m11, false) != vgc_mark_plan_count(8,
			w * us, ms, 2, 4, true, 0, m11, false) {
			return 24
		}
	}
	// a stop paced as several is untouched by this rule: under the several-thread
	// floor and with VGC_MARK_HELD_OVER_LINE=0 it is one per ms over the line (case 16)
	// VGC_MARK_ONE_OVER_LINE=0: one marker per line over it, as before
	saved_one := vgc_mark_one_over_line
	vgc_mark_one_over_line = false
	one_off := vgc_mark_plan_count(8, 1900 * us, ms, 1, 4, true, 0, m11, false)
	one_off3 := vgc_mark_plan_count(8, 3 * ms, ms, 1, 4, true, 0, m11, false)
	one_off_under := vgc_mark_plan_count(8, 600 * us, ms, 1, 4, true, 0, m11, false)
	vgc_mark_one_over_line = saved_one
	if one_off != 1 || one_off3 != 3 || one_off_under != 4 {
		return 25
	}
	return 0
}

// vgc_mark_plan_work_selftest — https://github.com/cx-home/cx-platform-reference/issues/15.
// The marker plan reads the previous mark's work; a parallel cycle's work is its
// markers times its wall, and that counts every marker's idle spin on an emptied grey
// set, so a small mark the floor put on four markers read over the line and the next
// cycle went back to one marker (one per ms over the line), whose work read under the
// line again: the count flapped 1/4 every other cycle. cx's CSV -> sqlite3 bulk load
// (one interpreter thread, 4 MB marked, 594 cycles a million rows) marked 935 us on one
// marker and 372 us on four: 320 of its cycles ran on one, 408 ms of 520 ms of stops
// were the mark; four on every cycle stops 327 ms. vgc_mark_plan_work answers the work
// the plan reads: after a parallel cycle, the one-marker equivalent (the one-marker
// rate times the marked set) when that is under the line and under the parallel work,
// else the work as recorded. A mark over the line keeps one marker per ms of its work.
// Driven by bench/parallel-alloc/vgc_mark_plan_work_test.v. 0 = ok; n = the failed case.
pub fn vgc_mark_plan_work_selftest() u32 {
	ms := u64(1000) * 1000
	us := u64(1000)
	mb := u64(1024) * 1024
	marked := 4 * mb
	// the one-marker rate of the bulk load: 935 us over 4 MB, ~228 ns/KB
	rate1 := u64(228)
	// four markers at 372 us: 1488 us of work as recorded, ~935 us one-marker equivalent
	w := vgc_mark_plan_work(4 * 372 * us, 4, rate1, marked, ms)
	if w >= ms || w < 900 * us {
		return 1
	}
	// planned from it the stop (two held, free CPUs, paced as one) keeps four markers,
	// as it does after a one-marker cycle of the same mark: no flap
	if vgc_mark_plan_count(8, w, ms, 2, 24, true, 0, marked, false) != 4
		|| vgc_mark_plan_count(8, 935 * us, ms, 2, 24, true, 0, marked, false) != 4 {
		return 2
	}
	// a one-marker cycle's work is read as recorded
	if vgc_mark_plan_work(1300 * us, 1, rate1, marked, ms) != 1300 * us {
		return 3
	}
	// a mark whose one-marker equivalent is over the line keeps its recorded work:
	// one marker per ms (8 markers x 1.25 ms of a 10 ms mark at ~244 ns/KB over 40 MB)
	if vgc_mark_plan_work(10 * ms, 8, 244, 40 * mb, ms) != 10 * ms {
		return 4
	}
	// no one-marker rate yet, or line 0 (VGC_MARK_PAR_MIN_US=0): the recorded work
	if vgc_mark_plan_work(1488 * us, 4, 0, marked, ms) != 1488 * us
		|| vgc_mark_plan_work(1488 * us, 4, rate1, marked, 0) != 1488 * us {
		return 5
	}
	// the equivalent never raises the work: a parallel cycle that read less keeps it
	if vgc_mark_plan_work(600 * us, 4, rate1, marked, ms) != 600 * us {
		return 6
	}
	return 0
}

// vgc_uaf_foreign_selftest — cx-private#2011. The passive UAF oracle
// (vgc_uaf_check_buf) bounds an address by [vgc_arena_lo, vgc_arena_hi), the
// span of the arenas. On Linux glibc's per-thread malloc arenas are mmaps that
// land inside that span, so a libc buffer between two arenas read as "span
// recycled/decommitted" (0xbf3 = 0xdec0): the concurrency-soundness gate's
// first Linux run counted ~2,000 such catches on the HTTP stressors, every one
// a clone of picoev's C.malloc'd request buffer. This plants that shape with
// no threads: a C.malloc'd buffer, the arena bounds widened over it, and the
// oracle must answer "not a vgc free" without counting a catch. A buffer vgc
// itself freed must still be caught. Driven by
// bench/parallel-alloc/vgc_uaf_foreign_test.v. 0 = ok; 1 = setup (the libc
// buffer is inside an arena); 2 = the foreign address read as freed (the old
// check); 3 = a vgc-freed buffer was not caught.
pub fn vgc_uaf_foreign_selftest() u32 {
	foreign := unsafe { C.malloc(64) }
	f := usize(foreign)
	if vgc_addr_in_arena(f) {
		unsafe { C.free(foreign) }
		return 1
	}
	lo := vgc_arena_lo
	hi := vgc_arena_hi
	if f < vgc_arena_lo {
		vgc_arena_lo = f
	}
	if f + 64 > vgc_arena_hi {
		vgc_arena_hi = f + 64
	}
	count0 := vgc_uaf_count
	caught := vgc_uaf_check_buf(f, 8)
	vgc_arena_lo = lo
	vgc_arena_hi = hi
	unsafe { C.free(foreign) }
	if caught || vgc_uaf_count != count0 {
		return 2
	}
	p := unsafe { malloc_noscan(32) }
	vgc_free(p)
	if !vgc_uaf_check_buf(usize(p), 8) {
		return 3
	}
	return 0
}

// vgc_arena_count answers the arenas mapped so far (arenas are never released,
// so it is the high-water mark the VGC_GCTRACE arenas= field reads).
// bench/parallel-alloc/vgc_arena_owner_idle_test.v.
pub fn vgc_arena_count() int {
	return vgc_heap.narenas
}

// vgc_pace_one_thread_selftest — cx-home/v#62. A cycle paces as one allocating thread (the
// quarter) only while at most one thread is stamped as allocating (~1 MB this cycle); then the
// count of threads that allocated 64 KB or more since the last stop decides: several when it
// reaches half the live mutators (and two or more), one when it does not, and it changes the
// answer only when this stop's count and the stop before's agree — one reading on the other side
// keeps the previous cycle's answer. The first collection (start-up) paces as one thread.
// template-render on 20 mutators read 0-1 stamped threads every cycle (the quarter's ~1.4 MB
// budget split 20 ways) and paced ~1,500 of 1,852 cycles at the quarter. json-codec at k=1 read
// its driver and its one worker both over 64 KB in ONE cycle (the hand-over of the work): that
// cycle's GOGC=100 goal of 5 MB raised the run's peak from 12.3 to 15.2 MB (misc-epic-56/-57).
// Under 20 mutators a back-to-back stop reads few threads over 64 KB: template-render's cycle 73
// dropped from a 256 MB headroom to the quarter's 1.4 MB (misc-epic-56's trace).
// Driven by bench/parallel-alloc/vgc_pace_one_thread_test.v. 0 = ok; n = the failed case.
// Arguments: nt, acct, prev (the stop before's acct), live (the live mutators), was_one (the
// previous cycle's answer), cycle.
pub fn vgc_pace_one_thread_selftest() u32 {
	// 20 of 22 mutators over 64 KB two stops running, none stamped: several, whatever came before
	if vgc_pace_one_thread(0, 20, 20, 22, true, 500) || vgc_pace_one_thread(1, 20, 20, 22, false, 500) {
		return 1
	}
	// two of three over 64 KB two stops running: several
	if vgc_pace_one_thread(1, 2, 2, 3, true, 500) {
		return 2
	}
	// one thread by both counts two stops running, or idle: one, whatever came before
	if !vgc_pace_one_thread(1, 1, 1, 3, false, 500) || !vgc_pace_one_thread(0, 0, 0, 3, false, 500)
		|| !vgc_pace_one_thread(0, 1, 0, 3, false, 500) || !vgc_pace_one_thread(0, 1, 1, 2, false, 500) {
		return 3
	}
	// several stamped (two or more, half the live mutators or more): several, whatever the 64 KB counts
	if vgc_pace_one_thread(4, 4, 4, 6, true, 500) || vgc_pace_one_thread(2, 0, 0, 3, true, 500) {
		return 4
	}
	// the first collection is start-up: one, whatever the 64 KB counts
	if !vgc_pace_one_thread(1, 3, 3, 5, false, 0) {
		return 5
	}
	// one stop with two over 64 KB after a one-thread cycle (k=1's hand-over): still one
	if !vgc_pace_one_thread(1, 2, 1, 3, true, 500) || !vgc_pace_one_thread(0, 20, 0, 22, true, 500) {
		return 6
	}
	// one stop with few over 64 KB after several (a back-to-back stop under 20 mutators): still several
	if vgc_pace_one_thread(0, 0, 20, 22, false, 500) || vgc_pace_one_thread(1, 1, 20, 22, false, 500) {
		return 7
	}
	return 0
}

// vgc_pace_answer_selftest (cx-home/v#62, cx-private#1869): the 64 KB count paces as several when
// two or more threads crossed 64 KB at this stop and at the stop before, whatever the live count;
// the ~1 MB stamp at two or more, as the head reads it. A server holds every thread it runs (27
// at http-json-echo C=128 on dev2, 87 at k=28 C=256) and its reactors cross 64 KB between stops
// (VGC_GCTRACE=2 pace lines at C=128: acct 4-12 of 27). Held to half the live mutators, the count
// read that server as one thread at every cycle, and the quarter (goal = marked + 25 %, ~2 MB on
// a 1-2 MB live set) drove ~330 collections a second of ~0.6-2 ms stops: p99 at 128 connections
// 2.34-2.54 ms against Python's 1.60 (misc-epic-91/-92/-95). VGC_ONE_THREAD_PCT=100 on the same
// build cut the collections ~4x and doubled the requests a second on the same box. One reading
// on the other side still keeps the previous cycle's answer, and one thread over 64 KB is one.
// 0 = pass, else the failing check. Driven by bench/parallel-alloc/vgc_pace_answer_test.v.
pub fn vgc_pace_answer_selftest() u32 {
	// server readings, two stops running, after a cycle that answered one: several
	if vgc_pace_one_thread(0, 7, 7, 87, true, 500) || vgc_pace_one_thread(1, 3, 3, 39, true, 500)
		|| vgc_pace_one_thread(0, 2, 2, 15, true, 500) || vgc_pace_one_thread(1, 2, 2, 6, true, 500)
		|| vgc_pace_one_thread(0, 12, 5, 27, true, 500) {
		return 1
	}
	// one burst on a server pacing as one, at this stop or the stop before only: still one
	if !vgc_pace_one_thread(0, 7, 1, 87, true, 500) || !vgc_pace_one_thread(0, 1, 7, 87, true, 500)
		|| !vgc_pace_one_thread(0, 12, 0, 27, true, 500) {
		return 2
	}
	// batch workers k of k+2, two stops running: several, at k = 1 (two of three), 16, 20, 28
	if vgc_pace_one_thread(0, 2, 2, 3, true, 500) || vgc_pace_one_thread(0, 16, 16, 18, true, 500)
		|| vgc_pace_one_thread(1, 20, 20, 22, true, 500) || vgc_pace_one_thread(0, 28, 28, 30, true, 500) {
		return 3
	}
	// two at both stops is several whatever the live count; one at both stops is one
	if vgc_pace_one_thread(0, 2, 2, 5, true, 500) || !vgc_pace_one_thread(0, 1, 1, 5, false, 500) {
		return 4
	}
	// the ~1 MB stamp at two or more is several whatever the live count and the cycle before,
	// as the head reads it: a server's pacing is the head's (http-json-echo k=4 C=256, P6's
	// VGC_GCTRACE=2 trace: 61 of 404 cycles several, every one by the stamp, none by the 64 KB
	// count). The half-of-live stamp (a2c8c5f15, 88fdac947) held http-json-echo k=12 C=256 at
	// the one-thread quarter, 6,347 collections against the head's 1,966, 80k requests/s
	// against 101-113k (misc-epic-71, the d1 trace)
	if vgc_pace_one_thread(4, 7, 6, 87, false, 500) || vgc_pace_one_thread(3, 3, 0, 87, false, 500)
		|| vgc_pace_one_thread(2, 0, 0, 4, false, 500) || vgc_pace_one_thread(2, 2, 2, 87, false, 500) {
		return 5
	}
	// after a one-thread cycle the stamp enters several at two or more (the head's reading:
	// two threads over ~1 MB under a one-thread goal), so hello-http k=4 is not held at one
	if vgc_pace_one_thread(3, 3, 0, 87, true, 500) || vgc_pace_one_thread(2, 2, 2, 15, true, 500) {
		return 6
	}
	return 0
}

// vgc_pace_startup_prev_selftest (cx-home/v#56, csv-aggregate's peak): the first collection is the
// program's start-up (vgc_pace_one_thread answers one there, whatever its counts), so its 64 KB
// count is no 'stop before' for the second collection to agree with. csv-aggregate 100 MB (cx
// interpreted) read 2 of 2 live threads over 64 KB at the start-up stop and 2 of 3 at the next:
// the two stops 'agreed', gc 1 paced as several (goal 4 MB, headroom 4,096 KB against the
// one-thread 256 KB floor) and the run ended at 2 collections with peak RSS 15.8 MB vs Python
// 3.12's 14.1 (VGC_GCTRACE=2 pace lines). Two readings after start-up still make several (a batch
// of k workers), and the ~1 MB stamp at two or more still does at any cycle past start-up.
// 0 = pass, else the failed check. Driven by bench/parallel-alloc/vgc_pace_startup_prev_test.v.
pub fn vgc_pace_startup_prev_selftest() u32 {
	// the stop after start-up, 2 of 3 over 64 KB now and 2 of 2 at start-up: one
	if !vgc_pace_one_thread(0, 2, 2, 3, true, 1) || !vgc_pace_one_thread(1, 2, 2, 2, true, 1) {
		return 1
	}
	// two readings past start-up (cycles 1 and 2) agree: several, as a batch reads
	if vgc_pace_one_thread(0, 2, 2, 3, true, 2) || vgc_pace_one_thread(0, 16, 16, 18, true, 2) {
		return 2
	}
	// the stamp at two or more past start-up: several at the stop after start-up too
	if vgc_pace_one_thread(2, 2, 2, 3, true, 1) {
		return 3
	}
	// the stop after start-up keeps the one-thread answer start-up gave when only it reads several
	if !vgc_pace_one_thread(0, 2, 0, 3, true, 1) {
		return 4
	}
	return 0
}

// vgc_minor_flag_selftest (cx-home/v#56 step 2): a cycle's kind belongs to the thread whose phase
// CAS started it. Every mutator over the trigger calls vgc_gc_start — beside a concurrent cycle's
// middle that is every allocating thread on every amortized check (heap_live stays over next_gc
// until the cycle ends) — and a call that loses the CAS must not touch the running cycle's
// vgc_minor_this_cycle. Built here: a full cycle in flight (phase mark, the flag false, as
// vgc_gc_start_concurrent leaves it after its CAS) and the young regime armed so that a plan
// made now answers minor; a losing call reads its plan and returns. 0 = pass, else the failed
// check. Driven by bench/parallel-alloc/vgc_minor_flag_test.v.
pub fn vgc_minor_flag_selftest() u32 {
	$if vgc_concurrent ? {
		s_phase := C.vgc_atomic_load_u32(&vgc_heap.gc_phase)
		s_flag := vgc_minor_this_cycle
		s_young := vgc_young_on
		s_minors := vgc_young_minors
		s_count := vgc_minor_count
		s_fm := vgc_full_marked
		s_fg := vgc_full_goal
		s_ff := C.vgc_atomic_load_u32(&vgc_force_full)
		s_pm := vgc_perm_mode
		s_pr := vgc_perm_request
		mut rc := u32(0)
		if s_phase != vgc_phase_off {
			return 9
		}
		// the full cycle in flight: its CAS is taken and it is not minor
		C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_mark)
		vgc_minor_this_cycle = false
		// the young regime armed after a full: a plan made now answers minor
		vgc_young_on = 1
		vgc_young_minors = 8
		vgc_minor_count = 0
		vgc_full_marked = 0
		vgc_full_goal = 0
		C.vgc_atomic_store_u32(&vgc_force_full, 0)
		vgc_perm_mode = 0
		vgc_perm_request = false
		if !vgc_minor_plan(false) {
			rc = 1
		} else {
			// a mutator over the trigger beside the cycle: its CAS fails
			vgc_gc_start()
			if C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_mark {
				rc = 2
			} else if vgc_minor_this_cycle {
				rc = 3
			}
		}
		vgc_perm_request = s_pr
		vgc_perm_mode = s_pm
		C.vgc_atomic_store_u32(&vgc_force_full, s_ff)
		vgc_full_goal = s_fg
		vgc_full_marked = s_fm
		vgc_minor_count = s_count
		vgc_young_minors = s_minors
		vgc_young_on = s_young
		vgc_minor_this_cycle = s_flag
		C.vgc_atomic_store_u32(&vgc_heap.gc_phase, s_phase)
		return rc
	} $else {
		return 0
	}
}

// vgc_stack_scan_selftest (cx-home/v#56 lever 16): the thread-stack scan reads every byte offset a
// with a + 8 <= hi (cx-home/v#60) and shades each value in [vgc_arena_lo, vgc_arena_hi). Its byte loop
// moves into vgc_stack_candidates (vgc_platform.h), which hands back up to cap candidate offsets a call
// and where to go on: driven to the end of a range, it must answer exactly the offsets the byte loop
// would, in address order, for every start and end offset (aligned or not) and every cap — the bounds
// themselves (alo in, ahi out), a value whose last byte would lie past hi, and a run of random bytes.
// 0 = pass, else the failed check. Driven by bench/parallel-alloc/vgc_stack_scan_test.v.
fn vgc_sst_put(at usize, v usize) {
	unsafe { C.memcpy(voidptr(at), &v, sizeof(usize)) }
}

// the offsets vgc_stack_candidates answers over [lo, hi), cap at a time: their count and an ordered hash
fn vgc_sst_scan(lo usize, hi usize, alo usize, ahi usize, cap int) (int, u64) {
	mut hits := [64]usize{}
	mut n := 0
	mut h := u64(0)
	mut addr := lo
	for addr + sizeof(usize) <= hi {
		mut next := hi
		k := C.vgc_stack_candidates(addr, hi, alo, ahi, &hits[0], cap, &next)
		if k < 0 || k > cap || (k == 0 && next <= addr) {
			return -1, h
		}
		for i in 0 .. k {
			n++
			h = h * 1000003 + u64(hits[i] - lo) + 1
		}
		addr = next
	}
	return n, h
}

// the byte loop vgc_scan_stack_range ran before lever 16, as the reference
fn vgc_sst_ref(lo usize, hi usize, alo usize, ahi usize) (int, u64) {
	mut n := 0
	mut h := u64(0)
	mut addr := lo
	for addr + sizeof(usize) <= hi {
		mut val := usize(0)
		unsafe { C.memcpy(&val, voidptr(addr), sizeof(usize)) }
		if val >= alo && val < ahi {
			n++
			h = h * 1000003 + u64(addr - lo) + 1
		}
		addr++
	}
	return n, h
}

pub fn vgc_stack_scan_selftest() u32 {
	alo := usize(0x2000_0000)
	ahi := usize(0x6000_0000)
	mut buf := [168]u8{}
	base := unsafe { usize(voidptr(&buf[0])) }
	// a run of random bytes, then the planted values over it
	mut x := u64(0x9e3779b97f4a7c15)
	for i in 0 .. 168 {
		x = x * 6364136223846793005 + 1442695040888963407
		buf[i] = u8(x >> 56)
	}
	vgc_sst_put(base + 0, alo) // the low bound: in
	vgc_sst_put(base + 13, ahi - 1) // the last address: in
	vgc_sst_put(base + 30, ahi) // the high bound: out
	vgc_sst_put(base + 41, alo - 1) // under the low bound: out
	vgc_sst_put(base + 57, alo + 0x1234)
	vgc_sst_put(base + 77, alo + 0x77)
	vgc_sst_put(base + 99, ahi - 0x99)
	vgc_sst_put(base + 120, alo + 0x120)
	vgc_sst_put(base + 160, alo + 8) // the last offset of the whole range
	// check 1: the whole range, as the byte loop reads it
	rn, rh := vgc_sst_ref(base, base + 168, alo, ahi)
	cn, ch := vgc_sst_scan(base, base + 168, alo, ahi, 64)
	if rn < 7 || cn != rn || ch != rh {
		return 1
	}
	// check 2: every start and end offset, aligned or not, and a cap of 1, 3 and 64
	for lo_off in 0 .. 17 {
		for hi_off in lo_off .. 169 {
			lo := base + usize(lo_off)
			hi := base + usize(hi_off)
			n0, h0 := vgc_sst_ref(lo, hi, alo, ahi)
			for cap in [1, 3, 64]! {
				n1, h1 := vgc_sst_scan(lo, hi, alo, ahi, cap)
				if n1 != n0 || h1 != h0 {
					return 2
				}
			}
		}
	}
	// check 3: the bounds one word at a time — alo and ahi - 1 in, ahi and alo - 1 out, and a value
	// whose last byte lies past hi is not read
	mut hits := [64]usize{}
	mut next := usize(0)
	if C.vgc_stack_candidates(base + 0, base + 8, alo, ahi, &hits[0], 64, &next) != 1 || hits[0] != base {
		return 3
	}
	if C.vgc_stack_candidates(base + 13, base + 21, alo, ahi, &hits[0], 64, &next) != 1
		|| hits[0] != base + 13 {
		return 3
	}
	if C.vgc_stack_candidates(base + 30, base + 38, alo, ahi, &hits[0], 64, &next) != 0
		|| C.vgc_stack_candidates(base + 41, base + 49, alo, ahi, &hits[0], 64, &next) != 0 {
		return 3
	}
	if C.vgc_stack_candidates(base + 160, base + 167, alo, ahi, &hits[0], 64, &next) != 0
		|| next != base + 167 {
		return 3
	}
	// check 4 (cx-home/v#105 R5): one pass over two ranges — the arenas' bounds and the closure
	// range's — answers the offsets of both in address order, the union of two one-range passes,
	// for every start and a cap of 1, 3 and 64; an empty second range answers the first alone
	blo := usize(0x7000_0000)
	bhi := usize(0x7100_0000)
	vgc_sst_put(base + 66, blo) // the closure range's low bound: in
	vgc_sst_put(base + 130, bhi - 1) // its last address: in
	vgc_sst_put(base + 140, bhi) // its high bound: out
	for lo_off in 0 .. 17 {
		lo := base + usize(lo_off)
		n0, h0 := vgc_sst_ref2(lo, base + 168, alo, ahi, blo, bhi)
		if n0 < 7 {
			return 4
		}
		for cap in [1, 3, 64]! {
			n1, h1 := vgc_sst_scan2(lo, base + 168, alo, ahi, blo, bhi, cap)
			if n1 != n0 || h1 != h0 {
				return 4
			}
		}
		na, ha := vgc_sst_ref(lo, base + 168, alo, ahi)
		n2, h2 := vgc_sst_scan2(lo, base + 168, alo, ahi, 0, 0, 64)
		if n2 != na || h2 != ha {
			return 4
		}
	}
	return 0
}

// the offsets vgc_stack_candidates2 answers over [lo, hi) for two ranges, cap at a time
fn vgc_sst_scan2(lo usize, hi usize, alo usize, ahi usize, blo usize, bhi usize, cap int) (int, u64) {
	mut hits := [64]usize{}
	mut n := 0
	mut h := u64(0)
	mut addr := lo
	for addr + sizeof(usize) <= hi {
		mut next := hi
		k := C.vgc_stack_candidates2(addr, hi, alo, ahi, blo, bhi, &hits[0], cap, &next)
		if k < 0 || k > cap || (k == 0 && next <= addr) {
			return -1, h
		}
		for i in 0 .. k {
			n++
			h = h * 1000003 + u64(hits[i] - lo) + 1
		}
		addr = next
	}
	return n, h
}

// the byte loop over two ranges, as the reference
fn vgc_sst_ref2(lo usize, hi usize, alo usize, ahi usize, blo usize, bhi usize) (int, u64) {
	mut n := 0
	mut h := u64(0)
	mut addr := lo
	for addr + sizeof(usize) <= hi {
		mut val := usize(0)
		unsafe { C.memcpy(&val, voidptr(addr), sizeof(usize)) }
		if (val >= alo && val < ahi) || (val >= blo && val < bhi) {
			n++
			h = h * 1000003 + u64(addr - lo) + 1
		}
		addr++
	}
	return n, h
}

// vgc_arena_of_selftest (cx-platform-store#55): vgc_arena_of — the arena lookup of the pool's span
// split, tail split, coalesce and decommit checks — answers every address of every arena from the
// address maps, never from a scan of the arena table. An arena is a 64 MB mmap at whatever address
// the OS hands out, so it straddles two 64 MB chunks of vgc_addr_map and shares each with a
// neighbour; for the part of an arena in a chunk whose first entry names the neighbour the answer is
// vgc_addr_map2 (cx-home/v#15 lever 3, which vgc_find_arena reads). Probes: each arena's first and
// last byte and both sides of every chunk boundary inside it. Returns (0 = pass else the failed
// check, the probes whose chunk's first entry names another arena, the scans during the probes).
// Driven by bench/parallel-alloc/vgc_arena_of_test.v.
pub fn vgc_arena_of_selftest() (u32, int, u64) {
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	if nar < 2 {
		return 1, 0, 0
	}
	mut probes := [64]usize{}
	mut nshared := 0
	before := C.vgc_atomic_load_u64(&vgc_arena_of_scans)
	for i in 0 .. nar {
		base := vgc_heap.arenas[i].base
		size := vgc_heap.arenas[i].size
		if size == 0 {
			continue
		}
		mut n := 0
		probes[n] = base
		n++
		probes[n] = base + size - 1
		n++
		chunk := usize(1) << 26
		mut b := (base / chunk + 1) * chunk
		for b < base + size && n + 2 <= 64 {
			probes[n] = b - 1
			n++
			probes[n] = b
			n++
			b += chunk
		}
		for k in 0 .. n {
			p := probes[k]
			if vgc_arena_of(p) != i {
				return 2, nshared, C.vgc_atomic_load_u64(&vgc_arena_of_scans) - before
			}
			if C.vgc_addr_to_arena(p) != i {
				nshared++
			}
		}
	}
	return 0, nshared, C.vgc_atomic_load_u64(&vgc_arena_of_scans) - before
}

// vgc_pool_kind_selftest (cx-platform-store#55): the pool answers "a span of this kind of n pages" without
// walking the spans of another kind. cx-home/v#58's arena kinds (plain, frames, small) share the pooled size
// lists, and vgc_pool_at walked a whole list (vgc_pool_first_of_kind, one arena lookup a span) to learn it held
// none of the asked kind — vgc_pool_best_fit and vgc_pool_kept_tail then asked every populated size above the
// request, so one refill walked every pooled span of the other kinds (the store daemon at 1,000,000 documents:
// most of the lock-holding thread's samples once vgc_arena_of's scan was gone). n plain spans (descriptors
// outside the arenas read as plain) on the list of np pages, nothing else there: asking it for a small span must
// look at no span; asking it for a plain one, at one. Answers (0 = pass else the failed check, the steps of the
// small ask, the steps of the plain ask). Driven by bench/parallel-alloc/vgc_pool_kind_test.v.
pub fn vgc_pool_kind_selftest(n int) (u32, u64, u64) {
	np := u32(8190)
	descs := unsafe { &VGC_Span(C.calloc(usize(n), sizeof(VGC_Span))) }
	if descs == unsafe { nil } {
		return 1, 0, 0
	}
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	saved_head := vgc_heap.free_spans[np]
	saved_tail := vgc_heap.free_spans_tail[np]
	saved_cold := vgc_heap.free_spans_cold[np]
	saved_bytes := vgc_heap.pool_bytes
	saved_hot_w := vgc_pool_hot_bits[np >> 6]
	saved_cold_w := vgc_pool_cold_bits[np >> 6]
	saved_k := vgc_pool_kind_save(np)
	vgc_heap.free_spans[np] = unsafe { nil }
	vgc_heap.free_spans_tail[np] = unsafe { nil }
	vgc_heap.free_spans_cold[np] = unsafe { nil }
	vgc_pool_kind_clear(np)
	for i in 0 .. n {
		mut d := unsafe { &descs[i] }
		d.npages = np
		vgc_pool_push(mut d)
	}
	mut rc := u32(0)
	vgc_pool_kind_steps = 0
	small := vgc_pool_at(np, vgc_kind_small)
	small_steps := vgc_pool_kind_steps
	vgc_pool_kind_steps = 0
	plain := vgc_pool_at(np, vgc_kind_plain)
	plain_steps := vgc_pool_kind_steps
	if small != unsafe { nil } {
		rc = 2
	} else if plain == unsafe { nil } {
		rc = 3
	}
	for i in 0 .. n {
		mut d := unsafe { &descs[i] }
		vgc_pool_unlink(mut d)
	}
	vgc_heap.free_spans[np] = saved_head
	vgc_heap.free_spans_tail[np] = saved_tail
	vgc_heap.free_spans_cold[np] = saved_cold
	vgc_heap.pool_bytes = saved_bytes
	vgc_pool_hot_bits[np >> 6] = saved_hot_w
	vgc_pool_cold_bits[np >> 6] = saved_cold_w
	vgc_pool_kind_restore(np, saved_k)
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	unsafe { C.free(descs) }
	return rc, small_steps, plain_steps
}

// vgc_pool_kind_thin_selftest (cx-home/v#108): a request for a span of one kind finds a pooled span of that
// kind without stepping over the pooled spans of the other kinds. A pool thin in the asked kind — the store#99
// 1M put-docs window held 18.8-20.4k small spans among the plain ones — cost the main thread a walk per request
// (vgc_get_free_span_cached: vgc_arena_of / vgc_span_kind per span passed). One small span (its descriptor's base
// in a small arena) is filed first, then n plain ones (bases outside the arenas read plain), on the sized list
// of np pages and on the oversized list; asking each for a small span must look at one span. Answers (0 = pass
// else the failed check, the steps of the sized ask, the steps of the oversized ask). Driven by
// bench/parallel-alloc/vgc_pool_kind_thin_test.v.
pub fn vgc_pool_kind_thin_selftest(n int) (u32, u64, u64) {
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	mut small_base := usize(0)
	for i in 0 .. nar {
		if vgc_heap.arenas[i].kind == vgc_kind_small {
			small_base = vgc_heap.arenas[i].base
			break
		}
	}
	if small_base == 0 {
		return 1, 0, 0
	}
	np := u32(8190)
	op := u32(vgc_max_pooled_pages) + 64
	descs := unsafe { &VGC_Span(C.calloc(usize(2 * n + 2), sizeof(VGC_Span))) }
	if descs == unsafe { nil } {
		return 1, 0, 0
	}
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	saved_head := vgc_heap.free_spans[np]
	saved_tail := vgc_heap.free_spans_tail[np]
	saved_cold := vgc_heap.free_spans_cold[np]
	saved_over := vgc_heap.free_oversized
	mut saved_over_kind := vgc_pool_over_kind
	saved_bytes := vgc_heap.pool_bytes
	saved_hot_w := vgc_pool_hot_bits[np >> 6]
	saved_cold_w := vgc_pool_cold_bits[np >> 6]
	saved_k := vgc_pool_kind_save(np)
	saved_ok := vgc_pool_over_save()
	vgc_heap.free_spans[np] = unsafe { nil }
	vgc_heap.free_spans_tail[np] = unsafe { nil }
	vgc_heap.free_spans_cold[np] = unsafe { nil }
	vgc_heap.free_oversized = unsafe { nil }
	vgc_pool_over_kind = [3]u32{}
	vgc_pool_kind_clear(np)
	vgc_pool_over_clear()
	for i in 0 .. 2 * n + 2 {
		mut d := unsafe { &descs[i] }
		d.npages = if i < n + 1 { np } else { op }
		if i == 0 || i == n + 1 {
			d.base = small_base
		}
		vgc_pool_push(mut d)
	}
	mut rc := u32(0)
	vgc_pool_kind_steps = 0
	sized := vgc_pool_at(np, vgc_kind_small)
	sized_steps := vgc_pool_kind_steps
	vgc_pool_kind_steps = 0
	over := vgc_pool_over_fit(np, 0, vgc_kind_small)
	over_steps := vgc_pool_kind_steps
	if voidptr(sized) != voidptr(unsafe { &descs[0] }) {
		rc = 2
	} else if voidptr(over) != voidptr(unsafe { &descs[n + 1] }) {
		rc = 3
	}
	for i in 0 .. 2 * n + 2 {
		mut d := unsafe { &descs[i] }
		vgc_pool_unlink(mut d)
	}
	vgc_heap.free_spans[np] = saved_head
	vgc_heap.free_spans_tail[np] = saved_tail
	vgc_heap.free_spans_cold[np] = saved_cold
	vgc_heap.free_oversized = saved_over
	vgc_pool_over_kind = saved_over_kind
	vgc_heap.pool_bytes = saved_bytes
	vgc_pool_hot_bits[np >> 6] = saved_hot_w
	vgc_pool_cold_bits[np >> 6] = saved_cold_w
	vgc_pool_kind_restore(np, saved_k)
	vgc_pool_over_restore(saved_ok)
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	unsafe { C.free(descs) }
	return rc, sized_steps, over_steps
}

// the oversized list's per-kind heads (cx-home/v#108), saved, cleared and restored by a selftest that files
// its own descriptors on the list
fn vgc_pool_over_save() [3]voidptr {
	mut k := [3]voidptr{}
	for r in 0 .. 3 {
		k[r] = vgc_pool_over_head[r]
	}
	return k
}

fn vgc_pool_over_clear() {
	vgc_pool_over_restore([3]voidptr{})
}

fn vgc_pool_over_restore(k [3]voidptr) {
	for r in 0 .. 3 {
		vgc_pool_over_head[r] = k[r]
	}
}

// the pool's per-kind tallies of list np (vgc_pool_kind_tally), saved, cleared and restored by a selftest
// that files its own descriptors on the list
// (and, cx-home/v#108, the kind lists' heads and tails)
struct VGC_PoolKindSave {
mut:
	tally [6]u32
	head  [6]voidptr
	tail  [6]voidptr
}

fn vgc_pool_kind_save(np u32) VGC_PoolKindSave {
	mut k := VGC_PoolKindSave{}
	for r in 0 .. 6 {
		k.tally[r] = vgc_pool_kind_tally[r * 8193 + int(np)]
		k.head[r] = vgc_pool_kind_head[r * 8193 + int(np)]
		k.tail[r] = vgc_pool_kind_tail[r * 8193 + int(np)]
	}
	return k
}

fn vgc_pool_kind_clear(np u32) {
	vgc_pool_kind_restore(np, VGC_PoolKindSave{})
}

fn vgc_pool_kind_restore(np u32, k VGC_PoolKindSave) {
	bit := u64(1) << u64(np & 63)
	for r in 0 .. 6 {
		vgc_pool_kind_head[r * 8193 + int(np)] = k.head[r]
		vgc_pool_kind_tail[r * 8193 + int(np)] = k.tail[r]
		vgc_pool_kind_tally[r * 8193 + int(np)] = k.tally[r]
		if k.tally[r] > 0 {
			vgc_pool_kind_bits[r * 129 + int(np >> 6)] |= bit
		} else {
			vgc_pool_kind_bits[r * 129 + int(np >> 6)] &= ~bit
		}
	}
}

// vgc_find_arena_selftest (cx-platform-store#55): an address in a 64 MB chunk that no arena touches resolves to
// -1 from the address map alone — every chunk an arena touches has a first map entry (vgc_addr_map_register), so
// an empty entry means no arena, and the arena table is not scanned. The mark asks vgc_find_span for every word
// it reads that lies inside [vgc_arena_lo, vgc_arena_hi); on a heap of hundreds of arenas spread over the address
// space most such non-pointers lie between arenas, and each one scanned the whole table (the store daemon at
// 1,000,000 documents: 70 % of a 4 s sample in that loop, a forced collection inside one put-docs). Probes: the
// chunk below the lowest arena, the chunk above the highest, and every chunk inside the hull no arena touches.
// Answers (0 = pass else the failed check, the probes, the scans during the probes).
pub fn vgc_find_arena_selftest() (u32, int, u64) {
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	if nar < 1 {
		return 1, 0, 0
	}
	chunk := usize(1) << 26
	mut lo := vgc_heap.arenas[0].base
	mut hi := vgc_heap.arenas[0].base + vgc_heap.arenas[0].size
	for i in 1 .. nar {
		if vgc_heap.arenas[i].base < lo {
			lo = vgc_heap.arenas[i].base
		}
		if vgc_heap.arenas[i].base + vgc_heap.arenas[i].size > hi {
			hi = vgc_heap.arenas[i].base + vgc_heap.arenas[i].size
		}
	}
	mut probes := 0
	before := C.vgc_atomic_load_u64(&vgc_find_arena_scans)
	mut c := (lo / chunk - 1) * chunk
	end := (hi / chunk + 2) * chunk
	for c < end && probes < 4096 {
		if C.vgc_addr_to_arena(c) < 0 && C.vgc_addr_to_arena(c + chunk - 1) < 0 {
			probes++
			if vgc_find_arena(c + 4096) != -1 {
				return 2, probes, C.vgc_atomic_load_u64(&vgc_find_arena_scans) - before
			}
		}
		c += chunk
	}
	return 0, probes, C.vgc_atomic_load_u64(&vgc_find_arena_scans) - before
}

// vgc_find_span_plain: the span of addr by a plain search of the arena table (no address map, no hint) — what
// vgc_find_span must answer, for vgc_find_span_selftest.
fn vgc_find_span_plain(addr usize) &VGC_Span {
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	for i in 0 .. nar {
		a := unsafe { &vgc_heap.arenas[i] }
		if addr >= a.base && addr < a.base + a.size {
			pg := (addr - a.base) / vgc_page_size
			return unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[pg]))))) }
		}
	}
	return unsafe { nil }
}

// vgc_find_span_selftest (https://github.com/cx-home/v/issues/134 slice V4): vgc_find_span answers what a plain
// search of the arena table answers — at the first word, the second word and the last byte of every page of every
// arena (an arena larger than 64 MB included: its map is longer), at the byte below and the byte past each arena,
// and in the chunks below the lowest and above the highest arena. Answers (0 = pass else the failed check, the
// addresses probed, the probes that named a span). Driven by bench/parallel-alloc/vgc_drain_word_test.v.
pub fn vgc_find_span_selftest() (u32, int, int) {
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	if nar < 1 {
		return 1, 0, 0
	}
	chunk := usize(1) << 26
	mut probes := 0
	mut named := 0
	mut lo := vgc_heap.arenas[0].base
	mut hi := vgc_heap.arenas[0].base + vgc_heap.arenas[0].size
	for i in 0 .. nar {
		a := unsafe { &vgc_heap.arenas[i] }
		if a.base < lo {
			lo = a.base
		}
		if a.base + a.size > hi {
			hi = a.base + a.size
		}
		npages := a.size / vgc_page_size
		for pg in 0 .. npages {
			p0 := a.base + pg * vgc_page_size
			for k in 0 .. 3 {
				addr := if k == 0 {
					p0
				} else if k == 1 {
					p0 + 8
				} else {
					p0 + vgc_page_size - 1
				}
				got := vgc_find_span(voidptr(addr))
				if voidptr(got) != voidptr(vgc_find_span_plain(addr)) {
					return 2, probes, named
				}
				probes++
				if got != unsafe { nil } {
					named++
				}
			}
		}
		for k in 0 .. 2 {
			addr := if k == 0 { a.base - 1 } else { a.base + a.size }
			if voidptr(vgc_find_span(voidptr(addr))) != voidptr(vgc_find_span_plain(addr)) {
				return 3, probes, named
			}
			probes++
		}
	}
	for k in 0 .. 2 {
		addr := if k == 0 { (lo / chunk - 1) * chunk + 4096 } else { (hi / chunk + 2) * chunk + 4096 }
		if vgc_find_span(voidptr(addr)) != unsafe { nil } || vgc_find_span_plain(addr) != unsafe { nil } {
			return 4, probes, named
		}
		probes++
	}
	return 0, probes, named
}

// vgc_mutex_selftest_lock / _unlock / vgc_selftest_thread_cpu_ns (cx-private#1923 §1): the collector's lock and the
// calling thread's CPU clock for bench/parallel-alloc/vgc_mutex_wait_test.v, which asks that a thread waiting on a
// held lock spends almost none of the wait on the CPU. At many allocating threads (json-codec 1 MB at k = 24 on 28
// cores) the waiters of free_spans_lock (the stash refills through vgc_central_get_fresh) were ~14 % of the
// program's CPU in sched_yield, every waiter kept runnable while one thread held the lock.
pub fn vgc_mutex_selftest_lock(lk &u32) {
	C.vgc_mutex_lock(lk)
}

pub fn vgc_mutex_selftest_unlock(lk &u32) {
	C.vgc_mutex_unlock(lk)
}

pub fn vgc_selftest_thread_cpu_ns() u64 {
	return C.vgc_thread_cpu_ns()
}

// vgc_pace_exit_selftest — https://github.com/cx-home/cx-platform-store/issues/29. After a cycle
// that paced as several (was_one false), the counts' one-thread answer (vgc_pace_one_thread)
// takes effect only once `quiet` stops in a row read one thread (at most one stamped and at most
// one over 64 KB), quiet >= k; before that the cycle stays several. A cycle that already paced as
// one stays one, and an answer of several is several, whatever quiet reads. 0 = pass, else the
// failed check. Driven by bench/parallel-alloc/vgc_pace_exit_test.v. Arguments: one (the counts'
// answer), was_one (the previous cycle's answer), quiet, k.
pub fn vgc_pace_exit_selftest() u32 {
	// a store batch after several: two quiet stops (its workers under 64 KB in a short interval)
	// keep several; so does k - 1
	if vgc_pace_exit(true, false, 2, 8) || vgc_pace_exit(true, false, 7, 8) {
		return 1
	}
	// k quiet stops in a row: back to the quarter
	if !vgc_pace_exit(true, false, 8, 8) || !vgc_pace_exit(true, false, 30, 8) {
		return 2
	}
	// a one-thread program stays one (it never entered several), whatever quiet reads
	if !vgc_pace_exit(true, true, 0, 8) || !vgc_pace_exit(true, true, 2, 8) {
		return 3
	}
	// several by the counts is several
	if vgc_pace_exit(false, true, 0, 8) || vgc_pace_exit(false, false, 0, 8) {
		return 4
	}
	// k <= 2 is the head's rule (two agreeing quiet stops leave several)
	if !vgc_pace_exit(true, false, 2, 2) || !vgc_pace_exit(true, false, 2, 0) {
		return 5
	}
	// the trigger's quiet count: a stop with at most one stamped and at most one over 64 KB adds
	// one, any other stop starts it again
	if vgc_pace_quiet_next(3, 1, 1) != 4 || vgc_pace_quiet_next(3, 0, 0) != 4
		|| vgc_pace_quiet_next(3, 0, 2) != 0 || vgc_pace_quiet_next(3, 2, 0) != 0 {
		return 6
	}
	return 0
}

// https://github.com/cx-home/cx-examples/issues/249 (mandelbrot [par 4], ~1 MB marked): a small
// live set under several allocating threads keeps the one-thread stash batch and half the
// several-thread floor's low clamp; a live set at or over the bound keeps both as before.
// bench/parallel-alloc/vgc_small_live_several_test.v drives it.
pub fn vgc_small_live_several_selftest() u32 {
	mb := u64(1024 * 1024)
	saved_marked := vgc_heap.heap_marked
	saved_acct := vgc_acct_threads
	saved_hr := vgc_headroom
	defer {
		vgc_heap.heap_marked = saved_marked
		vgc_acct_threads = saved_acct
		vgc_headroom = saved_hr
	}
	// a headroom that holds the x16 (https://github.com/cx-home/cx-platform-fabric/issues/5: a
	// scaled batch takes at most its share of the headroom, vgc_pool_batch_headroom_selftest)
	vgc_headroom = 64 * mb
	vgc_acct_threads = 4
	// 1 MB marked, four allocating threads, a thread past the batch threshold: the one-thread four
	vgc_heap.heap_marked = mb
	if vgc_tpool_batch(1, 8 * mb) != 4 {
		return 1
	}
	if vgc_several_floor_lo(mb, 4) != vgc_headroom_floor_lo / 2 {
		return 2
	}
	// 8 MB marked: the scaled batch (x min(4 x T, 16)) and the full low clamp, as before
	vgc_heap.heap_marked = 8 * mb
	if vgc_tpool_batch(1, 8 * mb) != 4 * 16 {
		return 3
	}
	if vgc_several_floor_lo(8 * mb, 4) != vgc_headroom_floor_lo {
		return 4
	}
	// the half clamp never goes under the one-thread low clamp
	if vgc_several_floor_lo(0, 4) < vgc_headroom_floor_lo1 {
		return 5
	}
	// six allocating threads over 1 MB marked ([par 4] and its feeder, with a margin): the one-thread four
	vgc_heap.heap_marked = mb
	vgc_acct_threads = 6
	if vgc_tpool_batch(1, 8 * mb) != 4 {
		return 7
	}
	// twenty allocating threads over 1 MB marked (cx-private#2040's k=20): the full low clamp
	if vgc_several_floor_lo(mb, 20) != vgc_headroom_floor_lo {
		return 8
	}
	// eight allocating threads over 1 MB marked (vgc_pool_batch_threads_test's shape): x16, as before
	vgc_heap.heap_marked = mb
	vgc_acct_threads = 8
	if vgc_tpool_batch(1, 8 * mb) != 4 * 16 {
		return 6
	}
	return 0
}

// https://github.com/cx-home/cx-examples/issues/249 (binary-trees 21 under [par]: 110-190 MB
// marked, six to eleven allocating threads on a 12-28 CPU box): several allocating threads,
// no more than the CPUs, over a big live set pace the goal at marked + 40 %, whatever the
// band — the GOGC term (100 %) and the per-thread floor (32 MB a thread, to the 3 x 64 MB cap)
// held it at 2-2.2 x marked, 398-407 MB peak RSS against Python 3.12's 270.42 MB (bar 283.9).
// One thread, a live set under the bound, a live set under 8 MB a thread (cx-private#2040's
// json-codec 1 MB holds ~7.3 MB a thread at k=20 and k=56, and its time rows need the
// per-thread floor), more threads than CPUs and an extra already under the cap keep the
// pacer's extra. bench/parallel-alloc/vgc_big_live_goal_test.v drives it.
pub fn vgc_big_live_goal_selftest() u32 {
	mb := u64(1024 * 1024)
	saved_ncpu := vgc_walk_ncpu
	defer {
		vgc_walk_ncpu = saved_ncpu
	}
	vgc_walk_ncpu = 28
	// 160 MB marked, nine threads, the pacer's 192 MB: 40 % of marked (64 MB)
	if vgc_big_live_extra(192 * mb, 160 * mb, 9, false) != 64 * mb {
		return 1
	}
	// the GOGC term alone (160 MB extra over 160 MB marked): 64 MB
	if vgc_big_live_extra(160 * mb, 160 * mb, 6, false) != 64 * mb {
		return 2
	}
	// one-thread pacing: the pacer's extra
	if vgc_big_live_extra(192 * mb, 160 * mb, 1, true) != 192 * mb {
		return 3
	}
	// a live set under the bound (32 MB marked): the pacer's extra
	if vgc_big_live_extra(64 * mb, 32 * mb, 9, false) != 64 * mb {
		return 4
	}
	// more allocating threads than CPUs (cx-private#2040 k=56): the pacer's extra
	if vgc_big_live_extra(512 * mb, 400 * mb, 56, false) != 512 * mb {
		return 5
	}
	// an extra already under 40 % of marked: kept
	if vgc_big_live_extra(40 * mb, 160 * mb, 9, false) != 40 * mb {
		return 6
	}
	// exactly at the bound (64 MB marked, four threads) applies: 25.6 MB
	if vgc_big_live_extra(64 * mb, 64 * mb, 4, false) != 64 * mb * 40 / 100 {
		return 7
	}
	// cx-private#2040 json-codec 1 MB at k=20 (146-149 MB marked, twenty threads on 28 CPUs:
	// ~7.3 MB of live set a thread): the pacer's extra — 40 % read 0.61 -> 1.12-1.22 s
	if vgc_big_live_extra(256 * mb, 146 * mb, 20, false) != 256 * mb {
		return 8
	}
	// binary-trees' lowest [par] cycle on the official size (106 MB marked, eleven threads:
	// 9.6 MB a thread): 40 % of marked
	if vgc_big_live_extra(192 * mb, 106 * mb, 11, false) != 106 * mb * 40 / 100 {
		return 9
	}
	return 0
}

// https://github.com/cx-home/cx-examples/issues/249 (mandelbrot 16000 under bare [par]: 28 workers,
// 0-2 MB marked, no thread allocating 64 KB between two stops — the pacer reads acct=0 at
// every stop): each worker warmed its private span in every class it touched (~13 classes, one
// 8 KB span each, ~20 % used at a collection's end): 3.0 MB of spans cached in the slots over
// 2.1 MB marked, 19.84 MB peak RSS against Python 3.12's 13.39 MB (bar 14.06). With eight or
// more live mutators and no thread past the accounting flush at this stop or the one before,
// every class stays on the class's one shared span (vgc_cold_alloc) and a full private span is
// dropped from its slot (B18) instead of refilled. Allocating threads (cx-private#2040's
// json-codec k=20: acct = the workers) and fewer than eight threads (cx-core-code#295's
// warm rule) keep their private spans. VGC_COLD_SHARED_THREADS=0 = the head.
// bench/parallel-alloc/vgc_cold_shared_slow_threads_test.v drives it.
pub fn vgc_cold_shared_selftest() u32 {
	saved_n := vgc_cold_shared_threads
	defer {
		vgc_cold_shared_threads = saved_n
	}
	vgc_cold_shared_threads = 8
	// 28 workers, nobody past the flush at this stop or the last: shared
	if !vgc_cold_shared(28, 0, 0, 0) {
		return 1
	}
	// eight live threads, the bound: shared
	if !vgc_cold_shared(8, 0, 0, 0) {
		return 2
	}
	// cx-private#2040's json-codec k=20: twenty allocating threads keep their spans
	if vgc_cold_shared(28, 20, 20, 0) || vgc_cold_shared(28, 2, 0, 0) || vgc_cold_shared(28, 0, 2, 0) {
		return 3
	}
	// a thread that allocated 64 KB since the last stop keeps its spans, whatever the stops
	// counted (one fast thread among idle ones: the shared span would be its lock)
	if vgc_cold_shared(28, 1, 0, 64 * 1024) || vgc_cold_shared(28, 0, 0, 64 * 1024)
		|| vgc_cold_shared(28, 1, 1, 1024 * 1024) {
		return 4
	}
	// seven threads: the warm rule as before
	if vgc_cold_shared(7, 0, 0, 0) {
		return 5
	}
	// the knob at 0: the head
	vgc_cold_shared_threads = 0
	if vgc_cold_shared(28, 0, 0, 0) {
		return 6
	}
	vgc_cold_shared_threads = 8
	// one counted thread does not turn the rule off for the threads under 64 KB (mandelbrot's
	// main thread, counted at a stop between two maps, beside the next map's 28 workers)
	if !vgc_cold_shared(28, 1, 0, 0) || !vgc_cold_shared(28, 0, 1, 16 * 1024)
		|| !vgc_cold_shared(28, 1, 1, 63 * 1024) {
		return 13
	}
	// the wiring, on this thread's slot: a warmed class (cold count at vgc_cold_warm) whose
	// slot holds a full span carves from the shared span and drops the full one
	ci := C.vgc_get_cache_idx()
	if ci < 0 {
		return 7
	}
	mut c := unsafe { vgc_cache(ci) }
	sc := 2 * int(C.vgc_size_class(u32(3000))) + 1 // a noscan class this thread does not use
	saved_slot := unsafe { c.alloc[sc] }
	saved_count := vgc_cold_count(c, sc)
	saved_live := C.vgc_atomic_load_u32(&vgc_heap.live_threads)
	saved_acct := vgc_acct_threads
	saved_prev := vgc_acct_threads_prev
	defer {
		unsafe {
			c.alloc[sc] = saved_slot
		}
		vgc_cold_set(mut c, sc, saved_count)
		C.vgc_atomic_store_u32(&vgc_heap.live_threads, saved_live)
		vgc_acct_threads = saved_acct
		vgc_acct_threads_prev = saved_prev
	}
	// a private span, filled
	full := vgc_cache_get_span(ci, sc)
	if full == unsafe { nil } {
		return 8
	}
	for full.alloc_count < full.nelems {
		if unsafe { vgc_span_alloc_obj(mut full) } == unsafe { nil } {
			break
		}
	}
	vgc_cold_set(mut c, sc, vgc_cold_warm)
	C.vgc_atomic_store_u32(&vgc_heap.live_threads, 28)
	vgc_acct_threads = 0
	vgc_acct_threads_prev = 0
	for i in 0 .. 64 {
		p, sp := vgc_cold_alloc(ci, sc)
		if p == unsafe { nil } || sp == unsafe { nil } || sp == full {
			return 9 + u32(if i == 0 {
				0
			} else {
				1
			})
		}
	}
	if unsafe { c.alloc[sc] } != 0 {
		return 11
	}
	// twenty allocating threads: a warmed class takes no shared object
	vgc_acct_threads = 20
	vgc_acct_threads_prev = 20
	p2, _ := vgc_cold_alloc(ci, sc)
	if p2 != unsafe { nil } {
		return 12
	}
	return 0
}

// https://github.com/cx-home/cx-platform-fabric/issues/5: a thread-scaled stash batch takes at most
// its share of the headroom. A server's parked threads count in the batch's thread count (the live
// mutators), so cx store-serve's 3-7 allocating threads among 27-45 live each took x16 (64 one-page
// spans a refill) and carved beside them: 44 MB of peak RSS under the fabric rows' 3x1 load against
// 33 MB with the one-thread batch (VGC_POOL_BATCH_THREADS=0). The bound: t threads' batches together
// within a quarter of the headroom, never under the one-thread batch; a headroom that holds x16 keeps
// it. bench/parallel-alloc/vgc_pool_batch_headroom_test.v drives it.
pub fn vgc_pool_batch_headroom_selftest() u32 {
	mb := u64(1024 * 1024)
	saved_marked := vgc_heap.heap_marked
	saved_acct := vgc_acct_threads
	saved_hr := vgc_headroom
	defer {
		vgc_heap.heap_marked = saved_marked
		vgc_acct_threads = saved_acct
		vgc_headroom = saved_hr
	}
	// store-serve's shape: 8 MB marked (past the small-live bound), 30 threads, an 8 MB headroom
	vgc_heap.heap_marked = 8 * mb
	vgc_acct_threads = 30
	vgc_headroom = 8 * mb
	t := u64(vgc_stash_threads())
	for np in [u32(1), 2, 3, 4, 10] {
		n := u64(vgc_tpool_batch(np, 8 * mb))
		one := if np <= 2 {
			u64(4)
		} else if np <= 4 {
			u64(2)
		} else {
			u64(1)
		}
		if n < one {
			return 10 + np
		}
		if n > one && n * u64(np) * u64(vgc_page_size) * t > vgc_headroom / 4 {
			return 20 + np
		}
	}
	// a headroom that holds the x16 for eight threads keeps it (cx-private#2040's contention)
	vgc_acct_threads = 8
	vgc_headroom = 64 * mb
	if int(C.vgc_atomic_load_u32(&vgc_heap.live_threads)) <= 8 && vgc_tpool_batch(1, 8 * mb) != 4 * 16 {
		return 3
	}
	return 0
}

// https://github.com/cx-home/cx-platform-fabric/issues/5: the small-live floor counts the threads that
// allocate, not the parked ones. cx fabric-serve under the fabric rows' 3x1 load marks under 1 MB with
// 15 live threads, a few of them allocating; the small-live rule (at most vgc_small_live_threads, the
// larger of the live mutators and the allocating ones) read 15 and kept the full 4 MB low clamp: a
// 4 MB goal for nothing live, fabric-serve 17 MB of peak RSS against 14 with the half clamp
// (VGC_HEADROOM_FLOOR_LO_MB=2, dev2 arm64, kit cx-f5j-P-8319cac with the one-thread stash batch). The
// case: 1 MB marked, 16 live threads, three of them allocated over the last two stops — the half clamp.
// bench/parallel-alloc/vgc_small_live_parked_test.v drives it.
pub fn vgc_small_live_parked_selftest() u32 {
	mb := u64(1024 * 1024)
	saved_marked := vgc_heap.heap_marked
	saved_acct := vgc_acct_threads
	saved_prev := vgc_acct_threads_prev
	saved_live := C.vgc_atomic_load_u32(&vgc_heap.live_threads)
	defer {
		vgc_heap.heap_marked = saved_marked
		vgc_acct_threads = saved_acct
		vgc_acct_threads_prev = saved_prev
		C.vgc_atomic_store_u32(&vgc_heap.live_threads, saved_live)
	}
	vgc_heap.heap_marked = mb
	vgc_acct_threads = 3
	vgc_acct_threads_prev = 3
	C.vgc_atomic_store_u32(&vgc_heap.live_threads, 16)
	if vgc_several_floor_lo(mb, vgc_small_live_threads_now()) != vgc_several_floor_lo(mb, 3) {
		return 1
	}
	// seven threads allocating: past vgc_small_live_threads, the full clamp, as before
	vgc_acct_threads = 7
	if vgc_several_floor_lo(mb, vgc_small_live_threads_now()) != vgc_headroom_floor_lo {
		return 2
	}
	// the stash batch's thread-scaled multiplier still counts the live mutators (cx-private#2040)
	vgc_acct_threads = 3
	vgc_heap.heap_marked = 8 * mb
	if vgc_tpool_batch_mul() != 16 {
		return 3
	}
	return 0
}

// vgc_verify_closure_hop_selftest (cx-home/v#105 R4): the mark-closure verifier
// follows a closure word as the mark does — a marked holder whose word is a
// closure slot in the closure range reaches the slot's context. holder holds
// the closure (a field of a heap object); ctx is that closure's context. The
// verifier runs twice with the holder marked: once with ctx marked, once with
// ctx's mark bit cleared; the second must count exactly one violation more
// (marked holder -> closure -> unmarked context). Both mark bits are put back.
// Answers (0 = ran else the failed lookup, the count with ctx marked, without).
pub fn vgc_verify_closure_hop_selftest(holder voidptr, ctx voidptr) (u32, int, int) {
	hs := vgc_find_span(holder)
	cs := vgc_find_span(ctx)
	if hs == unsafe { nil } || cs == unsafe { nil } || !hs.in_use || !cs.in_use
		|| hs.elem_size == 0 || cs.elem_size == 0 || hs.mark_bits == unsafe { nil }
		|| cs.mark_bits == unsafe { nil } || cs.alloc_bits == unsafe { nil } {
		return 1, 0, 0
	}
	hi := u32((usize(holder) - hs.base) / usize(hs.elem_size))
	ci := u32((usize(ctx) - cs.base) / usize(cs.elem_size))
	if C.vgc_bitmap_get(cs.alloc_bits, ci) == 0 {
		return 2, 0, 0
	}
	h_was := C.vgc_bitmap_get(hs.mark_bits, hi)
	c_was := C.vgc_bitmap_get(cs.mark_bits, ci)
	C.vgc_bitmap_set(hs.mark_bits, hi)
	C.vgc_bitmap_set(cs.mark_bits, ci)
	n_marked := vgc_verify_mark_closure_n(false)
	C.vgc_bitmap_clear(cs.mark_bits, ci)
	n_unmarked := vgc_verify_mark_closure_n(false)
	if c_was != 0 {
		C.vgc_bitmap_set(cs.mark_bits, ci)
	}
	if h_was == 0 {
		C.vgc_bitmap_clear(hs.mark_bits, hi)
	}
	return 0, n_marked, n_unmarked
}

// vgc_span_init_zero_selftest (cx-home/v#105 S8): under -d vgc_closonly / -d vgc_verify
// a span handed out again starts zeroed, so the closure verifier never reads a
// previous size class's words in a slot whose owner was stopped between the
// slot's claim and its own memset (the S8 soak's NOSCAN 'c105' lines: the
// span's newest slot, free_index = slot + 1, holding an old context's bytes).
// The span is a descriptor over a malloc'd buffer filled with 0xab; its slot is
// a live span's, whose in-use bit is already set, so vgc_span_init's publish
// changes no heap bit. Answers the bytes left nonzero (-1: no live span found).
pub fn vgc_span_init_zero_selftest() int {
	probe := unsafe { malloc(64) }
	live := vgc_find_span(probe)
	if live == unsafe { nil } || !live.in_use {
		return -1
	}
	class_idx := u8(C.vgc_size_class(u32(48)))
	npages := C.vgc_get_class_npages(int(class_idx))
	n := usize(npages) * usize(vgc_page_size)
	buf := unsafe { C.malloc(n) }
	if buf == unsafe { nil } {
		return -1
	}
	unsafe { C.memset(buf, 0xab, n) }
	mut s := VGC_Span{
		base:   usize(buf)
		npages: u32(npages)
		slot:   live.slot
	}
	vgc_span_init(mut s, class_idx, true)
	mut left := 0
	for i in 0 .. n {
		if unsafe { (&u8(buf))[i] } != 0 {
			left++
		}
	}
	unsafe { C.free(buf) }
	_ = probe
	return left
}
