// vgc_gc_d_vgc.c.v - V Garbage Collector: Mark, sweep, and orchestration
// Translated from Go's runtime GC (mgc.go, mgcmark.go, mgcsweep.go, mgcwork.go, mgcpacer.go)
// Concurrent tri-color mark-and-sweep with parallel marking.

@[has_globals]
module builtin

// ============================================================
// GC Orchestration (translated from Go's runtime.gcStart, gcMarkDone, gcMarkTermination)
// ============================================================

// cx #316: per-cycle safe-region coverage snapshot. Written ONLY by the
// collector (exclusive under cache_lock across the whole cycle): reset in the
// park-wait count loop (cooperative) / suspend loops (legacy, concurrent-mark),
// set at the suspend loop's authoritative safe==1 read, consumed by
// vgc_scan_suspended_roots and the vgc_passive coverage probe. A snapshot —
// not a live re-read — so the scan and the probe see EXACTLY the set the
// suspend loop exempted, even if a thread flips safe mid-cycle (it then spins
// in its exit handshake; its recorded roots stay valid — see
// vgc_safe_exit_handshake in vgc_platform.h). cx-home/v#27: the snapshot is
// VGC_Cache.cov_safe, per slot — no array sized to a cap.

// cx #316 observability: mach suspensions actually ACKed across all STW cycles
// (collector-exclusive increments). The safe-region selftest asserts this does
// NOT advance while the only other thread is parked in a safe region — i.e.
// the STW suspend set really is the awake set.
__global vgc_stat_mach_suspends = u64(0)

// cx #973: data-segment root ranges, CACHED at vgc_init (single-threaded,
// load-constructor context) instead of re-derived inside every STW window.
// vgc_data_segments calls the platform loader (_dyld_get_image_header/dladdr
// on darwin, dl_iterate_phdr on linux), which takes the LOADER LOCK — and a
// mach-suspended straggler can be frozen HOLDING that lock (the committed #973
// sample has one frozen in libSystem_atfork_parent mid-fork), deadlocking the
// collector inside vgc_mark_roots. The ranges are static per loaded image
// (main executable + the image carrying vgc), so deriving them once outside
// STW removes every loader-lock acquisition from the collector. 8 slots: 3
// mach-o data segments x 2 images, or the writable ELF PT_LOADs of both.
__global vgc_seg_lo = [8]usize{}
__global vgc_seg_hi = [8]usize{}
__global vgc_stw_plan_ns = u64(0)
__global vgc_nseg = int(0)

// cx #973: derive + cache the data-segment root ranges. Called from vgc_init
// (before any second thread exists). The mark-time fallback in vgc_mark_roots
// exists only for the _vinit-before-vgc_init ordering quirk (spans can be
// allocated before vgc_init runs) and would fire in a still-single-threaded
// world, where the loader lock cannot be held by a frozen peer.
fn vgc_cache_data_segments() {
	vgc_nseg = C.vgc_data_segments(&vgc_seg_lo[0], &vgc_seg_hi[0], 8)
	vgc_nnoscan = C.vgc_noscan_ranges(&vgc_noscan_lo[0], &vgc_noscan_hi[0], 4)
	C.vgc_tc_init() // https://github.com/cx-home/v/issues/125 V1: VGC_TC_GATE, read before any second thread
}

// cx-home/cx-core-code#278: the vnoscan section — the storage cgen gives every
// V const and `__global` of a pointer-free type (Gen.vgc_noscan_storage: an
// int, a float, a bool, an enum, an alias of one). Those words are integers,
// never references, and the data-segment scan read them conservatively: a
// value that falls inside the arenas' address range (on macOS arm64
// 0x1_0000_0000-0x2_0000_0000 = 4.3-8.6 s in nanoseconds, 4-8 GB in bytes)
// rooted whatever was carved there — cx-platform-store's
// `grp_shred_status_wait = 5 * time.second` (0x12a05f200) kept a dropped
// 12 MB array in cx's prof-052 (-d vgc_rootdiag: root=data
// sym=_const_store__grp_shred_status_wait+0 reaches=12000008 B, 91 of 96 red
// runs). The collector's own clocks were listed by hand (vgc_scan_data_range's
// own_los, cx-home/v#45); a program's consts and globals cannot be. One range
// per image (the executable and the image carrying vgc), cached beside the
// segments (vgc_noscan_ranges, vgc_platform.h; vgc_const_word_selftest).
// https://github.com/cx-home/v/issues/133: fixed arrays of such elements are
// in the section too, and mach-o keeps the zero-initialised storage in a
// second, zero-filled section (__vnoscanz): up to two ranges an image.
__global vgc_noscan_lo = [4]usize{}
__global vgc_noscan_hi = [4]usize{}
__global vgc_nnoscan = int(0)

fn C.vgc_noscan_ranges(los &usize, his &usize, max_ranges int) int

// vgc_noscan_word answers whether a data-segment address lies in the vnoscan
// section, i.e. is left out of the root scan (vgc_const_word_selftest's read).
@[markused]
pub fn vgc_noscan_word(addr usize) bool {
	for k in 0 .. vgc_nnoscan {
		if addr >= vgc_noscan_lo[k] && addr < vgc_noscan_hi[k] {
			return true
		}
	}
	return false
}

// cx-home/v#15: the current cycle's phase stamps (ns), written by the collector
// under STW, read by vgc_gctrace_emit for the VGC_GCTRACE=2 phase line:
// 0 world stopped, 1 mark bits cleared, 2 suspended roots scanned, 3 data
// segments scanned, 4 stacks scanned, 5 mark drained, 6 marked counted,
// 7 swept. The cycle's t0 and end are vgc_gc_t0 / vgc_gc_last_end.
__global vgc_ph = [8]u64{}

// cx-core-code#392 M0: the instructions the process retired at each phase
// stamp (vgc_phi, beside vgc_ph), read only under VGC_GCTRACE=2 for its
// `instr` line: the phases retire instructions at different rates (the mark
// 24-28 an ns, the data roots 7, the sweep 10-16 on the design's probe), so a
// phase's cost in instructions is a counter read, not its time. macOS reads
// proc_pid_rusage(RUSAGE_INFO_V4).ri_instructions (one syscall, ~7.7 k
// instructions, counted inside the phase that follows it); elsewhere 0. The
// `drain` counters (vgc_mtr) count the objects the mark's drain scanned, the
// permanent and the large ones apart, and the re-scan's selection: objects
// scanned because their span (or, under cx-home/v#392 K1, their 64 B granule)
// was dirty against those young_bits named, with their bytes.
$if macos {
	#include <libproc.h>
}

fn C.proc_pid_rusage(pid int, flavor int, buf voidptr) int
fn C.getpid() int
fn C.vgc__ws(s &char) // the collector's own writer: write(2), no lock (vgc_platform.h)
fn C.vgc__wdec(v u64) // a decimal through vgc__ws

__global vgc_phi = [16]u64{}

// the clock at the count's end (VGC_GCTRACE=2's note_us=)
__global vgc_note_t0 = u64(0)
// 0 drain objs, 1 drain bytes, 2 drain perm objs, 3 drain perm bytes, 4 drain
// large objs, 5 drain large bytes
__global vgc_mtr = [8]u64{}
__global vgc_mtr_w = [256]u64{}
// the re-scan's selection (vgc_rescan_perm_span, by marker w at stride 8):
// 0 objects selected by dirt, 1 their bytes, 2 objects selected by young_bits
// alone, 3 their bytes
__global vgc_mtr_rs = [256]u64{}
// the deferred candidates (cx-home/v#115) still named at the last pass: count, bytes
__global vgc_mtr_defer = [2]u64{}
// the objects the promotion's own scan read (vgc_perm_promote_scan, cx-home/v#134 V2): count,
// bytes; 2 the objects of earlier promotions an exclusion took back (each such
// promotion dirties every permanent span)
__global vgc_mtr_promo = [3]u64{}
// the objects of earlier promotions the current promotion's exclusion took back
__global vgc_perm_excluded_old = u64(0)
// https://github.com/cx-home/v/issues/134 V2: VGC_PERM_EXCL_OLD=1 — the
// exclusion takes back an earlier promotion's object too (vgc_perm_exclude_one),
// read before the first stop (vgc_perm_obj_dirty_init); default 0
__global vgc_perm_excl_old_on = 0
// the heap pointers resolved (vgc_meter_ptr), by marker at stride 8, and the
// phase the collector is in for them: 0 none, 1 the permanent re-scan, 2 the drain
__global vgc_mtr_ptr = [256]u64{}
__global vgc_mtr_ph = 0
// The counts are never left where a root scan reads them: a process's
// instruction and cycle counts (4-5 G a few seconds in) fall inside the
// heap's address range, so the rusage record is written into an os-allocated
// block no scan reads (not a stack buffer: -d vgc_cm_verify's re-mark read
// its stale words as pointers and reported misses — 10 of 100 runs of
// permanent/obj_dirty.v), and a stamp carries bit 63 (vgc_instr_tag), which
// no heap address has; the differences the trace prints cancel it.
const vgc_instr_tag = u64(1) << 63

__global vgc_instr_buf = &u64(unsafe { nil })

@[noinline]
fn vgc_instr_now() u64 {
	if vgc_gctrace < 2 {
		return vgc_instr_tag
	}
	$if macos {
		if vgc_instr_buf == unsafe { nil } {
			vgc_instr_buf = unsafe { &u64(C.vgc_os_alloc(512)) }
			if vgc_instr_buf == unsafe { nil } {
				return vgc_instr_tag
			}
		}
		C.proc_pid_rusage(C.getpid(), 4, voidptr(vgc_instr_buf))
		return unsafe { vgc_instr_buf[31] } | vgc_instr_tag
	} $else {
		return vgc_instr_tag
	}
}

// cx-core-code#392 M0: one drained object, on marker w's own counters
// (vgc_mtr_w, stride 8; summed by vgc_meter_drain_sum)
@[noinline]
fn vgc_meter_drain(span &VGC_Span, obj_addr usize, w int) {
	o := w * 8
	sz := u64(span.elem_size)
	vgc_mtr_w[o]++
	vgc_mtr_w[o + 1] += sz
	if span.perm != 0 && span.perm_bits != unsafe { nil } && span.elem_size != 0
		&& C.vgc_bitmap_get(span.perm_bits, u32((obj_addr - span.base) / usize(span.elem_size))) != 0 {
		vgc_mtr_w[o + 2]++
		vgc_mtr_w[o + 3] += sz
	}
	if span.nelems == 1 {
		vgc_mtr_w[o + 4]++
		vgc_mtr_w[o + 5] += sz
	}
}

// cx-core-code#392 M0: one heap pointer vgc_shade resolved in the re-scan
// — VGC_GCTRACE=3 only: the count costs the mark ~60 instructions a pointer,
// so the =2 instr line is read without it
// (vgc_mtr_ph 1) or the drain (2), by its target: permanent / already marked
// / newly marked (vgc_mtr_ptr, marker w at stride 8: re-scan 0-2, drain 3-5)
@[noinline]
fn vgc_meter_ptr(span &VGC_Span, idx u32, was int, w int) {
	cls := if span.perm != 0 && span.perm_bits != unsafe { nil }
		&& C.vgc_bitmap_get(span.perm_bits, idx) != 0 {
		0
	} else if was != 0 {
		1
	} else {
		2
	}
	vgc_mtr_ptr[w * 8 + (vgc_mtr_ph - 1) * 3 + cls]++
}

// vgc_meter_drain_sum folds the markers' drain counters into vgc_mtr[0..5]
// and clears them
fn vgc_meter_drain_sum() {
	for k in 0 .. 6 {
		vgc_mtr[k] = 0
	}
	for w in 0 .. vgc_max_markers {
		for k in 0 .. 6 {
			vgc_mtr[k] += vgc_mtr_w[w * 8 + k]
			vgc_mtr_w[w * 8 + k] = 0
		}
	}
}

@[inline]
fn vgc_ph_us(a u64, b u64) u64 {
	if b > a {
		return (b - a) / 1000
	}
	return 0
}

// vgc_gc_start triggers a garbage collection cycle.
// Translated from Go's gcStart() in mgc.go.
// Flow: sweep termination (STW) -> full STW mark -> sweep -> resume.
// Invoked via the vgc_run_gc_spilled trampoline (vgc_platform.h), which has
// already recorded THIS thread's stack range with callee-saved registers
// spilled — so vgc_gc_start must NOT re-record the collector's own range.
@[export: 'vgc_gc_start']
fn vgc_gc_start() {
	mut minor := false
	if vgc_perm_obj_dirty < 0 {
		vgc_perm_obj_dirty_init() // cx-core-code#392 K1, before any stop
	}
	$if vgc_concurrent ? {
		// cx-private#1910: the concurrent-mark cycle (two stops, the mark beside
		// the mutators) when the last mark's work was long enough to be worth
		// its second root scan and the dirty re-scan — the same 1 ms the marker
		// pool engages at — else the stop-the-world cycle below. Measured on
		// the door (27 threads, ~60 MB marked, VGC_HEADROOM_MB=4): STW pause
		// p50 129 ms / p99 443 ms, concurrent 8.9 / 17.6 ms; on the k=8 echo
		// (2 MB marked, a 1.2 ms mark): STW 3.4 ms, concurrent 5-8 ms. VGC_CM=0
		// never, VGC_CM=1 always, VGC_CM_MIN_US the threshold.
		// The concurrent cycle scans the roots a second time at termination, so
		// it pays when the mark is the larger part: the last mark's work at
		// least VGC_CM_MIN_US AND at least twice the last root scan (suspended
		// registers + data segments + stacks). The k=8 echo (mark 1.2 ms, roots
		// 0.9 ms) stays on the STW cycle; the door (mark 20-40 ms, roots 1-2 ms)
		// takes the concurrent one.
		// The feedback (vgc_cm_backoff, vgc_d_vgc.c.v): a concurrent cycle whose
		// stops were no shorter than the last STW pause sends the next cycles
		// here, and the concurrent cycle is probed again after them.
		// cut 1: and only when the middle's births are forecast to fit twice
		// the born bound (vgc_cm_born_fits) — sixteen hot allocators at ~10
		// GB/s put 300 MB through a 30 ms middle, a probe that lost before it
		// ran; the bound's throttle (vgc_cm_throttle) is the guarantee.
		// cx-home/v#15: the promotion cycle is stop-the-world under every VGC_CM
		// (an object born in a concurrent middle is filled after the stop with
		// no barrier, so it must not be promoted)
		promote := vgc_perm_mode != 0
			&& ((vgc_perm_on == 0 && vgc_perm_cycle != 0 && vgc_heap.gc_cycle + 1 >= vgc_perm_cycle)
			|| vgc_perm_request)
		// cx-home/v#56 step 2: a minor cycle stops the world; the concurrent
		// cycle is a full one. Lever 11: the test below reads the last FULL
		// cycle's mark work and root scan (a minor keeps its own records,
		// vgc_minor_mark_last_work_ns / vgc_minor_root_last_ns), so the full
		// that closes a run of minors is judged as the full before it was —
		// judged by the minor's 0.3 ms mark it ran stop-the-world every time
		// (binary-trees 18 cx interpreted: 88 fulls, 1,450 ms of stops).
		// The plan is this call's answer, not the cycle's: a call that loses the
		// phase CAS below (every mutator over the trigger beside a concurrent
		// middle reaches here) must leave the running cycle's kind alone, so
		// vgc_minor_this_cycle is written only after the CAS is won.
		minor = vgc_minor_plan(promote)
		if !promote && !minor && (vgc_cm_mode == 1
			|| (vgc_cm_mode == 2 && vgc_cm_backoff == 0 && vgc_mark_last_work_ns >= vgc_cm_min_ns
			&& vgc_mark_last_work_ns >= 2 * vgc_root_last_ns && vgc_cm_born_fits())) {
			vgc_gc_start_concurrent()
			return
		}
	}
	// Only one GC at a time
	mut expected := vgc_phase_off
	if !C.vgc_atomic_cas_u32(&vgc_heap.gc_phase, &expected, vgc_phase_mark) {
		return
	}
	if !vgc_pace_due() {
		C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_off)
		return
	}
	$if vgc_concurrent ? {
		vgc_minor_this_cycle = minor // this cycle's kind, now that it is this thread's cycle
		// one backoff cycle spent (after the CAS: every thread that reached the
		// pacer calls in for the same cycle). cx-home/v#56: a minor cycle
		// spends one too — under the young regime a back-off of 8, 16, 32, 64
		// cycles holds 1, 2, 4, 8 stop-the-world fulls (one probe a run of
		// minors), the old collector's cadence of probes in fulls
		if vgc_cm_backoff > 0 {
			vgc_cm_backoff--
		}
	}
	// cx-home/v#17: the collector's own carves never wait for its collection
	vgc_gc_owner = C.vgc_get_cache_idx()
	$if vgc_concurrent ? {
		vgc_cm_this_cycle = false
	}
	vgc_gc_t0 = C.vgc_now_ns() // cycle-cost measurement for the adaptive pacer (#71)
	if vgc_gctrace >= 2 {
		vgc_tm_note_start()
	}
	vgc_gc_cpu_t0 = C.vgc_thread_cpu_ns() // cx-home/v#42: the cost in CPU time
	vgc_gc_proc_cpu_t0 = C.vgc_process_cpu_ns() // cx-home/v#101: the program's CPU up to this cycle
	vgc_gc_wait_cpu = 0
	// cx-home/v#16: this cycle's marker count, and the pool threads created
	// BEFORE the world stops (see vgc_mark_workers_cfg).
	vgc_mark_nworkers_cur = vgc_mark_plan()
	vgc_walk_nworkers_cur = vgc_walk_plan() // fable-v16: the span walks' count

	// Take free_spans_lock for the WHOLE cycle, BEFORE stopping the world, so no
	// mutator is ever frozen mid-vgc_get_free_span holding it (which, if the lock
	// were then stolen, would resume into a corrupted free list and hand out a span
	// with a garbage base). Acquired while mutators still run, a current holder
	// releases promptly; thereafter the collector owns it and vgc_put_free_span
	// (collector-only) runs lock-free. Released right after sweep, before resume.
	// (Lock order: free_spans_lock then cache_lock; no mutator holds free_spans_lock
	// and then waits on cache_lock, so no deadlock.)
	// The cooperative-safepoint collector (DEFAULT) must NOT hold any allocator lock
	// while waiting for mutators to self-park (a thread blocked on the lock can't reach
	// the poll) — it acquires free_spans_lock + runs sweep_finish AFTER the park wait,
	// below. Only the legacy mach-suspend collector (-d vgc_legacy_stw) takes it up-front.
	$if vgc_legacy_stw ? {
		C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
		// === Phase 1: Sweep Termination (STW) ===
		// Ensure any previous sweep is complete
		vgc_sweep_finish()
	}

	// === Stop the world via OS-level mach suspend ===
	// Suspend every live registered mutator (except this collector). Unlike the
	// cooperative alloc-path safepoint (which cannot stop a thread blocked in a
	// syscall or spinning in a tight non-allocating loop), mach thread_suspend
	// stops a thread in ANY state. Mechanism validated standalone in
	// bench/parallel-alloc/suspend_world.c.
	self_idx := C.vgc_get_cache_idx()
	if vgc_watch_addr != 0 {
		vgc_watch_cycles++ // DIAGNOSTIC: count collections observed since the watch was set
		// Per-cycle reset of the root-scan localizers so each cycle's verdict
		// reflects THIS cycle's root scan (not a stale prior cycle's).
		vgc_watch_in_stack = 0
		vgc_watch_in_reg = 0
		vgc_watch_in_spawn = 0
		vgc_watch_rng_cov = 0
		vgc_watch_marked = 0
	}
	C.vgc_trace(5, self_idx, u64(vgc_heap.gc_cycle), u64(vgc_heap.ncaches)) // GC_BEG
	// VGC_Cache.cov_susp records which slots THIS cycle suspended, so resume targets
	// exactly them. Default path: every other registered mutator. Cooperative path:
	// only the stragglers that did not self-park. Used by both branches + the
	// resume loop. cx-home/v#28: every suspend is two passes — request for all,
	// then settle (ack) for all — so N parked stragglers cost one scheduling
	// latency per cycle, not N.
	vgc_stw_plan_ns = C.vgc_now_ns() - vgc_gc_t0 // https://github.com/cx-home/v/issues/125 V1
	vgc_stw_stop(self_idx)

	// Clear mark bits on all spans (prepare for new cycle); a minor cycle keeps
	// them — every marked object is old (cx-home/v#56 step 2)
	vgc_ph[0] = C.vgc_now_ns()
	vgc_phi[0] = vgc_instr_now()
	if vgc_minor_this_cycle {
		vgc_span_meta_promote_pending()
	} else {
		vgc_clear_mark_bits()
	}
	vgc_ph[1] = C.vgc_now_ns()
	vgc_phi[1] = vgc_instr_now()
	vgc_watch_snapshot(0) // STAGE 0: post-clear (expect found+in_use+alloc, mark=0)

	// Scan each suspended thread's roots: refresh its stack range from the
	// actual suspended SP and shade its register-resident roots (the exact roots
	// a stack-only scan misses; validated in bench/parallel-alloc/stw_root_scan.c).
	vgc_scan_suspended_roots(self_idx)
	vgc_ph[2] = C.vgc_now_ns()
	vgc_phi[2] = vgc_instr_now()
	vgc_watch_snapshot(1) // STAGE 1: post suspended-thread reg/stack roots (main's reg holds c)
	$if vgc_rangedump ? {
		// #58 diagnostic: dump EVERY registered thread's post-refresh scan range so a
		// rootfind EXTERNAL holder can be correlated — is it below stack_lo (size under-
		// estimated), above stack_hi (base wrong), or in no range at all (unregistered peer)?
		for di in 0 .. vgc_heap.ncaches {
			dc := unsafe { vgc_cache(di) }
			if dc.registered && dc.mach_port != 0 {
				C.write(2, c'[rangedump] ', usize(12))
				C.vgc_say(0x5a9e, u64(di))
				C.vgc_say(0x5a10, u64(dc.stack_lo))
				C.vgc_say(0x5a11, u64(dc.stack_hi))
				C.vgc_say(0x5aba, u64(dc.stack_base))
			}
		}
	}

	$if vgc_spcheck ? {
		// #58: shadow the exact ranges this cycle's root scan will use. Stragglers'
		// ranges were just refreshed from their captured SP (vgc_scan_suspended_roots);
		// parkers self-recorded theirs in vgc_park_spill. World is stopped: consistent.
		for si in 0 .. vgc_heap.ncaches {
			sc := unsafe { vgc_cache(si) }
			if sc.registered && si < 64 {
				vgc_spchk_lo[si] = sc.stack_lo
				vgc_spchk_hi[si] = sc.stack_hi
				vgc_spchk_cyc[si] = u64(vgc_heap.gc_cycle)
				vgc_spchk_parked[si] = u64(C.vgc_atomic_load_u32(&vgc_cache(si).stopped))
			}
		}
	}

	// === Phase 2: Mark (parallel) ===
	// Enable write barrier (for concurrent correctness)
	vgc_wb_set(1)

	// NOTE: the collector's own stack range was already recorded (with
	// registers spilled) by the vgc_run_gc_spilled trampoline before this
	// function was entered. Do NOT call vgc_refresh_stack_range() here — that
	// would overwrite the range with a higher SP and drop the spilled regs.

	// Scan roots: stacks + globals (conservative scanning)
	vgc_roots_par_n = vgc_roots_plan()
	$if vgc_unaligned_audit ? {
		C.vgc_ua_stop(1)
		vgc_ua_begin(!vgc_minor_this_cycle)
	}
	vgc_mark_roots()
	$if vgc_unaligned_audit ? {
		vgc_ua_defer = false
	}
	// cx-private#1910: the next cycle's selection; cx-home/v#56 lever 11: a
	// minor's record is its own (vgc_minor_root_last_ns), the full's stays
	if vgc_minor_this_cycle {
		vgc_minor_root_last_ns = vgc_ph[4] - vgc_ph[1]
	} else {
		vgc_root_last_ns = vgc_ph[4] - vgc_ph[1]
	}
	vgc_watch_snapshot(2) // STAGE 2: post stack roots

	// Shade in-flight spawn-argument structs. These are live (a freshly created
	// thread is about to read them) but unreachable from any scanned stack during
	// the create->start handoff, because the child is not yet registered. Reading
	// the array without the lock is safe here: the world is stopped, so no mutator
	// can be mid add/remove except one frozen holding the lock, and an entry is
	// only counted after its slot is written. (See vgc_spawn_roots.)
	for i in 0 .. vgc_nspawn_roots {
		root := usize(unsafe { vgc_spawn_roots[i] })
		vgc_shade_spawn_root(root)
		// DIAGNOSTIC (root-scan-miss localizer): is the watched object the spawn
		// arg itself (bit0), or reachable from it via arg->...->c (bit1)? Pins
		// whether the spawn-root drain actually reaches c.
		if vgc_watch_addr != 0 && root != 0 {
			if root == vgc_watch_addr {
				vgc_watch_in_spawn |= 1
			} else {
				vgc_watch_scan_obj(root)
			}
		}
	}
	vgc_watch_snapshot(3) // STAGE 3: post spawn-root shade
	mut mcpu0 := u64(0)
	mut mwait0 := u64(0)
	$if vgc_concurrent ? {
		// cx-home/v#15: the permanent spans written since the last cycle (their
		// objects are black from the clear; what they point to is found here)
		if vgc_perm_on != 0 {
			t_rescan := C.vgc_now_ns()
			vgc_phi[8] = vgc_instr_now()
			// cx-home/v#56: on the markers when the roots were (vgc_roots_plan)
			vgc_rescan_nworkers_cur = vgc_roots_par_n
			vgc_mtr_ph = 1
			vgc_rescan_dirty_spans(false)
			vgc_mtr_ph = 0
			vgc_rescan_nworkers_cur = 1
			vgc_perm_rescan_ns = C.vgc_now_ns() - t_rescan
			vgc_phi[9] = vgc_instr_now()
		}
		if vgc_minor_this_cycle {
			// the cards, cx-home/v#114's lists (Y2, Y5), cx-home/v#155: here, or on the markers
			if vgc_minor_par {
				// the scans are the mark's work wherever they run: left out when one marker ran
				// them here, the next minor's plan read the drain alone and kept to one marker
				mcpu0, mwait0 = vgc_mark_cpu_begin()
			}
			vgc_minor_scan_begin()
		}
	}
	vgc_roots_par_n = 1

	// FULL stop-the-world mark+sweep: the world stays stopped from here through
	// the end of sweep. The previous design resumed mutators here and marked
	// concurrently, but objects allocated DURING the concurrent mark were not
	// alloc-blacked and stack-local pointer writes carry no write barrier, so a
	// freshly-allocated-but-live object (e.g. `last` in a tight alloc loop) was
	// swept -> use-after-free. Keeping the world stopped through sweep removes
	// that entire unsound-concurrency window. (Concurrency is a later perf
	// optimization that must come with alloc-black + a correct barrier.)

	// Parallel mark: drain the work queue (workers only; mutators are stopped)
	if mcpu0 == 0 {
		mcpu0, mwait0 = vgc_mark_cpu_begin()
	}
	vgc_phi[10] = vgc_instr_now()
	vgc_mtr_ph = 2
	vgc_parallel_mark()
	if vgc_minor_this_cycle {
		vgc_minor_scan_end()
	}
	vgc_mtr_ph = 0
	vgc_phi[11] = vgc_instr_now()
	vgc_watch_snapshot(4) // STAGE 4: post parallel-mark drain

	// === Phase 3: Mark Termination (brief STW) ===
	C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_mark_term)

	// Final drain of work queue
	vgc_drain_mark_work(0)
	$if vgc_unaligned_audit ? {
		vgc_ua_finish()
	}
	vgc_ph[5] = C.vgc_now_ns()
	vgc_phi[5] = vgc_instr_now()
	// the next cycle's parallel-mark decision (cx-home/v#16). The
	// single-marker-equivalent work of that mark: n markers took last_ns,
	// so one would have taken about n x last_ns. The next cycle plans its
	// marker count from the WORK, not the wall time a parallel cycle left —
	// planned from the wall time, eight markers that cut a 3 ms mark to 0.6 ms
	// dropped the next cycle back to one marker, which took 3 ms again: the
	// count flapped 1/8 every other cycle and the pool's CPU was spent on
	// marks that one or two markers cover (json-codec 1 MB: user +15 % for
	// wall -5 %). cx-home/v#56 lever 11: a minor cycle's mark goes to the
	// minor's record; the full's (what the concurrent test and the next
	// full's marker plan read) stays until the next full.
	mark_ns := vgc_ph[5] - vgc_ph[4]
	work_ns := mark_ns * u64(if vgc_mark_nworkers_cur > 1 {
		vgc_mark_nworkers_cur
	} else {
		1
	})
	if vgc_minor_this_cycle {
		vgc_minor_mark_last_ns = mark_ns
		vgc_minor_mark_last_work_ns = work_ns
	} else {
		vgc_mark_last_ns = mark_ns
		vgc_mark_last_work_ns = work_ns
	}
	vgc_mark_work_from_cpu(mcpu0, mwait0)
	if vgc_minor_this_cycle {
		vgc_minor_work_sum += vgc_minor_mark_last_work_ns
	}
	vgc_watch_snapshot(5) // STAGE 5: post final drain (mark term)
	$if vgc_concurrent ? {
		// cx-home/v#15: the promotion cycle, and the verifier's full re-mark
		if vgc_perm_mode != 0
			&& ((vgc_perm_on == 0 && vgc_perm_cycle != 0 && vgc_heap.gc_cycle + 1 >= vgc_perm_cycle)
			|| vgc_perm_request) {
			vgc_perm_promote()
		} else {
			if vgc_perm_on != 0 && !vgc_minor_this_cycle
				&& (vgc_perm_defer_n != 0 || vgc_perm_named_n != 0) {
				vgc_perm_deferred_pass() // cx-home/v#115
			}
			vgc_quiet_epoch_tick() // cx-core-code#368 P7 (C5)
		}
		$if vgc_cm_verify ? {
			// https://github.com/cx-home/v/issues/124: the settled set after the
			// promotion, deferred and named passes, before the re-mark's union
			vgc_settled_verify(C.vgc_atomic_load_u64(&vgc_settled_bytes))
			vgc_pborn_verify_marked() // https://github.com/cx-home/v/issues/134 slice V5b
		}
		if vgc_perm_on != 0 || vgc_minor_this_cycle {
			vgc_cm_verify(self_idx)
		}
	}

	// Disable write barrier (cx-home/v#15: the permanent regime stays;
	// cx-home/v#56: the young regime's cards are read and cleared at a full
	// cycle's end; a minor cycle took its cards span by span)
	if vgc_minor_this_cycle {
		vgc_minor_count++
		vgc_minor_cycles++
	} else {
		vgc_minor_count = 0
	}
	// cx-private#2040: an explicit or an OOM-retry collection leaves what it
	// swept in the pool for the thread that asked (vgc_owner_stash_hand)
	vgc_own_forced = C.vgc_atomic_load_u32(&vgc_force_full) != 0
	C.vgc_atomic_store_u32(&vgc_force_full, 0)

	// Compute live bytes from mark bits
	marked := vgc_count_marked()
	vgc_note_t0 = C.vgc_now_ns() // https://github.com/cx-home/v/issues/155: the count's end
	vgc_phi[13] = vgc_instr_now()
	// cx-home/v#56 lever 12: a full cycle arms the young regime by its marked
	// set (vgc_young_end), then the gate's range is set under the stop
	if !vgc_minor_this_cycle {
		vgc_young_end(marked)
	} else if vgc_young_auto {
		vgc_young_minor_note(marked)
	}
	if vgc_young_mode != 0 {
		vgc_young_age_note() // cx-home/v#114: the next minor scans what it notes
	}
	vgc_wb_set(vgc_wb_regime())
	vgc_ph[6] = C.vgc_now_ns()
	vgc_phi[6] = vgc_instr_now()
	vgc_mark_adapt(marked) // cx-home/v#16: the next cycle's marker count
	vgc_grow_gate_prev_marked = C.vgc_atomic_load_u64(&vgc_heap.heap_marked)
	C.vgc_atomic_store_u64(&vgc_heap.heap_marked, marked)
	// Reset heap_live to match what we actually found alive. The per-thread
	// live_delta/alloc_delta (un-flushed accounting) are now stale — `marked` is
	// the true live set — so flush each thread's total-alloc stat and zero both
	// deltas. Safe: the world is stopped, so no mutator is mid-update.
	mut acct_threads := 0
	mut fast_idx := -1 // cx-examples#249: the one counted thread's slot (vgc_acct_fast_idx)
	mut unseen := u64(0) // cx-examples#249: allocated and not flushed at this stop
	mut unseen_max := u64(0)
	stop_top := vgc_acct_stop_max() // https://github.com/cx-home/cx-core-code/issues/414
	vgc_acct_stop_top = stop_top
	for ci in 0 .. vgc_heap.ncaches {
		unsafe {
			// cx-home/v#56: a thread that allocated vgc_acct_flush_min or more
			// since the last stop counts toward the scaled flush — when its bytes
			// are a tenth of the largest thread's or more (cx-core-code#414)
			stop_bytes := vgc_cache(ci).gen_bytes + vgc_cache(ci).alloc_delta
			// https://github.com/cx-home/v/issues/123: the share reads this interval and the one
			// before it (vgc_acct_two), so one short interval beside a helper's burst stays one
			two := vgc_acct_two(stop_bytes, vgc_cache(ci).prev_bytes)
			vgc_cache(ci).stop_bytes = two
			vgc_cache(ci).prev_bytes = stop_bytes
			if stop_bytes >= vgc_acct_flush_min && vgc_acct_share(two, stop_top, vgc_acct_share_div) {
				acct_threads++
				fast_idx = ci
			}
			unseen += vgc_cache(ci).alloc_delta
			if vgc_cache(ci).alloc_delta > unseen_max {
				unseen_max = vgc_cache(ci).alloc_delta
			}
			vgc_heap.total_alloc += vgc_cache(ci).alloc_delta
			vgc_cache(ci).alloc_flushed += vgc_cache(ci).alloc_delta
			vgc_cache(ci).alloc_delta = 0
			vgc_cache(ci).gen_bytes = 0
			vgc_cache(ci).live_delta = 0
		}
	}
	vgc_acct_unseen = unseen
	vgc_acct_unseen_max = unseen_max
	vgc_acct_fast_idx = if acct_threads == 1 { fast_idx } else { -1 }
	vgc_acct_threads_prev = vgc_acct_threads
	vgc_acct_threads = acct_threads
	C.vgc_atomic_store_u64(&vgc_heap.heap_live, marked)

	// === Phase 4: Sweep ===
	vgc_heap.sweep_gen++
	C.vgc_atomic_store_u32(&vgc_heap.sweep_done, 0)
	vgc_heap.sweep_idx = 0
	C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_sweep)

	// Sweep synchronously - it's fast and avoids race conditions
	vgc_watch_snapshot(6) // STAGE 6: immediately pre-sweep (the verdict mark+alloc state)
	$if vgc_closlean ? {
		// #145 deep-fix A: LEAN closure check (SCAN-referrer spans only — see the
		// noscan-skip in vgc_verify_mark_closure). Cheap enough to coexist with bf1.
		vgc_verify_mark_closure()
	}
	$if vgc_closonly ? {
		// #145 deep-fix A: LEAN closure-only oracle. Runs ONLY the marked-referrer →
		// unmarked-referent check (vgc_verify_mark_closure: tags 0xc105 total, 0x5ca0
		// scan-type=definite-bug, + per-edge vgc_verify_report naming holder/victim),
		// WITHOUT the heavy vgc_rootfind_enumerate all-anon-region scan that collapsed
		// throughput to ~3 rps under -d vgc_verify. A closure violation IS the descent
		// miss observed directly (every marked object, not a single sampled watch),
		// under STW. Paired throughput vs cx_coop_det decides whether even this second
		// heap scan masks. Isolated so the rootfind noise/cost can't confound.
		vgc_verify_mark_closure()
	}
	$if vgc_verify ? {
		// DEBUG: verify the mark reached closure before we free anything. Runs
		// fully inside this STW window (world stopped), so it does NOT perturb the
		// mutator/collector timing the residual depends on — unlike per-word probes.
		vgc_verify_mark_closure()
		// DEBUG: locate the missed root for any swept-while-live object by scanning
		// every writable non-arena region (thread stacks / libc heap / anon mmaps)
		// for pointers to allocated-but-unmarked objects.
		vgc_rootfind_count = 0
		C.vgc_rootfind_enumerate(u64(vgc_arena_lo), u64(vgc_arena_hi))
		if vgc_rootfind_count > 0 {
			C.vgc_say(0x4007, u64(vgc_rootfind_count)) // ROOT(find) total this cycle
		}
	}
	// Protect mcache-RESIDENT spans from reclamation this cycle (residual #4 fix — see
	// vgc_protect_cached_spans). MUST run under STW, after mark, before sweep, while
	// gc_cycle still holds THIS cycle's value (it is bumped only after the sweep).
	vgc_stop_cache_drain_stw(self_idx) // https://github.com/cx-home/v/issues/125 V5
	vgc_srl_ready = false // cx-home/v#130: the log was this stop's
	vgc_protect_cached_spans()
	C.vgc_trace(9, self_idx, u64(vgc_heap.gc_cycle), 0) // SWEEP0
	vgc_do_sweep()
	vgc_ph[7] = C.vgc_now_ns()
	vgc_phi[7] = vgc_instr_now()
	// cx-home/v#16: the three walks' time, for the next cycle's walker count
	vgc_walk_adapt((vgc_ph[1] - vgc_ph[0]) + (vgc_ph[6] - vgc_ph[5]) + vgc_ph_swalk_ns)
	C.vgc_trace(10, self_idx, u64(vgc_heap.gc_cycle), 0) // SWEEP1

	// Drop mcache slots whose cached span sweep just recycled to the pool (and the
	// tiny cursor). Must run while the world is still stopped, after sweep. Without
	// this, threads resume holding pointers to freed/decommitted spans -> reuse breaks
	// (unbounded arena growth) and the next alloc faults. See vgc_fixup_caches.
	vgc_fixup_caches()

	// Advance the cycle counter + recompute the next-GC trigger while the world is
	// STILL STOPPED — BEFORE resume. gc_cycle is read by mutators to stamp a freshly
	// acquired span's `sweep_gen` (vgc_span_alloc / vgc_central_get_span), and the
	// sweep's in-flight guard (vgc_sweep_span) recycles an empty span only when
	// `sweep_gen != gc_cycle`. Bumping gc_cycle AFTER resume left a tiny but real
	// window: a mutator that acquired an empty, still-in-flight span between resume
	// and the bump stamped it with the OLD cycle, so the NEXT cycle's sweep saw
	// `sweep_gen != gc_cycle` and recycled that span out from under the mutator — a
	// use-after-free (the residual sporadic crash under concurrent HTTP load; found
	// with ThreadSanitizer as a gc_cycle race between vgc_gc_start and vgc_span_alloc).
	// The sweep above already ran at the pre-bump cycle, so it still correctly skipped
	// spans acquired during THIS cycle. Doing the bump here closes the window: every
	// post-resume acquisition stamps exactly the cycle the next sweep checks against.
	vgc_update_trigger()
	$if vgc_concurrent ? {
		// cx-private#1910: what the next concurrent cycle's stops are judged by
		// — the last stop-the-world FULL's pause; cx-home/v#56 lever 11: a
		// minor's stop is not written here (a concurrent full whose two stops
		// read ~1.3 ms "lost" against the minor's ~1 ms and the back-off sent
		// the next 8, 16, 32, 64 cycles to stop-the-world fulls: binary-trees
		// 18 cx interpreted, 36 of the 44 fulls at 49 MB live stop-the-world
		// with the concurrent test itself already judged by the full's mark)
		if !vgc_minor_this_cycle && vgc_gc_last_end > vgc_gc_t0 {
			vgc_stw_last_pause_ns = vgc_gc_last_end - vgc_gc_t0
			vgc_stw_last_marked = vgc_full_marked // https://github.com/cx-home/v/issues/119
		}
	}
	vgc_gctrace_emit()
	// cx-private#2040: after the trim, the defrag and the trace line saw the
	// whole free set, each parked allocating thread gets back its own spans
	vgc_owner_stash_hand(self_idx)
	vgc_heap.gc_cycle++
	vgc_heap.total_alloc_at_gc = C.vgc_atomic_load_u64(&vgc_heap.total_alloc)

	$if vgc_unaligned_audit ? {
		C.vgc_ua_stop(0)
	}
	vgc_stw_resume(self_idx)
	$if vgc_unaligned_audit ? {
		// cx-home/v#74 piece 4: the stop's lines are named (dladdr) and written
		// only now — a thread stopped inside dlopen holds dyld's lock
		C.vgc_ua_flush()
	}

	C.vgc_trace(12, self_idx, u64(vgc_heap.gc_cycle), 0) // GC_END
	vgc_gc_owner = -1
	C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_off)
}

// vgc_stw_stop stops the world for the collector on this thread (cx-private#1910:
// the one stop both collectors use): the cooperative park wait, the allocator
// locks, the two-pass straggler suspend with safe-region coverage (or, under
// -d vgc_legacy_stw, a mach suspend of every registered thread), the passive
// probe, the work-queue reset and the span-stash drain. On return every other
// mutator is parked, safe or suspended, and this thread holds cache_lock,
// free_spans_lock, vgc_heap.lock, every central lock and the spawn-root lock.
// vgc_wait_cpu_begin / _end bracket one of the collecting thread's waits
// (cx-home/v#42): the CPU the wait spun is added to vgc_gc_wait_cpu, which the
// pacer takes off the cycle's cost. Only the collecting thread calls them.
@[inline]
fn vgc_wait_cpu_begin() u64 {
	if vgc_pacer_wall != 0 || vgc_gc_cpu_t0 == 0 {
		return 0
	}
	return C.vgc_thread_cpu_ns()
}

@[inline]
fn vgc_wait_cpu_end(t0 u64) {
	if t0 != 0 {
		t1 := C.vgc_thread_cpu_ns()
		if t1 > t0 {
			vgc_gc_wait_cpu += t1 - t0
		}
	}
}

fn vgc_stw_stop(self_idx int) {
	$if !vgc_legacy_stw ? {
		// #63 COOPERATIVE STW (DEFAULT; -d vgc_legacy_stw reverts to legacy mach-suspend-all):
		// request a cooperative stop; each RUNNING
		// mutator self-parks at the alloc-path poll (vgc_d_vgc.c.v:1407 -> vgc_safepoint ->
		// vgc_park_spill), self-spilling its own callee-saved registers onto its own
		// scanned stack — the SAME sound shape as the collector's setjmp self-scan
		// (vgc_run_gc_spilled). This removes the arbitrary-PC EXTERNAL register scan that is
		// the residual #63 root miss. Threads not reaching a poll within the bounded wait
		// (blocked in a syscall — thread_get_state capture PROVEN complete, GAP-1 — or in a
		// tight non-allocating loop) are mach-suspended as a fallback. Lock order: hold NO
		// allocator lock while waiting (else an allocating thread blocks before it can
		// reach the poll), take them AFTER, then mach-suspend stragglers (which, being
		// non-allocating/blocked, hold no allocator lock — preserving the
		// no-frozen-lock-holder invariant).
		C.vgc_mutex_lock(&vgc_heap.cache_lock) // registration gate (held across the cycle)
		C.vgc_atomic_store_u32(&vgc_heap.gc_stopped_count, 0)
		// Bump the stop-cycle generation BEFORE raising the flag: a parker that
		// enters because it saw the flag reads the seq of THIS cycle. The suspend
		// loop below trusts stopped==1 only with a matching park_seq — a stale
		// park from the previous back-to-back cycle is a WAKING (running) thread
		// and is signal-suspended like any straggler (#57/#58/#63/#145).
		_ = C.vgc_atomic_add_u32(&vgc_heap.gc_stop_seq, 1)
		C.vgc_stop_flag_raise(&vgc_heap.gc_stop_flag)
		// cx #316: threads inside a GC-safe blocking region are excluded from the
		// park-wait target — they never reach an alloc poll while parked, so
		// counting them only burns the plateau budget every cycle. The load of
		// `safe` is AFTER the seq_cst gc_stop_flag store above (the Dekker pairing
		// with vgc_safe_exit_handshake), and this count is a wait HEURISTIC only:
		// authoritative coverage is the suspend loop below, which re-derives every
		// thread's state. vgc_safe_cov[] is reset here (collector-exclusive under
		// cache_lock) and set at the authoritative read.
		mut want := u32(0)
		for i in 0 .. vgc_heap.ncaches {
			mut c := unsafe { vgc_cache(i) }
			c.cov_safe = false
			c.cov_req = false
			c.cov_susp = false
			if c.registered && i != self_idx && c.mach_port != 0
				&& C.vgc_atomic_load_u32(&vgc_cache(i).safe) == 0 {
				want++
			}
		}
		// Bounded wait: an ACTIVELY-ALLOCATING thread (the victim MatchEnv.clone path)
		// polls vgc_maybe_gc constantly and self-parks within microseconds; a thread
		// blocked in a syscall (kevent/recv) or a tight non-allocating loop never reaches
		// the poll, so waiting for it is pure waste — it is mach-suspended below. Keep the
		// wait short (just long enough for allocating threads to hit their next poll) so the
		// per-GC cost stays negligible. (20M spun ~tens of ms EVERY GC because an idle
		// listener thread never parks -> ~1.8x single-reactor slowdown; 200k is ~100x less.)
		sw0 := C.vgc_now_ns() // https://github.com/cx-home/v/issues/125 V1 diagnostic: the stop's parts
		C.vgc_dsc_addk(12, u64(want))
		$if vgc_wait_full ? {
			// #145 DIAGNOSTIC DISCRIMINATOR (quiescence wait): give EVERY running
			// mutator unbounded time to self-park (self-spill) instead of being
			// mach-suspended at an arbitrary PC and scanned by the legacy external
			// scanner. Wait until either all registered threads parked OR the parked
			// count plateaus for a long stretch — a plateau means the remaining
			// threads are syscall-blocked (idle listener) / tight non-allocating
			// loops, which never reach a poll and are mach-suspended below (sound for
			// syscall-blocked per GAP-1). If the sweep-while-live oracle goes SILENT
			// under this build (paired vs the bounded default), the root cause is the
			// mach-suspend-of-a-running-mutator external-scan fallback (H1).
			mut last := u32(0xffffffff)
			mut stable := u64(0)
			for C.vgc_atomic_load_u32(&vgc_heap.gc_stopped_count) < want {
				cur := C.vgc_atomic_load_u32(&vgc_heap.gc_stopped_count)
				if cur == last {
					stable++
					if stable > u64(200000000) {
						break
					}
				} else {
					stable = 0
					last = cur
				}
				C.vgc_atomic_fence()
			}
		} $else {
			// Bounded wait: an ACTIVELY-ALLOCATING thread polls vgc_maybe_gc constantly
			// and self-parks within microseconds; a syscall-blocked / tight-loop thread
			// never reaches the poll, so it is mach-suspended below. Keep it short so the
			// per-GC cost stays negligible.
			// PLATEAU early-exit (#71): `want` counts EVERY other registered mutator,
			// including permanently-blocked ones (main in thread-join, idle listeners in
			// kevent) that will never park — with any such thread present the plain
			// bounded wait burned the FULL spin budget every cycle, a fixed ~ms of pause
			// regardless of heap size. That floor fed the adaptive pacer's overhead
			// measurement and dragged the headroom (and RSS) up for programs whose GC
			// work is otherwise tiny. Instead, once the parked count stops advancing for
			// a stretch generously longer than any allocating thread's inter-poll gap
			// (a span refill is at most ~1024 bump allocations away), the remaining
			// threads are blocked/non-allocating by construction — stop waiting and
			// mach-suspend them (the designed-sound straggler path, GAP-1).
			// Plateau size: an allocating thread's worst-case inter-poll gap is one
			// span refill away (~1024 bump allocations, ~tens of us); 2000 pause-loop
			// iterations comfortably covers it while keeping the no-parker exit under
			// ~0.1 ms. cpu_pause, not a seq_cst fence: the acquire load already gives
			// the needed ordering, and 20k fence iterations alone cost ~1 ms of pause.
			mut spins := 0
			mut stable := 0
			mut last_stopped := u32(0xffffffff)
			wcpu := if C.vgc_atomic_load_u32(&vgc_heap.gc_stopped_count) < want {
				vgc_wait_cpu_begin()
			} else {
				u64(0)
			}
			for C.vgc_atomic_load_u32(&vgc_heap.gc_stopped_count) < want && spins < 200000 {
				cur := C.vgc_atomic_load_u32(&vgc_heap.gc_stopped_count)
				if cur != last_stopped {
					last_stopped = cur
					stable = 0
				} else {
					stable++
					if stable > 2000 {
						// https://github.com/cx-home/v/issues/141 S2d: on the driver's stop the
						// thread that handed the cycle over is an allocating thread by
						// construction; it gets up to vgc_cm_bg_park_ns to reach its poll
						if !vgc_cm_bg_trig_running(sw0) {
							break
						}
						stable = 0
					}
				}
				C.vgc_cpu_pause()
				spins++
			}
			vgc_wait_cpu_end(wcpu)
		}
		// Now safe to take allocator locks (parkers hold none at the poll site) + finish
		// any lazy sweep from the previous cycle.
		sw1 := C.vgc_now_ns()
		C.vgc_dsc_addk(8, sw1 - sw0)
		C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
		vgc_sweep_finish()
		sw2 := C.vgc_now_ns()
		C.vgc_dsc_addk(9, sw2 - sw1)
		C.vgc_mutex_lock(&vgc_heap.lock)
		for i in 0 .. 136 {
			C.vgc_mutex_lock(&vgc_heap.central[i].lock)
		}
		// SPAWN-ROOT LOCK, same lock-before-suspend discipline (#57/#58/#63/#145
		// ROOT CAUSE): the spawn-roots loop below iterated UNLOCKED on the belief
		// that "the world is stopped, so no mutator can be mid add/remove" — but a
		// DYING worker's exit path (thread_wrapper tail: vgc_spawn_root_remove)
		// runs with NO safepoint and can be past signal delivery (ESRCH => the
		// suspend loop rightly skips it). Its swap-remove moves the LAST entry
		// into a slot the iteration already passed => that entry — a STARTING
		// worker's arg struct carrying its cloned bindings/closures maps — is
		// never shaded => its keys arrays are swept => the new worker begins on
		// freed maps (string_clone segfault; victim = binding-key/worker-name
		// buffers). Holding the lock across the cycle makes the dying thread's
		// remove wait until after the resume, closing the race. Deadlock-free:
		// remove/add hold ONLY this lock, never allocate, never poll, so no
		// frozen holder exists (acquired before any suspension, like the rest).
		C.vgc_mutex_lock(&vgc_spawn_root_lock)
		sw3 := C.vgc_now_ns()
		C.vgc_dsc_addk(10, sw3 - sw2)
		susp0 := vgc_stat_mach_suspends
		// Mach-suspend only stragglers (registered, not self, not self-parked). Allocator
		// locks are held first, so a straggler cannot be frozen holding one.
		// Pass 1 (v#28): decide, and REQUEST every suspend (no ack waited here).
		for i in 0 .. vgc_heap.ncaches {
			mut c := unsafe { vgc_cache(i) }
			C.vgc_trace(6, i, if c.registered { u64(1) } else { u64(0) }, u64(c.mach_port))
			if c.registered && i != self_idx && c.mach_port != 0
				&& (C.vgc_atomic_load_u32(&vgc_cache(i).stopped) == 0
				|| c.park_seq != C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq)) {
				// cx #316: the AUTHORITATIVE safe-region read. A thread seen safe==1
				// here holds no in-flight GC state (contract at vgc_safe_enter_spill):
				// its roots are its entry-time stack prefix (already in stack_lo/hi)
				// plus its safe_regs snapshot — skip suspension entirely. Ordering:
				// this load is after the seq_cst gc_stop_flag store, so a thread
				// waking concurrently either published safe=0 first (seen here ->
				// mach-suspended below as a straggler mid-handshake, externally
				// scanned) or reads gc_stop_flag==1 in its exit handshake and blocks
				// until resume — it can never run through mark+sweep uncovered.
				// vgc_safe_cov[] snapshots the decision so the root scan and the
				// passive probe treat exactly the same set as covered.
				if C.vgc_atomic_load_u32(&vgc_cache(i).safe) != 0 {
					c.cov_safe = true
					continue
				}
				// stopped==1 counts ONLY with a matching park_seq: a stale park from
				// the previous cycle is a WAKING thread that will run through this
				// GC — suspend it like any straggler. cov_susp (pass 2) reflects the
				// ACK, not the attempt: an un-acked target is a gone thread (safe to
				// skip), never a running mutator (the settle waits for live targets).
				c.cov_req = C.vgc_suspend_request(i, c.mach_port) != 0
				$if vgc_serial_suspend ? {
					// A/B lever (cx-home/v#28 bisect): settle each slot right after
					// its request — the pre-two-pass interleaving.
					if c.cov_req {
						c.cov_req = false
						c.cov_susp = C.vgc_suspend_settle(i, c.mach_port) != 0
						if c.cov_susp {
							vgc_stat_mach_suspends++
						}
					}
				}
			}
		}
		// Pass 2: settle every requested suspend (ack / register capture). The
		// settle spins for the acks: its CPU is a wait (cx-home/v#42).
		wcpu2 := vgc_wait_cpu_begin()
		for i in 0 .. vgc_heap.ncaches {
			mut c := unsafe { vgc_cache(i) }
			if c.cov_req {
				c.cov_susp = C.vgc_suspend_settle(i, c.mach_port) != 0
				if c.cov_susp {
					vgc_stat_mach_suspends++
				}
				C.vgc_trace(7, i, u64(c.mach_port), 0)
			}
		}
		vgc_wait_cpu_end(wcpu2)
		C.vgc_dsc_addk(11, C.vgc_now_ns() - sw3)
		C.vgc_dsc_addk(13, u64(vgc_stat_mach_suspends - susp0))
	} $else {
		C.vgc_atomic_store_u32(&vgc_heap.gc_stop_flag, 0) // OS-suspend, not cooperative

		// Serialize thread registration/deregistration with STW: hold cache_lock across the
		// whole cycle. Acquired BEFORE any suspend (no holder frozen); blocks new
		// register/exit until the cycle ends (the create-vs-STW white-allocation race).
		C.vgc_mutex_lock(&vgc_heap.cache_lock)

		// Acquire EVERY allocator lock BEFORE stopping the world, so no mutator is ever
		// mach-suspended mid-critical-section (the thread-churn segv class). The collector
		// never re-enters vgc_heap.lock / central[].lock (mutator-only) and already holds
		// free_spans_lock, so acquisition order is deadlock-free.
		C.vgc_mutex_lock(&vgc_heap.lock)
		for i in 0 .. 136 {
			C.vgc_mutex_lock(&vgc_heap.central[i].lock)
		}
		C.vgc_mutex_lock(&vgc_spawn_root_lock) // see the cooperative branch above

		for i in 0 .. vgc_heap.ncaches {
			// cx #316: the legacy mach-suspend collector deliberately IGNORES safe
			// regions — it suspends every registered thread (a safe thread is just a
			// blocked thread; suspending it is today's proven-sound behavior) and
			// scans everyone externally. Reset the coverage snapshot so the shared
			// root-scan path takes the external branch for all of them.
			mut c := unsafe { vgc_cache(i) }
			c.cov_safe = false
			c.cov_req = false
			c.cov_susp = false
			reg := if c.registered { u64(1) } else { u64(0) }
			C.vgc_trace(6, i, reg, u64(c.mach_port)) // SUSP? (decision inputs for EVERY slot)
			if c.registered && i != self_idx && c.mach_port != 0 {
				c.cov_req = C.vgc_suspend_request(i, c.mach_port) != 0
			}
		}
		wcpu2 := vgc_wait_cpu_begin()
		for i in 0 .. vgc_heap.ncaches {
			mut c := unsafe { vgc_cache(i) }
			if c.cov_req {
				// cov_susp reflects the ACK (see the cooperative branch above).
				c.cov_susp = C.vgc_suspend_settle(i, c.mach_port) != 0
				if c.cov_susp {
					vgc_stat_mach_suspends++
				}
				C.vgc_trace(7, i, u64(c.mach_port), 0) // SUSP! (actually suspended)
			}
		}
		vgc_wait_cpu_end(wcpu2)
	}
	$if vgc_passive ? {
		// #145 LIGHT non-masking STW-completeness probe: at mark time every registered
		// peer must be either self-parked (stopped==1) or mach-suspended (susp[i]). Any
		// peer that is registered, not self, has a mach_port, yet is NEITHER ran free
		// during mark -> its live roots were never scanned (the smoking gun for a
		// sweep-while-live). O(ncaches), once per GC, emits only on anomaly -> no
		// per-word cost, cannot mask the race.
		mut uncovered := u32(0)
		for i in 0 .. vgc_heap.ncaches {
			c := unsafe { vgc_cache(i) }
			if c.registered && i != self_idx && c.mach_port != 0 {
				parked_now := C.vgc_atomic_load_u32(&vgc_cache(i).stopped) != 0
					&& c.park_seq == C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq)
				// cx #316: a safe-region thread is covered by its entry-time
				// stack prefix + register snapshot (vgc_safe_cov, the suspend
				// loop's authoritative decision), not by park or suspension.
				if !parked_now && !c.cov_susp && !c.cov_safe {
					uncovered++
				}
			}
		}
		if uncovered != 0 {
			C.vgc_say(0x57ab, u64(uncovered)) // STW-anomaly: peers running free during mark
		}
	}
	// work_lock is re-entered by vgc_work_put/get during mark; no mutator holds it
	// under full-STW (the write barrier never fires while mutators are frozen), so a
	// plain reset is enough (it is not pre-acquired since the collector re-enters it).
	C.vgc_atomic_store_u32(&vgc_heap.work_lock, 0)
	// cx-private#1910: the parked and safe threads' span stashes return to the
	// pool (free_spans_lock is held, the world is stopped), so the trim, the
	// defrag and the trace line below see the whole free set.
	vgc_tpool_drain_stw(self_idx)
	// cx-home/v#36: a thread inside a GC-safe region gives up its cached spans.
	vgc_safe_cache_drain_stw()
}

// vgc_safe_cache_drain_stw drops the span cache of every thread that is inside a
// GC-safe region at this stop (cov_safe), the shape of a parked channel worker.
// Each class it allocated in left a fresh span in its cache, a few objects into
// 8 KB. 10,000 parked workers kept ~10 spans each (1.25 GB against a 63 MB live
// set), and no other thread could allocate into their free slots (cx-home/v#36).
// A dropped span is the B18 case of vgc_cache_get_span: it stays in allspans,
// and this cycle's sweep returns it to circulation. An empty span goes to the
// free-span pool, and a partly used one is relinked onto central.partial, where
// the next refill of that class (any thread's) takes it. The tiny cursor goes too:
// its block is an allocated object that is swept like any other once nothing
// roots it. SOUND: by the safe-region contract the thread allocates nothing until
// it leaves, and it holds no span pointer across the region (it entered outside
// the allocator). A thread parked at the allocation poll (stopped) or
// mach-suspended (cov_susp) may be frozen mid-carve, so its cache is left alone.
// The drain runs at the stop, before vgc_protect_cached_spans stamps the cached
// spans, so the dropped spans are swept this cycle. On leaving the region the
// thread refills each class it touches from central, once.
fn vgc_safe_cache_drain_stw() {
	for i in 0 .. vgc_heap.ncaches {
		mut c := unsafe { vgc_cache(i) }
		if !c.registered || !c.cov_safe {
			continue
		}
		for sc in 0 .. 136 {
			unsafe {
				c.alloc[sc] = 0
			}
		}
		c.tiny = 0
		c.tiny_offset = 0
	}
}

// https://github.com/cx-home/v/issues/125 V5: at the stop before the sweep, the
// cache slots of every thread that is provably not inside a slot claim are
// emptied, so the sweep treats their spans as any span that has left a cache:
// nothing marked -> the free-span pool; some marked and some free -> the class's
// central.partial; full -> left in allspans (the B18 case of vgc_cache_get_span).
// The skip it replaces (vgc_protect_cached_spans' stamp, cx-private#58) exists
// for a thread SUSPENDED at an arbitrary instruction, which may be between its
// alloc-bit claim and the moment the object's address is anywhere the mark
// scans. On the store's journal row at 768,000 records the skipped cache spans
// were 1.3 to 2.4 MB of in-use span pages holding nothing live (V5a's split, sk)
// against a 4 to 5 MB live set: a class used once a rotation kept a span of dead
// buffers in its slot for a hundred pages.
// WHICH THREADS (the predicate of vgc_tpool_drain_stw): the thread running the
// collection (self_idx), and a thread parked at the safepoint poll THIS stop
// (stopped == 1 with park_seq == gc_stop_seq, not mach-suspended). A thread in a
// safe region already gave its slots up (vgc_safe_cache_drain_stw). A suspended
// straggler (cov_susp) or a stale park keeps its stamp, as before.
// WHY NO CLAIM IS OPEN at those points (pv125-p3a's poll-by-poll review on V
// main e82e79ca36): every park is vgc_safepoint -> vgc_park_spill, reached from
// (a) vgc_maybe_gc, which the allocators call only BEFORE a large allocation (no
// span in hand) or AFTER vgc_span_alloc_obj returned (the object claimed, its
// address in a local, the span local not read again), and in the tiny path after
// cache.tiny = ptr; (b) vgc_wait_gc_done in vgc_span_alloc_once(may_wait) inside
// vgc_cache_get_span's refill — in hand the old full span (not read after) and a
// popped span protected by inflight, the slot written only after the resume;
// vgc_force_collect_body (no claim); (c) vgc_cm_throttle inside vgc_maybe_gc;
// (d) vgc_native_poll_slow on cx native back-edges (no inline allocation).
// vgc_span_alloc_obj itself holds no poll. The collecting thread entered the
// collection from one of the same points.
// KEPT: the tiny cursor — cache.tiny carves from an allocated block that only
// the stamp on its span keeps (vgc_protect_cached_spans stamps it from
// cache.tiny, the slot or not); and each class's shared span (any thread carves
// it under the class lock), stamped there too.
// A STALE WORD in the thread's own frames at a free slot of a span it gives up
// would root whatever another thread later allocates there (cx-private#1886):
// each such slot is claimed first, zeroed and marked (the mark has run), so the
// sweep keeps it as an object nothing reaches and the next collection that finds
// the word gone frees it (vgc_safe_cache_quarantine's rule, at the stop).
// WHERE THE STACK WORDS COME FROM (V5b): the root scan of this stop read the same
// ranges and logged each distinct word that names a slot of a span in use
// (https://github.com/cx-home/v/issues/130, vgc_srl); every thread drained here has
// been stopped since, so the log is what a second read would find, and that read
// cost as much as the mark's own scan of the stack (811,000 instructions a
// collection on https://github.com/cx-home/v/issues/124's walk). The log does not say
// whose stack a word was on: a free slot any drained cache holds is claimed, which
// keeps at most a few more slots a cycle. The callee-saved registers are in it: the
// spill trampoline puts them at the bottom of the scanned range. The collector's own
// frames below that range are not — they are dead once the collection returns, and
// no mark reads them either. With no usable log (it overflowed, or
// VGC_STACK_REFS_LOG=0, or a build whose stack scan is not the aligned-word one) the
// stacks are walked.
// VGC_STOP_FLUSH=0 switches it off.
__global vgc_stop_flush = true
// caches the drain emptied at the last stop: the collecting thread's (0 or 1)
// and parked threads' (the split line's dself= / dpark=, VGC_GCTRACE=2)
__global vgc_stop_drained_self = u64(0)
__global vgc_stop_drained_park = u64(0)
// stack and register words the quarantine read by itself at the last stop, past
// the mark's own scan of the same stacks (the split line's qw=); entries of the
// root scan's log it read instead (ql=); free slots it claimed (qn=)
__global vgc_stop_quar_walked = u64(0)
__global vgc_stop_quar_logged = u64(0)
__global vgc_stop_quar_claimed = u64(0)

// vgc_stop_drains: whether the stop empties cache i's slots (WHICH THREADS, above)
@[inline]
fn vgc_stop_drains(i int, self_idx int, seq u32) bool {
	c := unsafe { vgc_cache(i) }
	if !c.registered || c.cov_safe || c.cov_susp {
		return false
	}
	return i == self_idx || (C.vgc_atomic_load_u32(&vgc_cache(i).stopped) != 0
		&& c.park_seq == seq)
}

// vgc_stop_quarantine_log: the quarantine from the root scan's log, before any slot
// is emptied. Most entries name an object that is allocated and leave at that test.
fn vgc_stop_quarantine_log(self_idx int, seq u32) {
	for w in 0 .. vgc_srl_slots {
		l := unsafe { &vgc_srl[w] }
		for k in 0 .. l.n {
			v := unsafe { l.words[k] }
			mut span, idx := vgc_stop_free_slot(v)
			if span == unsafe { nil } {
				continue
			}
			spc := int(span.class_idx) * 2 + if span.noscan { 1 } else { 0 }
			for i in 0 .. vgc_heap.ncaches {
				if unsafe { vgc_cache(i).alloc[spc] } == span.slot + 1
					&& vgc_stop_drains(i, self_idx, seq) {
					vgc_stop_claim_slot(mut span, idx)
					break
				}
			}
		}
		vgc_stop_quar_logged += u64(l.n)
	}
	$if vgc_cm_verify ? {
		// the walk of the same ranges must find nothing more to claim
		n0 := vgc_stop_quar_claimed
		w0 := vgc_stop_quar_walked
		for i in 0 .. vgc_heap.ncaches {
			mut c := unsafe { vgc_cache(i) }
			if vgc_stop_drains(i, self_idx, seq) && c.stack_lo > 0 {
				vgc_stop_quarantine_range(mut c, c.stack_lo, c.stack_hi)
			}
		}
		vgc_stop_quar_walked = w0
		if vgc_stop_quar_claimed != n0 {
			vgc_srl_missed += vgc_stop_quar_claimed - n0
			C.vgc_say(0x1933, vgc_stop_quar_claimed - n0)
			if vgc_verify_fatal {
				C.abort()
			}
		}
	}
}

fn vgc_stop_cache_drain_stw(self_idx int) {
	vgc_stop_drained_self = 0
	vgc_stop_drained_park = 0
	vgc_stop_quar_walked = 0
	vgc_stop_quar_logged = 0
	vgc_stop_quar_claimed = 0
	if !vgc_stop_flush {
		return
	}
	seq := C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq)
	use_log := vgc_srl_usable()
	if use_log {
		vgc_stop_quarantine_log(self_idx, seq)
	}
	for i in 0 .. vgc_heap.ncaches {
		mut c := unsafe { vgc_cache(i) }
		if !vgc_stop_drains(i, self_idx, seq) {
			continue
		}
		mut any := false
		for sc in 0 .. 136 {
			if unsafe { c.alloc[sc] } != 0 {
				any = true
				break
			}
		}
		if !any {
			continue
		}
		if i == self_idx {
			vgc_stop_drained_self++
		} else {
			vgc_stop_drained_park++
		}
		if !use_log {
			if i == self_idx {
				mut regs := [vgc_safe_spill_words]usize{}
				sp := C.vgc_spill_regs(&regs[0], vgc_safe_spill_words)
				for k in 0 .. vgc_safe_spill_words {
					vgc_stop_quarantine_word(mut c, regs[k])
				}
				vgc_stop_quar_walked += u64(vgc_safe_spill_words)
				vgc_stop_quarantine_range(mut c, sp, c.stack_base)
			} else {
				vgc_stop_quarantine_range(mut c, c.stack_lo, c.stack_hi)
			}
		}
		for sc in 0 .. 136 {
			unsafe {
				c.alloc[sc] = 0
			}
		}
	}
}

fn vgc_stop_quarantine_range(mut c VGC_Cache, lo usize, hi usize) {
	if hi <= lo {
		return
	}
	w := usize(sizeof(usize))
	mut a := (lo + w - 1) & ~(w - 1)
	if a + w <= hi {
		vgc_stop_quar_walked += u64((hi - a) / w)
	}
	for a + w <= hi {
		vgc_stop_quarantine_word(mut c, C.vgc_load_word(a))
		a += w
	}
}

// vgc_stop_quarantine_word: vgc_quarantine_word under the stop, after the mark —
// the claimed slot is marked too, so this cycle's sweep keeps it. The mark bit is
// set directly, not through vgc_alloc_black_hook, and that is right only because
// the mark has finished at both call sites: the stop-the-world cycle's sweep stop
// and the concurrent cycle's second stop (its re-scan and count done, gc_phase
// already vgc_phase_sweep) — a call from any earlier point would need the hook.
@[inline]
fn vgc_stop_quarantine_word(mut c VGC_Cache, v usize) {
	mut span, idx := vgc_stop_free_slot(v)
	if span == unsafe { nil } {
		return
	}
	spc := int(span.class_idx) * 2 + if span.noscan { 1 } else { 0 }
	if unsafe { c.alloc[spc] } == span.slot + 1 {
		vgc_stop_claim_slot(mut span, idx)
	}
}

// vgc_stop_free_slot: the small-object span and slot index a word names when that
// slot is free (its alloc bit clear), else nil
@[inline]
fn vgc_stop_free_slot(v usize) (&VGC_Span, u32) {
	if v < vgc_arena_lo || v >= vgc_arena_hi {
		return unsafe { nil }, 0
	}
	span := vgc_find_span(voidptr(v))
	if span == unsafe { nil } || !span.in_use || span.class_idx == 0 || span.elem_size == 0
		|| span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil } {
		return unsafe { nil }, 0
	}
	idx := u32((v - span.base) / usize(span.elem_size))
	if idx >= span.nelems || C.vgc_bitmap_get(span.alloc_bits, idx) != 0 {
		return unsafe { nil }, 0
	}
	return span, idx
}

@[inline]
fn vgc_stop_claim_slot(mut span VGC_Span, idx u32) {
	byte_i := idx >> 3
	mask := u8(1) << (idx & 7)
	unsafe {
		ab := &u8(voidptr(usize(span.alloc_bits) + usize(byte_i)))
		*ab = *ab | mask
		mb := &u8(voidptr(usize(span.mark_bits) + usize(byte_i)))
		*mb = *mb | mask
		span.alloc_count++
		C.memset(voidptr(span.base + usize(idx) * usize(span.elem_size)), 0, span.elem_size)
	}
	vgc_stop_quar_claimed++
	if vgc_oq_on != 0 {
		vgc_oq_drop(span) // https://github.com/cx-home/v/issues/155: its marks changed after the count
	}
}

// vgc_stw_resume releases the locks vgc_stw_stop took (reverse order), lets the
// cooperative parkers go and resumes exactly the slots the stop suspended.
fn vgc_stw_resume(self_idx int) {
	// cx-home/v#56 lever 3: every mutator is still parked, and every card and
	// dirty bit this stop cleared (vgc_cards_take, vgc_cards_clear, the rescan,
	// the promotion) is cleared by now: the stop count the generated C's second
	// gate compares against moves before any mutator can read it again.
	vgc_wb_epoch++
	// Mark + sweep done — release every allocator lock held across the cycle before
	// resuming, so resumed mutators don't block on them. (Reverse acquisition order.)
	C.vgc_mutex_unlock(&vgc_spawn_root_lock)
	for i in 0 .. 136 {
		C.vgc_mutex_unlock(&vgc_heap.central[i].lock)
	}
	C.vgc_mutex_unlock(&vgc_heap.lock)
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)

	$if !vgc_legacy_stw ? {
		// Release the cooperative parkers: they spin on gc_stop_flag, and the allocator
		// locks are already released above, so they will not block on resume. susp[] (set
		// only for mach-suspended stragglers) is the authoritative resume set, so clearing
		// gc_stop_flag here cannot confuse the resume loop below.
		C.vgc_atomic_store_u32(&vgc_heap.gc_stop_flag, 0)
		// cx-private#1893: parkers past their spin sleep on the flag (vgc_wait_flag_clear).
		C.vgc_wake_flag_waiters(&vgc_heap.gc_stop_flag)
	}

	// Resume the world: mark + sweep are complete, every live object survived, and
	// gc_cycle/trigger are already advanced (above) so resumed mutators stamp spans
	// with the correct cycle. Resume exactly the slots THIS cycle mach-suspended
	// (susp[]); cooperative parkers are released via gc_stop_flag above.
	C.vgc_atomic_fence()
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		if c.cov_susp {
			C.vgc_resume_slot(i, c.mach_port)
			C.vgc_trace(11, i, u64(c.mach_port), 0) // RESUME
		}
	}
	C.vgc_mutex_unlock(&vgc_heap.cache_lock) // release the registration gate
}

// ============================================================
// Concurrent mark (vgc_concurrent, the `-gc e` default since cx-private#1910;
// `-d vgc_stw` builds the stop-the-world collector above) — mark while
// mutators run.
// ============================================================
//
// The cycle has two stops, both the cooperative stop of vgc_stw_stop (park
// at the allocation poll, safe regions, two-pass straggler suspend):
//   (1) START: sweep_finish, clear marks, every thread's roots (suspended
//       registers, data segments, stacks, spawn roots, pins) into the grey
//       set, barrier on, resume.
//   (2) the MIDDLE, world running: the markers drain the grey set (the pool
//       when the plan says so). A mutator's pointer store into a heap object
//       dirties that object's span first (vgc_wb_store, codegen + the builtin
//       bulk mutators); an object born in a scan span sets the span's `born`
//       flag and its own mark bit (vgc_alloc_black_hook) — alloc-GRAY: the
//       object survives this cycle AND its span is re-scanned at termination,
//       so whatever filled it after the hook (decl_assign stores, memdup,
//       realloc's copy, HEAP_vgc) is seen without a barrier.
//   (3) TERMINATION, stopped: the roots again (the stacks moved), every span
//       with dirty or born set re-scanned object by object, the final drain,
//       barrier off, count, protect, sweep (parallel walkers), fixup, trigger,
//       resume. Dirty and born are cleared here only: a concurrent pre-pass
//       that cleared them would race the dirty-BEFORE-store barrier (dirty,
//       pass clears + scans, store lands clean) — unsound under preemption.
// Soundness rests on: every pointer store into a heap object outside the
// codegen barrier is in a builtin that calls vgc_wb_store (array, map,
// channels, arrays.copy); `-d vgc_cm_verify` re-marks the heap from scratch
// under the termination stop and names every object the concurrent mark
// missed (0x1910), the oracle the door and the suite ran under.

// cx-private#1910 cut 1: the births a concurrent middle would see, predicted
// from the allocation since the last cycle over its interval (the rate) times
// the last mark's wall, against twice the born bound (VGC_CM_BORN_PCT of the
// live set, at least 4 MB; 0 = no bound, always fits): the cut's own
// overshoot is about a bound (the stop's latency times the rate), so a probe
// forecast past two bounds would be cut at once and leave that much floating
// garbage for nothing. Read at the trigger, before the stop: the per-thread
// deltas are a racy read, the rate an estimate — the cut (vgc_cm_cut) is the
// bound's guarantee, this is its forecast, so a probe known to lose on space
// is not run. The forecast is deliberately not stricter: a loaded box
// stretches the stop-the-world mark (the door's 22 ms at load 40 against 5 ms
// quiet), and a forecast of twice that mark against one bound sent the door
// — the workload the concurrent cycle is for — to stop-the-world cycles,
// pause p50 1.6 -> 25 ms.
fn vgc_cm_born_fits() bool {
	if vgc_cm_born_pct == 0 || vgc_gc_last_end == 0 {
		return true
	}
	now := C.vgc_now_ns()
	if now <= vgc_gc_last_end {
		return true
	}
	interval := now - vgc_gc_last_end
	mut since := C.vgc_atomic_load_u64(&vgc_heap.total_alloc)
	for ci in 0 .. vgc_heap.ncaches {
		since += unsafe { vgc_cache(ci).alloc_delta }
	}
	if since <= vgc_heap.total_alloc_at_gc {
		return true
	}
	since -= vgc_heap.total_alloc_at_gc
	mut bound := C.vgc_atomic_load_u64(&vgc_heap.heap_marked) * vgc_cm_born_pct / 100
	if bound < vgc_cm_born_min {
		bound = vgc_cm_born_min
	}
	// since x mark / interval, without overflow: the rate in bytes per
	// millisecond first
	rate_per_ms := since / (interval / 1000000 + 1)
	pred := rate_per_ms * (vgc_mark_last_ns / 1000000 + 1)
	return pred <= 2 * bound
}

// cx-private#1910: this cycle's stop-the-world time (the two windows), the
// `pause=` the trace line reports under the concurrent collector; the pacer
// keeps the whole cycle as its cost (conservative).
__global vgc_cm_pause_ns = u64(0)
// true while the cycle being paced is a concurrent one (the trace line's pause)
__global vgc_cm_this_cycle = false
__global vgc_cm_stop1_ns = u64(0)
__global vgc_cm_middle_ns = u64(0)
__global vgc_cm_stop2_ns = u64(0)
__global vgc_cm_rescan_ns = u64(0)
__global vgc_cm_rescan_spans = u64(0)
__global vgc_cm_rescan_objs = u64(0)
__global vgc_cm_verify_missed = u64(0)

// https://github.com/cx-home/v/issues/107 S1t: the NON-permanent spans and
// objects a re-scan scanned (vgc_rescan_walk's non-permanent branch), and the
// first stop's share of them kept past the termination re-scan, which
// overwrites vgc_cm_rescan_spans / _objs (VGC_GCTRACE=2 cm line: stop1_spans=
// stop1_objs=; vgc_cm_stop1_rescan)
__global vgc_cm_rescan_np_spans = u64(0)
__global vgc_cm_rescan_np_objs = u64(0)
__global vgc_cm_stop1_spans = u64(0)
__global vgc_cm_stop1_objs = u64(0)

// https://github.com/cx-home/v/issues/107: set across a concurrent cycle's
// first-stop clear (vgc_walk_clear), which then also clears every
// non-permanent span's dirty and born flags
__global vgc_clear_np_flags = false

// vgc_cm_stop1_rescan answers the last concurrent cycle's first-stop re-scan:
// the non-permanent spans and objects it scanned (https://github.com/cx-home/v/issues/107 S1t).
pub fn vgc_cm_stop1_rescan() (u64, u64) {
	return vgc_cm_stop1_spans, vgc_cm_stop1_objs
}

// vgc_cm_term_rescan answers the last concurrent cycle's termination re-scan
// of non-permanent spans: the spans and objects it scanned (test only:
// https://github.com/cx-home/v/issues/107 S3).
pub fn vgc_cm_term_rescan() (u64, u64) {
	return vgc_cm_rescan_np_spans, vgc_cm_rescan_np_objs
}

// https://github.com/cx-home/v/issues/107 S4t: the last concurrent cycle's
// termination re-scan of PERMANENT spans: the objects it scanned, and of
// those the ones neither permanent nor marked at the scan (white: dead, or
// reached by the drain after it) — test only.
__global vgc_cm_rescan_perm_objs = u64(0)
__global vgc_cm_rescan_perm_dead = u64(0)

pub fn vgc_cm_term_rescan_perm() (u64, u64) {
	return vgc_cm_rescan_perm_objs, vgc_cm_rescan_perm_dead
}

// vgc_test_in_perm_span answers whether p lies in a span that holds permanent
// objects (test only: https://github.com/cx-home/v/issues/107 S4t).
pub fn vgc_test_in_perm_span(p voidptr) bool {
	span := vgc_find_span(p)
	return span != unsafe { nil } && span.in_use && span.perm != 0
		&& span.perm_bits != unsafe { nil }
}

// vgc_test_perm_spans answers the spans in use that hold permanent objects and
// their free slots (test only: https://github.com/cx-home/v/issues/107 S4t).
pub fn vgc_test_perm_spans() (u64, u64) {
	mut spans := u64(0)
	mut nfree := u64(0)
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span == unsafe { nil } || !span.in_use || span.perm == 0
			|| span.perm_bits == unsafe { nil } || span.alloc_bits == unsafe { nil } {
			continue
		}
		spans++
		mut used := u32(0)
		for b in 0 .. (span.nelems + 7) / 8 {
			used += u32(C.vgc_popcount8(unsafe { span.alloc_bits[b] }))
		}
		if used < span.nelems {
			nfree += u64(span.nelems - used)
		}
	}
	return spans, nfree
}

// vgc_test_span_born sets the born flag of the span holding p, as the
// alloc-black hook does for an allocation between a cycle's resume and its
// phase-off store (test only: https://github.com/cx-home/v/issues/107).
pub fn vgc_test_span_born(p voidptr) {
	span := vgc_find_span(p)
	if span != unsafe { nil } {
		vgc_perm_quiet_drop(span)
		unsafe {
			C.vgc_atomic_store_u32(&(&VGC_Span(span)).born, 1)
		}
	}
}

// Re-scan every span the barrier dirtied or an allocation touched during the
// concurrent middle: each allocated object's words are shaded (a superset of
// the Dijkstra insertion barrier's exact referent), so a white object stored
// into a black one, or filled into a black newborn, is found. Under the
// termination stop; clears both flags.
@[markused]
fn vgc_rescan_dirty_spans(term bool) {
	$if vgc_cm_nobarrier ? {
		// TEETH KNOB (testing only): skip the re-scan, i.e. no barrier. The
		// soundness gate (cm_stress) must reproduce live reclamation with it.
		return
	}
	for w in 0 .. vgc_max_markers {
		vgc_rescan_sum[w * 16] = 0
		vgc_rescan_sum[w * 16 + 1] = 0
		vgc_rescan_sum[w * 16 + 2] = 0
		vgc_rescan_sum[w * 16 + 3] = 0
		vgc_rescan_sum[w * 16 + 4] = 0
		vgc_rescan_sum[w * 16 + 5] = 0
		vgc_rescan_sum[w * 16 + 6] = 0
	}
	vgc_rescan_term = term
	vgc_pborn_stop() // https://github.com/cx-home/v/issues/134 V3: before the walk
	// https://github.com/cx-home/v/issues/124: the quiet spans stay out of the walk
	// (vgc_quiet_bits doc); the verifier build reads them instead
	vgc_rescan_quiet = vgc_quiet_ok && !term && vgc_quiet_bits != unsafe { nil }
	if vgc_rescan_quiet {
		vgc_quiet_cards_drop()
	}
	C.vgc_atomic_store_u32(&vgc_walk_cursor, 0)
	// cx-home/v#52: at eight allocating threads the termination re-scan was
	// one thread walking every span they dirtied or allocated into (2.5 ms of
	// a 3.5 ms stop, 3,000 objects a cycle) while the pool idled and every
	// mutator waited; the spans are disjoint, so each pool thread takes a
	// stripe of the span table and shades into its own work buffer
	n := vgc_rescan_nworkers_cur
	if n <= 1 || vgc_mark_pool_n == 0 {
		vgc_rescan_walk(0, 1)
	} else {
		vgc_pool_run(vgc_pool_phase_rescan, n)
	}
	// every span outside the quiet set was visited and its bit re-taken
	vgc_quiet_ok = vgc_quiet_bits != unsafe { nil }
	mut spans := u64(0)
	mut objs := u64(0)
	mut young := u64(0)
	mut np_spans := u64(0)
	mut np_objs := u64(0)
	mut p_objs := u64(0)
	mut p_dead := u64(0)
	for w in 0 .. vgc_max_markers {
		spans += vgc_rescan_sum[w * 16]
		objs += vgc_rescan_sum[w * 16 + 1]
		young += vgc_rescan_sum[w * 16 + 2]
		np_spans += vgc_rescan_sum[w * 16 + 3]
		np_objs += vgc_rescan_sum[w * 16 + 4]
		p_objs += vgc_rescan_sum[w * 16 + 5]
		p_dead += vgc_rescan_sum[w * 16 + 6]
	}
	if term {
		vgc_cm_rescan_perm_objs = p_objs // cx-home/v#107 S4t
		vgc_cm_rescan_perm_dead = p_dead
	}
	vgc_cm_rescan_np_spans = np_spans
	vgc_cm_rescan_np_objs = np_objs
	vgc_cm_rescan_spans = spans
	vgc_cm_rescan_objs = objs
	vgc_perm_young_objs = young
	vgc_pborn_stop_end() // https://github.com/cx-home/v/issues/134 V3
	if vgc_perm_named_n != 0 {
		// cx-core-code#392 K2: every named permanent whole, dirty or not, before
		// the drain (on the stop's own thread, slot 0's work buffer, as the
		// serial re-scan and the root scan shade)
		vgc_perm_named_scan(0)
	}
}

// One thread's share of the re-scan (vgc_rescan_dirty_spans): it claims
// vgc_rescan_chunk words of inuse_bits at a time from the shared cursor and
// touches only the spans of its claims — their dirty and born flags, their
// cards and young bits — and shades into its own work buffer (w), which a
// pool thread publishes to the shared list before it reports the phase done
// (the drain that follows may run on fewer markers than the re-scan had).
fn vgc_rescan_walk(w int, n int) {
	term := vgc_rescan_term
	// cx-core-code#392 K1: the object-grain selection runs only where the
	// cycle is stop-the-world from end to end (no concurrent middle, so no
	// black young object exists); VGC_PERM_OBJ_DIRTY=0 keeps the whole-span
	// selection on the same bit table. At a minor cycle too
	// (https://github.com/cx-home/v/issues/155; VGC_MINOR_SEL=0: the whole span)
	plain := vgc_perm_obj_dirty == 1 && !term && !vgc_cm_this_cycle
		&& (!vgc_minor_this_cycle || vgc_minor_sel)
	nb := u32((vgc_heap.nspans + 7) / 8)
	quiet_on := vgc_rescan_quiet // https://github.com/cx-home/v/issues/124
	quiet_set := vgc_quiet_bits != unsafe { nil }
	mut spans := u64(0)
	mut objs := u64(0)
	mut young := u64(0)
	mut np_spans := u64(0)
	mut np_objs := u64(0)
	for {
		w1 := C.vgc_atomic_add_u32(&vgc_walk_cursor, vgc_rescan_chunk)
		w0 := w1 - vgc_rescan_chunk
		if w0 >= nb {
			break
		}
		hi := if w1 < nb { w1 } else { nb }
		for wi in w0 .. hi {
			mut bits := unsafe { vgc_heap.inuse_bits[int(wi)] }
			mut quiet := u8(0)
			mut qset := u8(0) // this byte's bits to set / clear, stored once after it
			mut qclr := u8(0)
			if quiet_set {
				quiet = unsafe { vgc_quiet_bits[int(wi)] }
				$if !vgc_cm_verify ? {
					if quiet_on {
						bits &= ~quiet
					}
				}
			}
			for bits != 0 {
				bi := C.vgc_ctz8(bits)
				bits &= bits - 1
				span := unsafe { vgc_heap.allspans[int(wi) * 8 + bi] }
				if span == unsafe { nil } || !span.in_use {
					continue
				}
				$if vgc_cm_verify ? {
					// https://github.com/cx-home/v/issues/134 (slice V1): a span that
					// is not settled has no settled page (the verifier's walk reads
					// every span, the quiet ones too)
					if span.perm_settled == 0 {
						// slice V5 (b): a born span's pages carry the byte from its
						// birth; what they promise is checked instead — every
						// allocated object is permanent (not while a mutator is
						// frozen inside the born allocator, between the two bits)
						born_ok := span.pborn && span.perm != 0 && span.perm_bits != unsafe { nil }
						if born_ok && span.alloc_bits != unsafe { nil }
							&& C.vgc_atomic_load_u32(&vgc_pborn_lock) == 0
							&& C.vgc_bits_andnot_any(span.alloc_bits, span.perm_bits, (span.nelems + 7) / 8) != 0 {
							C.vgc_say(0x1349, u64(span.base) | 1) // a born span with an object that is not permanent
							C.abort()
						}
						for k in 0 .. usize(span.npages) {
							if !born_ok && C.vgc_spage_in(span.base + k * vgc_page_size) != 0 {
								C.vgc_say(0x1349, u64(span.base)) // a settled page of a span that is not settled
								C.abort()
							}
						}
					}
				}
				mut dirty := C.vgc_atomic_load_u32(&span.dirty) != 0
					|| C.vgc_atomic_load_u32(&span.born) != 0
				if span.perm != 0 && span.perm_bits != unsafe { nil } && !span.noscan {
					// https://github.com/cx-home/v/issues/124: flags clear, no card set
					// on its pages and young_bits empty — both paths below select
					// nothing (the plain one alloc & perm & (dsel | young_bits), the
					// other young_bits alone) and write nothing back: a few words read
					if !dirty && !vgc_span_cards_any(span)
						&& C.vgc_bits_any(vgc_young_bits(span), vgc_young_nbytes(span)) == 0 {
						if quiet_set && (quiet & u8(1 << bi)) == 0 && vgc_perm_settled(span) {
							qset |= u8(1 << bi)
						}
						continue
					}
					if (quiet & u8(1 << bi)) != 0 {
						$if vgc_cm_verify ? {
							if quiet_on {
								C.vgc_say(0x1248, u64(span.base)) // a quiet span the walk had to read
								C.abort()
							}
						}
						qclr |= u8(1 << bi)
					}
					if !dirty && plain && span.nelems <= vgc_perm_sel_max {
						// cx-core-code#392 K1: a plain stop-the-world cycle, the
						// span's flags clear — its permanent objects that overlap a
						// set granule, and those young_bits names
						mut dsel := [vgc_perm_sel_bytes]u8{}
						mut tsel := [vgc_perm_sel_bytes]u8{}
						vgc_cards_take_sel(span, &dsel[0], if vgc_minor_this_cycle {
							&tsel[0]
						} else {
							unsafe { &u8(nil) }
						})
						if vgc_minor_this_cycle {
							vgc_rescan_perm_tails(span, &dsel[0], &tsel[0], w)
						}
						ps, po, py := vgc_rescan_perm_span_sel(span, &dsel[0], w)
						spans += ps
						objs += po
						young += py
						continue
					}
					if vgc_cards_take(span) {
						dirty = true
					}
					// cx-home/v#15: a permanent span. Dirtied since the last stop: its
					// PERMANENT objects are scanned (every other object in it is traced
					// or swept as usual — scanning a dead one would keep what it points
					// to; at a concurrent termination every allocated object, as any
					// dirty span: a black young object mutated in the middle; at a
					// minor cycle every allocated and marked object, cx-home/v#56
					// step 2: an old object beside the permanent ones is not traced
					// there) and
					// young_bits re-taken; clean: only the permanent objects young_bits
					// names (they hold a pointer to a non-permanent object, which only
					// they keep alive).
					ps, po, py := vgc_rescan_perm_span(span, dirty, term, w)
					spans += ps
					objs += po
					young += py
					if dirty {
						unsafe {
							C.vgc_atomic_store_u32(&(&VGC_Span(span)).dirty, 0)
							C.vgc_atomic_store_u32(&(&VGC_Span(span)).born, 0)
						}
					}
					continue
				}
				if !dirty {
					// https://github.com/cx-home/v/issues/124: a settled noscan span — no
					// barrier or alloc-black hook flags one (both test !noscan) and its
					// visit reads nothing — is quiet too
					if quiet_set && span.noscan && (quiet & u8(1 << bi)) == 0
						&& vgc_perm_settled(span) {
						qset |= u8(1 << bi)
					}
					continue
				}
				if (quiet & u8(1 << bi)) != 0 {
					$if vgc_cm_verify ? {
						if quiet_on {
							C.vgc_say(0x1248, u64(span.base)) // a quiet span the walk had to read
							C.abort()
						}
					}
					qclr |= u8(1 << bi)
				}
				// https://github.com/cx-home/v/issues/107 S3: at a full cycle's
				// termination a dirty or born span scans only its MARKED objects.
				// Stop 2 runs vgc_cm_roots (stacks, data), then this re-scan, then
				// vgc_cm_drain. The re-scan is needed only for BLACK objects
				// (marked and already scanned) whose words changed after their
				// scan: a barrier store into one, or an initialising store into a
				// marked newborn. Black implies marked. An unmarked object is
				// white: dead, or reached from the roots or a marked object in the
				// drain, which scans all its words then. So skipping the unmarked
				// objects loses nothing; scanning them as roots kept a dropped
				// graph a dead one named for the cycle (cx's load: 49 dirty spans,
				// 5,964 objects at one termination, 94 MB marked).
				marked_only := term && !vgc_minor_this_cycle && span.mark_bits != unsafe { nil }
				unsafe {
					C.vgc_atomic_store_u32(&(&VGC_Span(span)).dirty, 0)
					C.vgc_atomic_store_u32(&(&VGC_Span(span)).born, 0)
				}
				// https://github.com/cx-home/v/issues/107: at a full cycle's first
				// stop the flags are cleared and the span is not scanned. A full
				// cycle traces every live object from the roots of this same stop;
				// a flag set before it (born: an allocation between the last
				// cycle's resume and its phase-off store; dirty: a barrier store
				// between cycles) made this walk scan the span's dead objects as
				// roots: +50-77 MB marked for one cycle on cx's columnar load.
				if !term && !vgc_minor_this_cycle {
					continue
				}
				if span.noscan || span.alloc_bits == unsafe { nil } {
					continue
				}
				spans++
				np_spans++
				nbytes := (span.nelems + 7) / 8
				for b in 0 .. nbytes {
					mut alloc_byte := unsafe { span.alloc_bits[b] }
					if marked_only {
						alloc_byte &= unsafe { span.mark_bits[b] }
					}
					if alloc_byte == 0 {
						continue
					}
					for bit in 0 .. 8 {
						idx := u32(b) * 8 + u32(bit)
						if idx >= span.nelems {
							break
						}
						if (alloc_byte & (u8(1) << u32(bit))) != 0 {
							objs++
							np_objs++
							obj_addr := span.base + usize(idx) * usize(span.elem_size)
							$if vgc_cm_verify ? {
								vgc_cmv_shadow_obj(span, obj_addr, obj_addr + usize(span.elem_size))
							}
							vgc_scan_range(obj_addr, obj_addr + usize(span.elem_size), w)
						}
					}
				}
			}
			if (qset | qclr) != 0 {
				// the walker owns this byte of the table for the stop (its claim of inuse_bits)
				unsafe {
					vgc_quiet_bits[int(wi)] = (vgc_quiet_bits[int(wi)] | qset) & ~qclr
				}
			}
		}
	}
	vgc_rescan_sum[w * 16] = spans
	vgc_rescan_sum[w * 16 + 1] = objs
	vgc_rescan_sum[w * 16 + 2] = young
	vgc_rescan_sum[w * 16 + 3] = np_spans
	vgc_rescan_sum[w * 16 + 4] = np_objs
	if w > 0 {
		vgc_work_flush_local(w)
	}
}

// cx-home/v#52: this cycle's re-scan thread count, planned before stop 1 (the
// pool grows outside a stop): one thread per quarter of vgc_mark_par_min_ns
// of the last re-scan's work, up to the marker configuration and the CPUs
// the rest of the box leaves free (the walks' load gate: a preempted thread
// holds its claim through the join); serial in a fork child and under the
// diagnostic builds whose shade path writes shared counters.
fn vgc_rescan_plan() int {
	if vgc_mark_workers_cfg <= 1 || vgc_mark_forked || vgc_watch_addr != 0 {
		return 1
	}
	$if vgc_rootdiag ? {
		return 1
	}
	$if vgc_birthcheck ? {
		return 1
	}
	$if vgc_passive ? {
		return 1
	}
	q := vgc_mark_par_min_ns / 4
	mut total := if q == 0 {
		vgc_mark_workers_cfg
	} else {
		int(vgc_rescan_last_work_ns / q)
	}
	if total > vgc_mark_workers_cfg {
		total = vgc_mark_workers_cfg
	}
	if vgc_walk_load_gate {
		if C.vgc_box_busy(vgc_walk_ncpu) != 0 {
			return 1
		}
		free_cpus := C.vgc_box_free_cpus(vgc_walk_ncpu,
			int(C.vgc_atomic_load_u32(&vgc_heap.live_threads)))
		if total > free_cpus {
			total = free_cpus
		}
	}
	if total <= 1 {
		return 1
	}
	return vgc_pool_ensure(total)
}

// vgc_cards_take reads and clears the cards of a span's pages (STW): true
// when a store landed in the span since the last stop (cx-home/v#15, v#56).
// A page's cards are 16 bytes (cx-core-code#392 K1), read as two words.
fn vgc_cards_take(span &VGC_Span) bool {
	mut any := false
	for k in 0 .. usize(span.npages) {
		c := vgc_card_ptr(span.base + k * vgc_page_size)
		if c == unsafe { nil } {
			continue
		}
		if vgc_page_cards_any(c) {
			any = true
			vgc_page_cards_zero(c)
		}
	}
	return any
}

// vgc_span_cards_any: a card set on one of the span's pages (read, not
// cleared — https://github.com/cx-home/v/issues/124's skip of a clean
// permanent span; vgc_cards_take clears).
fn vgc_span_cards_any(span &VGC_Span) bool {
	for k in 0 .. usize(span.npages) {
		c := vgc_card_ptr(span.base + k * vgc_page_size)
		if c != unsafe { nil } && vgc_page_cards_any(c) {
			return true
		}
	}
	return false
}

// the bytes of young_bits a span's slots use (young_bits is 136 bytes)
@[inline]
fn vgc_young_nbytes(span &VGC_Span) u32 {
	n := (span.nelems + 7) / 8
	return if n < u32(vgc_perm_sel_bytes) { n } else { u32(vgc_perm_sel_bytes) }
}

// vgc_cards_take_sel (cx-core-code#392 K1, a plain stop-the-world cycle's
// permanent span) reads and clears the span's cards as vgc_cards_take does
// and sets in dsel (a bitmap by object index, zeroed by the caller) every
// object that overlaps a set granule: the gate is given an address inside
// the object stored into (its base or an interior address — the page's card
// relied on the same), so that object is selected. A one-object span: any
// bit selects the object. tsel, when not nil (a minor cycle): an object that
// overlaps the granule with its end alone, the next object beginning there, is
// named in tsel instead (vgc_rescan_perm_tails).
fn vgc_cards_take_sel(span &VGC_Span, dsel &u8, tsel &u8) bool {
	mut any := false
	elem := usize(span.elem_size)
	nel := usize(span.nelems)
	for k in 0 .. usize(span.npages) {
		plo := span.base + k * vgc_page_size
		c := vgc_card_ptr(plo)
		if c == unsafe { nil } {
			continue
		}
		if !vgc_page_cards_any(c) {
			continue
		}
		any = true
		if nel <= 1 || elem == 0 {
			vgc_page_cards_zero(c)
			unsafe {
				dsel[0] = dsel[0] | 1
			}
			continue
		}
		// bit g of the page's (byte g/8, bit g%8 — the words read
		// little-endian) is the granule at plo + g << vgc_wb_gran_shift
		cw := unsafe { &u64(voidptr(c)) }
		for wi in 0 .. vgc_page_card_words {
			mut bits := unsafe { cw[wi] }
			if bits == 0 {
				continue
			}
			unsafe {
				cw[wi] = 0
			}
			for bits != 0 {
				g := usize(C.vgc_ctz64(bits)) + usize(wi) * 64
				bits &= bits - 1
				glo := plo + (g << vgc_wb_gran_shift)
				lo := (glo - span.base) / elem
				mut hi := (glo + (usize(1) << vgc_wb_gran_shift) - 1 - span.base) / elem
				if hi >= nel {
					hi = nel - 1
				}
				mut from := lo
				if tsel != unsafe { nil } && lo < hi && span.base + lo * elem < glo {
					// https://github.com/cx-home/v/issues/155 slice 1: the object ends in this
					// granule and the next begins in it (vgc_minor_cards' rule)
					unsafe {
						tsel[lo >> 3] = tsel[lo >> 3] | (u8(1) << (lo & 7))
					}
					from++
				}
				for idx := from; idx <= hi; idx++ {
					unsafe {
						dsel[idx >> 3] = dsel[idx >> 3] | (u8(1) << (idx & 7))
					}
				}
			}
		}
	}
	return any
}

// vgc_cards_piece is the end of the piece of [a, end) inside a's 64 MB chunk
// (cx-core-code#392 K1): the walks of the cards (count, clear, the minor
// cycle's) read the arenas' carved extent piece by piece, never a whole
// 128 KB table, so a table's pages no arena reaches stay untouched (not
// resident).
@[inline]
fn vgc_cards_piece(a usize, end usize) usize {
	cend := (a | ((usize(1) << 26) - 1)) + 1
	return if cend < end { cend } else { end }
}

// vgc_cards_count counts the set card bytes (512 B each) of the arenas'
// carved extent.
fn vgc_cards_count() u64 {
	mut n := u64(0)
	for i in 0 .. vgc_arenas_count() {
		base := unsafe { vgc_heap.arenas[i].base }
		end := base + unsafe { vgc_heap.arenas[i].used }
		mut a := base
		for a < end {
			pe := vgc_cards_piece(a, end)
			t := C.vgc_chunk_cards_of(a)
			if t != unsafe { nil } {
				lo := (a >> vgc_wb_card_shift) & (vgc_chunk_cards_n - 1)
				hi := ((pe - 1) >> vgc_wb_card_shift) & (vgc_chunk_cards_n - 1)
				for k in lo .. hi + 1 {
					if unsafe { t[k] } != 0 {
						n++
					}
				}
			}
			a = pe
		}
	}
	return n
}

// vgc_cards_clear clears the cards of the arenas' carved extent (STW).
fn vgc_cards_clear() {
	for i in 0 .. vgc_arenas_count() {
		base := unsafe { vgc_heap.arenas[i].base }
		end := base + unsafe { vgc_heap.arenas[i].used }
		mut a := base
		for a < end {
			pe := vgc_cards_piece(a, end)
			t := C.vgc_chunk_cards_of(a)
			if t != unsafe { nil } {
				lo := (a >> vgc_wb_card_shift) & (vgc_chunk_cards_n - 1)
				hi := ((pe - 1) >> vgc_wb_card_shift) & (vgc_chunk_cards_n - 1)
				unsafe { C.memset(voidptr(usize(t) + lo), 0, hi + 1 - lo) }
			}
			a = pe
		}
	}
}

// vgc_young_end runs at the end of a full cycle, STW (cx-home/v#56 step 1,
// the young regime's doc at vgc_young_mode): the cycle traced every object,
// so the cards are counted for the trace and cleared; from the first cycle on
// the regime is armed, and vgc_wb_set opens the gate over the arenas.
fn vgc_young_end(marked u64) {
	mut arm := false
	if vgc_young_auto {
		arm = vgc_young_rule(marked)
	}
	if vgc_young_mode == 0 {
		vgc_young_on = 0
		return
	}
	if vgc_gctrace >= 2 {
		vgc_young_cards_last = vgc_cards_count()
	}
	vgc_cards_clear()
	// cx-home/v#56 lever 12: armed for the cycles after this full only while
	// its marked set (the live set) reads under the bound (vgc_young_live_max)
	// (https://github.com/cx-home/v/issues/155: or, with no knob, while the rule holds)
	vgc_young_on = if (vgc_young_auto && arm) || (!vgc_young_auto
		&& (vgc_young_live_max == 0 || marked < vgc_young_live_max)) {
		u32(1)
	} else {
		u32(0)
	}
}

// vgc_young_alloc_kb: the KB the process allocated up to this stop (STW), what its threads have not
// flushed yet included.
fn vgc_young_alloc_kb() u64 {
	mut n := C.vgc_atomic_load_u64(&vgc_heap.total_alloc)
	for ci in 0 .. vgc_heap.ncaches {
		n += unsafe { vgc_cache(ci).alloc_delta }
	}
	return n / 1024
}

// vgc_young_shape answers whether a full cycle's end reads the shape the young regime serves (the doc
// at vgc_young_auto). marked, grew (the marked set's growth since the full before), alloc (allocated
// since then) and room (that full's headroom and the pool) in KB; live and allocating threads.
fn vgc_young_shape(marked u64, grew u64, alloc u64, room u64, live u64, allocating u64) bool {
	waiting := vgc_young_any || (live >= vgc_young_arm_live && live >= 2 * allocating)
	return waiting && marked >= vgc_young_arm_min / 1024
		&& room * 2 >= marked && alloc > 0 && grew * 8 <= alloc
}

// vgc_young_run_bad answers whether a run of n minors cost more than it saved (the doc at
// vgc_young_auto): promoted and alloc in KB, the minors' mark work and the full's in us.
fn vgc_young_run_bad(n u64, promoted u64, alloc u64, work u64, full_work u64) bool {
	return n >= 2 && (promoted * 8 > alloc || (full_work > 0 && work >= n * full_work))
}

// vgc_young_minor_note (STW, a minor's end, before its marked set is stored) adds the minor to its
// run's record.
fn vgc_young_minor_note(marked u64) {
	now := vgc_young_alloc_kb()
	vgc_young_run_n++
	if marked / 1024 > vgc_young_stop_marked_kb {
		vgc_young_run_promoted_kb += marked / 1024 - vgc_young_stop_marked_kb
	}
	vgc_young_stop_marked_kb = marked / 1024
	if now > vgc_young_stop_alloc_kb {
		vgc_young_run_alloc_kb += now - vgc_young_stop_alloc_kb
	}
	vgc_young_run_work_us += vgc_minor_mark_last_work_ns / 1000
	vgc_young_stop_alloc_kb = now
}

// vgc_young_rule (STW, a full cycle's end, before its marked set and goal are stored) decides whether
// minors run after this full (the doc at vgc_young_auto), and sets the mode at the first of the two
// arming stops.
fn vgc_young_rule(marked u64) bool {
	now := vgc_young_alloc_kb()
	alloc := if now > vgc_young_full_alloc_kb { now - vgc_young_full_alloc_kb } else { u64(0) }
	n, promoted, run_alloc, work := vgc_young_run_n, vgc_young_run_promoted_kb, vgc_young_run_alloc_kb, vgc_young_run_work_us
	// the last stop's own count, a concurrent middle's births in it as they are in this one
	last := vgc_young_stop_marked_kb
	vgc_young_full_alloc_kb = now
	vgc_young_stop_alloc_kb = now
	vgc_young_stop_marked_kb = marked / 1024
	vgc_young_run_n = 0
	vgc_young_run_promoted_kb = 0
	vgc_young_run_alloc_kb = 0
	vgc_young_run_work_us = 0
	if vgc_young_minors <= 0 {
		return false
	}
	if vgc_gctrace >= 2 && n > 0 {
		C.vgc__ws(c'[gc ')
		C.vgc__wdec(u64(vgc_heap.gc_cycle))
		C.vgc__ws(c'] young run n=')
		C.vgc__wdec(n)
		C.vgc__ws(c' promoted_KB=')
		C.vgc__wdec(promoted)
		C.vgc__ws(c' alloc_KB=')
		C.vgc__wdec(run_alloc)
		C.vgc__ws(c' work_us=')
		C.vgc__wdec(work)
		C.vgc__ws(c' full_work_us=')
		C.vgc__wdec(vgc_mark_last_work_ns / 1000)
		C.vgc__ws(c'\n')
	}
	if vgc_young_on != 0 {
		if n > 0 {
			if vgc_young_run_bad(n, promoted, run_alloc, work, vgc_mark_last_work_ns / 1000) {
				vgc_young_bad_runs++
			} else {
				vgc_young_bad_runs = 0
			}
		}
		if vgc_young_bad_runs < 2 {
			return true
		}
		vgc_young_bad_runs = 0
		vgc_young_shape_runs = 0
		vgc_young_disarms++
		vgc_young_left = true // this stop's trigger gives the headroom back (vgc_update_trigger)
		vgc_young_wait = vgc_young_wait_next
		if vgc_young_wait_next < 1024 {
			vgc_young_wait_next *= 2
		}
		return false
	}
	if vgc_young_wait > 0 {
		vgc_young_mode = 0 // a full after the disarming stop: as built from here on
	}
	// a forced cycle (gc_collect, an OOM retry) reads no interval of the program's own
	if vgc_own_forced {
		return false
	}
	if vgc_young_wait > 0 {
		vgc_young_wait--
		return false
	}
	grew := if marked / 1024 > last { marked / 1024 - last } else { u64(0) }
	// the interval the pacer gave the last full, before a hold cut it (vgc_young_hold)
	room := vgc_heap.pool_bytes / 1024 + vgc_young_room_next_kb
	allocating := if vgc_acct_threads > vgc_acct_threads_prev {
		vgc_acct_threads
	} else {
		vgc_acct_threads_prev
	}
	vgc_young_grew_kb = grew
	vgc_young_alloc_last_kb = alloc
	vgc_young_allocating = u64(allocating)
	if !vgc_young_shape(marked / 1024, grew, alloc, room,
		u64(C.vgc_atomic_load_u32(&vgc_heap.live_threads)), u64(allocating)) {
		vgc_young_shape_runs = 0
		vgc_young_mode = 0
		return false
	}
	vgc_young_shape_runs++
	if vgc_young_shape_runs < 2 {
		return false
	}
	if vgc_young_mode == 0 {
		// the first arming stop: the hooks run from here on, no minor yet
		vgc_young_mode = 1
		if vgc_nursery_base == 0 {
			vgc_nursery_reserve_range()
		}
		$if !vgc_young_arm_one_stop ? {
			return false
		}
	}
	vgc_young_arms++
	vgc_young_arm_headroom = vgc_headroom
	return true
}

// vgc_young_hold (vgc_update_trigger, STW) reads the shape once more at a full cycle's end, now with
// the room of the interval to come: goal is what the pacer would store. While the shape holds and the
// regime is not on yet, the goal stored is the tight one, a quarter of the marked set (never under
// the pacer's floor hr_min), so a process that arms never runs the wide intervals before it does: the
// spans they carve stay (the MCP door at 1 client: goal 39 -> 67 MB for three fulls at 32 MB marked,
// 5,021 -> 10,797 spans, 108 MB of peak RSS against 90 for a process armed from its start). The first
// full that reads the shape here counts as the first of the two (vgc_young_rule). A full without the
// shape ends the hold: its goal is the pacer's again, and the pacer's band read no held interval
// (vgc_update_trigger), so its headroom is the one from before the hold.
fn vgc_young_hold(marked u64, goal u64, hr_min u64) u64 {
	vgc_young_room_next_kb = if goal > marked { (goal - marked) / 1024 } else { u64(0) }
	if !vgc_young_auto || vgc_young_on != 0 || vgc_young_minors <= 0 || vgc_own_forced
		|| vgc_young_wait > 0 {
		vgc_young_held = false
		return goal
	}
	held := vgc_young_shape(marked / 1024, vgc_young_grew_kb, vgc_young_alloc_last_kb,
		vgc_heap.pool_bytes / 1024 + vgc_young_room_next_kb,
		u64(C.vgc_atomic_load_u32(&vgc_heap.live_threads)), vgc_young_allocating)
	mut next := goal
	if held {
		if vgc_young_shape_runs == 0 {
			vgc_young_shape_runs = 1
		}
		mut tight := vgc_one_thread_term(marked)
		if tight < hr_min {
			tight = hr_min
		}
		// a program's own floors stand, as under a minor's share (vgc_update_trigger)
		tight = vgc_goal_floor_extra(tight, marked, vgc_goal_floor_bytes)
		tight = vgc_headroom_floor_extra(tight, vgc_headroom_floor_under(vgc_prog_headroom_floor,
			marked, vgc_prog_headroom_cap), vgc_headroom_pinned)
		$if !vgc_young_no_hold ? {
			if next > marked + tight {
				next = marked + tight
			}
		}
	}
	vgc_young_held = held
	// names of its own: a test reads the first ' held=' of an output, its program's
	if vgc_gctrace >= 2 {
		C.vgc__ws(c'[gc ')
		C.vgc__wdec(u64(vgc_heap.gc_cycle))
		C.vgc__ws(c'] young shape hold_on=')
		C.vgc__wdec(u64(int(held)))
		C.vgc__ws(c' shape_runs=')
		C.vgc__wdec(u64(vgc_young_shape_runs))
		C.vgc__ws(c' young_mode=')
		C.vgc__wdec(u64(vgc_young_mode))
		C.vgc__ws(c' marked_KB=')
		C.vgc__wdec(marked / 1024)
		C.vgc__ws(c' room_KB=')
		C.vgc__wdec(vgc_young_room_next_kb)
		C.vgc__ws(c' pool_KB=')
		C.vgc__wdec(vgc_heap.pool_bytes / 1024)
		C.vgc__ws(c' grew_KB=')
		C.vgc__wdec(vgc_young_grew_kb)
		C.vgc__ws(c' alloc_KB=')
		C.vgc__wdec(vgc_young_alloc_last_kb)
		C.vgc__ws(c' allocating=')
		C.vgc__wdec(vgc_young_allocating)
		C.vgc__ws(c' goal_KB=')
		C.vgc__wdec(next / 1024)
		C.vgc__ws(c'\n')
	}
	return next
}

// vgc_minor_plan decides whether the cycle about to start is minor
// (cx-home/v#56 step 2; the doc at vgc_young_minors).
fn vgc_minor_plan(promote bool) bool {
	if vgc_young_on == 0 || vgc_young_minors <= 0 || promote || vgc_watch_addr != 0 {
		return false
	}
	if C.vgc_atomic_load_u32(&vgc_force_full) != 0 {
		return false
	}
	if vgc_minor_count >= u64(vgc_young_minors) {
		return false
	}
	marked := C.vgc_atomic_load_u64(&vgc_heap.heap_marked)
	if vgc_full_marked > 0 && marked >= 2 * vgc_full_marked {
		return false
	}
	// the budget: the minors run inside the last full cycle's goal — once the
	// promotions have carried the sticky marked set up to that goal (its
	// headroom consumed) the next cycle is full (vgc_full_goal, vgc_update_trigger)
	if vgc_full_goal > 0 && marked >= vgc_full_goal {
		return false
	}
	// https://github.com/cx-home/v/issues/118: the cycle whose trigger was held at the full
	// cycle's goal closes the run (vgc_run_close, vgc_update_trigger)
	if vgc_run_close {
		return false
	}
	return true
}

// vgc_minor_next answers, at a cycle's end (vgc_update_trigger, the minor
// count of this cycle already in), whether the NEXT cycle runs inside the
// full cycle's headroom: a minor by the plan vgc_minor_plan makes at its
// start — less the tests only that start knows (a due promotion, a watched
// address) — or the full that closes a run of minors, whatever closes it
// (the count reached, or the marked set past twice the last full's or past
// its goal). Then the next trigger is one share of that headroom (lever 8,
// cx-home/v#56): the full that closes the run collects after its share too,
// else the young garbage fills the heap from the last minor to the full goal
// (young/wave.v: eight minors at 62 MB, then 83 MB of heap before the full
// at 108). The growth tests of vgc_minor_plan are not repeated here: a
// minor's marked set is not a live-set measurement (the young spans the
// cards reach are kept whole until the full), so a full they force runs at
// the minors' marked set plus one share, and ITS marked set — the live set —
// sets the pacer's goal. Before, that full kept the pacer's goal over the
// minors' marked set: binary-trees 18 read 361 MB marked after its eighth
// minor at 108 MB live, a goal of 723 MB, and carved five arenas before the
// full (measure/collector-epic-84, the F trace; vgc_young_closing_full_test.v).
// A full after a full (the regime off, or no full goal yet) keeps the
// pacer's goal.
fn vgc_minor_next(marked u64) bool {
	if vgc_young_on == 0 || vgc_young_minors <= 0 || vgc_watch_addr != 0 {
		return false
	}
	if C.vgc_atomic_load_u32(&vgc_force_full) != 0 {
		return false
	}
	if vgc_full_goal == 0 || vgc_full_goal <= vgc_full_marked {
		return false
	}
	return true
}

// vgc_minor_cards scans, on every marker (slice 5, below), the old objects of every
// page a card was set in since the last stop (STW, cx-home/v#56 step 2): an
// old object's pointer to a young one lies in a page whose card the barrier
// set, and the young object is shaded like a root's referent. Lever 9: the
// scan walks the card tables — a byte a page, eight clean pages a word; by
// 64 MB chunk since lever 10 (vgc_chunk_cards) — and resolves a set card to
// its span (vgc_find_span, once per dirty page), so it reads the dirty set
// and no other span; before, it asked every span
// in use for its cards (vgc_cards_take: an arena lookup and a page loop a
// span, 33,000–52,000 spans a minor on binary-trees 18, 624 minors a run,
// measure/collector-epic-85's F trace), so a minor's stop grew with the
// heap. A card marks the page of the address the gate was given — an
// object's base (the generated C's gate, the bulk mutators: an array's
// buffer, a struct) — so the old objects scanned for a dirty page are those
// that overlap it, whole (an object straddling two dirty pages is scanned
// once: `done` keeps the index the span's scan reached). Every set card is
// cleared, a freed span's and a pointer-free span's too; a permanent span's
// cards were taken by the permanent rescan before this (vgc_rescan_walk:
// at a minor cycle it scans a dirty permanent span's old objects beside its
// permanent ones, vgc_rescan_perm_span), so they read clean here.
//
// https://github.com/cx-home/v/issues/155 slice 1: of a dirty page's old objects only those a set
// granule names are scanned. New objects are placed in the free slots of old spans, and a store
// into a young object sets its granule as a store into an old one does (the barrier does not know
// ages), so most dirty pages hold old objects nothing was stored into: the MCP server of that
// issue re-scanned 51,000 old objects a minor to find 2,100 survivors. Two rules:
//   - an old object is scanned when a granule it overlaps is set: the gate is given an address
//     inside the object stored into (the object's base, a struct or an element inside it, a
//     slice's first element), so that object overlaps the granule set for it;
//   - it is read from the lowest of its granules set to its end. A store lands at the address its
//     gate was given or after it (a field of the struct, an element of the buffer), so no store
//     went before that granule. An 80- or 112-byte object mostly ends in a granule the next one
//     begins in: a young neighbour's store there costs the few words between the granule's start
//     and the object's end, not the object. Those read in part are tails, the others old_objs.
// VGC_MINOR_SEL=0: every old object of a dirty page, whole. vgc_young_old_neighbours_test.v.
//
// https://github.com/cx-home/v/issues/155 slice 5: marker w's share. The carved extent is claimed in
// pieces of vgc_minor_piece bytes from one cursor. A piece begins and ends at a span's edge
// (vgc_minor_edge): both sides of a cut ask the same question of the same address, so every page is
// one marker's, a span is never read by two, and a large span belongs to the piece it begins in.
fn vgc_minor_cards(w int) {
	nar := vgc_arenas_count()
	mut ai := 0
	mut first := u32(0) // the number of arena ai's first piece
	for {
		k := C.vgc_atomic_add_u32(&vgc_minor_card_cursor, 1) - 1
		mut np := u32(0)
		for ai < nar {
			np = u32((unsafe { vgc_heap.arenas[ai].used } + vgc_minor_piece - 1) / vgc_minor_piece)
			if k < first + np {
				break
			}
			first += np
			ai++
		}
		if ai >= nar {
			return
		}
		abase := unsafe { vgc_heap.arenas[ai].base }
		aend := abase + unsafe { vgc_heap.arenas[ai].used }
		mut lo := abase + usize(k - first) * vgc_minor_piece
		mut hi := aend
		if k + 1 < first + np {
			hi = vgc_minor_edge(lo + vgc_minor_piece, aend)
		}
		if k > first {
			lo = vgc_minor_edge(lo, aend)
		}
		if lo < hi {
			vgc_minor_cards_range(lo, hi, w)
		}
		vgc_minor_scan_share_work(w)
	}
}

const vgc_minor_piece = usize(512) * 1024

// vgc_minor_edge answers where the piece that begins at page address a begins: at a, or past the
// span in use that a page of lies before a and a page of lies at it.
@[inline]
fn vgc_minor_edge(a usize, aend usize) usize {
	span := vgc_find_span(voidptr(a))
	if span == unsafe { nil } || !span.in_use || span.base >= a {
		return a
	}
	send := span.base + usize(span.npages) * vgc_page_size
	if send <= a {
		return a
	}
	return if send < aend { send } else { aend }
}

// vgc_minor_scan_share_work gives half of a scanning marker's grey buffer to the markers that have
// none, as the drain does between two objects (vgc_drain_mark_parallel).
@[inline]
fn vgc_minor_scan_share_work(w int) {
	if vgc_minor_scan_on && C.vgc_atomic_load_u32(&vgc_mark_idle) > 0
		&& unsafe { voidptr(vgc_heap.work_full) } == unsafe { nil } {
		vgc_work_balance(w)
	}
}

// vgc_minor_cards_range scans the pages [from_, to) of one arena (vgc_minor_cards).
fn vgc_minor_cards_range(from_ usize, to usize, w int) {
	mut spans := u64(0)
	mut objs := u64(0)
	mut visited := u64(0)
	mut tails := u64(0)
	mut nbytes := u64(0)
	// cx-core-code#392 K1: a page's cards are vgc_page_card_bytes (a bit for 64 B), read
	// as two words; a page is dirty when any bit is set. The walk reads the arenas'
	// carved extent by chunk piece (vgc_cards_piece), not whole tables.
	mut a := from_
	for a < to {
		pe := vgc_cards_piece(a, to)
		cards := C.vgc_chunk_cards_of(a)
		if cards == unsafe { nil } {
			a = pe
			continue
		}
		mut prev := &VGC_Span(unsafe { nil })
		mut counted := false
		mut done := u32(0)
		mut plo := a & ~(vgc_page_size - 1)
		for plo < pe {
			c := unsafe { &u8(voidptr(usize(cards) + ((plo >> vgc_wb_card_shift) & (vgc_chunk_cards_n - 1)))) }
			if !vgc_page_cards_any(c) {
				plo += vgc_page_size
				continue
			}
			// the page's bits, taken before they are cleared
			mut gbits := [2]u64{} // vgc_page_card_words of them (an 8 KB page)
			cw := unsafe { &u64(voidptr(c)) }
			for wi in 0 .. vgc_page_card_words {
				gbits[wi] = if vgc_minor_sel { unsafe { cw[wi] } } else { ~u64(0) }
			}
			vgc_page_cards_zero(c)
			pg_lo := plo
			plo += vgc_page_size
			mut span := vgc_find_span(voidptr(pg_lo))
			if span == unsafe { nil } || !span.in_use {
				continue
			}
			if span != prev {
				prev = span
				counted = false
				done = 0
				visited++
			}
			if span.noscan || span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil }
				|| span.elem_size == 0 {
				continue
			}
			if !counted {
				counted = true
				spans++
			}
			elem := usize(span.elem_size)
			// the old objects overlapping the page: from the one holding its first byte to the
			// one holding its last, those a set granule names
			mut lo := u32(0)
			if pg_lo > span.base {
				lo = u32((pg_lo - span.base) / elem)
			}
			if lo < done {
				lo = done
			}
			mut hi := u32((pg_lo + vgc_page_size - 1 - span.base) / elem)
			if hi >= span.nelems {
				hi = span.nelems - 1
			}
			if lo > hi {
				continue
			}
			for b := lo >> 3; b <= hi >> 3; b++ {
				mut old := u32(unsafe { span.alloc_bits[b] & span.mark_bits[b] })
				if b == lo >> 3 {
					old &= u32(0xff) << (lo & 7)
				}
				if b == hi >> 3 {
					old &= u32(0xff) >> (7 - (hi & 7))
				}
				for old != 0 {
					idx := (b << 3) + u32(C.vgc_ctz64(u64(old)))
					old &= old - 1
					olo := span.base + usize(idx) * elem
					// the object's granules in this page
					g0 := if olo > pg_lo { (olo - pg_lo) >> vgc_wb_gran_shift } else { usize(0) }
					mut g1 := (olo + elem - 1 - pg_lo) >> vgc_wb_gran_shift
					if g1 >= vgc_page_grans {
						g1 = vgc_page_grans - 1
					}
					g := vgc_grans_first(&gbits[0], g0, g1)
					if g > g1 {
						continue
					}
					// from the lowest granule set to the object's end (the doc above)
					mut from := pg_lo + (g << vgc_wb_gran_shift)
					if from < olo {
						from = olo
					}
					$if vgc_cm_verify ? {
						vgc_cmv_shadow_obj(span, from, olo + elem)
					}
					vgc_scan_old_words(from, olo + elem, w)
					if from == olo {
						objs++
					} else {
						tails++
					}
					nbytes += u64(olo + elem - from)
					done = idx + 1
				}
			}
		}
		a = pe
	}
	o := w * 16
	vgc_minor_scan_sum[o] += spans
	vgc_minor_scan_sum[o + 1] += objs
	vgc_minor_scan_sum[o + 2] += visited
	vgc_minor_scan_sum[o + 3] += tails
	vgc_minor_scan_sum[o + 4] += nbytes
}

// vgc_minor_scan_begin (STW, a minor, after its roots and the permanent re-scan) sets the two scans
// up. With more than one marker they run at the head of the mark phase, on all of them; else, and
// under the builds whose shade path writes shared counters, here, on the collecting thread.
fn vgc_minor_scan_begin() {
	for i in 0 .. vgc_walk_sum_len {
		vgc_minor_scan_sum[i] = 0
	}
	vgc_minor_cards_instr = 0
	vgc_minor_age_instr = 0
	C.vgc_atomic_store_u32(&vgc_minor_card_cursor, 0)
	C.vgc_atomic_store_u32(&vgc_minor_age_cursor, 0)
	// Y5: the births marked since the last cycle's end
	nb := C.vgc_atomic_load_u64(&vgc_young_born_n)
	vgc_young_born_last = nb
	vgc_minor_born_n = nb
	if nb > vgc_young_born_cap || (nb > 0 && vgc_young_born_objs == unsafe { nil }) {
		vgc_minor_born_n = 0
		vgc_young_born_overflow()
	}
	mut par := vgc_minor_par && vgc_mark_nworkers_cur > 1 && vgc_mark_pool_n > 0
	$if vgc_rootdiag ? || vgc_unaligned_audit ? {
		par = false
	}
	if par {
		vgc_minor_scan_on = true
		return
	}
	vgc_minor_scan(0)
}

// vgc_minor_scan is marker w's share of the two scans.
fn vgc_minor_scan(w int) {
	mut i0 := u64(0)
	mut i1 := u64(0)
	if w == 0 {
		i0 = vgc_instr_now()
	}
	vgc_minor_cards(w)
	if w == 0 {
		i1 = vgc_instr_now()
		vgc_minor_cards_instr = i1 - i0
	}
	vgc_young_age_scan(w)
	if w == 0 {
		vgc_minor_age_instr = vgc_instr_now() - i1
	}
}

// vgc_minor_scan_end (STW, after the mark phase's join) sums what the markers' scans read.
fn vgc_minor_scan_end() {
	vgc_minor_scan_on = false
	vgc_young_age_n = 0
	mut s := [6]u64{}
	for w in 0 .. vgc_max_markers {
		for k in 0 .. 6 {
			s[k] += vgc_minor_scan_sum[w * 16 + k]
		}
	}
	vgc_minor_last_spans = s[0]
	vgc_minor_last_objs = s[1]
	vgc_minor_last_visited = s[2]
	vgc_minor_last_tails = s[3]
	vgc_minor_last_bytes = s[4]
	vgc_age_bytes = s[5]
	if vgc_mark_nworkers_cur > 1 {
		vgc_minor_scan_own += vgc_minor_scan_sum[4] + vgc_minor_scan_sum[5]
		vgc_minor_scan_all += s[4] + s[5]
	}
}

// vgc_scan_old_words shades what the words of an old object name, as vgc_scan_range does, on
// marker w: the words that need nothing — zero, or outside the arenas and the closure
// range — are passed in one tight loop (vgc_perm_words_skip), and a word into a page of a settled
// permanent span names a permanent object or a free slot (vgc_scan_perm_obj's rule), so it is
// dropped before the span is looked up.
fn vgc_scan_old_words(lo usize, hi usize, w int) {
	$if vgc_cm_verify ? || vgc_rootdiag ? {
		vgc_scan_range(lo, hi, w)
		return
	}
	alo := vgc_arena_lo
	alen := vgc_arena_hi - alo
	mut addr := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	for {
		addr = C.vgc_perm_words_skip(addr, hi, alo, alen, vgc_closure_lo, vgc_closure_len)
		if addr + sizeof(usize) > hi {
			return
		}
		val := C.vgc_load_word(addr)
		addr += sizeof(usize)
		if val - alo < alen && C.vgc_spage_in(val) != 0 {
			continue
		}
		vgc_shade(val, w)
	}
}

// vgc_grans_first: the lowest of the granules g0..g1 set in the page's card words at gb, or one
// past g1 when none is
@[inline]
fn vgc_grans_first(gb &u64, g0 usize, g1 usize) usize {
	mut wi := g0 >> 6
	mut w := unsafe { gb[wi] } & (~u64(0) << (g0 & 63))
	for w == 0 {
		wi++
		if wi > g1 >> 6 {
			return g1 + 1
		}
		w = unsafe { gb[wi] }
	}
	g := (wi << 6) + usize(C.vgc_ctz64(w))
	return if g <= g1 { g } else { g1 + 1 }
}

// vgc_scan_perm_obj scans one object's words as vgc_scan_range does (every
// heap pointer shaded) and reports whether any of them refers to an allocated
// object outside the permanent generation (cx-home/v#15).
fn vgc_scan_perm_obj(lo usize, hi usize, w int) bool {
	mut young := false
	start := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	mut addr := start
	// -d vgc_cm_verify: each word's value into the span's shadow, 1 for a word
	// that names a young object (vgc_cmv_shadow_of doc)
	// (a local: the re-scan's workers each scan their own spans; unused, and
	// compiled away, in the other builds)
	mut sh := &usize(unsafe { nil })
	$if vgc_cm_verify ? {
		if vgc_cmv_in_verify == 0 && vgc_bl_on == 0 {
			hsp := vgc_find_span(voidptr(lo))
			if hsp != unsafe { nil } && hi <= hsp.base + usize(hsp.npages) * vgc_page_size
				&& lo >= hsp.base && hsp.elem_size != 0 && hsp.perm != 0
				&& hsp.perm_bits != unsafe { nil } {
				hi_ := u32((lo - hsp.base) / usize(hsp.elem_size))
				if hi_ < hsp.nelems && C.vgc_bitmap_get(hsp.perm_bits, hi_) != 0 {
					sh = vgc_cmv_shadow_of(hsp, start, true)
				} else {
					// an old object beside the permanent ones
					// (https://github.com/cx-home/v/issues/150)
					vgc_cmv_shadow_obj(hsp, lo, hi)
				}
			}
		}
	}
	_ = sh
	// https://github.com/cx-home/v/issues/134 (slice V1): the arena range and
	// the trace level, read once (this scan runs under a stop: no arena is
	// carved while it runs, and a range read short only sends a word down the
	// full path below)
	alo := vgc_arena_lo
	alen := vgc_arena_hi - alo
	tr3 := vgc_gctrace >= 3
	mut np := u64(0) // words into settled pages (counted at VGC_GCTRACE=3)
	for {
		$if !vgc_cm_verify ? {
			// the words that need nothing, in one tight loop (the verifier
			// build takes every word below — each goes into the shadow — and
			// so does VGC_GCTRACE=3, which counts the permanent targets)
			if !tr3 {
				addr = C.vgc_perm_words_skip(addr, hi, alo, alen, vgc_closure_lo, vgc_closure_len)
			}
		}
		if addr + sizeof(usize) > hi {
			break
		}
		mut val := C.vgc_load_word(addr)
		$if vgc_cm_verify ? {
			if sh != unsafe { nil } {
				unsafe {
					sh[(addr - start) / sizeof(usize)] = val
				}
			}
		}
		addr += sizeof(usize)
		// https://github.com/cx-home/v/issues/134 (slice V1): a word into a page
		// of a settled permanent span is dropped here. Every allocated object
		// of such a span is permanent (alloc_bits == perm_bits == mark_bits
		// when vgc_perm_settle set the page's byte, and every event that could
		// put a young object in the span clears the byte first:
		// vgc_perm_unsettle), so the full path below would find a permanent
		// object or a free slot and drop the word too — after a span lookup, a
		// division and two bitmap reads (94 + 19 + 11 of the 130 instructions
		// a pointer word cost). A closure's address is in no settled page, so
		// the test may come before the closure's.
		if val - alo < alen && C.vgc_spage_in(val) != 0 {
			np++
			continue
		}
		if val - vgc_closure_lo < vgc_closure_len {
			// cx-home/v#105: a permanent object holding a closure holds its context
			val = vgc_closure_ctx_of(val)
		}
		if val < vgc_arena_lo || val >= vgc_arena_hi {
			continue
		}
		sp := vgc_find_span(voidptr(val))
		if sp == unsafe { nil } || !sp.in_use || sp.elem_size == 0 {
			continue
		}
		idx := u32((val - sp.base) / usize(sp.elem_size))
		if idx >= sp.nelems || sp.alloc_bits == unsafe { nil }
			|| C.vgc_bitmap_get(sp.alloc_bits, idx) == 0 {
			continue
		}
		if sp.perm != 0 && sp.perm_bits != unsafe { nil }
			&& C.vgc_bitmap_get(sp.perm_bits, idx) != 0 {
			if tr3 {
				vgc_mtr_ptr[w * 8]++ // cx-core-code#392 M0: re-scan, a permanent target
			}
			continue // a permanent object: black already
		}
		young = true
		$if vgc_cm_verify ? {
			if sh != unsafe { nil } {
				unsafe {
					sh[(addr - sizeof(usize) - start) / sizeof(usize)] = 1
				}
			}
			vgc_shade(val, w)
		} $else {
			$if vgc_rootdiag ? {
				vgc_shade(val, w)
			} $else {
				if tr3 {
					vgc_shade(val, w)
				} else if sp.mark_bits != unsafe { nil } && C.vgc_bitmap_get(sp.mark_bits, idx) == 0 {
					// https://github.com/cx-home/v/issues/134 (slice V4): every test
					// vgc_shade makes before its mark held above for this word (the
					// closure, the arenas' hull, the span in use, the slot inside it
					// and allocated), so what is left of vgc_shade is the mark — and
					// only for a slot whose mark bit reads clear (vgc_mark_new)
					vgc_mark_new(sp, idx, w)
				}
			}
		}
	}
	if tr3 && np != 0 {
		vgc_mtr_ptr[w * 8] += np // cx-core-code#392 M0: re-scan, a permanent target
	}
	return young
}

// cx-core-code#392 K1: VGC_PERM_OBJ_DIRTY (default 1; 0 = a dirty permanent
// span re-scans all its permanent objects, as before the bit), read before
// the first stop (vgc_gc_start), -1 until then
__global vgc_perm_obj_dirty = -1
// the selection's bitmap by object index lives on the walker's stack: a span
// of more objects than it covers takes the whole-span rule (young_bits is
// 136 bytes, vgc_young_bits)
const vgc_perm_sel_bytes = 136
const vgc_perm_sel_max = u32(vgc_perm_sel_bytes * 8)

fn vgc_perm_obj_dirty_init() {
	e := C.getenv(c'VGC_PERM_OBJ_DIRTY')
	vgc_perm_obj_dirty = if e != unsafe { nil } && unsafe { e[0] } == `0` { 0 } else { 1 }
	en := C.getenv(c'VGC_PERM_NAMED')
	vgc_perm_named_on = if en != unsafe { nil } && unsafe { en[0] } == `0` { 0 } else { 1 }
	eo := C.getenv(c'VGC_PERM_EXCL_OLD')
	vgc_perm_excl_old_on = if eo != unsafe { nil } && unsafe { eo[0] } == `1` { 1 } else { 0 }
}

// vgc_rescan_perm_span_sel (cx-core-code#392 K1): a permanent span at a plain
// stop-the-world cycle, its dirty and born flags clear. It scans the
// permanent objects dsel names (they overlap a granule a gated store set
// since the last stop: vgc_cards_take_sel) and those young_bits names (they
// held a pointer to a non-permanent object at their last scan), and rewrites
// young_bits of each object it scanned from that scan. Sound: an object no
// set granule overlaps was the target of no gated store since its last scan
// (the gate is given an address inside the object stored into), so its words
// are as they were then and its young_bits bit is exact; a fresh scan's bit
// is exact by definition. The order (store, then gate; vgc_wb_gate_again
// after a stop) and the clearing points are unchanged (cx-home/v#84).
fn vgc_rescan_perm_span_sel(span &VGC_Span, dsel &u8, w int) (u64, u64, u64) {
	if span.alloc_bits == unsafe { nil } {
		return 0, 0, 0
	}
	rnb := vgc_pborn_read_bits(span)
	yb := vgc_young_bits(span)
	nbytes := (span.nelems + 7) / 8
	mut counted := false
	mut spans := u64(0)
	mut objs := u64(0)
	mut young := u64(0)
	for b in 0 .. nbytes {
		pbyte := unsafe { span.perm_bits[b] }
		d := unsafe { dsel[b] }
		mut sel := unsafe { span.alloc_bits[b] } & pbyte & (d | unsafe { yb[b] })
		if vgc_minor_this_cycle && span.mark_bits != unsafe { nil } {
			// https://github.com/cx-home/v/issues/155 slice 1: at a minor cycle the old objects
			// beside the permanent ones are not traced either (sticky marks), so those a set
			// granule names are read with them
			sel |= unsafe { span.alloc_bits[b] & span.mark_bits[b] } & d
		}
		if rnb != unsafe { nil } {
			// https://github.com/cx-home/v/issues/134 slice V5: read in full at
			// this stop already (vgc_pborn_read_bits); its young_bits bit stays
			// as that read wrote it (the store below keeps every bit outside sel)
			sel &= ~unsafe { rnb[b] }
		}
		if sel == 0 {
			continue
		}
		if !counted {
			spans++
			counted = true
		}
		if vgc_gctrace >= 2 {
			nd := u64(C.vgc_popcount8(sel & d))
			ny := u64(C.vgc_popcount8(sel & ~d))
			vgc_mtr_rs[w * 8] += nd
			vgc_mtr_rs[w * 8 + 1] += nd * u64(span.elem_size)
			vgc_mtr_rs[w * 8 + 2] += ny
			vgc_mtr_rs[w * 8 + 3] += ny * u64(span.elem_size)
		}
		mut nyb := u8(0)
		for bit in 0 .. 8 {
			idx := u32(b) * 8 + u32(bit)
			if idx >= span.nelems {
				break
			}
			m := u8(1) << u32(bit)
			if (sel & m) == 0 {
				continue
			}
			obj_addr := span.base + usize(idx) * usize(span.elem_size)
			if vgc_scan_perm_obj(obj_addr, obj_addr + usize(span.elem_size), w) && (pbyte & m) != 0 {
				nyb |= m
				young++
			}
			if (d & m) != 0 {
				objs++ // dirty_objs: the objects selected by dirt (as the span's rule counts)
			}
		}
		unsafe {
			yb[b] = (yb[b] & ~sel) | nyb
		}
	}
	return spans, objs, young
}

// vgc_rescan_perm_tails (https://github.com/cx-home/v/issues/155 slice 1, a minor cycle) reads the
// old and permanent objects whose only set granule is the last one, which the next object begins in
// (tsel & ~dsel): a store into such an object through an address in that granule lands at or after
// it, so its words from there to its end are read. A permanent one found to name a young object
// gets its young_bits bit; the bit is not cleared here (its other words were not read), and an
// object that has it is read whole after this (vgc_rescan_perm_span_sel).
fn vgc_rescan_perm_tails(span &VGC_Span, dsel &u8, tsel &u8, w int) {
	if span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil } {
		return
	}
	yb := vgc_young_bits(span)
	elem := usize(span.elem_size)
	for b in 0 .. (span.nelems + 7) / 8 {
		pbyte := unsafe { span.perm_bits[b] }
		mut t := u32(unsafe { tsel[b] & ~dsel[b] & span.alloc_bits[b] & (pbyte | span.mark_bits[b]) & ~yb[b] })
		for t != 0 {
			bit := u32(C.vgc_ctz64(u64(t)))
			t &= t - 1
			hi := span.base + usize(u32(b) * 8 + bit) * elem + elem
			lo := (hi - 1) & ~(vgc_wb_gran - 1)
			if vgc_scan_perm_obj(lo, hi, w) && (pbyte & (u8(1) << bit)) != 0 {
				unsafe {
					yb[b] = yb[b] | (u8(1) << bit)
				}
			}
		}
	}
}

// vgc_pborn_meter: VGC_GCTRACE=2 counts a born object read at its hold drop
// (vgc_pborn_stop) with the young-bit holders' reads (rescan_yb_objs / _KB).
fn vgc_pborn_meter(sz u64) {
	vgc_mtr_rs[2]++
	vgc_mtr_rs[3] += sz
}

// One permanent span's re-scan (see vgc_rescan_dirty_spans). young_bits is a
// subset of perm_bits: only a permanent object is a root for what it points to.
fn vgc_rescan_perm_span(span &VGC_Span, dirty bool, term bool, w int) (u64, u64, u64) {
	mut spans := u64(0)
	mut objs := u64(0)
	mut young := u64(0)
	if span.alloc_bits == unsafe { nil } {
		return 0, 0, 0
	}
	yb := vgc_young_bits(span)
	nbytes := (span.nelems + 7) / 8
	mut counted := false
	mut p_objs := u64(0)
	mut p_dead := u64(0)
	rnb := vgc_pborn_read_bits(span)
	for b in 0 .. nbytes {
		pbyte := unsafe { span.perm_bits[b] }
		// https://github.com/cx-home/v/issues/134 slice V5: the objects read in
		// full at this stop already (vgc_pborn_read_bits) are not read again,
		// and each keeps the young_bits bit that read wrote
		rn := if rnb != unsafe { nil } { unsafe { rnb[b] } } else { u8(0) }
		sel0 := if !dirty {
			unsafe { yb[b] }
		} else if term && vgc_perm_term_marked && !vgc_minor_this_cycle
			&& span.mark_bits != unsafe { nil } {
			// https://github.com/cx-home/v/issues/107 S4: at a full cycle's
			// termination a dirty or born permanent span scans its PERMANENT
			// and its MARKED objects only, as S3 does for the other spans.
			// Stop 2 runs vgc_cm_roots, then this re-scan, then vgc_cm_drain.
			// The re-scan is needed only for black objects whose words changed
			// after their scan (a barrier store, an initialising store into a
			// marked newborn) and for the permanent ones (pre-marked, never
			// traced: every one is scanned, so young_bits is re-taken in full
			// below). Black implies marked or permanent. An unmarked
			// non-permanent object is white: dead, or reached from the roots
			// or a marked object in the drain, which scans all its words then.
			// Scanning every allocated object kept, for the cycle, whatever a
			// dead one in the span's free slots named (K4: 31.3 MB newly marked
			// by this re-scan at one termination, gone at a stop-the-world
			// echo). A concurrent cycle sets vgc_minor_this_cycle = false at
			// its start, and the clear walk starts a permanent span's mark bits
			// from perm_bits (vgc_clear_mark_bits); the minor guard and the
			// perm_bits term keep both true by construction.
			unsafe { span.alloc_bits[b] & (pbyte | span.mark_bits[b]) }
		} else if term {
			unsafe { span.alloc_bits[b] }
		} else if vgc_minor_this_cycle && span.mark_bits != unsafe { nil } {
			// cx-home/v#56 step 2: at a minor cycle the span's old objects
			// outside the generation (allocated into its free slots after the
			// promotion, marked by a cycle since) are not traced — their
			// marks are sticky — so every allocated and marked object of a
			// dirty span is scanned, the permanent ones and the old ones
			// beside them: a young object such an old object alone holds is
			// found here, as vgc_minor_cards finds it in any other span
			unsafe { span.alloc_bits[b] & (pbyte | span.mark_bits[b]) }
		} else {
			unsafe { span.alloc_bits[b] } & pbyte
		}
		sel := sel0 & ~rn
		if sel == 0 {
			if dirty && sel0 != 0 {
				// every object of this byte was read at its hold drop: the
				// dirty span's young_bits byte is those reads' bits
				unsafe {
					yb[b] = yb[b] & rn
				}
			}
			continue
		}
		if vgc_gctrace >= 2 {
			n := u64(C.vgc_popcount8(sel))
			o := if dirty { w * 8 } else { w * 8 + 2 }
			vgc_mtr_rs[o] += n
			vgc_mtr_rs[o + 1] += n * u64(span.elem_size)
		}
		if !counted {
			spans++
			counted = true
		}
		if term && dirty {
			// cx-home/v#107 S4t: the termination's permanent-span objects, and
			// the white ones among them (neither permanent nor marked)
			mut white := sel & ~pbyte
			if span.mark_bits != unsafe { nil } {
				white &= ~unsafe { span.mark_bits[b] }
			}
			p_objs += u64(C.vgc_popcount8(sel))
			p_dead += u64(C.vgc_popcount8(white))
		}
		mut nyb := u8(0)
		for bit in 0 .. 8 {
			idx := u32(b) * 8 + u32(bit)
			if idx >= span.nelems {
				break
			}
			m := u8(1) << u32(bit)
			if (sel & m) == 0 {
				continue
			}
			obj_addr := span.base + usize(idx) * usize(span.elem_size)
			if vgc_scan_perm_obj(obj_addr, obj_addr + usize(span.elem_size), w) && (pbyte & m) != 0 {
				nyb |= m
				young++
			}
			if dirty {
				objs++
			}
		}
		if dirty {
			unsafe {
				yb[b] = nyb | (yb[b] & rn)
			}
		}
	}
	if p_objs != 0 {
		vgc_rescan_sum[w * 16 + 5] += p_objs
		vgc_rescan_sum[w * 16 + 6] += p_dead
	}
	return spans, objs, young
}

// The roots, as both stops take them: the suspended threads' registers and
// refreshed ranges, the data segments, the cache slots, every stack, the
// spawn-argument structs and the pins.
fn vgc_cm_roots(self_idx int) {
	// the phase stamps vgc_mark_roots sets belong to stop 1 (the phases line)
	ph3 := vgc_ph[3]
	ph4 := vgc_ph[4]
	vgc_scan_suspended_roots(self_idx)
	vgc_mark_roots()
	vgc_ph[3] = ph3
	vgc_ph[4] = ph4
	for i in 0 .. vgc_nspawn_roots {
		vgc_shade_spawn_root(usize(unsafe { vgc_spawn_roots[i] }))
	}
}

// The grey set drained to empty: on the pool when this cycle's plan has
// markers, else by this thread.
fn vgc_cm_drain() {
	if vgc_mark_nworkers_cur > 1 {
		vgc_work_flush_local(0)
		vgc_pool_run(vgc_pool_phase_mark, vgc_mark_nworkers_cur)
	}
	vgc_drain_mark_work(0)
}

// vgc_perm_promote (cx-home/v#15 lever 2): under the stop of a stop-the-world
// cycle, after its mark reached closure, every marked object becomes
// permanent: its span's perm_bits take the mark bits, and from now on the
// clear walk starts the span's mark bits from them (the object is black at
// the start of every cycle, never pushed, never traced, never swept) and the
// barrier regime is on (wb_enabled bit 1): a pointer store into a permanent
// span dirties it, and vgc_rescan_dirty_spans scans the span's objects at the
// next stop, so a pointer from a permanent object into a later generation is
// found there. Soundness: (1) every pointer a permanent object held at the
// promotion was traced by this cycle, so its referents are permanent too;
// (2) a pointer stored later goes through the barrier, called before and
// after the store — the dirty bit is set when the store lands or is set
// again after it (a cycle that cleared the bit between the two calls ran
// with the store not yet visible; the call after the store sets it again),
// so the next stop re-scans the span; (3) the only mutator-side store the
// codegen barrier does not cover is the initialization of a fresh object
// (decl_assign, memdup, the realloc copy), which is never a permanent
// object's — a freed permanent slot leaves the generation in vgc_free before
// it can be reused; (4) the span is dirtied by its address, so a store
// through an interior pointer (an array header inside a permanent struct) is
// covered as any other. -d vgc_cm_verify re-marks every cycle from zero and
// counts what the permanent scheme would have missed (vgc_cm_verify).
fn vgc_perm_promote() {
	$if vgc_concurrent ? {
		mut nsp := u64(0)
		mut nbytes_total := u64(0)
		mut lo := vgc_perm_lo
		mut hi := vgc_perm_hi
		// vgc_set_permanent's epoch: only the marked candidates (allocated
		// before the call) are promoted; without one (VGC_PERM_CYCLE=N) the
		// whole marked set is, as before
		epoch := vgc_perm_epoch
		for i in 0 .. vgc_heap.nspans {
			span := unsafe { vgc_heap.allspans[i] }
			if span == unsafe { nil } || !span.in_use || span.mark_bits == unsafe { nil } {
				continue
			}
			nb := (span.nelems + 7) / 8
			mut any := u8(0)
			if !epoch || span.perm_cand != unsafe { nil } {
				for b in 0 .. nb {
					any |= unsafe { span.mark_bits[b] } & (if epoch {
						unsafe { span.perm_cand[b] }
					} else {
						u8(0xff)
					})
				}
			}
			if any == 0 {
				// https://github.com/cx-home/v/issues/138: nothing of this span
				// is promoted now — under an epoch it has no candidate row (a
				// born-permanent span never has one) or no marked candidate —
				// but what it already holds stays permanent and stays counted:
				// vgc_perm_bytes below is the sum over every permanent span
				if span.perm != 0 && span.perm_bits != unsafe { nil } {
					mut c0 := u32(0)
					for b in 0 .. nb {
						c0 += u32(C.vgc_popcount8(unsafe { span.perm_bits[b] }))
					}
					if c0 > span.nelems {
						c0 = span.nelems
					}
					if c0 != 0 {
						nsp++
						nbytes_total += u64(c0) * u64(span.elem_size)
					}
				}
				continue
			}
			if span.perm_bits == unsafe { nil } {
				pb := vgc_perm_bits_alloc()
				if pb == unsafe { nil } {
					continue
				}
				unsafe {
					(&VGC_Span(span)).perm_bits = pb
				}
			}
			was := span.perm != 0
			mut nnew := u8(0)
			unsafe {
				if epoch {
					for b in 0 .. nb {
						v := span.mark_bits[b] & span.perm_cand[b]
						pp := &u8(voidptr(usize(span.perm_bits) + usize(b)))
						// https://github.com/cx-home/v/issues/134 V2: the
						// candidate row keeps, for this stop, the bits THIS
						// promotion sets (an old permanent object is marked and
						// a candidate too): the exclusion clears only those, and
						// vgc_perm_promote_scan reads only those
						nw := if was { v & ~(*pp) } else { v }
						*pp = if was { *pp | v } else { v }
						*(&u8(voidptr(usize(span.perm_cand) + usize(b)))) = nw
						nnew |= nw
					}
				} else {
					C.memcpy(span.perm_bits, span.mark_bits, nb)
					nnew = 1
				}
				if !was {
					// a span already permanent keeps its old holders' young bits:
					// they are not read again (vgc_perm_promote_scan's doc)
					C.memset(vgc_young_bits(span), 0, 136)
				}
				(&VGC_Span(span)).perm = 1
				if nnew != 0 {
					vgc_perm_unsettle(span) // https://github.com/cx-home/v/issues/124
				}
				if epoch {
					// a marked object born after the epoch stays young, and a
					// promoted one may point at it: vgc_perm_promote_scan reads
					// the promoted objects below and sets their young bits; the
					// span leaves the quiet set so the next walk visits it
					// (https://github.com/cx-home/v/issues/134 V2: no dirty flag)
					if nnew != 0 {
						vgc_perm_quiet_drop(span)
					}
				} else {
					// every pointer the span holds was traced by this cycle and
					// every marked object is promoted: nothing young is
					// referenced yet; a mutator suspended between its barrier
					// call and its store sets the bit again
					C.vgc_atomic_store_u32(&(&VGC_Span(span)).dirty, 0)
				}
			}
			mut count := u32(0)
			for b in 0 .. nb {
				count += u32(C.vgc_popcount8(unsafe { span.perm_bits[b] }))
			}
			if count > span.nelems {
				count = span.nelems
			}
			nsp++
			nbytes_total += u64(count) * u64(span.elem_size)
			if lo == 0 || span.base < lo {
				lo = span.base
			}
			end := span.base + usize(span.npages) * vgc_page_size
			if end > hi {
				hi = end
			}
		}
		// https://github.com/cx-home/v/issues/113: an object a thread's stack or
		// registers hold may be in the middle of its initialisation — a struct
		// literal's object whose next field's expression allocated (the stop
		// landed there, or inside the object's own allocation, which claims its
		// slot before the pacer's check), an init: loop's buffer — and its
		// remaining initialising stores carry no barrier (rule (3) above). It is
		// not promoted by this promotion: it stays young and is traced as any
		// young object, until a later promotion or for good.
		vgc_perm_excluded_old = 0
		vgc_perm_excluded = vgc_perm_exclude_stack_refs()
		if vgc_perm_excluded_old != 0 {
			// an object an earlier promotion made permanent lost its bit: the
			// permanent objects pointing at it carry no young bit for it, so every
			// permanent span is re-scanned at the next stop, which takes young_bits
			// from its permanent objects
			for i in 0 .. vgc_heap.nspans {
				span := unsafe { vgc_heap.allspans[i] }
				if span != unsafe { nil } && span.in_use && span.perm != 0 {
					vgc_perm_quiet_drop(span)
					unsafe { C.vgc_atomic_store_u32(&(&VGC_Span(span)).dirty, 1) }
				}
			}
			vgc_mtr_promo[2] += vgc_perm_excluded_old
		}
		if epoch || vgc_perm_excluded != 0 {
			// rule (1) no longer holds for an excluded object or one born after
			// the epoch: a promoted object may point at one. The promoted objects
			// are read now and their young bits set, so such a pointer is traced
			// every cycle (https://github.com/cx-home/v/issues/134 V2; before it,
			// the next stop re-read every permanent object of the spans promoted
			// into, and after an exclusion of every permanent span)
			vgc_perm_promote_scan(epoch)
		}
		vgc_perm_range_set(lo, hi)
		vgc_perm_spans = nsp
		vgc_perm_bytes = nbytes_total
		vgc_perm_promoted_cycle = vgc_heap.gc_cycle
		vgc_perm_request = false
		vgc_perm_on = 1
		vgc_perm_cand_drop()
	}
}

// vgc_perm_promote_scan (https://github.com/cx-home/v/issues/134 V2; STW, the
// promotion's stop, after the exclusion): every object THIS promotion made
// permanent is scanned (vgc_scan_perm_obj) and its young bit set from that
// scan. With an epoch those are the bits the candidate row keeps for the stop
// (vgc_perm_promote) still set in perm_bits; without one (the first promotion,
// VGC_PERM_CYCLE) every permanent object. Sound with no span dirtied:
// - a promoted object is read against the final permanent set (after the
//   exclusion), so its young bit is exact at the stop; it is named by no stack,
//   register or spill word (else excluded), so it is past its initialising
//   stores and every later store into it takes the barrier;
// - an OLD permanent object's referents that were permanent stay permanent
//   (the exclusion takes back only this promotion's objects, unless
//   VGC_PERM_EXCL_OLD=1, which dirties every permanent span), so its words name no non-permanent object they did
//   not name before, and those are covered by its kept young bit (this stop's
//   re-scan re-took it) or a record still pending — it is not read again;
// - a referent found young was marked by this cycle's closed mark; the shading
//   vgc_scan_perm_obj does is drained here in case one was not.
// Issue comment: https://github.com/cx-home/v/issues/134#issuecomment-7804502172
fn vgc_perm_promote_scan(epoch bool) {
	mut objs := u64(0)
	mut bytes := u64(0)
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span == unsafe { nil } || !span.in_use || span.perm == 0 || span.noscan
			|| span.perm_bits == unsafe { nil } || span.alloc_bits == unsafe { nil }
			|| span.elem_size == 0 {
			continue
		}
		if epoch && span.perm_cand == unsafe { nil } {
			continue
		}
		yb := vgc_young_bits(span)
		nb := (span.nelems + 7) / 8
		for b in 0 .. nb {
			mut sel := unsafe { span.perm_bits[b] & span.alloc_bits[b] }
			if epoch {
				sel &= unsafe { span.perm_cand[b] }
			}
			if sel == 0 {
				continue
			}
			mut nyb := u8(0)
			for bit in 0 .. 8 {
				m := u8(1) << u32(bit)
				if (sel & m) == 0 {
					continue
				}
				idx := u32(b) * 8 + u32(bit)
				if idx >= span.nelems {
					break
				}
				obj := span.base + usize(idx) * usize(span.elem_size)
				if vgc_scan_perm_obj(obj, obj + usize(span.elem_size), 0) {
					nyb |= m
				}
				objs++
				bytes += u64(span.elem_size)
			}
			unsafe {
				yb[b] = (yb[b] & ~sel) | nyb
			}
		}
	}
	vgc_drain_mark_work(0)
	vgc_mtr_promo[0] += objs
	vgc_mtr_promo[1] += bytes
}

// vgc_perm_range_set (STW): the permanent range [lo, hi) — the barrier gate's
// length in the permanent regime alone, and the page bitmap over the range.
// The promotion and the deferred promotion (cx-home/v#115) both widen it.
fn vgc_perm_range_set(lo usize, hi usize) {
	vgc_perm_lo = lo
	vgc_perm_hi = hi
	// the gate's range in the permanent regime alone (vgc_wb_set, at this
	// stop's end); the cards are the chunk tables' (vgc_chunk_cards, lever 10)
	vgc_perm_len = hi - lo
	// the page bitmap over the range (a promotion that widened the range
	// takes a fresh one and frees the old: nothing reads the bitmap outside
	// this stop since the barrier's gate moved to the chunk cards (lever 10),
	// so no mutator holds it — cx-home/v#107 L3, a later epoch per load)
	if hi > lo {
		npg := (hi - lo + vgc_page_size - 1) / vgc_page_size
		nwords := (npg + 63) / 64
		if nwords > vgc_perm_pages_n || vgc_perm_pages == unsafe { nil } {
			if vgc_perm_pages != unsafe { nil } {
				C.vgc_os_free(voidptr(vgc_perm_pages), vgc_perm_pages_n * 8)
			}
			vgc_perm_pages = unsafe { &u64(C.vgc_os_alloc(nwords * 8)) }
			vgc_perm_pages_n = if vgc_perm_pages != unsafe { nil } { nwords } else { 0 }
		}
		if vgc_perm_pages != unsafe { nil } {
			unsafe { C.memset(vgc_perm_pages, 0, nwords * 8) }
			for i in 0 .. vgc_heap.nspans {
				span := unsafe { vgc_heap.allspans[i] }
				if span == unsafe { nil } || !span.in_use || span.perm == 0 {
					continue
				}
				p0 := (span.base - lo) / vgc_page_size
				for k in 0 .. usize(span.npages) {
					pg := p0 + k
					if pg < npg {
						unsafe {
							vgc_perm_pages[pg / 64] |= u64(1) << (pg % 64)
						}
					}
				}
			}
		}
	}
}

// https://github.com/cx-home/v/issues/113: the number of objects the last
// promotion left young because a thread's stack or registers held them.
__global vgc_perm_excluded = u64(0)

// https://github.com/cx-home/v/issues/115: the deferred promotion. A promotion
// leaves young every object a stack, register or spill word names (v#113: it
// may still take initialising stores, which carry no barrier). Left there for
// good, a loaded root a frame named at the promotion (cx's table, an array's
// buffer of millions of pointers) is marked and scanned whole at every later
// full, its referents permanent. So the promotion remembers what it leaves
// out, by address, in a list outside the heap (vgc_os_alloc: no malloc under a
// stop), sorted; at each later full's mark end (a stop-the-world full, a
// concurrent termination) a remembered object still allocated and marked that
// no such word names is promoted, and its span dirtied once, so the next stop
// takes its young bits as an epoch's promotion does. Sound by v#113's premise:
// an object still being initialised is named by its builder's stack or
// registers at every stop until it is finished; one no word names is
// finished, and every later store into it goes through the barrier. An entry
// leaves when promoted, unmarked (dead: swept at this cycle's end) or no
// longer allocated; an object a frame names for the rest of the run stays
// young (vgc_set_permanent's doc).
__global vgc_perm_defer = &usize(unsafe { nil })
__global vgc_perm_defer_named = &u8(unsafe { nil })
// cx-core-code#392 K2: the consecutive deferred passes each entry was named at
__global vgc_perm_defer_age = &u8(unsafe { nil })
__global vgc_perm_defer_n = u64(0)
__global vgc_perm_defer_cap = u64(0)
__global vgc_perm_defer_promoted = u64(0)
__global vgc_perm_stack_mode = 0

fn vgc_perm_stack_word(a usize) u64 {
	if vgc_perm_stack_mode == 0 {
		return vgc_perm_exclude_one(a)
	}
	if vgc_perm_stack_mode == 2 {
		return vgc_pborn_named_word(a) // https://github.com/cx-home/v/issues/134 V3
	}
	return vgc_perm_defer_flag(a)
}

// vgc_perm_defer_add (STW) appends an object's address; vgc_perm_defer_sort
// orders the list and drops repeats (an object a later promotion leaves out
// again)
fn vgc_perm_defer_add(obj usize) {
	if vgc_perm_defer_n == vgc_perm_defer_cap {
		ncap := if vgc_perm_defer_cap == 0 { u64(512) } else { vgc_perm_defer_cap * 2 }
		na := C.vgc_os_alloc(usize(ncap) * sizeof(usize))
		nf := C.vgc_os_alloc(usize(ncap))
		ng := C.vgc_os_alloc(usize(ncap))
		if na == unsafe { nil } || nf == unsafe { nil } || ng == unsafe { nil } {
			if na != unsafe { nil } {
				C.vgc_os_free(na, usize(ncap) * sizeof(usize))
			}
			if nf != unsafe { nil } {
				C.vgc_os_free(nf, usize(ncap))
			}
			if ng != unsafe { nil } {
				C.vgc_os_free(ng, usize(ncap))
			}
			return
		}
		if vgc_perm_defer != unsafe { nil } {
			unsafe { C.memcpy(na, vgc_perm_defer, usize(vgc_perm_defer_n) * sizeof(usize)) }
			unsafe { C.memcpy(ng, vgc_perm_defer_age, usize(vgc_perm_defer_n)) }
			C.vgc_os_free(voidptr(vgc_perm_defer), usize(vgc_perm_defer_cap) * sizeof(usize))
			C.vgc_os_free(voidptr(vgc_perm_defer_named), usize(vgc_perm_defer_cap))
			C.vgc_os_free(voidptr(vgc_perm_defer_age), usize(vgc_perm_defer_cap))
		}
		vgc_perm_defer = unsafe { &usize(na) }
		vgc_perm_defer_named = unsafe { &u8(nf) }
		vgc_perm_defer_age = unsafe { &u8(ng) }
		vgc_perm_defer_cap = ncap
	}
	unsafe {
		vgc_perm_defer[vgc_perm_defer_n] = obj
		vgc_perm_defer_age[vgc_perm_defer_n] = 0
	}
	vgc_perm_defer_n++
}

fn vgc_perm_defer_sort() {
	n := int(vgc_perm_defer_n)
	if n < 2 {
		return
	}
	// shell sort (gaps 3k+1): a few thousand entries at most, under the stop
	mut gap := 1
	for gap < n / 3 {
		gap = gap * 3 + 1
	}
	for gap >= 1 {
		for i in gap .. n {
			v := unsafe { vgc_perm_defer[i] }
			va := unsafe { vgc_perm_defer_age[i] }
			mut j := i
			for j >= gap && unsafe { vgc_perm_defer[j - gap] } > v {
				unsafe {
					vgc_perm_defer[j] = vgc_perm_defer[j - gap]
					vgc_perm_defer_age[j] = vgc_perm_defer_age[j - gap]
				}
				j -= gap
			}
			unsafe {
				vgc_perm_defer[j] = v
				vgc_perm_defer_age[j] = va
			}
		}
		gap /= 3
	}
	mut k := 1
	for i in 1 .. n {
		if unsafe { vgc_perm_defer[i] != vgc_perm_defer[k - 1] } {
			unsafe {
				vgc_perm_defer[k] = vgc_perm_defer[i]
				vgc_perm_defer_age[k] = vgc_perm_defer_age[i]
			}
			k++
		} else if unsafe { vgc_perm_defer_age[i] > vgc_perm_defer_age[k - 1] } {
			unsafe {
				vgc_perm_defer_age[k - 1] = vgc_perm_defer_age[i]
			}
		}
	}
	vgc_perm_defer_n = u64(k)
}

// vgc_perm_defer_flag (mode 1): the remembered object a word names, if any,
// is flagged named (binary search on the sorted list)
fn vgc_perm_defer_flag(a usize) u64 {
	if a < vgc_arena_lo || a >= vgc_arena_hi {
		return 0
	}
	span := vgc_find_span(voidptr(a))
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0 || a < span.base {
		return 0
	}
	idx := u32((a - span.base) / usize(span.elem_size))
	if idx >= span.nelems {
		return 0
	}
	obj := span.base + usize(idx) * usize(span.elem_size)
	if vgc_perm_named_n != 0 {
		vgc_perm_named_flag_one(obj)
	}
	mut lo := 0
	mut hi := int(vgc_perm_defer_n)
	for lo < hi {
		mid := (lo + hi) / 2
		v := unsafe { vgc_perm_defer[mid] }
		if v == obj {
			unsafe {
				vgc_perm_defer_named[mid] = 1
			}
			return 1
		}
		if v < obj {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return 0
}

// vgc_perm_deferred_pass (STW, a full cycle's mark closed): promote the
// remembered objects no stack, register or spill word names now
fn vgc_perm_deferred_pass() {
	$if vgc_concurrent ? {
		n := int(vgc_perm_defer_n)
		if n == 0 && vgc_perm_named_n == 0 {
			return
		}
		if n != 0 {
			unsafe { C.memset(vgc_perm_defer_named, 0, usize(n)) }
		}
		if vgc_perm_named_n != 0 {
			unsafe { C.memset(vgc_perm_named_flag, 0, usize(vgc_perm_named_n)) }
		}
		vgc_perm_stack_mode = 1
		vgc_stack_refs_walk(false)
		vgc_perm_stack_mode = 0
		vgc_perm_named_pass() // cx-core-code#392 K2: an entry no word names leaves
		named_cap := vgc_perm_bytes / 8
		mut lo := vgc_perm_lo
		mut hi := vgc_perm_hi
		mut widened := false
		mut keep := 0
		for i in 0 .. n {
			obj := unsafe { vgc_perm_defer[i] }
			span := vgc_find_span(voidptr(obj))
			if span == unsafe { nil } || !span.in_use || span.elem_size == 0 || obj < span.base
				|| span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil } {
				continue // its span is gone or recycled: the entry leaves
			}
			idx := u32((obj - span.base) / usize(span.elem_size))
			if idx >= span.nelems || span.base + usize(idx) * usize(span.elem_size) != obj {
				continue
			}
			m := u8(1) << (idx & 7)
			if (unsafe { span.alloc_bits[idx >> 3] } & m) == 0
				|| (unsafe { span.mark_bits[idx >> 3] } & m) == 0 {
				continue // freed, or dead at this cycle (swept at its end)
			}
			if span.perm_bits != unsafe { nil } && (unsafe { span.perm_bits[idx >> 3] } & m) != 0 {
				continue // a later promotion took it
			}
			mut named := false
			if unsafe { vgc_perm_defer_named[i] } != 0 {
				// cx-core-code#392 K2: named at 8 consecutive passes, it becomes a
				// NAMED PERMANENT (the list's bytes at most 1/8 of the permanent
				// set's); otherwise it stays deferred, as before
				age := unsafe { vgc_perm_defer_age[i] }
				if age < 255 {
					unsafe {
						vgc_perm_defer_age[i] = age + 1
					}
				}
				if vgc_perm_named_on == 0 || age + 1 < vgc_perm_named_after
					|| vgc_perm_named_bytes + u64(span.elem_size) > named_cap
					|| !vgc_perm_named_room() {
					unsafe {
						vgc_perm_defer[keep] = obj
						vgc_perm_defer_age[keep] = vgc_perm_defer_age[i]
					}
					keep++
					vgc_mtr_defer[0]++ // cx-core-code#392 M0
					vgc_mtr_defer[1] += u64(span.elem_size)
					continue
				}
				named = true
			}
			if span.perm_bits == unsafe { nil } {
				pb := vgc_perm_bits_alloc()
				if pb == unsafe { nil } {
					unsafe {
						vgc_perm_defer[keep] = obj
						vgc_perm_defer_age[keep] = vgc_perm_defer_age[i]
					}
					keep++
					continue
				}
				unsafe {
					(&VGC_Span(span)).perm_bits = pb
				}
			}
			unsafe {
				pp := &u8(voidptr(usize(span.perm_bits) + usize(idx >> 3)))
				*pp = *pp | m
				vgc_perm_unsettle(span) // https://github.com/cx-home/v/issues/124
				if span.perm == 0 {
					C.memset(vgc_young_bits(span), 0, 136)
					(&VGC_Span(span)).perm = 1
					vgc_perm_spans++
				}
				// the object's referents may be young: the next stop re-scans the
				// span's permanent objects and takes young_bits from them
				vgc_perm_quiet_drop(span)
				C.vgc_atomic_store_u32(&(&VGC_Span(span)).dirty, 1)
			}
			vgc_perm_bytes += u64(span.elem_size)
			vgc_perm_defer_promoted++
			if named {
				vgc_perm_named_add(obj, u64(span.elem_size))
			}
			end := span.base + usize(span.npages) * vgc_page_size
			if lo == 0 || span.base < lo {
				lo = span.base
				widened = true
			}
			if end > hi {
				hi = end
				widened = true
			}
		}
		vgc_perm_defer_n = u64(keep)
		if widened {
			vgc_perm_range_set(lo, hi)
		}
	}
}

// vgc_perm_deferred_len / vgc_perm_deferred_promoted report the list's length
// after the last pass and the objects the deferred passes promoted in all
// (cx-home/v#115)
pub fn vgc_perm_deferred_len() u64 {
	return vgc_perm_defer_n
}

pub fn vgc_perm_deferred_promoted() u64 {
	return vgc_perm_defer_promoted
}

// cx-core-code#392 K2: NAMED PERMANENT. A deferred candidate (cx-home/v#115)
// that a stack, register or spill word still names at vgc_perm_named_after (8)
// consecutive deferred passes is the run's root object held by a frame for
// good (cx's table, a loaded array's buffer): left young, every permanent
// object pointing at it stays a young_bits holder and is re-scanned whole every
// cycle (the kit walker row: 36,309 heap words name three such objects, 6.4 k
// holders, 2 MB a cycle), and the drain traces it every cycle. It is promoted
// (its permanent bit set, so a pointer to it makes no holder and the drain
// stops at it) and goes on this list, which every stop that runs the permanent
// re-scan (stop-the-world, minor, the concurrent cycle's first stop and its
// termination) scans whole, dirty or not, before the drain, for as long as a
// word names it. Sound by v#113's own premise: the stores no barrier sees are
// an object's initialising ones, and an object still being initialised is
// named by its builder's frame at every stop; while named it is scanned whole
// at every stop, which shades whatever those stores wrote (today the mark
// traced it whole every cycle: the same guarantee). At the first deferred pass
// no word names it, it leaves the list and its span is dirtied once (the next
// stop takes its young bits, as the deferred promotion does); from then on
// every store into it takes the barrier. An entry also leaves when its object
// is no longer allocated or has lost its permanent bit (vgc_free clears it:
// the scan and the pass test both bits, so a freed or reused slot is never
// scanned as the entry). Cost: a named permanent that dies is never swept —
// bounded by the cap (the list's bytes at most 1/8 of the permanent set's;
// past it an entry stays deferred, as before). The list lives outside the
// heap (vgc_os_alloc): no scan reads it. VGC_PERM_NAMED=0: the deferral as
// before.
__global vgc_perm_named_on = 1
const vgc_perm_named_after = u8(8)
__global vgc_perm_named_list = &usize(unsafe { nil })
__global vgc_perm_named_flag = &u8(unsafe { nil })
__global vgc_perm_named_n = u64(0)
__global vgc_perm_named_cap = u64(0)
__global vgc_perm_named_bytes = u64(0)
__global vgc_perm_named_total = u64(0)

// vgc_perm_named_room (STW) makes room for one more entry
fn vgc_perm_named_room() bool {
	if vgc_perm_named_n < vgc_perm_named_cap {
		return true
	}
	ncap := if vgc_perm_named_cap == 0 { u64(64) } else { vgc_perm_named_cap * 2 }
	na := C.vgc_os_alloc(usize(ncap) * sizeof(usize))
	nf := C.vgc_os_alloc(usize(ncap))
	if na == unsafe { nil } || nf == unsafe { nil } {
		if na != unsafe { nil } {
			C.vgc_os_free(na, usize(ncap) * sizeof(usize))
		}
		if nf != unsafe { nil } {
			C.vgc_os_free(nf, usize(ncap))
		}
		return false
	}
	if vgc_perm_named_list != unsafe { nil } {
		unsafe { C.memcpy(na, vgc_perm_named_list, usize(vgc_perm_named_n) * sizeof(usize)) }
		C.vgc_os_free(voidptr(vgc_perm_named_list), usize(vgc_perm_named_cap) * sizeof(usize))
		C.vgc_os_free(voidptr(vgc_perm_named_flag), usize(vgc_perm_named_cap))
	}
	vgc_perm_named_list = unsafe { &usize(na) }
	vgc_perm_named_flag = unsafe { &u8(nf) }
	vgc_perm_named_cap = ncap
	return true
}

// vgc_perm_named_add (STW, the deferred pass; vgc_perm_named_room said yes)
// inserts obj in address order
fn vgc_perm_named_add(obj usize, size u64) {
	mut j := int(vgc_perm_named_n)
	for j > 0 && unsafe { vgc_perm_named_list[j - 1] } > obj {
		unsafe {
			vgc_perm_named_list[j] = vgc_perm_named_list[j - 1]
		}
		j--
	}
	unsafe {
		vgc_perm_named_list[j] = obj
	}
	vgc_perm_named_n++
	vgc_perm_named_bytes += size
	vgc_perm_named_total++
}

// vgc_perm_named_flag_one (the deferred pass's stack walk): the entry obj is,
// if any, is named
fn vgc_perm_named_flag_one(obj usize) {
	mut lo := 0
	mut hi := int(vgc_perm_named_n)
	for lo < hi {
		mid := (lo + hi) / 2
		v := unsafe { vgc_perm_named_list[mid] }
		if v == obj {
			unsafe {
				vgc_perm_named_flag[mid] = 1
			}
			return
		}
		if v < obj {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
}

// vgc_perm_named_obj: the entry's span and size when it is still an allocated
// permanent object, else nil
fn vgc_perm_named_obj(obj usize) &VGC_Span {
	span := vgc_find_span(voidptr(obj))
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0 || obj < span.base
		|| span.alloc_bits == unsafe { nil } || span.perm_bits == unsafe { nil } || span.perm == 0 {
		return unsafe { nil }
	}
	idx := u32((obj - span.base) / usize(span.elem_size))
	if idx >= span.nelems || span.base + usize(idx) * usize(span.elem_size) != obj {
		return unsafe { nil }
	}
	m := u8(1) << (idx & 7)
	if (unsafe { span.alloc_bits[idx >> 3] } & m) == 0
		|| (unsafe { span.perm_bits[idx >> 3] } & m) == 0 {
		return unsafe { nil }
	}
	return span
}

// vgc_perm_named_scan (a stop, before the drain): each entry whole
fn vgc_perm_named_scan(w int) {
	$if vgc_perm_named_noscan ? {
		// TEETH KNOB (testing only): no whole scan of the named permanents. The
		// test's no-barrier stores into a named buffer must then be lost.
		return
	}
	for i in 0 .. int(vgc_perm_named_n) {
		obj := unsafe { vgc_perm_named_list[i] }
		span := vgc_perm_named_obj(obj)
		if span == unsafe { nil } {
			continue // freed or reused: the next pass drops the entry
		}
		_ = vgc_scan_perm_obj(obj, obj + usize(span.elem_size), w)
	}
}

// vgc_perm_named_pass (the deferred pass, after its stack walk): an entry no
// word names leaves (its span dirtied once), a dead or freed one leaves
fn vgc_perm_named_pass() {
	mut keep := 0
	mut bytes := u64(0)
	for i in 0 .. int(vgc_perm_named_n) {
		obj := unsafe { vgc_perm_named_list[i] }
		span := vgc_perm_named_obj(obj)
		if span == unsafe { nil } {
			continue
		}
		if unsafe { vgc_perm_named_flag[i] } == 0 {
			vgc_perm_quiet_drop(span)
			unsafe { C.vgc_atomic_store_u32(&(&VGC_Span(span)).dirty, 1) }
			continue
		}
		unsafe {
			vgc_perm_named_list[keep] = obj
		}
		keep++
		bytes += u64(span.elem_size)
	}
	vgc_perm_named_n = u64(keep)
	vgc_perm_named_bytes = bytes
}

// vgc_perm_named_len / vgc_perm_named_kb / vgc_perm_named_promoted: the
// list's length and bytes after the last pass, the entries it took in all
// (cx-core-code#392 K2)
pub fn vgc_perm_named_len() u64 {
	return vgc_perm_named_n
}

pub fn vgc_perm_named_kb() u64 {
	return vgc_perm_named_bytes / 1024
}

pub fn vgc_perm_named_promoted() u64 {
	return vgc_perm_named_total
}

// vgc_perm_young_objs_last: the permanent objects the last re-scan found
// holding a pointer to a non-permanent object (the young_bits holders)
pub fn vgc_perm_young_objs_last() u64 {
	return vgc_perm_young_objs
}

// https://github.com/cx-home/v/issues/124: the settled spans' marked bytes
// (vgc_settled_bytes) and the objects the last promotion left young because a
// stack, register or spill word named them (vgc_perm_excluded)
pub fn vgc_perm_settled_bytes() u64 {
	return C.vgc_atomic_load_u64(&vgc_settled_bytes)
}

pub fn vgc_perm_excluded_last() u64 {
	return vgc_perm_excluded
}

// vgc_perm_exclude_one clears the permanent bit of the object a holds, if a
// is a word into one this promotion just set (a word that names no object is
// skipped, as the root scan skips it).
fn vgc_perm_exclude_one(a usize) u64 {
	if a < vgc_arena_lo || a >= vgc_arena_hi {
		return 0
	}
	span := vgc_find_span(voidptr(a))
	if span == unsafe { nil } || !span.in_use || span.perm_bits == unsafe { nil }
		|| span.elem_size == 0 || a < span.base {
		return 0
	}
	idx := u32((a - span.base) / usize(span.elem_size))
	if idx >= span.nelems {
		return 0
	}
	m := u8(1) << (idx & 7)
	pp := unsafe { &u8(voidptr(usize(span.perm_bits) + usize(idx >> 3))) }
	if (unsafe { *pp } & m) == 0 {
		return 0
	}
	// https://github.com/cx-home/v/issues/134 V2: a bit an EARLIER promotion set
	// (with an epoch, the candidate row keeps for the stop the bits THIS one set,
	// vgc_perm_promote) stays. The object is past its initialising stores: by
	// v#113's premise an object being initialised is named by its builder's frame
	// at every stop, and it was named by no word at the promotion that made it
	// permanent (or at the deferred pass that did), or it is a named permanent,
	// scanned whole at every stop while named. Taking it back would leave its
	// holders without a young bit for it, so every permanent span would have to
	// be read again (the graded program of v#134: 24 to 105 such objects at each
	// of its promotions, 1.3 to 5.2 MB re-read at the next stop).
	// VGC_PERM_EXCL_OLD=1: taken back as before the slice, and that promotion
	// dirties every permanent span (vgc_perm_excluded_old).
	if vgc_perm_epoch && (span.perm_cand == unsafe { nil }
		|| (unsafe { span.perm_cand[idx >> 3] } & m) == 0) {
		if vgc_perm_excl_old_on == 0 {
			return 0
		}
		vgc_perm_excluded_old++
	}
	// https://github.com/cx-home/v/issues/124: the bit may be an earlier
	// promotion's, in a span settled since — the span leaves the settled set
	// before its bits differ, so the next clear copies the permanent bits over
	// the mark bits and the object is traced as a young one
	vgc_perm_unsettle(span)
	unsafe {
		*pp = *pp & ~m
	}
	vgc_perm_defer_add(span.base + usize(idx) * usize(span.elem_size))
	return 1
}

// vgc_perm_exclude_stack_refs (STW, the promotion's stop): every aligned word
// of every registered thread's stack range (the ranges this stop's root scan
// read: a cooperative parker's self-spilled range holds its registers, the
// collector's own thread's range its spilled ones), a suspended thread's
// registers and a safe-region thread's spill — the sources the root scan
// shades directly. An object they name keeps its slot young. Over-exclusion
// (a stale word) only leaves an object young.
fn vgc_perm_exclude_stack_refs() u64 {
	vgc_perm_stack_mode = 0
	n := vgc_stack_refs_walk(false)
	vgc_perm_defer_sort()
	return n
}

// vgc_stack_ref_one is the walk's step for one word: the permanent
// promotion's exclusion or the deferred promotion's check (vgc_perm_stack_word,
// by vgc_perm_stack_mode; cx-home/v#115), or the young regime's note
// (cx-home/v#114).
@[inline]
fn vgc_stack_ref_one(a usize, young bool) u64 {
	if young {
		return vgc_young_age_note_one(a)
	}
	return vgc_perm_stack_word(a)
}

// https://github.com/cx-home/v/issues/114: the old objects the last cycle
// under the young regime found named by a thread's stack, registers or
// safe-region spill (vgc_young_age_note): their bases, in a buffer outside the
// heap, which the next minor scans whole (vgc_young_age_scan). Not the cards:
// a full cycle ends with every card clear (vgc_young_end), which the minor's
// card walk and vgc_young_cards_test read.
__global vgc_young_age_objs = &usize(unsafe { nil })
__global vgc_young_age_cap = u64(0)
__global vgc_young_age_n = u64(0)
// the objects the last cycle's end noted
__global vgc_young_age_noted = u64(0)

// vgc_young_age_note_one notes the base of the object a names, if a is a word
// into an old (allocated and marked) object of a scanned span.
fn vgc_young_age_note_one(a usize) u64 {
	if a < vgc_arena_lo || a >= vgc_arena_hi {
		return 0
	}
	span := vgc_find_span(voidptr(a))
	if span == unsafe { nil } || !span.in_use || span.noscan || span.elem_size == 0
		|| span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil } || a < span.base {
		return 0
	}
	idx := u32((a - span.base) / usize(span.elem_size))
	if idx >= span.nelems {
		return 0
	}
	b := idx >> 3
	m := u8(1) << (idx & 7)
	if unsafe { span.alloc_bits[b] & span.mark_bits[b] & m } == 0 {
		return 0
	}
	base := span.base + usize(idx) * usize(span.elem_size)
	if vgc_young_age_n > 0 && unsafe { vgc_young_age_objs[vgc_young_age_n - 1] } == base {
		return 0
	}
	if vgc_young_age_n == vgc_young_age_cap {
		ncap := if vgc_young_age_cap == 0 { u64(512) } else { vgc_young_age_cap * 2 }
		mut nb := unsafe { &usize(C.vgc_os_alloc(usize(ncap) * sizeof(usize))) }
		if nb == unsafe { nil } {
			return 0
		}
		if vgc_young_age_objs != unsafe { nil } {
			unsafe {
				C.memcpy(nb, vgc_young_age_objs, usize(vgc_young_age_n) * sizeof(usize))
			}
			C.vgc_os_free(vgc_young_age_objs, usize(vgc_young_age_cap) * sizeof(usize))
		}
		vgc_young_age_objs = nb
		vgc_young_age_cap = ncap
	}
	unsafe {
		vgc_young_age_objs[vgc_young_age_n] = base
	}
	vgc_young_age_n++
	return 1
}

// https://github.com/cx-home/v/issues/114 Y5: the objects the alloc-black
// hook marked at birth under the young regime outside a concurrent middle —
// born between a cycle's phase CAS and its stop, or between its resume and
// the phase's end — old at birth, named by no stop, their initialising stores
// without a card. The birth takes an index with one atomic add (no lock) and
// stores its base; the next minor scans each one whole (vgc_young_age_scan),
// and every cycle's end empties the list (vgc_young_age_note, STW, before the
// resume). More births than the buffer holds: that minor scans every old
// object instead (vgc_young_born_overflow), as a full cycle would trace them.
// The buffer is allocated at the first cycle's end that arms the regime.
const vgc_young_born_cap = u64(65536)
__global vgc_young_born_objs = &usize(unsafe { nil })
__global vgc_young_born_n = u64(0)
// the births the last minor read (VGC_GCTRACE=2: tag 0x1922)
__global vgc_young_born_last = u64(0)
__global vgc_young_born_overflows = u64(0)

// vgc_young_born_note (mutator context, the alloc-black hook): a pointer-free
// birth needs nothing (it holds no pointer); in a concurrent middle the born
// span is re-scanned at the termination (alloc-gray). A birth before the
// buffer exists counts as an overflow.
@[noinline]
fn vgc_young_born_note(span &VGC_Span, obj_idx u32) {
	if span.noscan {
		return
	}
	if (C.vgc_atomic_load_u32(&vgc_wb_mode) & 1) != 0 {
		return
	}
	k := C.vgc_atomic_add_u64(&vgc_young_born_n, 1) - 1
	if k < vgc_young_born_cap && vgc_young_born_objs != unsafe { nil } {
		unsafe {
			vgc_young_born_objs[k] = span.base + usize(obj_idx) * usize(span.elem_size)
		}
	}
}

// vgc_young_born_overflow (STW, a minor's mark): more births than the buffer
// held — every allocated and marked (old) object of every scanned span is
// scanned whole, the born ones among them.
fn vgc_young_born_overflow() {
	vgc_young_born_overflows++
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span == unsafe { nil } || !span.in_use || span.noscan || span.elem_size == 0
			|| span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil } {
			continue
		}
		elem := usize(span.elem_size)
		for idx in 0 .. span.nelems {
			if unsafe { span.alloc_bits[idx >> 3] & span.mark_bits[idx >> 3] & (u8(1) << (idx & 7)) } == 0 {
				continue
			}
			olo := span.base + usize(idx) * elem
			$if vgc_cm_verify ? {
				vgc_cmv_shadow_obj(span, olo, olo + elem)
			}
			vgc_scan_range(olo, olo + elem, 0)
		}
	}
}

// vgc_young_age_note (STW, at the end of every cycle — full or minor — under
// the armed young regime; https://github.com/cx-home/v/issues/114): an object
// a thread's stack, registers or safe-region spill names may be in the middle
// of its initialisation (a struct literal whose next field's expression
// allocated, or whose own allocation ran the stop: vgc_malloc_typed_opts
// claims the slot before the pacer's check). The cycle just marked it, so it
// is old, and its remaining initialising stores carry no card barrier: a minor
// would never trace what they add. It is noted, and the next minor scans it
// whole (vgc_young_age_scan) and shades what those stores added; if that
// minor's stop lands in the initialisation again, its end notes it again. The
// object stays old (marked), so an old object that already points at it needs
// no re-scan. The sources are vgc_perm_exclude_stack_refs's (one walk). With
// the regime off (VGC_YOUNG=0, the default) vgc_young_on is 0 and nothing
// is noted.
fn vgc_young_age_note() {
	vgc_young_age_n = 0
	// Y5: the births before this stop were traced by this cycle
	C.vgc_atomic_store_u64(&vgc_young_born_n, 0)
	if vgc_young_on != 0 && vgc_young_born_objs == unsafe { nil } {
		vgc_young_born_objs = &usize(C.vgc_os_alloc(usize(vgc_young_born_cap) * sizeof(usize)))
	}
	if vgc_young_on == 0 {
		vgc_young_age_noted = 0
		return
	}
	vgc_young_age_noted = vgc_stack_refs_walk(true)
	// Y6: each thread's last hook birth (VGC_Cache.young_born_last). Its
	// allocation may not have returned at this stop — then no word the walk
	// above read names it, and the birth list was just emptied. Noted here it
	// is scanned whole by the next minor, and noted again at every cycle's end
	// until the thread's next hook birth replaces it: by then its allocation
	// has returned, and from that return on a stack or register word names the
	// object until it is finished (the walk's case). One object a thread; a
	// finished thread's is skipped (its allocations have all returned).
	mut inflight := u64(0)
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		if !c.registered || c.finished || c.young_born_last == 0 {
			continue
		}
		inflight += vgc_young_age_note_one(~c.young_born_last)
	}
	vgc_young_age_noted += inflight
	if vgc_gctrace >= 2 {
		// VGC_GCTRACE=2: the list this cycle's end built (it is rebuilt from
		// empty at every cycle's end) and the buffer's capacity; 0x1923 = the
		// threads' last hook births among them (Y6)
		C.vgc_say(0x1920, vgc_young_age_n)
		C.vgc_say(0x1921, vgc_young_age_cap)
		C.vgc_say(0x1922, vgc_young_born_last)
		C.vgc_say(0x1923, inflight)
	}
}

// vgc_young_age_scan (STW, a minor's mark, beside vgc_minor_cards) scans
// whole every object the last cycle's end noted that is still old, the births
// since then, and each thread's last hook birth.
//
// The last hook births (https://github.com/cx-home/v/issues/155): a stop can
// find a thread inside its allocation, past the hook's mark bit and before its
// entry in the birth list. That object is old and on no list, and its words are
// the slot's last tenant's. Nothing live hangs on them (the next minor scans the
// object finished: Y6 in vgc_young_age_note), but a marked object no one read
// is what -d vgc_cm_verify counts as a miss. While a dirty page had all its old
// objects read, that read covered it by luck; it is read here by name.
//
// https://github.com/cx-home/v/issues/155 slice 5: marker w's share. The noted objects, the threads'
// last births and the births since the last cycle's end are one row of numbers, claimed in groups.
fn vgc_young_age_scan(w int) {
	n_age := vgc_young_age_n
	n_caches := u64(vgc_heap.ncaches)
	total := n_age + n_caches + vgc_minor_born_n
	for {
		lo := u64(C.vgc_atomic_add_u32(&vgc_minor_age_cursor, vgc_minor_age_group) - vgc_minor_age_group)
		if lo >= total {
			return
		}
		hi := if lo + vgc_minor_age_group < total { lo + vgc_minor_age_group } else { total }
		for i in lo .. hi {
			if i < n_age {
				vgc_young_age_scan_one(unsafe { vgc_young_age_objs[i] }, w)
			} else if i < n_age + n_caches {
				c := unsafe { vgc_cache(int(i - n_age)) }
				if c.registered && !c.finished && c.young_born_last != 0 {
					vgc_young_age_scan_one(~c.young_born_last, w)
				}
			} else {
				vgc_young_age_scan_one(unsafe { vgc_young_born_objs[i - n_age - n_caches] }, w)
			}
		}
		vgc_minor_scan_share_work(w)
	}
}

const vgc_minor_age_group = u32(16)

// vgc_young_age_scan_one scans the object at base whole when it is old
// (allocated and marked).
fn vgc_young_age_scan_one(base usize, w int) {
	span := vgc_find_span(voidptr(base))
	if span == unsafe { nil } || !span.in_use || span.noscan || span.elem_size == 0 || base < span.base
		|| span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil } {
		return
	}
	idx := u32((base - span.base) / usize(span.elem_size))
	if idx >= span.nelems {
		return
	}
	if unsafe { span.alloc_bits[idx >> 3] & span.mark_bits[idx >> 3] & (u8(1) << (idx & 7)) } == 0 {
		return
	}
	$if vgc_cm_verify ? {
		vgc_cmv_shadow_obj(span, base, base + usize(span.elem_size))
	}
	vgc_minor_scan_sum[w * 16 + 5] += u64(span.elem_size)
	vgc_scan_old_words(base, base + usize(span.elem_size), w)
}

// vgc_stack_refs_walk visits every aligned word of every registered thread's
// stack range, a suspended thread's registers and a safe-region thread's spill
// (STW; see vgc_perm_exclude_stack_refs) with vgc_stack_ref_one.
fn vgc_stack_refs_walk(young bool) u64 {
	mut n := u64(0)
	self_idx := C.vgc_get_cache_idx()
	// cx-home/v#130: the stack ranges' words come from the root scan's log
	// when this stop's scan filled it; the registers and spills are read here
	use_log := vgc_srl_usable()
	mut read := u64(0)
	if use_log {
		for w in 0 .. vgc_srl_slots {
			l := unsafe { &vgc_srl[w] }
			for k in 0 .. l.n {
				n += vgc_stack_ref_one(unsafe { l.words[k] }, young)
			}
			read += u64(l.n)
		}
		vgc_srl_logged_last = read
		$if vgc_cm_verify ? {
			vgc_srl_verify(young)
		}
	} else {
		vgc_srl_fallbacks++
	}
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		if !c.registered || c.finished {
			continue
		}
		if !use_log && c.stack_lo > 0 && c.stack_hi > c.stack_lo {
			mut a := (c.stack_lo + sizeof(usize) - 1) & ~(sizeof(usize) - 1)
			for a + sizeof(usize) <= c.stack_hi {
				n += vgc_stack_ref_one(unsafe { *(&usize(voidptr(a))) }, young)
				a += sizeof(usize)
				read++
			}
		}
		if i == self_idx || c.mach_port == 0 {
			continue
		}
		if c.cov_safe {
			for k in 0 .. vgc_safe_spill_words {
				n += vgc_stack_ref_one(unsafe { vgc_cache(i).safe_regs[k] }, young)
			}
			continue
		}
		$if !vgc_legacy_stw ? {
			if C.vgc_atomic_load_u32(&vgc_cache(i).stopped) != 0
				&& c.park_seq == C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq) {
				continue
			}
		}
		mut sp := usize(0)
		mut regs := [95]usize{}
		nr := C.vgc_thread_regs(i, &sp, &regs[0], 95)
		for k in 0 .. nr {
			n += vgc_stack_ref_one(regs[k], young)
		}
	}
	vgc_srl_read_last = read
	return n
}

// vgc_srl_verify (-d vgc_cm_verify, after a step read the log): the walk of
// every stack range the step used to make, counting what it still finds — a
// remembered or named entry not yet flagged (the deferred check), a permanent
// bit still set (a promotion's exclusion), an object not yet noted (the young
// note). Each is a word the log did not give: vgc_srl_missed, 0x1930.
fn vgc_srl_verify(young bool) {
	mode1 := !young && vgc_perm_stack_mode == 1
	young_n0 := vgc_young_age_n
	mut part := [2]u64{}
	// pass 0: the threads stopped at this stop, whose stacks hold what the
	// root scan read. Pass 1: the threads in a GC-safe region — the blocking
	// call under the recorded range's low end runs on and rewrites the dead
	// frames there, so a word of theirs can differ from the scan's: counted
	// apart (0x1932, vgc_srl_safe_diff), never fatal.
	for pass in 0 .. 2 {
		mut flags0 := u64(0)
		if mode1 {
			flags0 = vgc_srl_flag_sum()
		}
		yn0 := vgc_young_age_n
		mut got := u64(0)
		for i in 0 .. vgc_heap.ncaches {
			c := unsafe { vgc_cache(i) }
			if !c.registered || c.finished || c.stack_lo == 0 || c.stack_hi <= c.stack_lo {
				continue
			}
			if c.cov_safe != (pass == 1) {
				continue
			}
			mut a := (c.stack_lo + sizeof(usize) - 1) & ~(sizeof(usize) - 1)
			for a + sizeof(usize) <= c.stack_hi {
				r := vgc_stack_ref_one(unsafe { *(&usize(voidptr(a))) }, young)
				if !young && !mode1 {
					got += r // a permanent bit the log's words had left set
				}
				a += sizeof(usize)
			}
		}
		if mode1 {
			got += vgc_srl_flag_sum() - flags0
		}
		if young {
			// the walk notes an object again unless it was the last one noted:
			// an entry past young_n0 that is not among the first young_n0 is
			// one the log did not give
			for k in yn0 .. vgc_young_age_n {
				b := unsafe { vgc_young_age_objs[k] }
				mut found := false
				for j in 0 .. young_n0 {
					if unsafe { vgc_young_age_objs[j] } == b {
						found = true
						break
					}
				}
				if !found {
					got++
				}
			}
		}
		part[pass] = got
	}
	if young && part[0] == 0 && part[1] == 0 {
		vgc_young_age_n = young_n0
	}
	if part[1] != 0 {
		vgc_srl_safe_diff += part[1]
		C.vgc_say(0x1932, part[1])
	}
	if part[0] != 0 {
		vgc_srl_missed += part[0]
		C.vgc_say(0x1930, part[0])
		if vgc_verify_fatal {
			C.abort()
		}
	}
}

fn vgc_srl_flag_sum() u64 {
	mut f := u64(0)
	for i in 0 .. vgc_perm_defer_n {
		f += u64(unsafe { vgc_perm_defer_named[i] })
	}
	for i in 0 .. vgc_perm_named_n {
		f += u64(unsafe { vgc_perm_named_flag[i] })
	}
	return f
}

// -d vgc_cm_verify: under the termination stop, after the concurrent mark's
// final drain, the heap is marked again from scratch — exactly the STW
// collector's mark — and every object that mark reaches but the concurrent
// one did not is a missed pointer: a store the barrier did not cover. Reports
// 0x1910 (the count) and 0x1911/0x1912 (the first eight objects' address and
// element size); the union of both marks stays, so the run remains sound.
// -d vgc_cm_verify, cx-home/v#56's diagnosis: the first missed object is
// watched from the next cycle on — every vgc_shade call naming a word inside
// it reports (0x1915: the word, 0x1916: the span's state as the call saw it,
// bit 0 in_use, 1 the alloc bit, 2 the mark bit before, 3 inflight, 4
// sweep_gen == gc_cycle, 5 the verifier's re-mark (0: the cycle's own mark),
// 6 more than one marker, 7 the span noscan; 0x1917: its span's base and
// elem size), so the cycle's root scan and the verifier's are compared on
// the one word: whether the cycle's scan presents it at all, and what state
// turned it away.
// -d vgc_cm_verify, https://github.com/cx-home/v/issues/132 (the second cause):
// the re-mark does not follow a permanent object's word that is older than the
// object it names when the cycle had not marked that object
// (vgc_cmv_shadow_of doc, vgc_d_vgc.c.v); 0x191d: the number of such words the
// re-mark left, when not 0 — each would have been a miss before.
// https://github.com/cx-home/v/issues/150: under the young regime the same for
// an old object's word. Each word left is named (the first 40 of a cycle):
// 0x191e its holder's address, 0x191f its offset in the holder, 0x1925 the
// holder's element size.
// -d vgc_cm_verify, https://github.com/cx-home/v/issues/132: a miss names what
// the re-mark followed (vgc_bl_run). With the world still stopped, every root
// word and every word of every object the cycle's own mark had marked is read
// once more, and each one that names a missed object is an edge from (the roots
// + the cycle's marked set) into the missed set. The pass marks nothing and
// changes no count; VGC_VERIFY_FATAL=1 aborts after it. First, one line a
// registered thread:
//   0x194c  its cache index | flags << 8 | its stack range's size << 16; flags:
//           1 cov_safe, 2 stopped, 4 parked at this stop (park_seq ==
//           gc_stop_seq), 8 the collecting thread, 16 safe
// then for each edge (the first 40 of a miss):
//   0x1940  kind | flags << 8. kind: 1 a data-segment word, 2 a word of the
//           thread caches, 3 a suspended thread's register, 4 a safe-region
//           thread's register spill, 5 a word of a thread's stack range, 6 a
//           pin, 7 a spawn root, 8 a word of a heap object the cycle marked (a
//           heap parent). flags: kinds 3-5, the thread's as in 0x194c; kind 8,
//           1 the parent's span permanent, 2 the parent's perm bit, 4 its span
//           dirty, 8 its span born, and the parent's elem size from bit 16 of
//           the value; kinds 1, 2, 6, 7: 0
//   0x1941  kinds 3-5: the thread's cache index; 6 / 7: the pin's / the spawn
//           root's index; 8: the parent object's address; 1, 2: 0
//   0x1942  kind 5: the word's offset below stack_hi; 8: its offset in the
//           parent; else 0
//   0x1943  the missed object's address
//   0x1944  the word's value
//   0x1945  the missed object's span: 1 noscan, 2 permanent, 4 born, 8 dirty, 16
//           swept this cycle (sweep_gen == gc_cycle), 32 large_born | elem size
//           << 8
//   0x1946 / 0x1947  kind 1: the address of a data word holding the value (up
//           to four a segment) and vgc_heap's address: nm on the binary names
//           the symbol at that offset from vgc_heap
//   0x1948  kind 2: the cache index << 32 | the word's offset in the cache
// and last 0x194a / 0x194b, the root and the heap edge totals. Both 0: no word
// names a missed object any more, the word the re-mark followed changed after it
// read it (vgc_mtr_defer did, 28 of 28 misses in four cx tests). A kind-8 edge
// is a pointer a heap object the cycle marked holds and the cycle did not trace
// (a store no barrier covered); a data word is an integer the scan should not
// read. 0x194f: a span of more than 1088 objects (a side-table row) is not read
// as a parent; the value is its object count.
// 0x194e, after the totals: vgc_bl_side | vgc_bl_a | vgc_bl_b as the pass left
// them, 0 (https://github.com/cx-home/v/issues/133: vgc_bl_side is address-sized
// and scanned, and the table it named is freed right after the pass).
__global vgc_cmv_watch_lo = usize(0)
__global vgc_cmv_watch_hi = usize(0)
__global vgc_cmv_in_verify = u32(0)
// https://github.com/cx-home/v/issues/132 (the second cause): set while the
// re-mark presents a permanent object's word that equals its shadow
// (vgc_cmv_shadow_of doc) — vgc_shade then follows it only to a permanent
// object; vgc_cmv_stale counts the words it left (note 0x191d at the re-mark's
// end, when not 0).
__global vgc_cmv_perm_only = u32(0)
__global vgc_cmv_stale = u64(0)
// the cycle's own mark bits while the re-mark runs (vgc_cm_verify's copy, 136
// bytes a span, by span.slot; nil outside it): a word equal to its shadow is
// left only when the cycle had not marked the object it names — the re-mark
// reads every other word as it did before the shadow
__global vgc_cmv_side = &u8(unsafe { nil })
__global vgc_cmv_side_n = u32(0)
__global vgc_cmv_pinned = u32(0)

// vgc_cm_verify_watch sets the watch to the whole span holding p (a test
// program's hook: the worker's scratch buffer's span, every slot of it);
// a no-op outside -d vgc_cm_verify.
@[markused]
pub fn vgc_cm_verify_watch(p voidptr) {
	$if vgc_cm_verify ? {
		if vgc_cmv_pinned != 0 {
			return
		}
		span := vgc_find_span(p)
		if span == unsafe { nil } || span.npages == 0 {
			return
		}
		lo := span.base
		hi := span.base + usize(span.npages) * vgc_page_size
		if lo != vgc_cmv_watch_lo || hi != vgc_cmv_watch_hi {
			vgc_cmv_watch_lo = lo
			vgc_cmv_watch_hi = hi
			C.vgc_say(0x1914, u64(lo))
			C.vgc_say(0x1913, u64(hi))
		}
	}
}

// vgc_quiet_epoch_tick reads the load-quiet epoch's rule (vgc_quiet_epoch_due) at a cycle's mark
// termination with the world stopped, so no allocation races the snapshot. The epoch's next stop
// is the promotion cycle (vgc_perm_request; stop-the-world under every VGC_CM), whose full mark
// traces every pointer the promoted objects hold, a concurrent middle's births included.
// https://github.com/cx-home/cx-core-code/issues/368 P7 (C5).
fn vgc_quiet_epoch_tick() {
	if vgc_quiet_epoch_due() && vgc_perm_snapshot() {
		vgc_perm_request = true
		vgc_survivor_at = 0 // cx-core-code#392 K3: a quiet epoch replaces a survivor window
		if vgc_gctrace >= 1 {
			C.vgc__ws(c'[gc ')
			C.vgc__wdec(u64(vgc_heap.gc_cycle))
			C.vgc__ws(c'] quiet epoch ')
			C.vgc__wdec(u64(vgc_quiet_epochs_n))
			C.vgc__ws(c' at ')
			C.vgc__wdec(u64(vgc_ll_at_epoch))
			C.vgc__ws(c' noted\n')
		}
		return
	}
	if vgc_minor_this_cycle {
		return
	}
	// cx-core-code#392 K3: the survivor epoch (vgc_survivor_due's doc, vgc_d_vgc.c.v)
	if vgc_survivor_at != 0 {
		if vgc_heap.gc_cycle >= vgc_survivor_at {
			vgc_survivor_at = 0
			if !vgc_perm_epoch || vgc_perm_request {
				return
			}
			kb := vgc_survivor_cand_bytes() / 1024
			if kb != 0 && kb * 1024 <= vgc_perm_bytes / 4 {
				vgc_perm_request = true
				vgc_survivor_last_kb = kb
				if vgc_gctrace >= 1 {
					C.vgc__ws(c'[gc ')
					C.vgc__wdec(u64(vgc_heap.gc_cycle))
					C.vgc__ws(c'] survivor epoch promote ')
					C.vgc__wdec(u64(kb))
					C.vgc__ws(c' KB of ')
					C.vgc__wdec(u64(vgc_perm_bytes / 1024))
					C.vgc__ws(c' KB permanent\n')
				}
			} else {
				vgc_perm_cand_drop()
				if vgc_gctrace >= 1 {
					C.vgc__ws(c'[gc ')
					C.vgc__wdec(u64(vgc_heap.gc_cycle))
					C.vgc__ws(c'] survivor epoch dropped (')
					C.vgc__wdec(u64(kb))
					C.vgc__ws(c' KB over budget of ')
					C.vgc__wdec(u64(vgc_perm_bytes / 1024))
					C.vgc__ws(c' KB permanent)\n')
				}
			}
		}
		return
	}
	if vgc_survivor_due() && vgc_perm_snapshot() {
		vgc_survivor_at = vgc_heap.gc_cycle + vgc_survivor_delay
		vgc_survivor_epochs_n++
		if vgc_gctrace >= 1 {
			C.vgc__ws(c'[gc ')
			C.vgc__wdec(u64(vgc_heap.gc_cycle))
			C.vgc__ws(c'] survivor epoch snapshot np=')
			C.vgc__wdec(u64((vgc_full_marked - vgc_perm_bytes) / 1024))
			C.vgc__ws(c' KB rows=')
			C.vgc__wdec(u64(vgc_survivor_rows_kb()))
			C.vgc__ws(c' KB\n')
		}
	}
}

// vgc_survivor_cand_bytes (a full's mark closed): the bytes of the objects still marked, allocated
// and candidates of the epoch, not yet permanent (cx-core-code#392 K3)
fn vgc_survivor_cand_bytes() u64 {
	mut total := u64(0)
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span == unsafe { nil } || !span.in_use || span.perm_cand == unsafe { nil }
			|| span.mark_bits == unsafe { nil } || span.alloc_bits == unsafe { nil } {
			continue
		}
		nb := (span.nelems + 7) / 8
		mut c := u64(0)
		for b in 0 .. nb {
			mut v := unsafe { span.mark_bits[b] & span.perm_cand[b] & span.alloc_bits[b] }
			if span.perm_bits != unsafe { nil } {
				v &= ~unsafe { span.perm_bits[b] } // already permanent
			}
			for v != 0 {
				c++
				v &= v - 1
			}
		}
		total += c * u64(span.elem_size)
	}
	return total
}

// vgc_survivor_rows_kb: the candidate rows' resident bytes (the spans that took a row)
fn vgc_survivor_rows_kb() u64 {
	mut total := u64(0)
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span != unsafe { nil } && span.perm_cand != unsafe { nil } {
			total += ((u64(span.nelems) + 7) / 8 + 7) & ~u64(7)
		}
	}
	return total / 1024
}

// The verifier's blame pass (vgc_bl_run, notes 0x1940-0x194f: the doc above
// vgc_cmv_watch_lo). vgc_bl_on turns vgc_shade into a reader (vgc_bl_hit): a
// word naming a missed object is reported under the kind and the 0x1941 /
// 0x1942 values (vgc_bl_a, vgc_bl_b) the pass set before the scan that presents
// it. vgc_bl_side: the verifier's side table, the missed bits by allspans slot;
// vgc_bl_root_edges / vgc_bl_heap_edges: 0x194a / 0x194b; vgc_bl_said: the edges
// printed for this miss (at most 40); vgc_bl_self: the collecting thread's cache.
__global vgc_bl_on = u32(0)
__global vgc_bl_kind = u32(0)
__global vgc_bl_a = u64(0)
__global vgc_bl_b = u64(0)
__global vgc_bl_side = usize(0)
__global vgc_bl_root_edges = u64(0)
__global vgc_bl_heap_edges = u64(0)
__global vgc_bl_said = u64(0)
__global vgc_bl_self = int(0)

fn vgc_bl_hit(addr usize, span &VGC_Span) {
	$if vgc_cm_verify ? {
		if span == unsafe { nil } || !span.in_use || span.elem_size == 0
			|| span.mark_bits == unsafe { nil } {
			return
		}
		oi := u32((addr - span.base) / usize(span.elem_size))
		if oi >= span.nelems || oi >= 1088 {
			return
		}
		mb := unsafe { *(&u8(voidptr(vgc_bl_side + usize(span.slot) * 136 + usize(oi / 8)))) }
		if (mb & (u8(1) << (oi % 8))) == 0 {
			return
		}
		if vgc_bl_kind == 8 {
			vgc_bl_heap_edges++
		} else {
			vgc_bl_root_edges++
		}
		if vgc_bl_said >= 40 {
			return
		}
		vgc_bl_said++
		mut fl := u64(0)
		if vgc_bl_kind >= 3 && vgc_bl_kind <= 5 {
			c := unsafe { vgc_cache(int(vgc_bl_a)) }
			if c.cov_safe {
				fl |= 1
			}
			if C.vgc_atomic_load_u32(&c.stopped) != 0 {
				fl |= 2
			}
			if c.park_seq == C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq) {
				fl |= 4
			}
			if int(vgc_bl_a) == vgc_bl_self {
				fl |= 8
			}
			if C.vgc_atomic_load_u32(&c.safe) != 0 {
				fl |= 16
			}
		} else if vgc_bl_kind == 8 {
			ps := vgc_find_span(voidptr(usize(vgc_bl_a)))
			if ps != unsafe { nil } {
				poi := u32((usize(vgc_bl_a) - ps.base) / usize(ps.elem_size))
				if ps.perm != 0 {
					fl |= 1
				}
				if ps.perm_bits != unsafe { nil } && poi < ps.nelems
					&& C.vgc_bitmap_get(ps.perm_bits, poi) != 0 {
					fl |= 2
				}
				if ps.dirty != 0 {
					fl |= 4
				}
				if ps.born != 0 {
					fl |= 8
				}
				fl |= u64(ps.elem_size) << 8
			}
		}
		mut tf := u64(0)
		if span.noscan {
			tf |= 1
		}
		if span.perm != 0 {
			tf |= 2
		}
		if span.born != 0 {
			tf |= 4
		}
		if span.dirty != 0 {
			tf |= 8
		}
		if span.sweep_gen == u32(vgc_heap.gc_cycle) {
			tf |= 16
		}
		if span.large_born {
			tf |= 32
		}
		C.vgc_say(0x1940, u64(vgc_bl_kind) | fl << 8)
		C.vgc_say(0x1941, vgc_bl_a)
		C.vgc_say(0x1942, vgc_bl_b)
		C.vgc_say(0x1943, u64(span.base + usize(oi) * usize(span.elem_size)))
		C.vgc_say(0x1944, u64(addr))
		C.vgc_say(0x1945, tf | u64(span.elem_size) << 8)
		if vgc_bl_kind == 1 {
			// which data word: its offset from vgc_heap (nm gives the symbol)
			for k in 0 .. vgc_nseg {
				mut a := (vgc_seg_lo[k] + 7) & ~usize(7)
				mut said := 0
				for a + 8 <= vgc_seg_hi[k] && said < 4 {
					if C.vgc_load_word(a) == addr {
						C.vgc_say(0x1946, u64(a))
						C.vgc_say(0x1947, u64(usize(voidptr(&vgc_heap))))
						said++
					}
					a += 8
				}
			}
		} else if vgc_bl_kind == 2 {
			mut left := vgc_heap.ncaches
			mut ci0 := 0
			for ci in 0 .. C.vgc_ncache_chunks() {
				if left <= 0 {
					break
				}
				n := if left < vgc_cache_chunk_slots { left } else { vgc_cache_chunk_slots }
				base := usize(C.vgc_cache_chunk(ci))
				mut a := base
				for a + 8 <= base + usize(n) * usize(sizeof(VGC_Cache)) {
					if C.vgc_load_word(a) == addr {
						off := a - base
						csz := usize(sizeof(VGC_Cache))
						C.vgc_say(0x1948, u64(ci0 + int(off / csz)) << 32 | u64(off % csz))
					}
					a += 8
				}
				left -= n
				ci0 += n
			}
		}
	}
}

fn vgc_bl_run(self_idx int, side &u8, nsp int) {
	$if vgc_cm_verify ? {
		vgc_bl_side = usize(voidptr(side))
		vgc_bl_root_edges = 0
		vgc_bl_heap_edges = 0
		vgc_bl_said = 0
		vgc_bl_self = self_idx
		saved_par := vgc_roots_par_n
		saved_n := vgc_mark_nworkers_cur
		vgc_roots_par_n = 1
		vgc_mark_nworkers_cur = 1
		// the threads as this stop holds them
		for i in 0 .. vgc_heap.ncaches {
			c := unsafe { vgc_cache(i) }
			if !c.registered || c.finished {
				continue
			}
			mut fl := u64(0)
			if c.cov_safe {
				fl |= 1
			}
			if C.vgc_atomic_load_u32(&c.stopped) != 0 {
				fl |= 2
			}
			if c.park_seq == C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq) {
				fl |= 4
			}
			if i == self_idx {
				fl |= 8
			}
			if C.vgc_atomic_load_u32(&c.safe) != 0 {
				fl |= 16
			}
			C.vgc_say(0x194c, u64(i) | fl << 8 | u64(c.stack_hi - c.stack_lo) << 16)
		}
		vgc_bl_on = 1
		vgc_bl_b = 0
		vgc_scan_suspended_roots(self_idx) // kinds 3 and 4
		vgc_bl_kind = 1
		vgc_bl_a = 0
		for k in 0 .. vgc_nseg {
			if vgc_seg_lo[k] > 0 && vgc_seg_hi[k] > vgc_seg_lo[k] {
				vgc_scan_data_range(vgc_seg_lo[k], vgc_seg_hi[k], 0)
			}
		}
		vgc_bl_kind = 2
		mut left := vgc_heap.ncaches
		for ci in 0 .. C.vgc_ncache_chunks() {
			if left <= 0 {
				break
			}
			n := if left < vgc_cache_chunk_slots { left } else { vgc_cache_chunk_slots }
			base := usize(C.vgc_cache_chunk(ci))
			vgc_scan_cache_slots(base, n, false)
			left -= n
		}
		vgc_bl_kind = 5
		for i in 0 .. vgc_heap.ncaches {
			c := unsafe { vgc_cache(i) }
			if !c.registered || c.finished {
				continue
			}
			if c.stack_lo > 0 && c.stack_hi > c.stack_lo {
				vgc_bl_a = u64(i)
				mut a := (c.stack_lo + 7) & ~usize(7)
				for a + 8 <= c.stack_hi {
					val := C.vgc_load_word(a)
					if val != 0 {
						vgc_bl_b = u64(c.stack_hi - a)
						vgc_shade(val, 0)
					}
					a += 8
				}
			}
		}
		vgc_bl_b = 0
		vgc_bl_kind = 6
		for k in 0 .. vgc_npins {
			vgc_bl_a = u64(k)
			vgc_shade(usize(unsafe { vgc_pins[k] }), 0)
		}
		vgc_bl_kind = 7
		for i in 0 .. vgc_nspawn_roots {
			// the root word itself: the words of the object it names are
			// kind 8 when the cycle marked it, and missed objects otherwise
			vgc_bl_a = u64(i)
			vgc_shade(usize(unsafe { vgc_spawn_roots[i] }), 0)
		}
		vgc_bl_kind = 8
		for i in 0 .. nsp {
			span := unsafe { vgc_heap.allspans[i] }
			if span == unsafe { nil } || !span.in_use || span.mark_bits == unsafe { nil }
				|| span.alloc_bits == unsafe { nil } || span.noscan || span.elem_size == 0 {
				continue
			}
			if span.nelems > 1088 {
				C.vgc_say(0x194f, u64(span.nelems))
				continue
			}
			for oi in 0 .. span.nelems {
				if C.vgc_bitmap_get(span.mark_bits, oi) == 0
					|| C.vgc_bitmap_get(span.alloc_bits, oi) == 0 {
					continue
				}
				mb := unsafe { *(&u8(voidptr(usize(side) + usize(i) * 136 + usize(oi / 8)))) }
				if (mb & (u8(1) << (oi % 8))) != 0 {
					continue // a missed object: its own words are inside the missed set
				}
				obj := span.base + usize(oi) * usize(span.elem_size)
				vgc_bl_a = u64(obj)
				mut a := obj
				for a + 8 <= obj + usize(span.elem_size) {
					val := C.vgc_load_word(a)
					if val != 0 {
						vgc_bl_b = u64(a - obj)
						vgc_shade(val, 0)
					}
					a += 8
				}
			}
		}
		vgc_bl_on = 0
		vgc_bl_kind = 0
		// https://github.com/cx-home/v/issues/133 (the keeper's read of
		// https://github.com/cx-home/v/issues/132): nothing of the pass stays
		// behind. vgc_bl_side is address-sized, so the data scan reads it, and
		// the side table is unmapped by the caller: a later arena carved there
		// would have its first object rooted by this word. vgc_bl_a / vgc_bl_b
		// are u64 scalars (vnoscan, never roots); zeroed for the next reader.
		vgc_bl_side = 0
		vgc_bl_a = 0
		vgc_bl_b = 0
		vgc_roots_par_n = saved_par
		vgc_mark_nworkers_cur = saved_n
		C.vgc_say(0x194a, vgc_bl_root_edges)
		C.vgc_say(0x194b, vgc_bl_heap_edges)
	}
}

fn vgc_cm_verify(self_idx int) {
	$if vgc_cm_verify ? {
		nsp := vgc_heap.nspans
		side := &u8(C.vgc_os_alloc(usize(nsp) * 136))
		if side == unsafe { nil } {
			return
		}
		for i in 0 .. nsp {
			span := unsafe { vgc_heap.allspans[i] }
			if span == unsafe { nil } || !span.in_use || span.mark_bits == unsafe { nil } {
				continue
			}
			unsafe {
				C.memcpy(voidptr(usize(side) + usize(i) * 136), span.mark_bits,
					(span.nelems + 7) / 8)
			}
		}
		// cx-home/v#15: from zero — the permanent objects are traced too, so a
		// pointer stored into one that no barrier dirtied shows as a miss
		vgc_perm_clear_zero = true
		vgc_walk_run(vgc_pool_phase_clear)
		vgc_perm_clear_zero = false
		saved_n := vgc_mark_nworkers_cur
		vgc_mark_nworkers_cur = 1
		vgc_cmv_in_verify = 1
		vgc_cmv_stale = 0
		vgc_cmv_side = unsafe { &u8(voidptr(side)) }
		vgc_cmv_side_n = u32(nsp)
		vgc_cm_roots(self_idx)
		vgc_drain_mark_work(0)
		vgc_cmv_in_verify = 0
		vgc_cmv_side = unsafe { nil }
		vgc_cmv_side_n = 0
		vgc_cmv_fh_remarked = 1 // https://github.com/cx-home/v/issues/121 S1f
		if vgc_cmv_stale != 0 {
			C.vgc_say(0x191d, vgc_cmv_stale)
		}
		vgc_mark_nworkers_cur = saved_n
		mut missed := u64(0)
		for i in 0 .. nsp {
			span := unsafe { vgc_heap.allspans[i] }
			if span == unsafe { nil } || !span.in_use || span.mark_bits == unsafe { nil } {
				continue
			}
			nbytes := (span.nelems + 7) / 8
			for b in 0 .. nbytes {
				old := unsafe { *(&u8(voidptr(usize(side) + usize(i) * 136 + usize(b)))) }
				full := unsafe { span.mark_bits[b] }
				miss := full & ~old
				if miss != 0 {
					for bit in 0 .. 8 {
						if (miss & (u8(1) << u32(bit))) != 0 {
							if missed < 8 {
								C.vgc_say(0x1911, u64(span.base + usize(u32(b) * 8 +
									u32(bit)) * usize(span.elem_size)))
								C.vgc_say(0x1912, u64(span.elem_size))
							}
							if vgc_cmv_pinned == 0 {
								// the first miss pins the watch to its span, every slot of it
								vgc_cmv_pinned = 1
								vgc_cmv_watch_lo = span.base
								vgc_cmv_watch_hi = span.base + usize(span.npages) * vgc_page_size
								C.vgc_say(0x1914, u64(vgc_cmv_watch_lo))
								C.vgc_say(0x1913, u64(vgc_cmv_watch_hi))
							}
							missed++
						}
					}
				}
				// the union: what the concurrent mark marked stays marked
				unsafe {
					span.mark_bits[b] = full | old
					*(&u8(voidptr(usize(side) + usize(i) * 136 + usize(b)))) = miss
				}
			}
		}
		if missed != 0 {
			C.vgc_say(0x1910, missed)
			vgc_cm_verify_missed += missed
			vgc_bl_run(self_idx, side, nsp)
			// https://github.com/cx-home/v/issues/133: what the pass left in its
			// three words — the side table's address is freed below
			C.vgc_say(0x194e, u64(vgc_bl_side) | vgc_bl_a | vgc_bl_b)
			if vgc_verify_fatal {
				C.abort() // cx-home/v#130: VGC_VERIFY_FATAL=1, a suite run reads a miss as a failed test
			}
		}
		C.vgc_os_free(side, usize(nsp) * 136)
	}
}

// The concurrent-mark cycle. Entered via the vgc_run_gc_spilled trampoline
// (like vgc_gc_start), so THIS thread's stack range + spilled registers are
// already recorded; the collector stays in here across the middle, so that
// range still covers the triggering mutator's frames at termination (do NOT
// refresh self).
@[markused]
fn vgc_gc_start_concurrent() {
	mut expected := vgc_phase_off
	if !C.vgc_atomic_cas_u32(&vgc_heap.gc_phase, &expected, vgc_phase_mark) {
		return
	}
	if !vgc_pace_due() {
		C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_off)
		return
	}
	vgc_gc_owner = C.vgc_get_cache_idx()
	vgc_cm_this_cycle = true
	vgc_minor_this_cycle = false
	vgc_gc_t0 = C.vgc_now_ns() // the pacer's cycle cost (#71): the whole cycle, middle included
	if vgc_gctrace >= 2 {
		vgc_tm_note_start()
	}
	vgc_gc_cpu_t0 = C.vgc_thread_cpu_ns() // cx-home/v#42: the cost in CPU time
	vgc_gc_proc_cpu_t0 = C.vgc_process_cpu_ns() // cx-home/v#101: the program's CPU up to this cycle
	vgc_gc_wait_cpu = 0
	vgc_mark_nworkers_cur = vgc_mark_plan()
	vgc_walk_nworkers_cur = vgc_walk_plan()
	vgc_rescan_nworkers_cur = vgc_rescan_plan() // cx-home/v#52
	// https://github.com/cx-home/v/issues/141 S2: the driver thread exists before the world
	// stops (pthread_create under a stop can wait on a lock a stopped mutator holds)
	bg := vgc_cm_bg_ensure()
	vgc_cm_stop1_spans = 0 // cx-home/v#107 S1t: no first-stop re-scan unless one runs
	vgc_cm_stop1_objs = 0
	self_idx := C.vgc_get_cache_idx()
	C.vgc_trace(5, self_idx, u64(vgc_heap.gc_cycle), u64(vgc_heap.ncaches)) // GC_BEG

	// ===== STOP 1: the snapshot of the roots =====
	vgc_stw_plan_ns = C.vgc_now_ns() - vgc_gc_t0 // https://github.com/cx-home/v/issues/125 V1: the stw phase's plan / stop split (a duration: a scanned global)
	vgc_stw_stop(self_idx)
	vgc_ph[0] = C.vgc_now_ns()
	vgc_phi[0] = vgc_instr_now()
	// cut 1: this cycle's births start at zero (every thread is stopped: its
	// born_delta is reset here, not by it), and the middle's bound is a share
	// of the last live set
	C.vgc_atomic_store_u64(&vgc_cm_born, 0)
	C.vgc_atomic_store_u32(&vgc_cm_cut, 0)
	for ci in 0 .. vgc_heap.ncaches {
		unsafe {
			vgc_cache(ci).born_delta = 0
		}
	}
	vgc_cm_born_bound = 0
	if vgc_cm_born_pct > 0 {
		vgc_cm_born_bound = C.vgc_atomic_load_u64(&vgc_heap.heap_marked) * vgc_cm_born_pct / 100
		if vgc_cm_born_bound < vgc_cm_born_min {
			vgc_cm_born_bound = vgc_cm_born_min
		}
	}
	// https://github.com/cx-home/v/issues/107: the non-permanent spans' dirty and
	// born flags set before this stop are cleared here, permanent regime on or
	// off, before the barrier is live and before any mutator runs: with the
	// regime off no re-scan runs at this stop, and a stale flag lived into the
	// middle, where the termination re-scan scanned the span's dead objects as
	// roots. This cycle traces every live object from this stop's roots.
	vgc_clear_np_flags = true
	vgc_clear_mark_bits()
	vgc_clear_np_flags = false
	vgc_ph[1] = C.vgc_now_ns()
	vgc_phi[1] = vgc_instr_now()
	// The barrier and alloc-gray are live BEFORE the roots are taken and
	// before any mutator runs again: gc_phase is already vgc_phase_mark (the
	// CAS above), which vgc_alloc_black_hook tests; wb_enabled gates the barrier.
	vgc_wb_set(1)
	vgc_scan_suspended_roots(self_idx)
	vgc_ph[2] = C.vgc_now_ns()
	vgc_phi[2] = vgc_instr_now()
	vgc_mark_roots() // sets vgc_ph[3], vgc_ph[4]
	vgc_srl_ready = false // cx-home/v#130: the mutators run before the next reader
	vgc_root_last_ns = vgc_ph[4] - vgc_ph[1]
	for i in 0 .. vgc_nspawn_roots {
		vgc_shade_spawn_root(usize(unsafe { vgc_spawn_roots[i] }))
	}
	// cx-home/v#15: the permanent spans written since the last cycle
	if vgc_perm_on != 0 {
		t_rescan1 := C.vgc_now_ns()
		vgc_rescan_dirty_spans(false)
		vgc_perm_rescan_ns = C.vgc_now_ns() - t_rescan1
		vgc_cm_stop1_spans = vgc_cm_rescan_np_spans // cx-home/v#107 S1t
		vgc_cm_stop1_objs = vgc_cm_rescan_np_objs
	}
	// https://github.com/cx-home/v/issues/84: no card survives into the middle.
	// A card set between cycles (the permanent regime's gate covers the
	// permanent spans' address range, so non-permanent spans inside it too; the
	// young regime's cards) made the generated gate return before vgc_wb_store
	// for every store into that page during the middle, so the span was never
	// dirtied and, being no permanent span, its card was never read: the store
	// was lost. The permanent spans' cards were taken just above, and this cycle
	// traces every other object, so none is needed; in the middle the barrier
	// dirties spans and sets no card.
	if vgc_perm_on != 0 || vgc_young_mode != 0 {
		vgc_cards_clear()
	}
	t_resume1 := C.vgc_now_ns()
	vgc_cm_stop1_ns = t_resume1 - vgc_gc_t0
	vgc_cm_t_resume1 = t_resume1
	if bg {
		// https://github.com/cx-home/v/issues/141 S2: the rest of the cycle is the driver's.
		// This thread is a mutator again from the resume: no owner (its carves and its
		// births wait as any other's: vgc_carve_waits, vgc_cm_throttle), and its CPU in the
		// plan and stop 1 is carried into the cycle's cost.
		cpu_now := C.vgc_thread_cpu_ns()
		vgc_cm_bg_cpu_carry = if cpu_now > vgc_gc_cpu_t0 { cpu_now - vgc_gc_cpu_t0 } else { u64(0) }
		vgc_cm_bg_trig = self_idx // S2d: stop 2 waits for it to park (vgc_cm_bg_trig_running)
		vgc_gc_owner = -1
		C.vgc_atomic_store_u32(&vgc_cm_bg_busy, 1)
		vgc_stw_resume(self_idx)
		_ = C.vgc_atomic_add_u32(&vgc_cm_bg_go, 1)
		C.vgc_mark_wake(&vgc_cm_bg_go)
		return
	}
	vgc_stw_resume(self_idx)
	vgc_cm_finish(self_idx)
}

// vgc_cm_finish runs a concurrent cycle from stop 1's resume to its end: the middle, stop 2
// (the re-scan, the count, the sweep) and the resume. self_idx is the thread that ran stop 1,
// or -1 on the driver thread (https://github.com/cx-home/v/issues/141 S2: no thread is skipped
// by the stop, the root scan or the drains — the triggering thread parks at stop 2 as any).
fn vgc_cm_finish(self_idx int) {
	t_resume1 := vgc_cm_t_resume1

	// ===== MIDDLE: the world runs, the markers trace =====
	mcpu0, mwait0 := vgc_mark_cpu_begin()
	vgc_cm_drain()
	mcpu1 := C.vgc_thread_cpu_ns()
	mwait1 := vgc_gc_wait_cpu
	t_stop2 := C.vgc_now_ns()
	vgc_cm_middle_ns = t_stop2 - t_resume1

	// ===== STOP 2: termination =====
	vgc_stw_stop(self_idx)
	C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_mark_term)
	// cut 1: the middle's births (every thread is stopped: the deltas are
	// final), and whether they throttled the allocators; the flag is down
	// before the resume
	vgc_cm_cut_last = C.vgc_atomic_load_u32(&vgc_cm_cut) != 0
	C.vgc_atomic_store_u32(&vgc_cm_cut, 0)
	vgc_cm_born_bound = 0
	mut born := C.vgc_atomic_load_u64(&vgc_cm_born)
	for ci in 0 .. vgc_heap.ncaches {
		unsafe {
			born += vgc_cache(ci).born_delta
			vgc_cache(ci).born_delta = 0
		}
	}
	vgc_cm_born_last = born
	vgc_cm_roots(self_idx)
	t_rescan := C.vgc_now_ns()
	rcpu0, _ := vgc_mark_cpu_begin()
	vgc_rescan_dirty_spans(true)
	vgc_cm_rescan_ns = C.vgc_now_ns() - t_rescan
	vgc_rescan_last_work_ns = vgc_cm_rescan_ns * u64(vgc_rescan_nworkers_cur)
	// cx-home/v#55: a serial re-scan's work is its CPU time when the box
	// stretched its wall (vgc_mark_work_from_cpu)
	if rcpu0 != 0 && vgc_rescan_nworkers_cur <= 1 {
		rcpu1 := C.vgc_thread_cpu_ns()
		if rcpu1 > rcpu0 && rcpu1 - rcpu0 < vgc_rescan_last_work_ns {
			vgc_rescan_last_work_ns = rcpu1 - rcpu0
		}
	}
	vgc_cm_drain()
	if vgc_perm_on != 0 && (vgc_perm_defer_n != 0 || vgc_perm_named_n != 0) {
		vgc_perm_deferred_pass() // cx-home/v#115: the mark is closed, under stop 2
	}
	vgc_quiet_epoch_tick() // cx-core-code#368 P7 (C5), under stop 2
	$if vgc_cm_verify ? {
		// https://github.com/cx-home/v/issues/124: after the deferred and named
		// passes, before the re-mark's union
		vgc_settled_verify(C.vgc_atomic_load_u64(&vgc_settled_bytes))
		vgc_pborn_verify_marked() // https://github.com/cx-home/v/issues/134 slice V5b
	}
	vgc_cm_verify(self_idx)
	vgc_ph[5] = C.vgc_now_ns()
	vgc_phi[5] = vgc_instr_now()
	// the next cycle's marker plan sees the middle's wall as the mark (the
	// pool's share of it as work), as the STW collector does for its mark
	vgc_mark_last_ns = vgc_cm_middle_ns
	vgc_mark_last_work_ns = vgc_mark_last_ns * u64(if vgc_mark_nworkers_cur > 1 {
		vgc_mark_nworkers_cur
	} else {
		1
	})
	vgc_mark_work_from_cpu_at(mcpu0, mwait0, mcpu1, mwait1)
	// https://github.com/cx-home/v/issues/119: this cycle's own mark for the back-off's
	// reference (vgc_cm_ref_ns) — the work over the markers that ran (the middle for a
	// parallel mark, the lesser of the middle and the marker's CPU for one marker), read
	// here, before vgc_mark_adapt changes the marker count
	cm_own_mark_ns := vgc_mark_last_work_ns / u64(if vgc_mark_nworkers_cur > 1 {
		vgc_mark_nworkers_cur
	} else {
		1
	})
	vgc_minor_count = 0 // cx-home/v#56 step 2: a concurrent cycle is a full one
	// cx-private#2040: an explicit or an OOM-retry collection leaves what it
	// swept in the pool for the thread that asked (vgc_owner_stash_hand)
	vgc_own_forced = C.vgc_atomic_load_u32(&vgc_force_full) != 0
	C.vgc_atomic_store_u32(&vgc_force_full, 0)

	marked := vgc_count_marked()
	vgc_note_t0 = C.vgc_now_ns() // https://github.com/cx-home/v/issues/155: the count's end
	vgc_phi[13] = vgc_instr_now()
	vgc_young_end(marked) // cx-home/v#56 lever 12: armed by the marked set
	if vgc_young_mode != 0 {
		vgc_young_age_note() // cx-home/v#114: the next minor scans what it notes
	}
	vgc_wb_set(vgc_wb_regime()) // cx-home/v#15: the permanent regime stays
	// https://github.com/cx-home/v/issues/124: the middle's barrier set span.dirty with
	// no card, and a barrier call a mutator was stopped in lands after this stop —
	// the next re-scan visits every span (vgc_quiet_bits doc)
	vgc_quiet_ok = false
	vgc_full_marked = marked
	vgc_ph[6] = C.vgc_now_ns()
	vgc_phi[6] = vgc_instr_now()
	vgc_mark_adapt(marked)
	vgc_grow_gate_prev_marked = C.vgc_atomic_load_u64(&vgc_heap.heap_marked)
	// cut 1: the count read every bit the alloc-black hook set — the middle's
	// births, alive or already dead, which this cycle could not judge. The
	// pacer's live set (heap_marked, the goal's base and the trace's marked=)
	// is the count less the births; heap_live keeps the whole count, so the
	// births stand as allocation since this cycle and the next one judges them.
	mut net := marked
	if born < net {
		net -= born
	} else {
		net = 0
	}
	C.vgc_atomic_store_u64(&vgc_heap.heap_marked, net)
	mut acct_threads := 0
	mut fast_idx := -1 // cx-examples#249: the one counted thread's slot (vgc_acct_fast_idx)
	mut unseen := u64(0) // cx-examples#249: allocated and not flushed at this stop
	mut unseen_max := u64(0)
	stop_top := vgc_acct_stop_max() // https://github.com/cx-home/cx-core-code/issues/414
	vgc_acct_stop_top = stop_top
	for ci in 0 .. vgc_heap.ncaches {
		unsafe {
			// cx-home/v#56: a thread that allocated vgc_acct_flush_min or more
			// since the last stop counts toward the scaled flush — when its bytes
			// are a tenth of the largest thread's or more (cx-core-code#414)
			stop_bytes := vgc_cache(ci).gen_bytes + vgc_cache(ci).alloc_delta
			// https://github.com/cx-home/v/issues/123: the share reads this interval and the one
			// before it (vgc_acct_two), so one short interval beside a helper's burst stays one
			two := vgc_acct_two(stop_bytes, vgc_cache(ci).prev_bytes)
			vgc_cache(ci).stop_bytes = two
			vgc_cache(ci).prev_bytes = stop_bytes
			if stop_bytes >= vgc_acct_flush_min && vgc_acct_share(two, stop_top, vgc_acct_share_div) {
				acct_threads++
				fast_idx = ci
			}
			unseen += vgc_cache(ci).alloc_delta
			if vgc_cache(ci).alloc_delta > unseen_max {
				unseen_max = vgc_cache(ci).alloc_delta
			}
			vgc_heap.total_alloc += vgc_cache(ci).alloc_delta
			vgc_cache(ci).alloc_flushed += vgc_cache(ci).alloc_delta
			vgc_cache(ci).alloc_delta = 0
			vgc_cache(ci).gen_bytes = 0
			vgc_cache(ci).live_delta = 0
		}
	}
	vgc_acct_unseen = unseen
	vgc_acct_unseen_max = unseen_max
	vgc_acct_fast_idx = if acct_threads == 1 { fast_idx } else { -1 }
	vgc_acct_threads_prev = vgc_acct_threads
	vgc_acct_threads = acct_threads
	C.vgc_atomic_store_u64(&vgc_heap.heap_live, marked)

	// Sweep, stopped: no span is freed during the middle, so this is the STW
	// collector's sweep. vgc_protect_cached_spans first, as there (a span a
	// thread still allocates from is not an orphan).
	vgc_heap.sweep_gen++
	C.vgc_atomic_store_u32(&vgc_heap.sweep_done, 0)
	vgc_heap.sweep_idx = 0
	C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_sweep)
	// https://github.com/cx-home/v/issues/125 V5: the mark is complete here (re-scan
	// and count above), so the drain's quarantine may set mark bits directly
	vgc_stop_cache_drain_stw(self_idx)
	vgc_srl_ready = false // cx-home/v#130: the log was this stop's
	vgc_protect_cached_spans()
	C.vgc_trace(9, self_idx, u64(vgc_heap.gc_cycle), 0) // SWEEP0
	vgc_do_sweep()
	vgc_ph[7] = C.vgc_now_ns()
	vgc_phi[7] = vgc_instr_now()
	vgc_walk_adapt((vgc_ph[1] - vgc_ph[0]) + (vgc_ph[6] - vgc_ph[5]) + vgc_ph_swalk_ns)
	C.vgc_trace(10, self_idx, u64(vgc_heap.gc_cycle), 0) // SWEEP1
	vgc_fixup_caches()
	// The cycle and the trigger advance while the world is STILL stopped (see
	// vgc_gc_start's note: a mutator resumed before the bump stamps a span it
	// acquires with the old cycle). The trace line's pause is the two stops.
	vgc_update_trigger()
	vgc_cm_stop2_ns = vgc_gc_last_end - t_stop2
	vgc_cm_pause_ns = vgc_cm_stop1_ns + vgc_cm_stop2_ns
	// the feedback (vgc_cm_backoff): this cycle's stops against the last
	// stop-the-world pause (https://github.com/cx-home/v/issues/119, https://github.com/cx-home/v/issues/141:
	// over a grown marked set, this cycle's stops plus its own mark, never under that pause;
	// vgc_cm_ref_ns)
	if vgc_cm_mode == 2 && vgc_stw_last_pause_ns > 0 {
		cm_own_ns := vgc_cm_pause_ns + cm_own_mark_ns
		stw_ref_ns := vgc_cm_ref_ns(vgc_stw_last_pause_ns, vgc_stw_last_marked, marked, cm_own_ns)
		// at least half the pause must be bought: the middle costs the mutators
		// the markers' cores and the allocation that runs through it (RSS)
		// (cut 1: a middle whose births throttled the allocators is judged
		// by its stops like any other — the bound is what the probe may cost
		// in floating garbage, the netting takes the rest)
		if vgc_cm_pause_ns * 2 >= stw_ref_ns {
			vgc_cm_backoff = vgc_cm_backoff_len
			// https://github.com/cx-home/v/issues/119: the back-off this cycle sets, on the trace
			if vgc_gctrace >= 2 {
				C.vgc__ws(c'[gc ')
				C.vgc__wdec(u64(vgc_heap.gc_cycle))
				C.vgc__ws(c'] backoff cm=')
				C.vgc__wdec(u64(vgc_cm_backoff))
				C.vgc__ws(c' stops=')
				C.vgc__wdec(u64(vgc_cm_pause_ns / 1000))
				C.vgc__ws(c'us stw_last=')
				C.vgc__wdec(u64(vgc_stw_last_pause_ns / 1000))
				C.vgc__ws(c'us ref=')
				C.vgc__wdec(u64(stw_ref_ns / 1000))
				C.vgc__ws(c'us own=')
				C.vgc__wdec(u64(cm_own_ns / 1000))
				C.vgc__ws(c'us\n')
			}
			if vgc_cm_backoff_len < 64 {
				vgc_cm_backoff_len *= 2
			}
		} else {
			vgc_cm_backoff_len = 8
		}
	}
	vgc_gctrace_emit()
	// cx-private#2040: after the trim, the defrag and the trace line saw the
	// whole free set, each parked allocating thread gets back its own spans
	vgc_owner_stash_hand(self_idx)
	vgc_heap.gc_cycle++
	vgc_heap.total_alloc_at_gc = C.vgc_atomic_load_u64(&vgc_heap.total_alloc)
	vgc_stw_resume(self_idx)
	C.vgc_trace(12, self_idx, u64(vgc_heap.gc_cycle), 0) // GC_END
	vgc_gc_owner = -1
	vgc_rescan_nworkers_cur = 1 // the stop-the-world collector's re-scan is serial
	if self_idx < 0 {
		// https://github.com/cx-home/v/issues/141 S2: before the phase opens the next cycle
		vgc_cm_bg_trig = -1
		_ = C.vgc_atomic_add_u64(&vgc_cm_bg_cycles, 1)
		C.vgc_atomic_store_u32(&vgc_cm_bg_busy, 0)
	}
	C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_off)
}

// vgc_cm_bg_ensure answers whether this concurrent cycle hands its middle to the driver
// thread (https://github.com/cx-home/v/issues/141 S2), starting the driver at the first one.
// Called by the cycle's owner before stop 1, with the mutators running: the start waits for
// the driver to arrive (as vgc_pool_ensure does for the pool, cx-home/v#68). A fork child
// (one marker until exec, no pthread_create) and VGC_CM_BG=0 run the cycle inline; a start
// that fails runs every later cycle inline. A forced cycle (gc_collect, the reclaim-and-retry
// loop: vgc_force_collect_body) runs inline too — its caller reads the sweep when it returns.
fn vgc_cm_bg_ensure() bool {
	if vgc_cm_bg_on == 0 || vgc_mark_forked || C.vgc_atomic_load_u32(&vgc_force_full) != 0 {
		return false
	}
	st := C.vgc_atomic_load_u32(&vgc_cm_bg_state)
	if st == 1 {
		return true
	}
	if st != 0 {
		return false
	}
	if C.vgc_start_thread_rc(vgc_cm_bg_main) != 0 {
		C.vgc_atomic_store_u32(&vgc_cm_bg_state, 2)
		return false
	}
	for C.vgc_atomic_load_u32(&vgc_cm_bg_state) == 0 {
		C.vgc_yield()
	}
	return true
}

// vgc_cm_gate_bg answers whether a grow gate that fires now hands its collection to the driver
// (https://github.com/cx-home/v/issues/141 S2b): the driver can run (or start) and the last full
// mark took vgc_cm_bg_gate_ns or more. A shorter mark keeps the gate's inline collection, which
// reclaims before this carve (small heaps' peak RSS stays as it was).
fn vgc_cm_gate_bg() bool {
	$if vgc_concurrent ? {
		return vgc_cm_bg_on != 0 && vgc_cm_mode != 0 && !vgc_mark_forked
			&& C.vgc_atomic_load_u32(&vgc_cm_bg_state) != 2 && vgc_mark_last_ns >= vgc_cm_bg_gate_ns
	}
	return false
}

// vgc_cm_bg_trig_running answers whether the stop's park wait keeps waiting for the thread
// that handed a concurrent cycle to the driver (https://github.com/cx-home/v/issues/141 S2d):
// it is registered, not finished, not inside a safe region and not yet parked for this stop,
// and the stop has waited less than vgc_cm_bg_park_ns. That thread was the collector before
// S2 and never needed to park; it allocates by construction (it just crossed the trigger), so
// it reaches its poll within one refill — the plateau's 2,000 pauses are a few microseconds on
// arm64, under its gap, and a thread suspended instead keeps its cache spans out of the sweep
// and its bytes unflushed (vgc_cache_flush_at_stop_test 279 KB, vgc_acct_large_pub_test 275 KB).
fn vgc_cm_bg_trig_running(sw0 u64) bool {
	t := vgc_cm_bg_trig
	if t < 0 || t >= vgc_heap.ncaches {
		return false
	}
	c := unsafe { vgc_cache(t) }
	if !c.registered || c.finished || c.mach_port == 0 || C.vgc_atomic_load_u32(&vgc_cache(t).safe) != 0 {
		return false
	}
	if C.vgc_atomic_load_u32(&vgc_cache(t).stopped) != 0
		&& c.park_seq == C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq) {
		return false
	}
	return C.vgc_now_ns() - sw0 < vgc_cm_bg_park_ns
}

// vgc_cm_bg_main is the driver thread (https://github.com/cx-home/v/issues/141 S2): never
// registered, holds no mutator roots, allocates nothing from the heap (as a pool thread,
// vgc_mark_worker_main). It waits on vgc_cm_bg_go and runs each handed cycle's tail from
// stop 1's resume (vgc_cm_finish(-1)); the cycle's CPU cost reads this thread's clock plus
// the triggering thread's carried share (u64 arithmetic wraps: now - t0 is the sum).
fn vgc_cm_bg_main() {
	mut seen := C.vgc_atomic_load_u32(&vgc_cm_bg_go)
	C.vgc_atomic_store_u32(&vgc_cm_bg_state, 1)
	for {
		C.vgc_mark_wait(&vgc_cm_bg_go, seen)
		g := C.vgc_atomic_load_u32(&vgc_cm_bg_go)
		if g == seen {
			continue
		}
		seen = g
		vgc_gc_cpu_t0 = C.vgc_thread_cpu_ns() - vgc_cm_bg_cpu_carry
		vgc_cm_finish(-1)
	}
}

// vgc_gctrace_emit writes the VGC_GCTRACE=1 per-cycle pacing line (GODEBUG=gctrace
// analog) for the cycle about to be counted. Both collectors call it under STW right
// after the trigger recompute and before gc_cycle advances, so every field is a
// consistent snapshot: cycle, marked (true live set), the recomputed base goal (pre
// thread-multiplier), arena/span pressure, live mutators. Env-gated (one integer
// test per cycle when off).
@[markused]
fn vgc_gctrace_emit() {
	if vgc_gctrace == 0 {
		return
	}
	// https://github.com/cx-home/v/issues/124: the cycle end (end=) stops here — what
	// follows is the trace writing its own lines (trace=), not the collector's work
	vgc_phi[12] = vgc_instr_now()
	mut pause_us := u64(0)
	if vgc_gc_last_end > vgc_gc_t0 {
		pause_us = (vgc_gc_last_end - vgc_gc_t0) / 1000
	}
	$if vgc_concurrent ? {
		// cx-private#1910: a concurrent cycle's pause is its two stops (the
		// middle ran beside the mutators); a stop-the-world cycle's is the cycle
		if vgc_cm_this_cycle {
			pause_us = vgc_cm_pause_ns / 1000
		}
	}
	C.vgc_gctrace_line(u64(vgc_heap.gc_cycle), C.vgc_atomic_load_u64(&vgc_heap.heap_marked),
		C.vgc_atomic_load_u64(&vgc_heap.next_gc), u64(vgc_heap.narenas), u64(vgc_heap.nspans),
		u64(C.vgc_atomic_load_u32(&vgc_heap.live_threads)), vgc_headroom / 1024, pause_us,
		vgc_heap.pool_bytes / 1024, vgc_heap.pool_trimmed_bytes / 1024, vgc_idle_defrag_merged_kb)
	// cx-home/v#62: at VGC_GCTRACE=2, the cycle's pacing answer and its inputs — the threads the
	// ~1 MB stamp counted, the threads over 64 KB at this stop and the stop before, the live
	// mutators, the process's CPU since the stop before in percent of a core and the threads the
	// headroom is paced by (vgc_apart_next), one thread or several (level 1 keeps one line per
	// collection)
	if vgc_gctrace >= 2 {
		// under the stop: the collector's own writer, never fprintf (a stopped mutator may hold
		// libc's locale lock; vgc_gctrace_stop_safe_test)
		C.vgc_gctrace_pace(u64(vgc_heap.gc_cycle), u64(vgc_trace_pace_nt), u64(vgc_acct_threads),
			u64(vgc_acct_threads_prev), u64(C.vgc_atomic_load_u32(&vgc_heap.live_threads)),
			vgc_trace_cores, vgc_trace_run, u64(vgc_pace_threads), u64(if vgc_trace_pace_one { 1 } else { 0 }))
	}
	if vgc_gctrace >= 2 {
		// cx-examples#249: what the trigger did not see in the interval this stop ended
		C.vgc_gctrace_unseen(u64(vgc_heap.gc_cycle), vgc_acct_unseen / 1024, vgc_acct_unseen_max / 1024,
			vgc_acct_flush_cur / 1024)
	}
	if vgc_gctrace >= 2 {
		// cx-examples#249: the explicit large frees since the last collection
		C.vgc_gctrace_lfree(u64(vgc_heap.gc_cycle), C.vgc_atomic_load_u64(&vgc_lfree_n),
			C.vgc_atomic_load_u64(&vgc_lfree_bytes) / 1024, C.vgc_atomic_load_u64(&vgc_lfree_pooled))
		C.vgc_atomic_store_u64(&vgc_lfree_n, 0)
		C.vgc_atomic_store_u64(&vgc_lfree_bytes, 0)
		C.vgc_atomic_store_u64(&vgc_lfree_pooled, 0)
	}
	if vgc_gctrace >= 2 {
		// cx-home/v#15: where the pause went (us per phase), the data-segment
		// bytes the root scan walked and the spans the clear/sweep walks visited.
		mut seg := u64(0)
		for k in 0 .. vgc_nseg {
			if vgc_seg_hi[k] > vgc_seg_lo[k] {
				seg += u64(vgc_seg_hi[k] - vgc_seg_lo[k])
			}
		}
		mut in_use := u64(0)
		for w in 0 .. (vgc_heap.nspans + 7) / 8 {
			in_use += u64(C.vgc_popcount8(unsafe { vgc_heap.inuse_bits[w] }))
		}
		// cx-home/v#56 lever 13: the busiest marker's share of the objects the
		// parallel drains scanned (0 = one marker), the counters cleared for the
		// next cycle
		mut mobjs := u64(0)
		mut mtop := u64(0)
		for w in 0 .. vgc_max_markers {
			c := vgc_mark_objs[w * 16]
			mobjs += c
			if c > mtop {
				mtop = c
			}
			vgc_mark_objs[w * 16] = 0
		}
		mshare := if mobjs == 0 { u64(0) } else { mtop * 100 / mobjs }
		// cx-core-code#392 M0: the drain's objects (permanent and large apart),
		// the re-scan's selection (by dirt / by young_bits alone) and the
		// deferred candidates still named, then the phases in instructions
		vgc_meter_drain_sum()
		mut rs := [4]u64{}
		for w in 0 .. vgc_max_markers {
			for k in 0 .. 4 {
				rs[k] += vgc_mtr_rs[w * 8 + k]
				vgc_mtr_rs[w * 8 + k] = 0
			}
		}
		C.vgc__ws(c'[gc ')
		C.vgc__wdec(u64(vgc_heap.gc_cycle))
		C.vgc__ws(c'] drain objs=')
		C.vgc__wdec(u64(vgc_mtr[0]))
		C.vgc__ws(c' KB=')
		C.vgc__wdec(u64(vgc_mtr[1] / 1024))
		C.vgc__ws(c' perm_objs=')
		C.vgc__wdec(u64(vgc_mtr[2]))
		C.vgc__ws(c' perm_KB=')
		C.vgc__wdec(u64(vgc_mtr[3] / 1024))
		C.vgc__ws(c' large_objs=')
		C.vgc__wdec(u64(vgc_mtr[4]))
		C.vgc__ws(c' large_KB=')
		C.vgc__wdec(u64(vgc_mtr[5] / 1024))
		C.vgc__ws(c' rescan_dirt_objs=')
		C.vgc__wdec(u64(rs[0]))
		C.vgc__ws(c' rescan_dirt_KB=')
		C.vgc__wdec(u64(rs[1] / 1024))
		C.vgc__ws(c' rescan_yb_objs=')
		C.vgc__wdec(u64(rs[2]))
		C.vgc__ws(c' rescan_yb_KB=')
		C.vgc__wdec(u64(rs[3] / 1024))
		C.vgc__ws(c' defer_named=')
		C.vgc__wdec(u64(vgc_mtr_defer[0]))
		C.vgc__ws(c' defer_named_KB=')
		C.vgc__wdec(u64(vgc_mtr_defer[1] / 1024))
		C.vgc__ws(c' named_perm=')
		C.vgc__wdec(u64(vgc_perm_named_n))
		C.vgc__ws(c' named_perm_KB=')
		C.vgc__wdec(u64(vgc_perm_named_bytes / 1024))
		C.vgc__ws(c' promo_scan_objs=')
		C.vgc__wdec(u64(vgc_mtr_promo[0]))
		C.vgc__ws(c' promo_scan_KB=')
		C.vgc__wdec(u64(vgc_mtr_promo[1] / 1024))
		C.vgc__ws(c' promo_excl_old=')
		C.vgc__wdec(u64(vgc_mtr_promo[2]))
		C.vgc__ws(c'\n')
		vgc_mtr_defer[0] = 0
		vgc_mtr_defer[1] = 0
		vgc_mtr_promo[0] = 0
		vgc_mtr_promo[1] = 0
		vgc_mtr_promo[2] = 0
		mut pt := [6]u64{}
		for w in 0 .. vgc_max_markers {
			for k in 0 .. 6 {
				pt[k] += vgc_mtr_ptr[w * 8 + k]
				vgc_mtr_ptr[w * 8 + k] = 0
			}
		}
		C.vgc__ws(c'[gc ')
		C.vgc__wdec(u64(vgc_heap.gc_cycle))
		C.vgc__ws(c'] ptr rescan=')
		C.vgc__wdec(u64(pt[0]))
		C.vgc__ws(c'/')
		C.vgc__wdec(u64(pt[1]))
		C.vgc__ws(c'/')
		C.vgc__wdec(u64(pt[2]))
		C.vgc__ws(c' drain=')
		C.vgc__wdec(u64(pt[3]))
		C.vgc__ws(c'/')
		C.vgc__wdec(u64(pt[4]))
		C.vgc__ws(c'/')
		C.vgc__wdec(u64(pt[5]))
		C.vgc__ws(c' (permanent/marked/new)\n')
		C.vgc__ws(c'[gc ')
		C.vgc__wdec(u64(vgc_heap.gc_cycle))
		C.vgc__ws(c'] instr clear=')
		C.vgc__wdec(u64(vgc_phi[1] - vgc_phi[0]))
		C.vgc__ws(c' susp=')
		C.vgc__wdec(u64(vgc_phi[2] - vgc_phi[1]))
		C.vgc__ws(c' data=')
		C.vgc__wdec(u64(vgc_phi[3] - vgc_phi[2]))
		C.vgc__ws(c' stacks=')
		C.vgc__wdec(u64(vgc_phi[4] - vgc_phi[3]))
		C.vgc__ws(c' mark=')
		C.vgc__wdec(u64(vgc_phi[5] - vgc_phi[4]))
		C.vgc__ws(c' (rootshade=')
		C.vgc__wdec(u64(vgc_phi[8] - vgc_phi[4]))
		C.vgc__ws(c' rescan=')
		C.vgc__wdec(u64(vgc_phi[9] - vgc_phi[8]))
		C.vgc__ws(c' pmark=')
		C.vgc__wdec(u64(vgc_phi[11] - vgc_phi[10]))
		C.vgc__ws(c' drain=')
		C.vgc__wdec(u64(vgc_phi[5] - vgc_phi[11]))
		C.vgc__ws(c') count=')
		C.vgc__wdec(u64(vgc_phi[6] - vgc_phi[5]))
		C.vgc__ws(c' sweep=')
		C.vgc__wdec(u64(vgc_phi[7] - vgc_phi[6]))
		C.vgc__ws(c' end=')
		C.vgc__wdec(u64(vgc_phi[12] - vgc_phi[7]))
		C.vgc__ws(c' trace=')
		C.vgc__wdec(u64(vgc_instr_now() - vgc_phi[12]))
		// https://github.com/cx-home/v/issues/155: count='s part after the count (vgc_young_age_note)
		C.vgc__ws(c' note=')
		C.vgc__wdec(u64(vgc_phi[6] - vgc_phi[13]))
		C.vgc__ws(c' note_us=')
		C.vgc__wdec(u64(vgc_ph_us(vgc_note_t0, vgc_ph[6])))
		C.vgc__ws(c'\n')
		C.vgc_gctrace_phases(u64(vgc_heap.gc_cycle), vgc_ph_us(vgc_gc_t0, vgc_ph[0]), vgc_ph_us(vgc_ph[0],
			vgc_ph[1]), vgc_ph_us(vgc_ph[1], vgc_ph[2]), vgc_ph_us(vgc_ph[2], vgc_ph[3]), vgc_ph_us(vgc_ph[3],
			vgc_ph[4]), vgc_ph_us(vgc_ph[4], vgc_ph[5]), vgc_ph_us(vgc_ph[5], vgc_ph[6]), vgc_ph_us(vgc_ph[6],
			vgc_ph[7]), vgc_ph_us(vgc_ph[7], vgc_gc_last_end), seg / 1024, in_use,
			u64(vgc_mark_nworkers_cur), u64(vgc_walk_nworkers_cur), vgc_ph_swalk_ns / 1000,
			vgc_ph_sapply_ns / 1000, mshare)
		$if vgc_concurrent ? {
			// cx-home/v#15: the permanent generation's share of the cycle
			if vgc_perm_on != 0 {
				C.vgc_gctrace_perm(u64(vgc_heap.gc_cycle), vgc_perm_spans, vgc_perm_bytes / 1024,
					vgc_cm_rescan_spans, vgc_cm_rescan_objs, vgc_perm_young_objs,
					vgc_perm_rescan_ns / 1000, vgc_cm_verify_missed, u64(if vgc_perm_promoted_cycle == vgc_heap.gc_cycle {
					1
				} else {
					0
				}))
			}
			// cx-home/v#56 step 1: the young regime's cards at the cycle's end
			if vgc_minor_this_cycle {
				// cx-home/v#56 step 2: the minor cycle's shape
				C.vgc_gctrace_minor(u64(vgc_heap.gc_cycle), vgc_minor_count, vgc_minor_last_spans,
					vgc_minor_last_objs, vgc_cm_verify_missed)
				// https://github.com/cx-home/v/issues/155: what the card scan read
				C.vgc__ws(c'[gc ')
				C.vgc__wdec(u64(vgc_heap.gc_cycle))
				C.vgc__ws(c'] cards tails=')
				C.vgc__wdec(vgc_minor_last_tails)
				C.vgc__ws(c' KB=')
				C.vgc__wdec(vgc_minor_last_bytes / 1024)
				C.vgc__ws(c' instr=')
				C.vgc__wdec(vgc_minor_cards_instr)
				C.vgc__ws(c' age_KB=')
				C.vgc__wdec(vgc_age_bytes / 1024)
				C.vgc__ws(c' age_instr=')
				C.vgc__wdec(vgc_minor_age_instr)
				C.vgc__ws(c' own_KB=')
				C.vgc__wdec((vgc_minor_scan_sum[4] + vgc_minor_scan_sum[5]) / 1024)
				C.vgc__ws(c' swept_spans=')
				C.vgc__wdec(vgc_minor_walk_last)
				C.vgc__ws(c'\n')
			} else if vgc_young_on != 0 {
				C.vgc_gctrace_young(u64(vgc_heap.gc_cycle), vgc_young_cards_last)
			}
			// cx-private#1910: the concurrent cycle's shape — the two stops, the
			// middle, the termination re-scan's spans/objects and time
			if vgc_cm_this_cycle {
				C.vgc_gctrace_cm(u64(vgc_heap.gc_cycle), vgc_cm_stop1_ns / 1000,
					vgc_cm_middle_ns / 1000, vgc_cm_stop2_ns / 1000, vgc_cm_rescan_ns / 1000,
					vgc_cm_rescan_spans, vgc_cm_rescan_objs, vgc_cm_verify_missed,
					vgc_cm_born_last / 1024, u64(if vgc_cm_cut_last { 1 } else { 0 }),
					vgc_cm_stop1_spans, vgc_cm_stop1_objs)
			}
		}
	}
	// https://github.com/cx-home/v/issues/125 V1: the fixed cost's parts — the cycle's last trace line
	// (after its cm line: vgc_cm_born_test pairs a cm line with the marked= line at most 8 lines above it)
	if vgc_gctrace >= 2 {
		C.vgc__ws(c'[gc ')
		C.vgc__wdec(u64(vgc_heap.gc_cycle))
		C.vgc__ws(c'] fixed plan=')
		C.vgc__wdec(vgc_stw_plan_ns / 1000)
		C.vgc__ws(c' stop=')
		C.vgc__wdec(vgc_ph_us(vgc_gc_t0 + vgc_stw_plan_ns, vgc_ph[0]))
		C.vgc__ws(c'us ncaches=')
		C.vgc__wdec(u64(vgc_heap.ncaches))
		C.vgc__ws(c' rootsn=')
		C.vgc__wdec(u64(vgc_roots_par_n))
		C.vgc__ws(c' dscan=')
		C.vgc__wdec(C.vgc_dsc_get(0) / 1024)
		C.vgc__ws(c'KB asked=')
		C.vgc__wdec(C.vgc_dsc_get(1))
		C.vgc__ws(c' calls=')
		C.vgc__wdec(C.vgc_dsc_get(2))
		C.vgc__ws(c' | stop wait=')
		C.vgc__wdec(C.vgc_dsc_get(8) / 1000)
		C.vgc__ws(c' sfin=')
		C.vgc__wdec(C.vgc_dsc_get(9) / 1000)
		C.vgc__ws(c' locks=')
		C.vgc__wdec(C.vgc_dsc_get(10) / 1000)
		C.vgc__ws(c' susp=')
		C.vgc__wdec(C.vgc_dsc_get(11) / 1000)
		C.vgc__ws(c'us want=')
		C.vgc__wdec(C.vgc_dsc_get(12))
		C.vgc__ws(c' suspends=')
		C.vgc__wdec(C.vgc_dsc_get(13))
		C.vgc__ws(c' settle_polls=')
		C.vgc__wdec(C.vgc_dsc_get(16))
		C.vgc__ws(c' settle_wait=')
		C.vgc__wdec(C.vgc_dsc_get(17) / 1000)
		C.vgc__ws(c'us')
		C.vgc__ws(c' | gated=')
		C.vgc__wdec(C.vgc_dsc_get(14))
		C.vgc__ws(c' regq=')
		C.vgc__wdec(C.vgc_dsc_get(15))
		C.vgc__ws(c'\n')
		C.vgc_dsc_reset()
	}
	// https://github.com/cx-home/v/issues/125: the mem and split lines print after the cycle's
	// existing lines (its marked=, pace, cm and fixed lines), so a reader that pairs a cm line
	// with the marked= line above it (vgc_cm_born_test) still finds it
	if vgc_gctrace >= 2 {
		vgc_tm_emit()
		vgc_tm_split_emit()
	}
}

// Scan the roots of every suspended mutator: refresh its stack range from its
// real (suspended) SP and shade its register-resident roots. Mach
// thread_get_state yields both, so register roots come for free — closing the
// stack-only-scan gap that dropped live values. (stw_root_scan.c prototype.)
fn vgc_scan_suspended_roots(self_idx int) {
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		// store#99: a finished thread (vgc_thread_finish) has no roots left
		if !c.registered || i == self_idx || c.mach_port == 0 || c.finished {
			continue
		}
		$if !vgc_legacy_stw ? {
			// Cooperative parkers (stopped==1 AND parked for THIS cycle) already
			// recorded their SELF-SPILLED range via vgc_park_spill; calling
			// thread_get_state on a spinning parker would overwrite stack_lo/hi
			// with the spin-loop range and drop its roots. A stale park (previous
			// cycle's seq) means the thread was signal-suspended above — its range
			// MUST be refreshed externally (the stale self-recorded one no longer
			// covers its current frames).
			if C.vgc_atomic_load_u32(&vgc_cache(i).stopped) != 0
				&& c.park_seq == C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq) {
				continue
			}
			// cx #316: a safe-region thread (per the suspend loop's snapshot — NOT a
			// live re-read: the thread may since have stored safe=0 and be spinning
			// in its exit handshake, and thread_get_state on a spinning, unsuspended
			// thread yields racy garbage) keeps its self-recorded entry-time range;
			// shade its off-stack callee-saved snapshot here — the stack scan cannot
			// see it (the enter frame died and the blocking call reused its
			// addresses; that is exactly why the spill is off-stack).
			if c.cov_safe {
				$if vgc_cm_verify ? {
					vgc_bl_kind = 4
					vgc_bl_a = u64(i)
				}
				for k in 0 .. vgc_safe_spill_words {
					vgc_shade(unsafe { vgc_cache(i).safe_regs[k] }, 0)
					if C.vgc_asan_on() != 0 {
						vgc_asan_follow(i, unsafe { vgc_cache(i).safe_regs[k] }, 0, 0)
					}
				}
				continue
			}
		}
		mut sp := usize(0)
		// 31 GP (x0–x28 + fp + lr) + 64 NEON lanes (v0–v31 × 2) = 95 conservative
		// root candidates per suspended thread (arm64; x86_64 fills only the first 15).
		mut regs := [95]usize{}
		n := C.vgc_thread_regs(i, &sp, &regs[0], 95)
		C.vgc_trace(8, i, u64(sp), u64(n)) // SCAN (sp + reg count actually captured)
		if n > 0 && sp != 0 {
			$if vgc_cm_verify ? {
				vgc_bl_kind = 3
				vgc_bl_a = u64(i)
			}
			vgc_refresh_stack_range_for_sp(i, sp) // [sp, stack_base]
			for k in 0 .. n {
				vgc_shade(regs[k], 0) // register-resident roots
				if C.vgc_asan_on() != 0 {
					vgc_asan_follow(i, regs[k], 0, 0) // cx-home/v#92
				}
			}
			// DIAGNOSTIC (root-scan-miss localizer): is the watched object held
			// only in this suspended thread's registers (e.g. main spin-waiting
			// on c with c in a callee-saved reg)? Bounded to n captured regs.
			if vgc_watch_addr != 0 {
				for k in 0 .. n {
					if regs[k] == vgc_watch_addr {
						vgc_watch_in_reg = u32(i + 1)
						break
					}
				}
			}
		}
	}
}

// ============================================================
// Mark phase (translated from Go's mgcmark.go)
// ============================================================

// Clear all mark bits before a new GC cycle
fn vgc_clear_mark_bits() {
	// Cycle start, under STW with vgc_heap.lock held (both the STW and concurrent
	// collectors route through here once per cycle): promote descriptors retired
	// by LAST cycle's pool coalescing to the reusable list — the one-cycle grace
	// that keeps a retired descriptor's identity stable across any mutator frozen
	// mid-vgc_free at the previous STW (cx #360, see span_meta_pending).
	vgc_span_meta_promote_pending()
	vgc_oq_drop_all() // https://github.com/cx-home/v/issues/155
	vgc_walk_run(vgc_pool_phase_clear) // cx-home/v#16: on the pool when the table is large
}

// cx-home/v#16: one walker's share of the clear. Chunks of vgc_walk_chunk
// inuse_bits words are claimed from vgc_walk_cursor until the table is done;
// with one walker (n == 1) that is the whole table in order.
fn vgc_walk_clear(w int, n int) {
	nb := u32((vgc_heap.nspans + 7) / 8)
	// https://github.com/cx-home/v/issues/124: a settled span's mark_bits
	// already equal perm_bits (the verifier's clear from zero takes them all)
	skip := !vgc_perm_clear_zero && vgc_settled_bits != unsafe { nil }
	for {
		w1 := C.vgc_atomic_add_u32(&vgc_walk_cursor, vgc_walk_chunk)
		w0 := w1 - vgc_walk_chunk
		if w0 >= nb {
			return
		}
		hi := if w1 < nb { w1 } else { nb }
		for wi in w0 .. hi {
			mut bits := unsafe { vgc_heap.inuse_bits[int(wi)] }
			if skip {
				bits &= ~unsafe { vgc_settled_bits[int(wi)] }
			}
			for bits != 0 {
				bi := C.vgc_ctz8(bits)
				bits &= bits - 1
				span := unsafe { vgc_heap.allspans[int(wi) * 8 + bi] }
				if span == unsafe { nil } || !span.in_use {
					continue
				}
				// https://github.com/cx-home/v/issues/107: a concurrent cycle's first
				// stop; each flag is stored only when set (most spans are clean)
				if vgc_clear_np_flags && span.perm == 0 {
					if C.vgc_atomic_load_u32(&span.dirty) != 0 {
						unsafe {
							C.vgc_atomic_store_u32(&(&VGC_Span(span)).dirty, 0)
						}
					}
					if C.vgc_atomic_load_u32(&span.born) != 0 {
						unsafe {
							C.vgc_atomic_store_u32(&(&VGC_Span(span)).born, 0)
						}
					}
				}
				if span.mark_bits != unsafe { nil } {
					bitmap_size := (span.nelems + 7) / 8
					// cx-home/v#15: a permanent span's objects start the cycle
					// marked (the verifier's full re-mark starts from zero)
					if span.perm != 0 && span.perm_bits != unsafe { nil } && !vgc_perm_clear_zero {
						// https://github.com/cx-home/v/issues/124: a settled span's
						// mark_bits already equal perm_bits
						if !vgc_perm_settled(span) {
							unsafe { C.memcpy(span.mark_bits, span.perm_bits, bitmap_size) }
						}
					} else {
						unsafe { C.memset(span.mark_bits, 0, bitmap_size) }
					}
				}
			}
		}
	}
}

// One walker's share of the count: marked bytes into its own stride of
// vgc_walk_sum (the collector sums the strides after the join).
fn vgc_walk_count(w int, n int) {
	nb := u32((vgc_heap.nspans + 7) / 8)
	mut total := u64(0)
	mut large_noscan := u64(0)
	mut visited := u64(0)
	oq := vgc_oq_on != 0 // https://github.com/cx-home/v/issues/155
	for {
		w1 := C.vgc_atomic_add_u32(&vgc_walk_cursor, vgc_walk_chunk)
		w0 := w1 - vgc_walk_chunk
		if w0 >= nb {
			break
		}
		hi := if w1 < nb { w1 } else { nb }
		for wi in w0 .. hi {
			mut bits := unsafe { vgc_heap.inuse_bits[int(wi)] }
			if vgc_settled_bits != unsafe { nil } {
				bits &= ~unsafe { vgc_settled_bits[int(wi)] } // https://github.com/cx-home/v/issues/124
			}
			if oq {
				bits &= ~unsafe { vgc_oq_bits[int(wi)] }
			}
			for bits != 0 {
				bi := C.vgc_ctz8(bits)
				bits &= bits - 1
				span := unsafe { vgc_heap.allspans[int(wi) * 8 + bi] }
				if span == unsafe { nil } || !span.in_use || span.mark_bits == unsafe { nil } {
					continue
				}
				visited++
				// https://github.com/cx-home/v/issues/124: a word at a time
				mut count := if vgc_perm_settled(span) {
					span.settled_n
				} else {
					C.vgc_bits_popcount(span.mark_bits, (span.nelems + 7) / 8)
				}
				// Clamp to nelems (last byte may have extra bits)
				if count > span.nelems {
					count = span.nelems
				}
				total += u64(count) * u64(span.elem_size)
				if span.class_idx == 0 && span.noscan {
					large_noscan += u64(count) * u64(span.elem_size)
				}
			}
		}
	}
	vgc_walk_sum[w * 16] = total
	vgc_walk_sum[w * 16 + 1] = large_noscan
	vgc_walk_sum[w * 16 + 2] = visited
}

// One walker's share of the sweep: the per-span bit work, and the span's
// verdict into vgc_walk_tag[slot]. No list is touched here (the RULE at
// vgc_walk_chunk); vgc_walk_sweep_apply applies the verdicts after the join.
fn vgc_walk_sweep(w int, n int) {
	nb := u32((vgc_heap.nspans + 7) / 8)
	tags := unsafe { &u8(voidptr(vgc_walk_tag)) }
	oq := vgc_oq_on != 0 // https://github.com/cx-home/v/issues/155
	oq_set := vgc_oq_take
	mut visited := u64(0)
	mut kept := u64(0)
	for {
		w1 := C.vgc_atomic_add_u32(&vgc_walk_cursor, vgc_walk_chunk)
		w0 := w1 - vgc_walk_chunk
		if w0 >= nb {
			break
		}
		hi := if w1 < nb { w1 } else { nb }
		for wi in w0 .. hi {
			mut bits := unsafe { vgc_heap.inuse_bits[int(wi)] }
			if vgc_settled_bits != unsafe { nil } {
				bits &= ~unsafe { vgc_settled_bits[int(wi)] } // https://github.com/cx-home/v/issues/124
			}
			if oq {
				bits &= ~unsafe { vgc_oq_bits[int(wi)] }
			}
			mut qset := u8(0)
			for bits != 0 {
				bi := C.vgc_ctz8(bits)
				bits &= bits - 1
				idx := int(wi) * 8 + bi
				span := unsafe { vgc_heap.allspans[idx] }
				if span == unsafe { nil } || !span.in_use {
					continue
				}
				visited++
				tag := vgc_sweep_span_bits(span)
				if tag != vgc_walk_tag_none {
					unsafe {
						tags[idx] = tag
					}
				}
				if oq_set && tag != vgc_walk_tag_recycle && vgc_oq_span(span) {
					b := u64(C.vgc_bits_popcount(span.mark_bits, (span.nelems + 7) / 8)) * u64(span.elem_size)
					unsafe {
						(&VGC_Span(span)).oq_bytes = b
					}
					kept += b
					qset |= u8(1) << bi
				}
			}
			if qset != 0 {
				_ = C.vgc_atomic_fetch_or_u8(unsafe { &vgc_oq_bits[int(wi)] }, qset)
			}
		}
	}
	vgc_walk_sum[w * 16 + 3] = visited
	vgc_walk_sum[w * 16 + 4] = kept
}

// this sweep sets vgc_oq_bits (vgc_do_sweep)
__global vgc_oq_take = false

// vgc_oq_span answers whether a span this sweep has read may be passed by at the next minor
// (vgc_oq_bits): swept (a stamped or in-flight span was not), not a settled one (its own bit), and
// not a large pointer-free one, whose bytes the count also sums apart (vgc_marked_large_noscan).
@[inline]
fn vgc_oq_span(span &VGC_Span) bool {
	return span.sweep_gen != u32(vgc_heap.gc_cycle) && C.vgc_atomic_load_u32(&span.inflight) == 0
		&& span.perm_settled == 0 && span.alloc_bits != unsafe { nil }
		&& span.mark_bits != unsafe { nil } && !(span.class_idx == 0 && span.noscan)
}

// The sweep's serial tail: the verdicts in slot order — the order the serial
// sweep visited the spans — so the pool and the central lists end the cycle
// exactly as a one-thread sweep leaves them. Clears each tag as it goes.
fn vgc_walk_sweep_apply() {
	tags := unsafe { &u8(voidptr(vgc_walk_tag)) }
	ns := vgc_heap.nspans
	mut next := 0
	for next < ns {
		idx := next
		// eight spans without a verdict at once (the table is 8-aligned, 8 bytes over the slots)
		if idx & 7 == 0 && unsafe { *(&u64(voidptr(usize(tags) + usize(idx)))) } == 0 {
			next += 8
			continue
		}
		next++
		t := unsafe { tags[idx] }
		if t == vgc_walk_tag_none {
			continue
		}
		unsafe {
			tags[idx] = vgc_walk_tag_none
		}
		span := unsafe { vgc_heap.allspans[idx] }
		if span == unsafe { nil } || !span.in_use {
			continue
		}
		vgc_sweep_span_apply(span, t)
	}
}

// Run one walk phase: alone when this cycle has one walker (or no pool
// thread exists), else on the pool with the collector as walker 0, joined
// before this returns.
fn vgc_walk_run(phase u32) {
	C.vgc_atomic_store_u32(&vgc_walk_cursor, 0)
	n := vgc_walk_nworkers_cur
	if n <= 1 || vgc_mark_pool_n == 0 {
		vgc_pool_phase_run(phase, 0, 1)
		return
	}
	vgc_pool_run(phase, n)
}

// Conservative root scanning: scan thread stacks and look for pointers into the heap.
// Translated from Go's markroot() / scanblock() - but using conservative scanning
// since V compiles to C and we don't have precise type info at runtime.
fn C.vgc_data_segments(los &usize, his &usize, max_ranges int) int

// vgc_protect_cached_spans stamps every mcache-RESIDENT span's sweep_gen with the
// current gc_cycle so THIS cycle's sweep skips it (residual #4 fix). A span cached in
// a thread's mcache (caches[i].alloc[sc], on_central==0) is referenced only by that
// cache slot AND, for a thread suspended mid-allocation, by a local register/stack
// pointer. A span DESCRIPTOR is vgc_os_alloc'd OUTSIDE the GC arena, so the
// conservative root scan never protects it. An empty (alloc_count==0) cached span
// would otherwise be reclaimed by vgc_sweep_span — the on_central==0 path skips the
// central unlink and calls vgc_put_free_span, which resets nelems/elem_size=0 and pools
// it on free_spans — while it is still in the mcache / held in a suspended owner's
// local. The owner resumes and reads a zeroed-or-torn span (nelems=0) ->
// vgc_span_alloc_obj nil -> vgc_malloc NULL -> caller null-deref (the residual
// concurrent-HTTP segv; register/niltrace-confirmed: nelems=0, in_use=1, on_central=0).
// vgc_fixup_caches nulls the recycled CACHE SLOT post-sweep but cannot fix a local
// pointer held by a thread frozen inside vgc_malloc. Reusing the existing in-flight
// sweep_gen guard is the fix. Excludes exited threads (registered=false) so their spans
// still reclaim, and a span evicted to central (on_central!=0) is no longer reachable
// here so it reclaims next cycle. MUST run under STW, after mark, before sweep, while
// gc_cycle still holds this cycle's value.
fn vgc_protect_cached_spans() {
	// cx-home/v#77: each class's shared span is a cache slot every thread carves
	// from under the class's lock (vgc_cold_alloc).
	for sc in 0 .. 136 {
		s := vgc_heap.central[sc].shared
		if s != unsafe { nil } {
			unsafe {
				vgc_perm_unsettle(s)
				s.sweep_gen = u32(vgc_heap.gc_cycle)
			}
		}
	}
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		if !c.registered {
			continue
		}
		for sc in 0 .. 136 {
			mut s := vgc_cache_span(c, sc)
			if s != unsafe { nil } {
				unsafe {
					vgc_perm_unsettle(s)
					s.sweep_gen = u32(vgc_heap.gc_cycle)
				}
			}
		}
		// #58: protect the TINY-cursor block's owning span too. Once the tiny
		// block's span fills, it is evicted from c.alloc[] to central and the loop
		// above no longer reaches it — yet the cursor still carves from it. The
		// block itself is conservatively rooted (the caches array lives inside the
		// vgc_heap global, which mark_roots scans as a data segment), so it is
		// marked and its span non-empty; this stamp is belt-and-braces against
		// alloc_count drift ever making that span look empty to the recycler.
		if c.tiny != 0 {
			ts := vgc_find_span(voidptr(c.tiny))
			if ts != unsafe { nil } {
				unsafe {
					vgc_perm_unsettle(ts)
					(&VGC_Span(ts)).sweep_gen = u32(vgc_heap.gc_cycle)
				}
			}
		}
	}
}

// vgc_fixup_caches clears every per-thread mcache slot whose cached span was
// recycled by THIS cycle's sweep (the tiny-allocator cursor is KEPT — see the #58
// note inside; dropping it raced signal-frozen mutators mid-carve). The collector
// sweeps ALL spans, including the one a thread currently has cached in
// caches[i].alloc[class]; if sweep finds that span empty it recycles it to the
// free-span pool (in_use=false, bitmaps freed, pages decommitted) while the mcache
// still points at it. Left alone, that stale pointer (a) makes the next alloc
// sub-allocate into freed/decommitted memory, and (b) breaks span reuse —
// vgc_cache_get_span sees alloc_count(0) < nelems(0) == false, mis-treats the pooled
// span as "full", and the allocator creates fresh spans despite a full pool ->
// unbounded arena growth. Nulling the slot makes the thread refill cleanly from
// central / the pool after resume. Spans that survived sweep (still in_use) stay
// cached. MUST be called after vgc_do_sweep and before the world is resumed; it only
// reads span.in_use and writes mcache fields (no central-list surgery -> no
// double-membership, no span-init race).
fn vgc_fixup_caches() {
	for i in 0 .. vgc_heap.ncaches {
		mut c := unsafe { vgc_cache(i) }
		// #58 ROOT CAUSE (workers8 string_clone segfault, lldb-captured): the tiny
		// cursor was UNCONDITIONALLY dropped here. But a mutator can be SIGNAL-
		// FROZEN (darwin/linux async-suspend STW stops threads at arbitrary PCs)
		// inside vgc_malloc_noscan_opts BETWEEN its `cache.tiny != 0` check and the
		// `cache.tiny + off` carve. Zeroing the cursor under it made the resumed
		// thread compute ptr = 0 + off (near-NULL) and hand THAT out as a live
		// buffer -> immediate SIGSEGV on the first write (captured: res.str = 0x8
		// with a healthy 2-byte source key). The drop is also UNNECESSARY: the tiny
		// block is conservatively ROOTED (this caches array lives inside the
		// vgc_heap global, which mark_roots scans as a data segment), so it is
		// marked, survives sweep, and vgc_protect_cached_spans stamps its owning
		// span against recycle. Keep the cursor; drop it ONLY if its span was
		// genuinely recycled this cycle — which the protections above make
		// impossible, so say it LOUDLY if it ever fires.
		if c.tiny != 0 {
			ts := vgc_find_span(voidptr(c.tiny))
			if ts == unsafe { nil } || !ts.in_use {
				C.vgc_say(0x717e, u64(c.tiny)) // TINY cursor span recycled — protection hole
				c.tiny = 0
				c.tiny_offset = 0
			}
		}
		for sc in 0 .. 136 {
			span := vgc_cache_span(c, sc)
			if span != unsafe { nil } && !span.in_use {
				unsafe {
					c.alloc[sc] = 0
				}
			}
		}
	}
}

// cx-home/v#56: a stop-the-world cycle whose mark runs on the pool also takes
// its roots there: each marker scans a slice of every data segment and every
// n-th thread's stack into its own work buffer (the mark drains them, as the
// concurrent termination's re-scan stripes), and the permanent generation's
// re-scan stripes the span table on them. On an http server at c128 these were
// the stop's serial part beside a four-marker mark: data segments ~50 us
// (1.58 MB), stacks ~37 us (27 threads), the permanent re-scan ~50 us. One
// marker, a watched address or the root diagnostics: serial, as before.
fn vgc_roots_plan() int {
	$if vgc_rootdiag ? {
		return 1
	}
	$if vgc_unaligned_audit ? {
		return 1
	}
	n := vgc_mark_nworkers_cur
	if n <= 1 || vgc_mark_pool_n == 0 || vgc_watch_addr != 0 || !vgc_roots_par {
		return 1
	}
	// https://github.com/cx-home/v/issues/125 V1: a small stop's roots stay on the collector. With few
	// threads and a small touched data segment the pool's two dispatches cost more than they split:
	// on the store journal-append row (one allocating thread and a fold worker, 125 KB of touched
	// data, the hot rule's four markers) the data phase read 28 us a collection on the pool and 20 on
	// the collector, the stacks 11 and 7 (VGC_ROOTS_PAR=0 on the same binary). The http server of
	// cx-home/v#56 (27 threads, 1.58 MB) keeps the pool.
	if vgc_data_scan_last <= vgc_roots_small_data && vgc_live_threads() <= vgc_roots_small_threads {
		return 1
	}
	return n
}

// the bytes the last root scan read in the data segments (vgc_mark_roots) and the bounds of a small
// stop (vgc_roots_plan)
__global vgc_data_scan_last = u64(0)
const vgc_roots_small_data = u64(512 * 1024)
const vgc_roots_small_threads = 4

fn vgc_live_threads() int {
	mut n := 0
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		if c.registered && !c.finished {
			n++
		}
	}
	return n
}

fn vgc_roots_data_slice(slot int, n int) {
	for k in 0 .. vgc_nseg {
		lo := vgc_seg_lo[k]
		hi := vgc_seg_hi[k]
		if lo == 0 || hi <= lo {
			continue
		}
		span := hi - lo
		a := if slot == 0 { lo } else { (lo + span * usize(slot) / usize(n)) & ~usize(7) }
		b := if slot == n - 1 { hi } else { (lo + span * usize(slot + 1) / usize(n)) & ~usize(7) }
		if b > a {
			vgc_scan_data_range(a, b, slot)
		}
	}
}

fn vgc_roots_stacks_slice(slot int, n int) {
	mut i := slot
	for i < vgc_heap.ncaches {
		cache := unsafe { vgc_cache(i) }
		if cache.registered && !cache.finished && cache.stack_lo > 0
			&& cache.stack_hi > cache.stack_lo {
			vgc_scan_thread_stack(i, cache.stack_lo, cache.stack_hi, cache.spill_hi, slot)
		}
		i += n
	}
}

fn vgc_mark_roots() {
	// Scan the global / BSS data segments (V __global roots). Without this, an
	// object reachable only through a global (e.g. rand.default_rng) is reclaimed,
	// and a later access — typically a module's at-exit _deinit — dereferences
	// freed memory and SIGSEGVs. Conservative, like the stack scan.
	// cx #973: read the init-time cache — NEVER call into the loader from here.
	// This runs under STW, and the loader lock can be held by a mach-suspended
	// straggler (see the vgc_seg_lo doc above); acquiring it deadlocks the
	// collector. The fallback fires only if a cycle precedes vgc_init.
	if vgc_nseg == 0 {
		vgc_cache_data_segments()
	}
	// https://github.com/cx-home/v/issues/125 V1: a new root scan for the untouched-page gate
	// (vgc_tc_entry_for, vgc_platform.h): its entries' sums are read once a scan
	C.vgc_tc_cycle()
	data_b0 := C.vgc_dsc_get(0)
	nseg := vgc_nseg
	$if vgc_rootdiag ? {
		vgc_rd_begin_cycle()
		vgc_rd_cat = 1
	}
	// Scan the WHOLE data segment, including the collector's own `vgc_heap` struct.
	// It is tempting to skip vgc_heap (it is large and is "just" collector metadata),
	// but doing so intermittently reclaims live data: vgc_heap's per-thread caches
	// hold pointers (the tiny-allocator cursor / the in-flight mcache spans' object
	// memory) that conservatively root objects the stack+register scan does not fully
	// cover during thread create/exit churn. Excluding it removes that protection and
	// G-CHURN fails ~1-in-3 with reclaimed anchor nodes (verified by isolation). So
	// the caches stay scanned; the rest of vgc_heap and the collector's other
	// region-address words do NOT (vgc_scan_data_range, cx-private #1783): an
	// arena's base or a slab's end is also the address of the object carved there,
	// and scanning those words rooted it for the life of the process.
	$if vgc_verify ? {
		// DEBUG: dump the data-segment ranges once so we can check whether a given
		// __global's address is actually covered by the conservative root scan.
		if !vgc_segdump_done {
			vgc_segdump_done = true
			C.vgc_say(0x5e60, u64(nseg)) // SEG count
			for k in 0 .. nseg {
				C.vgc_say(0x5e61, u64(vgc_seg_lo[k])) // SEG lo
				C.vgc_say(0x5e62, u64(vgc_seg_hi[k])) // SEG hi
			}
		}
	}
	if vgc_roots_par_n > 1 {
		// cx-home/v#56: a slice of every data segment per marker (vgc_roots_plan)
		vgc_pool_run(vgc_pool_phase_roots_data, vgc_roots_par_n)
	} else {
		for k in 0 .. nseg {
			if vgc_seg_lo[k] > 0 && vgc_seg_hi[k] > vgc_seg_lo[k] {
				vgc_scan_data_range(vgc_seg_lo[k], vgc_seg_hi[k], 0)
			}
		}
	}
	vgc_data_scan_last = C.vgc_dsc_get(0) - data_b0
	// The per-thread cache slots, to the high-water mark only (cx-home/v#27): the
	// tiny cursor and the in-flight mcache spans are load-bearing roots during
	// thread create/exit churn (see above); the slots live in vgc_os_alloc'd
	// chunks now, outside the data segment, so they are scanned here, chunk by
	// chunk, ncaches records in all — not a fixed 1,024 x 1.5 KB array.
	$if vgc_rootdiag ? {
		vgc_rd_cat = 2
	}
	mut left := vgc_heap.ncaches
	for ci in 0 .. C.vgc_ncache_chunks() {
		if left <= 0 {
			break
		}
		n := if left < vgc_cache_chunk_slots { left } else { vgc_cache_chunk_slots }
		base := usize(C.vgc_cache_chunk(ci))
		vgc_scan_cache_slots(base, n, true)
		left -= n
	}
	// The suspend records are NOT scanned as a range (cx-home/cx-platform-store#74):
	// the registers a thread was suspended with in THIS cycle are shaded precisely
	// in vgc_scan_suspended_roots (vgc_thread_regs: regs[0..nregs] of the records
	// acked this cycle), a cooperative parker's in its self-spilled range, and a
	// safe-region thread's in its safe_regs. A whole-range scan of the records
	// added only stale register files: those of threads not suspended this cycle,
	// of threads that have exited (a store seal thread's record held one put-docs
	// batch, ~0.8 MB, through every later cycle), and the words past nregs.
	// vgc_exited_thread_regs_test.v.
	vgc_ph[3] = C.vgc_now_ns()
	vgc_phi[3] = vgc_instr_now()

	// Scan each registered thread's stack (cx-home/v#56: every n-th one per
	// marker, vgc_roots_plan)
	mut nstk := vgc_heap.ncaches
	vgc_srl_begin(if vgc_roots_par_n > 1 { vgc_roots_par_n } else { 1 }) // cx-home/v#130
	if vgc_roots_par_n > 1 {
		vgc_pool_run(vgc_pool_phase_roots_stacks, vgc_roots_par_n)
		nstk = 0
	}
	for i in 0 .. nstk {
		cache := unsafe { vgc_cache(i) }
		// store#99: a finished thread (vgc_thread_finish) has no roots left
		if !cache.registered || cache.finished {
			continue
		}
		if cache.stack_lo > 0 && cache.stack_hi > 0 && cache.stack_hi > cache.stack_lo {
			$if vgc_rootdiag ? {
				vgc_rd_cat = u32(10 + i)
				vgc_rd_base = cache.stack_hi
				vgc_rd_own = i == C.vgc_get_cache_idx()
			}
			$if vgc_unaligned_audit ? {
				vgc_ua_thread = u32(i)
				vgc_ua_base = cache.stack_hi
				vgc_ua_own = i == C.vgc_get_cache_idx()
			}
			vgc_scan_thread_stack(i, cache.stack_lo, cache.stack_hi, cache.spill_hi, 0)
			$if vgc_rootdiag ? {
				vgc_rd_cat = 0
				vgc_rd_base = 0
				vgc_rd_own = false
			}
			// DIAGNOSTIC (root-scan-miss localizer): does THIS thread's stack hold
			// a pointer to the watched object? Bounded to the stack ranges only.
			if vgc_watch_addr != 0 {
				vgc_watch_scan_range(cache.stack_lo, cache.stack_hi, i)
			}
		}
	}
	// cx-home/v#130: every stack range went through vgc_scan_stack_words —
	// under the aligned-word scan only
	$if vgc_unaligned_audit ? {
	} $else {
		$if vgc_byte_stack_scan ? {
		} $else {
			$if vgc_rootdiag ? {
			} $else {
				vgc_srl_ready = true
			}
		}
	}

	vgc_ph[4] = C.vgc_now_ns()
	vgc_phi[4] = vgc_instr_now()

	// Shade pinned objects — cgo-safe explicit roots (see vgc_pin). A live object
	// reachable only from non-GC (FFI/C) memory is invisible to the precise scan
	// above; pinning makes it a root so it (and its transitive referents) survive.
	// Lock-free read under STW: frozen mutators cannot mutate the set, and unpin's
	// publish-before-shrink keeps every live pin visible (see vgc_pin/vgc_unpin).
	np := vgc_npins
	for k in 0 .. np {
		vgc_shade(usize(unsafe { vgc_pins[k] }), 0)
	}
	$if vgc_rootdiag ? {
		vgc_rd_cat = 0
	}
}

// vgc_scan_data_range scans a data-segment range as vgc_scan_range does, minus
// the collector's own bookkeeping words: every field of vgc_heap except the
// per-thread caches, plus the vgc_arena_lo and vgc_workbuf_cur/_end globals.
// Those words hold region addresses and counters, never object references: the
// arena table holds each arena's base, span_meta_cur/_end and the workbuf
// cursor/end hold the ends of mmapped slabs, and the central and free-span lists
// hold span DESCRIPTORS (bump-slab memory outside the arenas). But a region's
// base, or the end of a slab mmapped directly below an arena, is also the
// address of the first object carved in that arena, so scanning them rooted that
// object and everything it reaches for the life of the process. The first such
// root found was the arena table: once the VGCG-1 grow gate moved one carve,
// the streaming bench's finished 24 MB result landed at the second arena's base
// and was marked in every later cycle (cx-private #1783;
// bench/parallel-alloc/vgc_arena_base_root_test.v). The second reader then found
// span_meta_end (vgc_metadata_roots_test.v). vgc_arena_hi is not excluded
// because vgc_shade already refuses addresses at or above it. The caches stay
// scanned: their tiny cursor and in-flight spans are load-bearing roots during
// thread create/exit churn (see vgc_mark_roots).
fn vgc_scan_data_range(lo usize, hi usize, worker int) {
	// cx-home/v#27: the caches no longer sit inside vgc_heap (chunks, scanned to
	// the high-water mark by vgc_mark_roots), so the whole struct is excluded.
	heap_lo := usize(voidptr(&vgc_heap))
	heap_hi := heap_lo + usize(sizeof(VGC_Heap))
	w := usize(sizeof(usize))
	// cx-home/v#15: the permanent range's bounds and the barrier gate's base are
	// span addresses too — vgc_perm_hi is the END of the highest permanent span,
	// which is the base of whatever span follows it, and vgc_perm_lo / vgc_wb_lo
	// the base of the lowest, whose first slot may hold a young object: scanned,
	// they rooted that object for the life of the process (a dropped 1.9 MB
	// array and the 7.5 MB of strings it held, permanent/perm_transient.v)
	// cx-home/cx-core-code#278: slots 14 to 17 are the vnoscan sections' ranges
	// in each image — the pointer-free consts and globals (vgc_noscan_lo doc).
	mut ex_los := [heap_lo, usize(voidptr(&vgc_arena_lo)), usize(voidptr(&vgc_workbuf_cur)),
		usize(voidptr(&vgc_workbuf_end)), usize(voidptr(&vgc_perm_lo)), usize(voidptr(&vgc_perm_hi)),
		usize(voidptr(&vgc_wb_lo)), 0, 0, 0, 0, 0, 0, 0, vgc_noscan_lo[0], vgc_noscan_lo[1],
		vgc_noscan_lo[2], vgc_noscan_lo[3]]!
	mut ex_his := [heap_hi, usize(voidptr(&vgc_arena_lo)) + w, usize(voidptr(&vgc_workbuf_cur)) + w,
		usize(voidptr(&vgc_workbuf_end)) + w, usize(voidptr(&vgc_perm_lo)) + w,

			usize(voidptr(&vgc_perm_hi)) + w, usize(voidptr(&vgc_wb_lo)) + w, 0, 0, 0, 0, 0, 0,
		0, vgc_noscan_hi[0], vgc_noscan_hi[1], vgc_noscan_hi[2], vgc_noscan_hi[3]]!
	// cx-home/v#15: the collector's own static tables (vgc_static_tables doc,
	// vgc_platform.h): the arena address maps, the chunk tables and the
	// touched-page cache, the chunk card tables (lever 10) — VGC_STATIC_TABLES
	// (7) of them, from slot 7.
	C.vgc_static_tables(&ex_los[7], &ex_his[7])
	// The collector's own clocks, CPU times and bit summaries are integers, not
	// references, and nothing else stores into them: scanned, a value that falls
	// inside the arenas roots whatever it points at. vgc_gc_cpu_t0 (cx-home/v#42)
	// holds the collecting thread's CPU time in ns, ~4.3-8.6e9 after 4-8 s of
	// work = 0x1_0000_0000-0x2_0000_0000, where the macOS arenas sit: on the
	// streaming bench (code_streaming_throughput_bench) it held an interior
	// address of a dead 100 MiB corpus copy at gc 43, so that cycle marked
	// 200 MB for 100, the goal went to 600 MB three cycles later and a seventh
	// arena was carved: peak RSS 513 -> 613 MB, the loop's perf-pair red on
	// ffc9f039f (VGC_ROOTDIAG named the word; cx-home/v#45). Monotonic ns since boot (a CI
	// VM minutes old: 1e11-1e12) and the pool's bit summaries alias the same way.
	// cx-home/v#15 lever 5: the #58 scanned-window shadow (vgc_spchk_*, 32 KB):
	// stack bounds, cycle numbers and parked flags, written only under
	// -d vgc_spcheck, never a reference.
	spchk_len := usize(vgc_spchk_slots) * w
	own_los := [usize(voidptr(&vgc_spchk_lo[0])), usize(voidptr(&vgc_spchk_hi[0])),
		usize(voidptr(&vgc_spchk_cyc[0])), usize(voidptr(&vgc_spchk_parked[0])),
		usize(voidptr(&vgc_ph[0])), usize(voidptr(&vgc_walk_sum[0])),
		usize(voidptr(&vgc_pool_hot_bits[0])), usize(voidptr(&vgc_pool_cold_bits[0])),
		usize(voidptr(&vgc_gc_t0)), usize(voidptr(&vgc_gc_last_end)), usize(voidptr(&vgc_gc_cpu_t0)),
		usize(voidptr(&vgc_gc_wait_cpu)), usize(voidptr(&vgc_gate_last_pause)),
		usize(voidptr(&vgc_gate_last_interval)), usize(voidptr(&vgc_stw_last_pause_ns)),
		usize(voidptr(&vgc_perm_rescan_ns)), usize(voidptr(&vgc_root_last_ns)),
		usize(voidptr(&vgc_mark_last_ns)), usize(voidptr(&vgc_mark_last_work_ns)),
		usize(voidptr(&vgc_ph_swalk_ns)), usize(voidptr(&vgc_ph_sapply_ns)),
		usize(voidptr(&vgc_envchk_last)), usize(voidptr(&vgc_cm_pause_ns)),
		usize(voidptr(&vgc_cm_stop1_ns)), usize(voidptr(&vgc_cm_middle_ns)),
		usize(voidptr(&vgc_cm_stop2_ns)), usize(voidptr(&vgc_cm_rescan_ns)),
		usize(voidptr(&vgc_perm_slab_cur)), usize(voidptr(&vgc_perm_slab_end)),
		usize(voidptr(&vgc_pool_kind_tally[0])), usize(voidptr(&vgc_pool_kind_bits[0])),
		usize(voidptr(&vgc_pool_kind_head[0])), usize(voidptr(&vgc_pool_kind_tail[0])),
		usize(voidptr(&vgc_large_demand[0])), usize(voidptr(&vgc_large_block_demand[0])),
		usize(voidptr(&vgc_large_block_bits[0])), usize(voidptr(&vgc_large_seen_bits[0])),
		usize(voidptr(&vgc_own_cand[0])), usize(voidptr(&vgc_own_tally[0])),
		usize(voidptr(&vgc_rescan_sum[0])), usize(voidptr(&vgc_mark_objs[0])),
		usize(voidptr(&vgc_mtr_w[0])), usize(voidptr(&vgc_mtr_rs[0])),
		usize(voidptr(&vgc_mtr_ptr[0])), usize(voidptr(&vgc_mtr_defer[0])),
		usize(voidptr(&vgc_cmv_watch_lo)), usize(voidptr(&vgc_cmv_watch_hi)),
		usize(voidptr(&vgc_perm_len)), usize(voidptr(&vgc_wb_len)),
		usize(voidptr(&vgc_mtr_promo[0]))]!
	// cx-home/cx-core-code#278: the perm-bits slab's cursor and end (vgc_perm_bits_alloc)
	// are addresses of the collector's own vgc_os_alloc'd chunk, never references
	// into the heap — and the end is also the address of whatever the arena
	// carves next to that chunk: scanned, it rooted cx's prof-052 dropped 2.4 MB
	// array buffer (vgc_slab_word_selftest)
	// https://github.com/cx-home/v/issues/124 (DESIGN-402 slice 1 item 2): the pool's
	// per-kind lists and tallies, the large-demand tallies and bits, the owner-stash
	// candidates and tallies, and the markers' meters. Integers, or addresses of span
	// descriptors (vgc_alloc_span_meta's vgc_os_alloc'd slabs, outside every arena):
	// no word of them is ever a reference to a heap object, and only the collector
	// and the allocator write them. They were ~200 KB of the ~220 KB a cycle scanned
	// on a 2 MB heap (340k of the scan's instructions at -O2; 74k without them).
	// https://github.com/cx-home/v/issues/132: vgc_mtr_defer, the deferred pass's
	// count and byte tally (cx-core-code#392 M0), zeroed only by the VGC_GCTRACE=2
	// line, so past 4.3 GB the bytes lie in the macOS arenas and the word rooted
	// whatever slot it named; the pass adds to it between a concurrent cycle's
	// stop-2 root scan and -d vgc_cm_verify's, which counted that slot as missed:
	// 28 of 28 misses (0x1910) in four cx tests. vgc_cmv_watch_lo / _hi, the
	// verifier's watch, hold a missed span's bounds — the base is its first
	// object's address, which they rooted in every later cycle
	// (vgc_meter_word_selftest).
	// https://github.com/cx-home/v/issues/134 V2: vgc_mtr_promo, the promotion
	// scan's count and byte tally, is vgc_mtr_defer's kind (zeroed only by the
	// VGC_GCTRACE=2 line, added to between a cycle's root scan and the verifier's).
	// https://github.com/cx-home/v/issues/132 (the third cause): vgc_perm_len,
	// the permanent range's length hi - lo, and vgc_wb_len, the gate's copy of
	// it. With permanent spans in a low arena and in the high ones the length
	// is a value inside the high arenas' addresses, so the two words rooted
	// whatever object lay there; a deferred promotion widens the range between
	// a cycle's root scan and the verifier's, which then counted that object
	// as missed (one edge from a data word). vgc_perm_lo, vgc_perm_hi and
	// vgc_wb_lo are in the first list above.
	own_lens := [spchk_len, spchk_len, spchk_len, spchk_len, usize(8) * w,
		usize(vgc_walk_sum_len) * w, usize(129) * w, usize(129) * w, w, w, w, w, w, w, w, w, w,
		w, w, w, w, w, w, w, w, w, w, w, w, usize(sizeof(vgc_pool_kind_tally)),
		usize(sizeof(vgc_pool_kind_bits)), usize(sizeof(vgc_pool_kind_head)),
		usize(sizeof(vgc_pool_kind_tail)), usize(sizeof(vgc_large_demand)),
		usize(sizeof(vgc_large_block_demand)), usize(sizeof(vgc_large_block_bits)),
		usize(sizeof(vgc_large_seen_bits)), usize(vgc_own_cap) * w, usize(vgc_own_slots) * 8,
		usize(sizeof(vgc_rescan_sum)), usize(sizeof(vgc_mark_objs)), usize(sizeof(vgc_mtr_w)),
		usize(sizeof(vgc_mtr_rs)), usize(sizeof(vgc_mtr_ptr)), usize(sizeof(vgc_mtr_defer)), w,
		w, w, w, usize(sizeof(vgc_mtr_promo))]!
	mut cur := lo
	for cur < hi {
		// the excluded range that starts first among those ending past cur
		mut ex_lo := hi
		mut ex_hi := hi
		for k in 0 .. ex_los.len {
			if ex_his[k] > cur && ex_los[k] < ex_lo {
				ex_lo = ex_los[k]
				ex_hi = ex_his[k]
			}
		}
		for k in 0 .. own_los.len {
			if own_los[k] + own_lens[k] > cur && own_los[k] < ex_lo {
				ex_lo = own_los[k]
				ex_hi = own_los[k] + own_lens[k]
			}
		}
		if ex_lo > cur {
			vgc_scan_touched(cur, if ex_lo < hi { ex_lo } else { hi }, worker)
		}
		if ex_hi <= cur {
			break
		}
		cur = ex_hi
	}
}

// vgc_scan_touched scans the pages of a data-segment range the process has
// touched since exec (cx-home/v#15; vgc_touched_ranges doc, vgc_platform.h): a
// never-written zero-fill page holds no reference, and reading it faulted a
// zeroed page in, so the scan kept the whole data segment resident and spent
// about half its time on zero pages. Off darwin (or on any mincore failure)
// the range is scanned whole, as before.
fn C.vgc_dsc_add(b u64)
fn C.vgc_tc_cycle()
fn C.vgc_tc_init()
fn C.vgc_dsc_get(k int) u64
fn C.vgc_dsc_reset()
fn C.vgc_dsc_addk(k int, b u64)

fn vgc_scan_touched(lo usize, hi usize, w int) {
	mut los := [usize(0), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
		0, 0, 0, 0, 0, 0, 0, 0]!
	mut his := [usize(0), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
		0, 0, 0, 0, 0, 0, 0, 0]!
	n := C.vgc_touched_ranges(lo, hi, &los[0], &his[0], 32)
	for k in 0 .. n {
		vgc_scan_data_words(los[k], his[k], w)
		C.vgc_dsc_add(u64(his[k] - los[k]))
	}
}

// vgc_scan_cache_slots scans `n` cache records at `base` as roots, without the
// stack words of each record: stack_base, stack_lo, stack_hi, spill_hi, the two
// stack limits and thread_id (https://github.com/cx-home/v/issues/148). They are
// bounds and an OS thread id, never references, and a stack's end is the address
// of whatever is mapped above it. On Linux the kernel lays a thread's stack
// directly below the lowest arena, so the slot of a thread that had exited kept
// `stack_base` = vgc_arena_lo (unregistering clears stack_lo, stack_hi and
// spill_hi only) and rooted the arena's first object for the life of the
// process: vgc_metadata_roots_test's dropped 245 MB list stayed marked in 30 of
// 80 runs on Linux arm64 with 4 KB pages. Nor does it scan what follows
// safe_regs (live_delta to the record's end): byte counts, flags, cycle numbers,
// the span pool (descriptors, outside the heap) and `cold`, two bits a size
// class. None is a reference, and a count can equal a heap address: the `cold`
// bytes 11 22 00 20 01 read as 0x120002211, inside a dropped 24 MB list, which
// stayed marked for as long as those counts stood (vgc_cache_word_selftest).
// The tiny cursor, the span ids and safe_regs stay scanned (the load-bearing
// roots, vgc_mark_roots). `words` =
// vgc_scan_data_words (the root scan), else vgc_scan_range (the blame pass).
fn vgc_scan_cache_slots(base usize, n int, words bool) {
	rec := usize(sizeof(VGC_Cache))
	skip_lo := usize(__offsetof(VGC_Cache, stack_base))
	skip_hi := usize(__offsetof(VGC_Cache, stopped))
	end := usize(__offsetof(VGC_Cache, live_delta))
	for i in 0 .. n {
		r := base + usize(i) * rec
		if words {
			vgc_scan_data_words(r, r + skip_lo, 0)
			vgc_scan_data_words(r + skip_hi, r + end, 0)
		} else {
			vgc_scan_range(r, r + skip_lo, 0)
			vgc_scan_range(r + skip_hi, r + end, 0)
		}
	}
}

// https://github.com/cx-home/v/issues/125 V1: vgc_scan_data_words scans a root range (the data
// segments' touched pages, the per-thread cache records) as vgc_scan_range does, but reads the words
// in C (vgc_word_candidates, vgc_platform.h): eight aligned words a pass, one unsigned compare each
// against the arenas' bounds and the closure range — vgc_shade's own first two tests — and only the
// words that pass are shaded. On the store journal-append row the touched data was 125 KB of mostly
// small integers and addresses outside the heap: shading every non-zero word cost 14 us a collection.
// The mark's object scans keep vgc_scan_range.
fn vgc_scan_data_words(lo usize, hi usize, w int) {
	$if vgc_rootdiag ? {
		vgc_scan_range(lo, hi, w)
		return
	}
	mut hits := [64]usize{}
	mut addr := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	for addr + sizeof(usize) <= hi {
		mut next := hi
		n := C.vgc_word_candidates(addr, hi, vgc_arena_lo, vgc_arena_hi, vgc_closure_lo, vgc_closure_lo +
			vgc_closure_len, &hits[0], 64, &next)
		for k in 0 .. n {
			vgc_shade(C.vgc_load_word(hits[k]), w)
		}
		addr = next
	}
}

fn C.vgc_word_candidates(a usize, hi usize, alo usize, ahi usize, blo usize, bhi usize, out &usize, cap int, next &usize) int

// Scan a memory range conservatively, looking for pointers into the GC heap.
// Each word-aligned value that looks like a heap pointer is treated as a root
// (a thread stack is scanned at every byte offset: vgc_scan_stack_range).
// Translated from Go's scanblock() with conservative pointer finding.
// `w` is the marker's slot (0 = the collector; cx-home/v#16): the work buffer
// a newly greyed object is pushed to.
fn vgc_scan_range(lo usize, hi usize, w int) {
	// Align to word boundaries
	start := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	mut addr := start
	for addr + sizeof(usize) <= hi {
		val := C.vgc_load_word(addr)
		if val != 0 {
			$if vgc_rootdiag ? {
				if vgc_rd_cat != 0 {
					vgc_rd_shade_root(addr, val, w)
				} else {
					vgc_shade(val, w)
				}
			} $else {
				vgc_shade(val, w)
			}
		}
		addr += sizeof(usize)
	}
}

// vgc_scan_stack_range scans a thread's stack as vgc_scan_range does, but at
// every byte offset, not only at word-aligned ones (cx-home/v#60). An optimized
// build can keep the only reference to a live object at an unaligned stack
// offset: the option unwrap copies T through an untyped `byte data[sizeof(T)]`,
// and clang spilled a ?cx.Node's bytes 1..23, which put its element pointer at
// sp+0x407 (cx-platform-fabric#10). Heap objects and the data segment keep the
// aligned scan: their pointer fields are typed, so the compiler aligns them.
// A value outside the arena bounds is dropped before the shade, as vgc_shade's
// first check would drop it. cx-home/v#56 lever 16: the byte loop is
// vgc_stack_candidates (vgc_platform.h), a C function the PGO profile neither
// instruments nor reads, which hands back up to 64 offsets whose word lies in
// the arena bounds a call; each is read again (memcpy, an unaligned load) and
// shaded here in address order, as the byte loop shaded them.
fn vgc_scan_stack_range(lo usize, hi usize, w int) {
	mut hits := [64]usize{}
	mut addr := lo
	for addr + sizeof(usize) <= hi {
		mut next := hi
		// cx-home/v#105 R5: one pass reads the closure range too; vgc_shade turns a closure word
		// into its context
		n := C.vgc_stack_candidates2(addr, hi, vgc_arena_lo, vgc_arena_hi, vgc_closure_lo,
			vgc_closure_lo + vgc_closure_len, &hits[0], 64, &next)
		for k in 0 .. n {
			at := hits[k]
			val := C.vgc_load_word_u(at) // cx-home/v#92: unchecked by ASan
			$if vgc_unaligned_audit ? {
				// cx-home/v#74 (c): an unaligned word waits for the aligned mark
				if vgc_ua_defer && (at & (sizeof(usize) - 1)) != 0 && vgc_ua_push(at, val) {
					continue
				}
			}
			$if vgc_rootdiag ? {
				if vgc_rd_cat != 0 {
					vgc_rd_shade_root(at, val, w)
				} else {
					vgc_shade(val, w)
				}
			} $else {
				vgc_shade(val, w)
			}
		}
		addr = next
	}
}

// cx-home/v#92: ASan's fake stack. With detect_stack_use_after_return on, an
// instrumented function's escaping locals live in a fake-stack frame off the
// machine stack, and the machine stack (or a register) holds only the frame's
// address. vgc_asan_scan_fake reads [lo, hi) of thread idx's stack and scans
// every live fake frame a word of it lands in; vgc_asan_follow scans one such
// frame and the frames its words land in, up to vgc_asan_depth deep. Only an
// ASan build calls them (vgc_asan_on), and only a frame of the thread's own
// fake stack counts (vgc_asan_fake_frame).
const vgc_asan_depth = 8

fn vgc_asan_scan_fake(idx int, lo usize, hi usize, w int) {
	mut addr := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	mut last := usize(0)
	for addr + sizeof(usize) <= hi {
		val := C.vgc_load_word(addr)
		addr += sizeof(usize)
		if val == 0 || val == last {
			continue
		}
		if vgc_asan_follow(idx, val, w, 0) {
			last = val
		}
	}
}

fn vgc_asan_follow(idx int, val usize, w int, depth int) bool {
	mut beg := usize(0)
	mut end := usize(0)
	if C.vgc_asan_fake_frame(idx, val, &beg, &end) == 0 {
		return false
	}
	mut a := (beg + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	for a + sizeof(usize) <= end {
		v := C.vgc_load_word(a)
		a += sizeof(usize)
		if v == 0 {
			continue
		}
		vgc_shade(v, w)
		if depth < vgc_asan_depth && (v < beg || v >= end) {
			vgc_asan_follow(idx, v, w, depth + 1)
		}
	}
	return true
}

// https://github.com/cx-home/v/issues/130: the stack-reference log. The root
// scan reads every word of every thread's stack; three later steps of a stop
// used to read them all again (vgc_stack_refs_walk: the deferred promotion's
// check at every full cycle, a promotion's exclusion, the young regime's
// note), which on a deep stack cost more than the root scan itself (16,000
// levels of a cx recursion: 8.35 M words, 198 M instructions for the scan and
// 264 M for the second walk). Those steps act only on a word that names a
// slot of a span in use, and a deep stack holds few distinct ones (81
// there), so the root scan logs each such word once and the steps read the
// log.
//   - one log a root-scan marker slot (the stack scan runs on several
//     markers, vgc_roots_stacks_slice); a 1,024-entry table of the values
//     last seen, two a bucket, drops repeats (a repeat that slips through
//     is harmless: the steps are idempotent a word);
//   - vgc_mark_roots empties the logs before it scans the stacks and marks
//     them ready after; a stop's end, and a concurrent cycle's first stop,
//     mark them not ready, so a step only ever reads the log its own stop's
//     root scan built over the ranges the step itself would walk;
//   - a slot whose stacks hold more distinct such words than the log
//     (vgc_srl_cap) overflows, and the steps walk the stacks as before; so do
//     the builds whose stack scan is not the aligned-word scan (rootdiag, the
//     unaligned audit, the byte scan).
// -d vgc_cm_verify runs both and counts what the walk still finds
// (vgc_stack_refs_missed, 0x1930).
const vgc_srl_tab_n = 1024
const vgc_srl_cap = u32(16384)

struct VGC_StackRefLog {
mut:
	tab   &usize = unsafe { nil } // the values last seen, two a bucket
	words &usize = unsafe { nil }
	n     u32
	over  bool
	dirty bool // the table was written since it was last cleared
}

__global vgc_srl = [vgc_max_markers]VGC_StackRefLog{}
__global vgc_srl_ready = false
__global vgc_srl_slots = 0 // the slots the last root scan used
__global vgc_srl_over_any = false // a scan ran on a slot past vgc_srl_slots: its words are in no log
__global vgc_srl_off = false // VGC_STACK_REFS_LOG=0: the steps walk the stacks
__global vgc_srl_read_last = u64(0) // words the last step read for the stack ranges
__global vgc_srl_logged_last = u64(0) // words the last ready log held
__global vgc_srl_fallbacks = u64(0) // steps that walked the stacks
__global vgc_srl_missed = u64(0) // -d vgc_cm_verify: what a walk found past the log
__global vgc_srl_safe_diff = u64(0) // the same on a GC-safe thread's range (it runs on)
// VGC_VERIFY_FATAL=1 (-d vgc_cm_verify builds): a miss the verifier counts —
// 0x1910, an object the cycle's mark did not reach; 0x1930, a stack word the
// log did not give — aborts, so a test suite run under the verifier fails the
// test whose output it would not show.
__global vgc_verify_fatal = false

// vgc_stack_refs_read_last: the words the last stack-reference step (the
// deferred check, a promotion's exclusion, the young note) read for the
// threads' stack ranges — the log's entries, or every stack word when it
// walked. vgc_stack_refs_logged_last: the entries of the log it read.
// vgc_stack_refs_fallbacks: the steps that walked the stacks since the start.
// vgc_stack_refs_missed: -d vgc_cm_verify, what the walk found that the log
// had not given (0 in a sound build).
@[markused]
pub fn vgc_stack_refs_read_last() u64 {
	return vgc_srl_read_last
}

@[markused]
pub fn vgc_stack_refs_logged_last() u64 {
	return vgc_srl_logged_last
}

@[markused]
pub fn vgc_stack_refs_fallbacks() u64 {
	return vgc_srl_fallbacks
}

@[markused]
pub fn vgc_stack_refs_missed() u64 {
	return vgc_srl_missed
}

// vgc_srl_begin (STW, vgc_mark_roots before the stacks): empties the logs of
// the n slots this scan uses. A slot's buffers are taken at its first logged
// word (vgc_srl_slot_init), and its table is cleared only if the last scan
// wrote it, so a slot that logs nothing costs nothing.
fn vgc_srl_begin(n int) {
	vgc_srl_ready = false
	vgc_srl_slots = n
	vgc_srl_over_any = false
	for w in 0 .. n {
		mut l := unsafe { &vgc_srl[w] }
		if l.dirty {
			unsafe { C.memset(l.tab, 0, usize(vgc_srl_tab_n) * sizeof(usize)) }
			l.dirty = false
		}
		l.n = 0
		l.over = false
	}
}

// vgc_srl_slot_init: the slot's table and log, one region from the OS (not
// scanned as a root: the words in it are stale after the stop). False when
// the OS refuses: the slot overflows and the steps walk the stacks.
@[noinline]
fn vgc_srl_slot_init(w int) bool {
	mut l := unsafe { &vgc_srl[w] }
	tb := usize(vgc_srl_tab_n) * sizeof(usize)
	m := C.vgc_os_alloc(tb + usize(vgc_srl_cap) * sizeof(usize))
	if m == unsafe { nil } {
		l.over = true
		return false
	}
	l.tab = unsafe { &usize(m) }
	l.words = unsafe { &usize(voidptr(usize(m) + tb)) }
	return true
}

// vgc_srl_usable: the steps may read the logs (the last root scan of this stop
// filled them and none overflowed)
fn vgc_srl_usable() bool {
	if !vgc_srl_ready || vgc_srl_off || vgc_srl_over_any {
		return false
	}
	for w in 0 .. vgc_srl_slots {
		if unsafe { vgc_srl[w].over } {
			return false
		}
	}
	return true
}

// vgc_scan_stack_words is vgc_scan_range for a thread's stack range under the
// aligned-word scan, and logs each word that names a slot of a span in use
// once (above). A word outside the arena bounds and the closure range is
// dropped here, as vgc_shade's first two tests would drop it, without the
// call: on a deep cx stack that is five words in six of the non-zero ones.
fn vgc_scan_stack_words(lo usize, hi usize, w int) {
	$if vgc_rootdiag ? {
		vgc_scan_range(lo, hi, w)
		return
	}
	if w < 0 || w >= vgc_srl_slots {
		// a slot vgc_srl_begin did not empty (none today): the steps walk
		vgc_srl_over_any = true
		vgc_scan_range(lo, hi, w)
		return
	}
	mut l := unsafe { &vgc_srl[w] }
	if l.over {
		vgc_scan_range(lo, hi, w)
		return
	}
	alo := vgc_arena_lo
	alen := vgc_arena_hi - vgc_arena_lo
	clo := vgc_closure_lo
	clen := vgc_closure_len
	mut n := l.n
	mut addr := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	for addr + sizeof(usize) <= hi {
		val := C.vgc_load_word(addr)
		addr += sizeof(usize)
		if val == 0 {
			continue
		}
		if val - alo < alen {
			if l.tab == unsafe { nil } && !l.over {
				vgc_srl_slot_init(w)
			}
			if l.tab != unsafe { nil } {
				// two entries a bucket: two values that alternate down the
				// stack do not push each other out
				h := (((val >> 4) ^ (val >> 14)) & usize(vgc_srl_tab_n / 2 - 1)) << 1
				t0 := unsafe { l.tab[h] }
				if t0 != val && unsafe { l.tab[h + 1] } != val {
					unsafe {
						l.tab[h + 1] = t0
						l.tab[h] = val
					}
					if !l.dirty {
						l.dirty = true
					}
					// a word that names no slot of a span in use does nothing
					// in any of the steps (each one's first test): not logged.
					// The arena bounds can span a thread's stack, and then
					// every saved frame pointer of a deep recursion is such a
					// word.
					sp := vgc_find_span(voidptr(val))
					if sp == unsafe { nil } || !sp.in_use || sp.elem_size == 0 || val < sp.base {
						// not logged
					} else if n < vgc_srl_cap {
						unsafe {
							l.words[n] = val
						}
						n++
					} else {
						l.over = true
					}
				}
			}
			vgc_shade(val, w)
		} else if val - clo < clen {
			vgc_shade(val, w)
		}
	}
	l.n = n
}

// vgc_scan_thread_stack scans a registered thread's [lo, hi) stack range. The
// bottom of it, up to spill_hi, is the jmp_buf of callee-saved registers the
// spill trampoline (vgc_run_gc_spilled, vgc_park_spill) put there and that
// trampoline's own words: every word in it is aligned, so it is scanned at
// aligned words only; the frames above keep the byte-offset scan (cx-home/v#60).
// The byte scan over the jmp_buf built a root from two adjacent spilled words
// (cx-home/v#66): the high half of clang's 0x28F5C28F5C28F5C3 (`/ 100`) and the
// low half of a register holding 1 read at a 4-byte offset as 0x1_28f5c28f, an
// interior address of a dropped 240 MB list, which vgc_metadata_roots_test kept
// marked at -O2. spill_hi 0 (a range another path set) scans the range as before.
fn vgc_scan_thread_stack(idx int, lo usize, hi usize, spill_hi usize, w int) {
	if C.vgc_asan_on() != 0 {
		vgc_asan_scan_fake(idx, lo, hi, w)
	}
	$if vgc_unaligned_audit ? {
		// cx-home/v#74 piece 4: the audit of the shadow build reads the byte
		// scan, so its unaligned words are counted (real / only), not dropped
	} $else {
		$if vgc_byte_stack_scan ? {
			// the scan of cx-home/v#60: every byte offset (below)
		} $else {
			// cx-home/v#74 (a), the default since piece 6: the reference-carrying
			// aggregates escape at their declaration (cgen, vgc_shadow.v), so clang
			// keeps them whole in aligned stack slots; the machine stack is read
			// at aligned words only. cx-home/v#130: and logged (vgc_srl)
			vgc_scan_stack_words(lo, hi, w)
			return
		}
	}
	if spill_hi > lo && spill_hi <= hi {
		vgc_scan_range(lo, spill_hi, w)
		vgc_scan_stack_range(spill_hi, hi, w)
	} else {
		vgc_scan_stack_range(lo, hi, w)
	}
}

// Shade marks an object grey (discovered but not yet scanned).
// Translated from Go's shade() in mgcmark.go.
fn vgc_shade(word usize, w int) {
	mut addr := word
	// cx-home/v#105: a closure slot keeps its context. Checked first: the closure
	// range may lie between two arenas, inside [vgc_arena_lo, vgc_arena_hi).
	// The context takes the slot's place here (vgc_closure_ctx_of never answers
	// another slot). It is not a call of vgc_shade on itself: clang inlines no
	// recursive function, so whether the marking loops held this body hung on an
	// earlier pass turning that call into a loop, which moved with the profile —
	// `cx fmt` took 57 G instructions from one profile-guided build and 102 G
	// from another (https://github.com/cx-home/cx-core-code/issues/464).
	if addr - vgc_closure_lo < vgc_closure_len {
		addr = vgc_closure_ctx_of(addr)
		if addr == 0 {
			return
		}
	}
	if addr < vgc_arena_lo || addr >= vgc_arena_hi {
		return
	}
	span := vgc_find_span(voidptr(addr))
	$if vgc_cm_verify ? {
		if vgc_bl_on != 0 {
			vgc_bl_hit(addr, span)
			return
		}
		if vgc_cmv_watch_hi != 0 && addr >= vgc_cmv_watch_lo && addr < vgc_cmv_watch_hi {
			C.vgc_say(0x1915, u64(addr))
			if span == unsafe { nil } {
				C.vgc_say(0x1916, u64(0x100) | u64(vgc_cmv_in_verify) << 5)
			} else {
				oi := u32((addr - span.base) / usize(span.elem_size))
				mut st := u64(0)
				if span.in_use {
					st |= 1
				}
				if span.alloc_bits != unsafe { nil } && oi < span.nelems
					&& C.vgc_bitmap_get(span.alloc_bits, oi) != 0 {
					st |= 2
				}
				if span.mark_bits != unsafe { nil } && oi < span.nelems
					&& C.vgc_bitmap_get(span.mark_bits, oi) != 0 {
					st |= 4
				}
				if C.vgc_atomic_load_u32(&span.inflight) != 0 {
					st |= 8
				}
				if span.sweep_gen == u32(vgc_heap.gc_cycle) {
					st |= 16
				}
				st |= u64(vgc_cmv_in_verify) << 5
				if vgc_mark_nworkers_cur > 1 {
					st |= 64
				}
				if span.noscan {
					st |= 128
				}
				C.vgc_say(0x1916, st)
				C.vgc_say(0x1917, u64(span.base) | u64(span.elem_size) << 48)
			}
		}
	}
	if span == unsafe { nil } || !span.in_use {
		return
	}
	if span.elem_size == 0 {
		return
	}
	// Find which object this address belongs to
	obj_idx := u32((addr - span.base) / usize(span.elem_size))
	if obj_idx >= span.nelems {
		return
	}
	// NOTE: the watched-object check is intentionally NOT done here — vgc_shade is
	// the hottest path (called per scanned word) and a per-word compare perturbed
	// timing enough to mask the (timing-sensitive) residual. `marked` and `swept`
	// for the watched object are derived in vgc_sweep_span instead (once per span).
	// Check if object is allocated
	if span.alloc_bits == unsafe { nil } || C.vgc_bitmap_get(span.alloc_bits, obj_idx) == 0 {
		return
	}
	$if vgc_cm_verify ? {
		// https://github.com/cx-home/v/issues/121 S1f: the re-mark follows no word
		// to a slot the program freed (on hold until this cycle's sweep)
		if vgc_cmv_in_verify != 0 && vgc_cmv_fh_held(span, obj_idx) {
			return
		}
		// https://github.com/cx-home/v/issues/132: a permanent object's word,
		// unchanged since a scan at which it named no young object, names an
		// object outside the permanent generation — the word is older than the
		// object (vgc_cmv_shadow_of doc): not followed
		if vgc_cmv_perm_only != 0 && (span.perm == 0 || span.perm_bits == unsafe { nil }
			|| C.vgc_bitmap_get(span.perm_bits, obj_idx) == 0) {
			// ... and only when the cycle had not marked it (vgc_cmv_side doc):
			// an object the cycle marked is followed as before
			mut cyc := false
			if vgc_cmv_side != unsafe { nil } && span.slot < vgc_cmv_side_n && obj_idx < 1088 {
				sb := unsafe { *(&u8(voidptr(usize(vgc_cmv_side) + usize(span.slot) * 136 +
					usize(obj_idx >> 3)))) }
				cyc = (sb & (u8(1) << (obj_idx & 7))) != 0
			}
			if !cyc {
				vgc_cmv_stale++
				return
			}
		}
	}
	// Mark it (grey -> will be scanned). More than one marker this cycle: the
	// bit is set atomically (cx-home/v#16).
	if span.mark_bits != unsafe { nil } {
		// cx-private#1910: under the concurrent collector the mutators' alloc
		// hook ORs into the same mark bytes the markers set, so the set is
		// always atomic there (a plain read-modify-write would erase a newborn's
		// mark — swept while live).
		mut was := 0
		$if vgc_concurrent ? {
			was = C.vgc_bitmap_test_and_set_atomic(span.mark_bits, obj_idx)
		} $else {
			was = if vgc_mark_nworkers_cur > 1 {
				C.vgc_bitmap_test_and_set_atomic(span.mark_bits, obj_idx)
			} else {
				C.vgc_bitmap_test_and_set(span.mark_bits, obj_idx)
			}
		}
		if vgc_gctrace >= 3 && vgc_mtr_ph != 0 {
			vgc_meter_ptr(span, obj_idx, was, w)
		}
		if was == 0 {
			$if vgc_rootdiag ? {
				vgc_rd_bytes += u64(span.elem_size)
				vgc_rd_objs++
			}
			// Newly marked - add to work queue for scanning (only if it may contain pointers)
			if !span.noscan {
				obj_addr := span.base + usize(obj_idx) * usize(span.elem_size)
				vgc_work_put(obj_addr, w)
			}
		}
	}
}

// ── -d vgc_rootdiag: which root word keeps what (cx-home/v#46) ───────────────
// A conservative root scan keeps whatever a stale word names: a spill slot or an
// uninitialised local in a live frame, a counter in the data segment that happens
// to equal an arena address. Each instance so far (cx-home/v#45's clock word,
// cx-private#1941's memo backing, the fmt_8k lane slot, #1886's joiner word) cost
// a bisect to find, and the trigger was always a codegen change elsewhere that
// moved a frame. Built with -d vgc_rootdiag, the root scan drains the mark work
// after every root word and charges the bytes newly marked to that word: a word
// reaching VGC_ROOTDIAG_MIN_KB or more (default 1024) is reported on stderr with
// its root kind, its address (the offset below the stack top, or the data
// symbol) and, on the collecting thread's own stack, the function whose frame
// holds it. A diagnostic build: the per-word drain makes the root scan slower,
// and the default build carries none of it.
__global vgc_rd_cat = u32(0)
__global vgc_rd_base = usize(0)
__global vgc_rd_own = false
__global vgc_rd_bytes = u64(0)
__global vgc_rd_objs = u64(0)
__global vgc_rd_min = u64(0)
__global vgc_rd_top_cat = u32(0)
__global vgc_rd_top_bytes = u64(0)
__global vgc_rd_top_where = usize(0)
__global vgc_rd_top_off = i64(0)

fn C.vgc_rd_report(cycle u64, cat u32, where usize, off i64, word usize, bytes u64, objs u64, own int)

fn vgc_rd_begin_cycle() {
	if vgc_rd_min == 0 {
		e := C.getenv(c'VGC_ROOTDIAG_MIN_KB')
		kb := if e != unsafe { nil } { u64(C.atoll(e)) } else { u64(1024) }
		vgc_rd_min = if kb == 0 { u64(1) } else { kb * 1024 }
	}
	vgc_rd_top_cat = 0
	vgc_rd_top_bytes = 0
	vgc_rd_top_where = 0
	vgc_rd_top_off = 0
}

// vgc_rd_shade_root shades one root word and drains what it reaches before the
// next word is read, so the bytes newly marked are this word's alone (the
// first word to reach an object is charged with it).
fn vgc_rd_shade_root(addr usize, val usize, w int) {
	cat := vgc_rd_cat
	b0 := vgc_rd_bytes
	o0 := vgc_rd_objs
	$if vgc_cm_verify ? {
		if vgc_cmv_watch_hi != 0 && val >= vgc_cmv_watch_lo && val < vgc_cmv_watch_hi {
			// the root word naming a watched address: its kind (vgc_rd_cat), own
			// stack or not, the verifier's pass or the cycle's, and the word's
			// offset below the stack top
			C.vgc_say(0x1918,
				u64(cat) | u64(if vgc_rd_own { 1 } else { 0 }) << 8 | u64(vgc_cmv_in_verify) << 9)
			C.vgc_say(0x1919, u64(if cat >= 10 { vgc_rd_base - addr } else { addr }))
		}
	}
	vgc_shade(val, w)
	vgc_rd_cat = 0
	vgc_drain_mark_work(w)
	vgc_rd_cat = cat
	got := vgc_rd_bytes - b0
	if got == 0 {
		return
	}
	off := if cat >= 10 { i64(vgc_rd_base) - i64(addr) } else { i64(0) }
	if got > vgc_rd_top_bytes {
		vgc_rd_top_cat = cat
		vgc_rd_top_bytes = got
		vgc_rd_top_where = addr
		vgc_rd_top_off = off
	}
	if got >= vgc_rd_min {
		C.vgc_rd_report(vgc_heap.gc_cycle, cat, addr, off, val, got, vgc_rd_objs - o0, if cat >= 10
			&& vgc_rd_own {
			1
		} else {
			0
		})
	}
}

// vgc_rootdiag_top answers the cycle's heaviest root word: its kind (1 data,
// 2 cache slots, 3 suspend records, 10 + n thread n's stack, 0 none), the bytes it
// alone reached, its address and, for a stack word, its offset below the stack
// top. Only in a -d vgc_rootdiag build.
@[markused]
pub fn vgc_rootdiag_top() (u32, u64, usize, i64) {
	return vgc_rd_top_cat, vgc_rd_top_bytes, vgc_rd_top_where, vgc_rd_top_off
}

// ── -d vgc_unaligned_audit: real unaligned stack roots (cx-home/v#74 (c)) ──────
// The operator's V74-C ruling: before the stack scan is narrowed to aligned
// words, measure whether clang ever keeps a live pointer ONLY at an unaligned
// stack offset on our builds (cx-home/v#60 found one: a ?cx.Node copied through
// an untyped byte array, cx-platform-fabric#10). In this build a stop-the-world
// full cycle (VGC_CM is forced to 0 and the root scan is serial) scans every
// root but the stacks' unaligned words, which wait in a buffer; after the final
// drain each waiting word is shaded and drained alone: a word that marks an
// object no aligned root reached is an unaligned-only root (`only`: the upper
// bound, false and real alike). The object it names is remembered (its base),
// and when a later audited full cycle — the very next cycle, so the allocation
// cannot have been swept and reused between them — reaches it from an aligned
// root, the word was a real root (`real`): the program held a live reference
// there and loaded it back. A stale word naming a dropped object never comes
// back. `real` is a lower bound (a reference reloaded and dropped between two
// cycles is not seen); `only` == 0 over a run is the proof the ruling asks for.
// The audit keeps what the byte scan keeps: every waiting word is shaded.
// Lines go to VGC_UA_LOG or stderr (vgc_ua_line, vgc_platform.h).
// the defer buffer's words: VGC_UA_CAP overrides the 65,536 (cx-home/v#74 piece 4:
// overflow=0 needs room for every unaligned heap-pointing word a full cycle sees)
__global vgc_ua_cap = 65536
const vgc_ua_ucap = 4096

__global vgc_ua_defer = false
__global vgc_ua_active = false // this cycle is audited
__global vgc_ua_thread = u32(0)
__global vgc_ua_base = usize(0)
__global vgc_ua_own = false
__global vgc_ua_n = 0
__global vgc_ua_at = &usize(unsafe { nil })
__global vgc_ua_val = &usize(unsafe { nil })
__global vgc_ua_meta = &u64(unsafe { nil }) // thread << 1 | own
__global vgc_ua_sbase = &usize(unsafe { nil })
// the remembered objects: base, the cycle, the word's offset / address / value / frame
__global vgc_ua_nu = 0
__global vgc_ua_uobj = &usize(unsafe { nil })
__global vgc_ua_uoff = &i64(unsafe { nil })
__global vgc_ua_uwhere = &usize(unsafe { nil })
__global vgc_ua_uword = &usize(unsafe { nil })
__global vgc_ua_ulr = &usize(unsafe { nil })
__global vgc_ua_uthr = &u32(unsafe { nil })
// VGC_UA_POISON=1 (cx-home/v#74 piece 4): the exact verdict. An aligned word
// that names a remembered object again proves nothing — a dropped 81 MB buffer
// was named for 385 cycles by one unaligned integer and called real 5 times
// (stale words in unwritten slots of new frames, then a plain integer inside
// it; x86-wit74d). Under the poison an unaligned-only object is filled with
// 0xF5 before its word is shaded (so nothing is marked THROUGH it, as the
// aligned-only scan would have it) and stays allocated while a word names it:
// the program that really holds it reads the pattern (its own checks fail) —
// and a byte of it written since (wit_write) or its free (wit_free) is the
// `real` verdict. A naming aligned word is no verdict there.
__global vgc_ua_poison = false
__global vgc_ua_upois = &u8(unsafe { nil }) // 1: the remembered object is poisoned
__global vgc_ua_last_cycle = u64(0)
// each thread's stack_lo when the last audited cycle ended (the witness lines'
// old / new split); vgc_ua_nprev entries
const vgc_ua_nprev = 256
__global vgc_ua_prev_lo = &usize(unsafe { nil })

fn C.vgc_ua_add(k int, n u64)
fn C.vgc_ua_get(k int) u64
fn C.vgc_ua_frame_lr(where usize) usize
fn C.vgc_ua_frame_lr_any(where usize, lo usize, hi usize) usize
fn C.vgc_ua_line(real int, cycle u64, thread u32, off i64, where usize, word usize, obj usize, bytes u64, lr usize)
fn C.vgc_ua_stop(on int)
fn C.vgc_ua_flush()
fn C.vgc_ua_dladdr_in_stop() u64
fn C.vgc_ua_poison_fill(p usize, n u64)
fn C.vgc_ua_poison_check(p usize, n u64) i64

// vgc_unaligned_audit_poisoned answers how many objects the audit poisoned
// (VGC_UA_POISON=1) and how many frame names it asked dyld for while the world
// was stopped (0 is the invariant; cx-home/v#74 piece 4)
@[markused]
pub fn vgc_unaligned_audit_poisoned() (u64, u64) {
	$if vgc_unaligned_audit ? {
		return C.vgc_ua_get(6), C.vgc_ua_dladdr_in_stop()
	}
	return 0, 0
}

// vgc_unaligned_audit_counts answers the audit's totals so far: unaligned-only
// roots, real ones, audited cycles (0, 0, 0 outside -d vgc_unaligned_audit).
@[markused]
pub fn vgc_unaligned_audit_counts() (u64, u64, u64) {
	$if vgc_unaligned_audit ? {
		return C.vgc_ua_get(0), C.vgc_ua_get(1), C.vgc_ua_get(2)
	}
	return 0, 0, 0
}

fn vgc_ua_begin(full bool) {
	$if vgc_unaligned_audit ? {
		vgc_ua_n = 0
		if vgc_ua_at == unsafe { nil } {
			cap_env := C.getenv(c'VGC_UA_CAP')
			if cap_env != unsafe { nil } && C.atoll(cap_env) > 0 {
				vgc_ua_cap = int(C.atoll(cap_env))
			}
			vgc_ua_at = unsafe { &usize(C.vgc_os_alloc(usize(vgc_ua_cap) * 8)) }
			vgc_ua_val = unsafe { &usize(C.vgc_os_alloc(usize(vgc_ua_cap) * 8)) }
			vgc_ua_meta = unsafe { &u64(C.vgc_os_alloc(usize(vgc_ua_cap) * 8)) }
			vgc_ua_sbase = unsafe { &usize(C.vgc_os_alloc(usize(vgc_ua_cap) * 8)) }
			vgc_ua_uobj = unsafe { &usize(C.vgc_os_alloc(usize(vgc_ua_ucap) * 8)) }
			vgc_ua_uoff = unsafe { &i64(C.vgc_os_alloc(usize(vgc_ua_ucap) * 8)) }
			vgc_ua_uwhere = unsafe { &usize(C.vgc_os_alloc(usize(vgc_ua_ucap) * 8)) }
			vgc_ua_uword = unsafe { &usize(C.vgc_os_alloc(usize(vgc_ua_ucap) * 8)) }
			vgc_ua_ulr = unsafe { &usize(C.vgc_os_alloc(usize(vgc_ua_ucap) * 8)) }
			vgc_ua_uthr = unsafe { &u32(C.vgc_os_alloc(usize(vgc_ua_ucap) * 4)) }
			vgc_ua_prev_lo = unsafe { &usize(C.vgc_os_alloc(usize(vgc_ua_nprev) * 8)) }
			vgc_ua_upois = unsafe { &u8(C.vgc_os_alloc(usize(vgc_ua_ucap))) }
			pz := C.getenv(c'VGC_UA_POISON')
			vgc_ua_poison = pz != unsafe { nil } && C.atoll(pz) > 0
		}
		ok := vgc_ua_at != unsafe { nil } && vgc_ua_val != unsafe { nil }
			&& vgc_ua_meta != unsafe { nil } && vgc_ua_sbase != unsafe { nil }
			&& vgc_ua_uobj != unsafe { nil } && vgc_ua_uoff != unsafe { nil }
			&& vgc_ua_uwhere != unsafe { nil } && vgc_ua_uword != unsafe { nil }
			&& vgc_ua_ulr != unsafe { nil } && vgc_ua_uthr != unsafe { nil }
			&& vgc_ua_prev_lo != unsafe { nil } && vgc_ua_upois != unsafe { nil }
		vgc_ua_defer = full && ok
		vgc_ua_active = vgc_ua_defer
		// a remembered object is judged only by the very next cycle: any cycle
		// in between (a minor, a concurrent one, an unaudited one) may have
		// swept it and handed its address to a new object
		if !vgc_ua_defer || vgc_heap.gc_cycle != vgc_ua_last_cycle + 1 {
			vgc_ua_nu = 0
		}
	}
}

// vgc_ua_push keeps one unaligned word for after the aligned mark; false when
// the buffer is full (the word is shaded at once, as the byte scan would)
fn vgc_ua_push(at usize, val usize) bool {
	$if vgc_unaligned_audit ? {
		if vgc_ua_n >= vgc_ua_cap {
			C.vgc_ua_add(3, 1)
			return false
		}
		unsafe {
			vgc_ua_at[vgc_ua_n] = at
			vgc_ua_val[vgc_ua_n] = val
			vgc_ua_meta[vgc_ua_n] = u64(vgc_ua_thread) << 1 | u64(if vgc_ua_own { 1 } else { 0 })
			vgc_ua_sbase[vgc_ua_n] = vgc_ua_base
		}
		vgc_ua_n++
		return true
	}
	return false
}

// vgc_ua_obj answers the base of the allocated object `val` points into (0 for
// none) and whether it is marked
fn vgc_ua_obj(val usize) (usize, bool, u32) {
	if val < vgc_arena_lo || val >= vgc_arena_hi {
		return 0, false, 0
	}
	span := vgc_find_span(voidptr(val))
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0 {
		return 0, false, 0
	}
	idx := u32((val - span.base) / usize(span.elem_size))
	if idx >= span.nelems || span.alloc_bits == unsafe { nil }
		|| C.vgc_bitmap_get(span.alloc_bits, idx) == 0 {
		return 0, false, 0
	}
	marked := span.mark_bits != unsafe { nil } && C.vgc_bitmap_get(span.mark_bits, idx) != 0
	return span.base + usize(idx) * usize(span.elem_size), marked, span.elem_size
}

// vgc_ua_class answers a word's class for the real verdict (cx-home/v#74
// piece 4): 1 round (low 24 bits 0 or 1), 2 pair (two small 32-bit integers
// side by side: high half under 256, low half within +-64 K as a signed int —
// x86-64's heap starts at 4 GB, so (lo, 1) and (lo, 2) land in it), 0 a word
// with an address's shape
fn vgc_ua_class(w u64) int {
	if (w & u64(0xfffffe)) == 0 {
		return 1
	}
	lo := i64(i32(u32(w & 0xffffffff)))
	if (w >> 32) < 256 && lo >= -65536 && lo < 65536 {
		return 2
	}
	return 0
}

// vgc_unaligned_audit_class names vgc_ua_class's answer: round, pair or pointer
@[markused]
pub fn vgc_unaligned_audit_class(w u64) string {
	return match vgc_ua_class(w) {
		1 { 'round' }
		2 { 'pair' }
		else { 'pointer' }
	}
}

// vgc_ua_forget drops a remembered object the program frees (vgc_free): its
// slot may hold a new object by the judging cycle, which an aligned root then
// reaches without the old unaligned word having been a reference. Runs on a
// mutator; the list is compacted only under the stop (vgc_ua_finish), so a
// cleared entry (0) is skipped there.
fn vgc_ua_forget(base usize) {
	$if vgc_unaligned_audit ? {
		n := vgc_ua_nu
		if n <= 0 || vgc_ua_uobj == unsafe { nil } {
			return
		}
		for i in 0 .. n {
			if unsafe { vgc_ua_uobj[i] } == base {
				if vgc_ua_poison && unsafe { vgc_ua_upois[i] } != 0 {
					// the program frees an object the aligned roots did not
					// reach: it held the reference (wit_free: where = the caller)
					w := u64(unsafe { vgc_ua_uword[i] })
					cls := vgc_ua_class(w)
					C.vgc_ua_add(if cls == 1 { 4 } else if cls == 2 { 5 } else { 1 }, 1)
					C.vgc_ua_line(if cls == 1 { 2 } else if cls == 2 { 6 } else { 1 }, vgc_heap.gc_cycle, unsafe { vgc_ua_uthr[i] },
						unsafe { vgc_ua_uoff[i] }, unsafe { vgc_ua_uwhere[i] }, usize(w), base, 0, unsafe { vgc_ua_ulr[i] })
					C.vgc_ua_line(8, vgc_heap.gc_cycle, 0, 0, 0, 0, base, 0, usize(C.vgc_ra2()))
				}
				unsafe {
					vgc_ua_uobj[i] = 0
				}
			}
		}
	}
}

// vgc_ua_witness writes, after a `real` line, every aligned word of a
// registered thread's stack that names the object (cx-home/v#74 piece 4): the
// aligned root the judging cycle reached it from. kind=wit_old: the slot lay
// inside the range that thread's scan covered when the previous audited cycle
// ended; wit_new: below it (a frame deeper since, written or left unwritten);
// wit_heap: no aligned stack word names it (a heap or register path).
fn vgc_ua_witness(cycle u64, obj usize, esz u32) {
	$if vgc_unaligned_audit ? {
		mut found := false
		for i in 0 .. vgc_heap.ncaches {
			c := unsafe { vgc_cache(i) }
			if !c.registered || c.stack_lo == 0 || c.stack_hi <= c.stack_lo {
				continue
			}
			prev := if i < vgc_ua_nprev { unsafe { vgc_ua_prev_lo[i] } } else { usize(0) }
			own := i == C.vgc_get_cache_idx()
			mut at := (c.stack_lo + 7) & ~usize(7)
			for at + 8 <= c.stack_hi {
				v := C.vgc_load_word(at)
				if v >= obj && v < obj + usize(esz) {
					lr := if own { C.vgc_ua_frame_lr(at) } else { C.vgc_ua_frame_lr_any(at, c.stack_lo, c.stack_hi) }
					C.vgc_ua_line(if prev != 0 && at >= prev { 3 } else { 4 }, cycle, u32(i),
						i64(c.stack_hi) - i64(at), at, v, obj, u64(esz), lr)
					found = true
				}
				at += 8
			}
		}
		if !found {
			C.vgc_ua_line(5, cycle, 0, 0, 0, 0, obj, u64(esz), 0)
		}
	}
}

// vgc_ua_finish runs after the cycle's final drain (the aligned roots' mark is
// whole): it judges the remembered objects, then shades the waiting words.
fn vgc_ua_finish() {
	$if vgc_unaligned_audit ? {
		if !vgc_ua_active {
			return
		}
		vgc_ua_active = false
		cycle := vgc_heap.gc_cycle
		C.vgc_ua_add(2, 1)
		// (1) last cycle's unaligned-only objects an aligned root reaches now
		mut keep := 0
		for i in 0 .. vgc_ua_nu {
			obj := unsafe { vgc_ua_uobj[i] }
			if obj == 0 {
				continue
			}
			base, marked, esz := vgc_ua_obj(obj)
			if vgc_ua_poison {
				// the exact verdict: a poisoned object is real when a byte of it
				// was written since; an aligned word naming it is no verdict
				if base != obj {
					continue
				}
				if unsafe { vgc_ua_upois[i] } != 0 {
					bad := C.vgc_ua_poison_check(obj, u64(esz))
					if bad >= 0 {
						cls := vgc_ua_class(u64(unsafe { vgc_ua_uword[i] }))
						C.vgc_ua_add(if cls == 1 { 4 } else if cls == 2 { 5 } else { 1 }, 1)
						C.vgc_ua_line(if cls == 1 { 2 } else if cls == 2 { 6 } else { 1 }, cycle, unsafe { vgc_ua_uthr[i] }, unsafe { vgc_ua_uoff[i] },
							unsafe { vgc_ua_uwhere[i] }, unsafe { vgc_ua_uword[i] }, obj, u64(esz),
							unsafe { vgc_ua_ulr[i] })
						wa := (obj + usize(bad)) & ~usize(7)
						C.vgc_ua_line(7, cycle, 0, bad, obj + usize(bad), C.vgc_load_word(wa), obj, u64(esz), 0)
						vgc_ua_witness(cycle, obj, esz)
						continue
					}
				}
				unsafe {
					vgc_ua_uobj[keep] = vgc_ua_uobj[i]
					vgc_ua_uoff[keep] = vgc_ua_uoff[i]
					vgc_ua_uwhere[keep] = vgc_ua_uwhere[i]
					vgc_ua_uword[keep] = vgc_ua_uword[i]
					vgc_ua_ulr[keep] = vgc_ua_ulr[i]
					vgc_ua_uthr[keep] = vgc_ua_uthr[i]
					vgc_ua_upois[keep] = vgc_ua_upois[i]
				}
				keep++
				continue
			}
			if base == obj && marked {
				// cx-home/v#74 piece 4: a round value (low 24 bits 0 or 1) or a pair
				// of small integers is two integers read across a boundary, not a
				// sliced pointer (vgc_unaligned_audit_class)
				cls := vgc_ua_class(u64(unsafe { vgc_ua_uword[i] }))
				C.vgc_ua_add(if cls == 1 { 4 } else if cls == 2 { 5 } else { 1 }, 1)
				C.vgc_ua_line(if cls == 1 { 2 } else if cls == 2 { 6 } else { 1 }, cycle, unsafe { vgc_ua_uthr[i] }, unsafe { vgc_ua_uoff[i] },
					unsafe { vgc_ua_uwhere[i] }, unsafe { vgc_ua_uword[i] }, obj, u64(esz),
					unsafe { vgc_ua_ulr[i] })
				vgc_ua_witness(cycle, obj, esz)
				continue
			}
			if base == obj {
				// not reached by an aligned root (yet): kept for the words below
				unsafe {
					vgc_ua_uobj[keep] = vgc_ua_uobj[i]
					vgc_ua_uoff[keep] = vgc_ua_uoff[i]
					vgc_ua_uwhere[keep] = vgc_ua_uwhere[i]
					vgc_ua_uword[keep] = vgc_ua_uword[i]
					vgc_ua_ulr[keep] = vgc_ua_ulr[i]
					vgc_ua_uthr[keep] = vgc_ua_uthr[i]
				}
				keep++
			}
		}
		vgc_ua_nu = keep
		// (2) the waiting unaligned words, one at a time
		for k in 0 .. vgc_ua_n {
			at := unsafe { vgc_ua_at[k] }
			val := unsafe { vgc_ua_val[k] }
			base, marked, esz := vgc_ua_obj(val)
			if base != 0 && !marked {
				meta := unsafe { vgc_ua_meta[k] }
				thr := u32(meta >> 1)
				own := (meta & 1) != 0
				sb := unsafe { vgc_ua_sbase[k] }
				off := i64(sb) - i64(at)
				lr := if own {
					C.vgc_ua_frame_lr(at)
				} else if thr < u32(vgc_heap.ncaches) {
					tc := unsafe { vgc_cache(int(thr)) }
					C.vgc_ua_frame_lr_any(at, tc.stack_lo, tc.stack_hi)
				} else {
					usize(0)
				}
				C.vgc_ua_add(0, 1)
				C.vgc_ua_line(0, cycle, thr, off, at, val, base, u64(esz), lr)
				// cx-home/v#129 JUDGE-129 (2): the two aligned stack words the
				// unaligned word is read across (where = the lower one's address,
				// word = the lower word, obj = the upper word, bytes = the object's
				// size class; thread = 1 when the object is allocated this cycle).
				// An integer pair reads as an upper word under 2^32 over a lower
				// word whose top bytes are zero.
				lo_at := at & ~usize(7)
				C.vgc_ua_line(10, cycle, 1, off, lo_at, C.vgc_load_word(lo_at), C.vgc_load_word(lo_at + 8),
					u64(esz), 0)
				mut seen := false
				for j in 0 .. vgc_ua_nu {
					if unsafe { vgc_ua_uobj[j] } == base {
						seen = true
						break
					}
				}
				if !seen && vgc_ua_nu < vgc_ua_ucap {
					unsafe {
						vgc_ua_uobj[vgc_ua_nu] = base
						vgc_ua_uoff[vgc_ua_nu] = off
						vgc_ua_uwhere[vgc_ua_nu] = at
						vgc_ua_uword[vgc_ua_nu] = val
						vgc_ua_ulr[vgc_ua_nu] = lr
						vgc_ua_uthr[vgc_ua_nu] = thr
						vgc_ua_upois[vgc_ua_nu] = 0
					}
					if vgc_ua_poison {
						// before the shade: nothing is marked through the object
						C.vgc_ua_poison_fill(base, u64(esz))
						C.vgc_ua_add(6, 1)
						unsafe {
							vgc_ua_upois[vgc_ua_nu] = 1
						}
					}
					vgc_ua_nu++
				}
			}
			vgc_shade(val, 0)
			vgc_drain_mark_work(0)
		}
		vgc_ua_n = 0
		// (3) a remembered object nothing marked this cycle is swept now
		keep = 0
		for i in 0 .. vgc_ua_nu {
			obj := unsafe { vgc_ua_uobj[i] }
			base, marked, _ := vgc_ua_obj(obj)
			if base == obj && marked {
				unsafe {
					vgc_ua_uobj[keep] = vgc_ua_uobj[i]
					vgc_ua_uoff[keep] = vgc_ua_uoff[i]
					vgc_ua_uwhere[keep] = vgc_ua_uwhere[i]
					vgc_ua_uword[keep] = vgc_ua_uword[i]
					vgc_ua_ulr[keep] = vgc_ua_ulr[i]
					vgc_ua_uthr[keep] = vgc_ua_uthr[i]
					vgc_ua_upois[keep] = vgc_ua_upois[i]
				}
				keep++
			}
		}
		vgc_ua_nu = keep
		vgc_ua_last_cycle = cycle
		for i in 0 .. vgc_ua_nprev {
			mut lo := usize(0)
			if i < vgc_heap.ncaches {
				c := unsafe { vgc_cache(i) }
				if c.registered && c.stack_hi > c.stack_lo {
					lo = c.stack_lo
				}
			}
			unsafe {
				vgc_ua_prev_lo[i] = lo
			}
		}
	}
}

// vgc_shade_spawn_root shades an in-flight spawn-argument struct AND unconditionally
// scans its whole object range for pointers — EVEN IF the span is noscan. V's spawn
// codegen allocates the arg struct by raw size (builtin___v_malloc(sizeof thread_arg_...),
// untyped => noscan), yet it holds the child thread's live argument pointers (e.g. a
// [?worker]'s cloned bindings/closures maps). Plain vgc_shade would MARK-but-not-TRACE it
// (the `if !span.noscan` enqueue skip), leaving those args' referents — the map key
// strings — unmarked => swept-while-live => the #58/#63 concurrent-worker UAF
// (string_clone segfault). Conservatively scanning the arg object roots the whole
// argument graph. (A spawn-root ALWAYS carries pointers, so the noscan skip is wrong here.)
fn vgc_shade_spawn_root(addr usize) {
	if addr < vgc_arena_lo || addr >= vgc_arena_hi {
		return
	}
	span := vgc_find_span(voidptr(addr))
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0 {
		return
	}
	obj_idx := u32((addr - span.base) / usize(span.elem_size))
	if obj_idx >= span.nelems {
		return
	}
	if span.alloc_bits == unsafe { nil } || C.vgc_bitmap_get(span.alloc_bits, obj_idx) == 0 {
		return
	}
	if span.mark_bits != unsafe { nil } {
		C.vgc_bitmap_test_and_set(span.mark_bits, obj_idx)
	}
	obj_base := span.base + usize(obj_idx) * usize(span.elem_size)
	vgc_scan_range(obj_base, obj_base + usize(span.elem_size), 0)
}

// Parallel mark using OS threads.
// Translated from Go's gcDrain() with multiple workers.
// The markers of this cycle (cx-home/v#16): one, or the pool plus the
// collector. Decided and the pool created BEFORE the world stops.
// cx-home/v#55: the marker plan's work estimate on the collecting thread's
// CPU time. The plan engages the pool once the last mark's work reaches
// vgc_mark_par_min_ns, and a one-marker mark's work was its WALL time; with
// N processes on one box (the MP cells: 28 copies of one program) a 0.3-1.3
// ms mark read 2-8 ms of wall while it waited for a core, so every copy woke
// up to seven markers that spun on an emptied grey set and the copies scaled
// worse than Python's (json-codec 1 MB: 0.86 of Python's scaling, 1.02 with
// VGC_MARK_WORKERS=1). A one-marker mark's work is now the lesser of its wall
// and its CPU time, less the waits the cycle spun (vgc_gc_wait_cpu): a mark
// the box slowed down reads what it cost, and a large single process (its
// mark's CPU close to its wall) plans as before. A parallel mark keeps n x
// wall (vgc_mark_adapt judges whether it paid). Where there is no thread CPU
// clock (Windows) or VGC_PACER_WALL=1, the wall time, as before.
@[inline]
fn vgc_mark_cpu_begin() (u64, u64) {
	if vgc_pacer_wall != 0 || vgc_gc_cpu_t0 == 0 {
		return 0, 0
	}
	return C.vgc_thread_cpu_ns(), vgc_gc_wait_cpu
}

fn vgc_mark_work_from_cpu(cpu0 u64, wait0 u64) {
	if cpu0 == 0 {
		return
	}
	vgc_mark_work_from_cpu_at(cpu0, wait0, C.vgc_thread_cpu_ns(), vgc_gc_wait_cpu)
}

fn vgc_mark_work_from_cpu_at(cpu0 u64, wait0 u64, cpu1 u64, wait1 u64) {
	if cpu0 == 0 || vgc_mark_nworkers_cur > 1 || cpu1 <= cpu0 {
		return
	}
	mut cpu := cpu1 - cpu0
	if wait1 > wait0 {
		w := wait1 - wait0
		cpu = if w < cpu { cpu - w } else { 0 }
	}
	vgc_mark_last_cpu_ns = cpu
	// cx-home/v#56 lever 11: the record of this cycle's kind
	if vgc_minor_this_cycle {
		if cpu < vgc_minor_mark_last_work_ns {
			vgc_minor_mark_last_work_ns = cpu
		}
	} else if cpu < vgc_mark_last_work_ns {
		vgc_mark_last_work_ns = cpu
	}
}

// vgc_mark_last_work answers the single-marker work the cycle about to start
// is planned from: the last cycle of its kind (cx-home/v#56 lever 11) — a
// minor's from the last minor, a full's from the last full. The minor after
// a full planned from the full's 17 ms mark took eight markers for a 0.3 ms
// mark (binary-trees 18, 643 minors a run), and the full after a minor
// planned from the minor's took one marker for a 17 ms mark.
@[inline]
fn vgc_mark_last_work() u64 {
	if vgc_minor_this_cycle {
		return vgc_minor_mark_last_work_ns
	}
	return vgc_mark_last_work_ns
}

// cx-home/v#56: a stop holds every registered mutator, so its length costs
// that many threads' time: an http server's ~200 stops a second at 27 threads
// and a 1 MB live set (a ~200 us mark, a 2,500-span table: both below the
// pool's lines) spent ~9 % of its wall stopped, and its p99 at c128 rode the
// stop (cx-private#1869). With four markers and four walkers the mean stop
// went 482 -> 345 us. vgc_stop_weighed_cpus answers, for work below its
// line, the CPUs the pool may take this stop: 0 when the work times the
// registered mutators stays below the line (one thread counts as two,
// vgc_stop_weighs), else the CPUs the rest of the box leaves free (vgc_box_free_cpus;
// 0 on a busy box). VGC_STOP_WEIGH=0: the lines alone, as before.
fn vgc_stop_weighed_cpus(work u64, line u64) int {
	if !vgc_stop_weigh {
		return 0
	}
	n := int(C.vgc_atomic_load_u32(&vgc_heap.live_threads))
	if !vgc_stop_weighs(work, line, n) {
		return 0
	}
	if C.vgc_box_busy(vgc_walk_ncpu) != 0 {
		return 0
	}
	return C.vgc_box_free_cpus(vgc_walk_ncpu, n)
}

// vgc_stop_weighs: does a stop that holds `held` mutators weigh its work by
// them — the work times the held threads at the line.
// https://github.com/cx-home/cx-core-code/issues/324: one held thread weighs as two.
// It waits out its own mark as a second thread would, and an embedder that parks
// its main thread on the program's (the plain cx run: two held) must plan as one
// that runs the program on the main thread (cx's built executable: one held).
// Held one, the built executable kept one marker on a 1.9-2.05 ms mark for its
// first 63-155 collections, where the plain run took the under-the-line floor
// from its early marks: w26 gen 1M 2,181-2,193 ms against 2,130-2,135 on pbm1,
// 2,141-2,152 with a second marker. A one-thread mark under half the line still
// plans one marker (vgc_mark_held_selftest cases 5, 19, 20).
@[inline]
fn vgc_stop_weighs(work u64, line u64, held int) bool {
	if held < 1 {
		return false
	}
	h := if held < 2 { u64(2) } else { u64(held) }
	return work * h >= line
}

fn vgc_mark_plan() int {
	if vgc_mark_workers_cfg <= 1 || vgc_mark_forked {
		return 1
	}
	mut last_work := vgc_mark_last_work() // cx-home/v#56 lever 11: of this cycle's kind
	// https://github.com/cx-home/cx-platform-reference/issues/15: after a parallel full, a
	// small mark's one-marker equivalent (vgc_mark_plan_work)
	if !vgc_minor_this_cycle {
		mut rate1 := vgc_mark_rate1
		$if vgc_concurrent ? {
			if vgc_cm_this_cycle {
				rate1 = vgc_mark_rate1_cm
			}
		}
		// https://github.com/cx-home/v/issues/125: after a pool the hot rule fielded
		rate1 = vgc_hot_rate1(rate1, vgc_mark_rate1, vgc_mark_rate1_cm, vgc_hot_pooled)
		last_work = vgc_mark_plan_work(last_work, vgc_mark_nworkers_cur, rate1,
			C.vgc_atomic_load_u64(&vgc_heap.heap_marked), vgc_mark_par_min_ns)
	}
	live := int(C.vgc_atomic_load_u32(&vgc_heap.live_threads))
	mut free_cpus := vgc_stop_weighed_cpus(last_work, vgc_mark_par_min_ns)
	weighed := free_cpus > 0
	// https://github.com/cx-home/v/issues/125: a hot one-thread stop takes the pool
	hot := vgc_one_hot_stop(vgc_one_hot_pool, vgc_paced_one, vgc_one_lifted)
	if hot && free_cpus == 0 {
		free_cpus = vgc_stop_hot_cpus(true, 0, C.vgc_box_busy(vgc_walk_ncpu) != 0, C.vgc_box_free_cpus(vgc_walk_ncpu,
			live))
	}
	total := vgc_mark_plan_hot_count(vgc_mark_workers_cfg, last_work, vgc_mark_par_min_ns,
		live, free_cpus, vgc_mark_wide && !vgc_mark_workers_env, vgc_mark_n_target,
		C.vgc_atomic_load_u64(&vgc_heap.heap_marked), !vgc_paced_one, hot, weighed)
	if !vgc_minor_this_cycle {
		vgc_hot_pooled = hot && !weighed && total > 1
	}
	if total <= 1 {
		return 1
	}
	return vgc_pool_ensure(total)
}

// vgc_one_hot_stop: is this stop a HOT one-thread stop (https://github.com/cx-home/v/issues/125,
// vgc_one_hot_pool doc) — the switch `on`, the cycle paced as one allocating thread, and the
// one-thread lift's state (vgc_one_lifted: its collections read expensive).
@[inline]
fn vgc_one_hot_stop(on bool, paced_one bool, lifted bool) bool {
	return on && paced_one && lifted
}

// vgc_hot_rate1 answers the one-marker mark rate (ns per KB) the plan and the pacer estimate
// a parallel mark's one-marker work from (vgc_mark_plan_work, vgc_pace_one_cost): `rate`,
// the rate of the cycle's own kind (`stw` vgc_mark_rate1, `cm` vgc_mark_rate1_cm) — and,
// when that kind has none yet and the mark's markers were the hot rule's (`hot_pooled`,
// vgc_hot_pooled: a hot one-thread stop the weigh left shut), the other kind's. A rate is
// learned on one-marker marks only (vgc_mark_adapt), and a program lifted by its start-up
// runs its first concurrent mark on the hot rule's markers: with no rate the plan and the
// pacer read the markers' summed wall (3,808 us for a 1.8 ms mark on pbm1), which opened
// the weigh — four markers for the rest of the run, the lift long ended — and read the
// cycle at twice its one-marker cost. A stop-the-world mark is the faster per KB of the
// two (cx-private#1910), so its rate under-reads a concurrent mark by a tenth: the weigh
// and the band read the mark near what one marker takes, not four times its wall. A
// weighed stop's pool reads as before.
fn vgc_hot_rate1(rate u64, stw u64, cm u64, hot_pooled bool) u64 {
	if rate > 0 || !hot_pooled {
		return rate
	}
	return if stw > 0 { stw } else { cm }
}

// vgc_stop_hot_cpus answers the CPUs the pool may take this stop: the `weighed` ones
// (vgc_stop_weighed_cpus) as before, and for a hot one-thread stop (vgc_one_hot_stop) the
// weigh did not open, the CPUs the rest of the box leaves free (`box_free`,
// vgc_box_free_cpus) — 0 on a busy box (`busy`, vgc_box_busy), as the weigh answers there.
fn vgc_stop_hot_cpus(hot bool, weighed int, busy bool, box_free int) int {
	if !hot || weighed > 0 {
		return weighed
	}
	return if busy || box_free < 0 { 0 } else { box_free }
}

// vgc_hot_markers answers the markers a hot one-thread stop fields for `work` ns of one-marker
// mark work (vgc_hot_marker_slice_ns doc, vgc_d_vgc.c.v): the nearest whole number of slices,
// at least one, at most four, at most the `free` CPUs and the configured count `cfg`.
fn vgc_hot_markers(work u64, free int, cfg int) int {
	mut n := int((work + vgc_hot_marker_slice_ns / 2) / vgc_hot_marker_slice_ns)
	if n > 4 {
		n = 4
	}
	if n > free {
		n = free
	}
	if n > cfg {
		n = cfg
	}
	return if n < 1 { 1 } else { n }
}

// vgc_mark_plan_hot_count answers the markers a stop fields: vgc_mark_plan_count's, and for
// a hot one-thread stop (`hot`, vgc_one_hot_stop; never one paced as `several`) one marker
// for every slice of its mark's one-marker `work` (vgc_hot_markers: four at most, one under a
// slice and a half), which the mark's back-off target (vgc_mark_adapt) does not cut: the
// back-off judges a probe by its markers' CPU against the wall it saved, and a hot stop's
// wall is a tenth or more of the one thread's time. `weighed`: the stop's weigh opened
// (vgc_stop_weighed_cpus answered CPUs: its work times the held threads reached the line) —
// then the plan is at least vgc_mark_plan_count's, as before; a hot stop the weigh left shut
// takes the slices' count (vgc_mark_plan_count's under-the-line floor of four is the
// weighed stop's, and four markers on a 139 us mark spin: vgc_hot_marker_slice_ns doc), at
// least the plan that stop had before the pool — vgc_mark_plan_count's with no free CPU: on
// a busy box a mark over the line keeps its one marker per line of work, and line 0
// (VGC_MARK_PAR_MIN_US=0) the configured count.
fn vgc_mark_plan_hot_count(cfg int, work u64, line u64, live int, free int, wide bool, target int, marked u64, several bool, hot bool, weighed bool) int {
	n := vgc_mark_plan_count(cfg, work, line, live, free, wide, target, marked, several)
	if !hot || several || cfg <= 1 {
		return n
	}
	h := vgc_hot_markers(work, free, cfg)
	if !weighed {
		// the stop's plan before the pool: no free CPU (a busy box, or work under the
		// weigh) — one marker per line of work over the line, the configured count at line 0
		n0 := vgc_mark_plan_count(cfg, work, line, live, 0, wide, target, marked, several)
		return if n0 < h { h } else { n0 }
	}
	return if n < h { h } else { n }
}

// vgc_mark_plan_work answers the previous mark's work the marker plan reads
// (https://github.com/cx-home/cx-platform-reference/issues/15). A parallel cycle records its
// markers times its wall (the flap that planning from the wall made, above vgc_ph[5]'s
// record), and that counts each marker's idle spin on an emptied grey set: four markers
// over a 4 MB mark read 372 us, recorded as 1488 us, over the line, where one marker
// takes 935 us, under it. So a small mark the under-the-line floor put on four markers
// planned the next cycle on one, whose work put it back on four: cx's CSV -> sqlite3
// bulk load ran 320 of 594 cycles on one marker (408 ms of its 520 ms of stops in the
// mark; four on every cycle: 327 ms). After a parallel cycle (`n_last` > 1) the plan
// reads the one-marker equivalent — the one-marker rate (`rate1`, ns per KB,
// vgc_mark_adapt's baseline) times the marked set — when it is under the line and under
// the recorded work; else the recorded work. A mark over the line keeps one marker per
// ms of its recorded work, as before; no rate yet or line 0 change nothing.
fn vgc_mark_plan_work(work u64, n_last int, rate1 u64, marked u64, line u64) u64 {
	if n_last <= 1 || rate1 == 0 || line == 0 {
		return work
	}
	est := rate1 * (marked / 1024 + 1)
	if est < line && est < work {
		return est
	}
	return work
}

// vgc_mark_plan_count answers the markers a stop fields (before the pool is
// grown): `cfg` configured, the previous mark's `work` against the pool's
// `line` (vgc_mark_par_min_ns), the `live` mutators the stop holds, the `free`
// CPUs vgc_stop_weighed_cpus leaves the stop (0 when the work times the held
// mutators stays below the line, or on a busy box), `wide` (vgc_mark_wide_total)
// and the back-off's `target` (vgc_mark_adapt; 0 = none).
//
// One marker per `line` of the previous mark's work: a 3 ms mark gets three
// markers, a 10 ms one the configured count. The whole pool on a small mark is
// CPU for nothing — each marker's time is the mark's wall time, mostly
// idle-spinning on an emptied grey set. line = 0 (VGC_MARK_PAR_MIN_US=0)
// forces the configured count (and is no divisor: x86 traps on it, arm64
// reads 0 and would never engage the pool).
//
// cx-home/v#56: a stop that holds several mutators (free >= 2) engages the
// pool with a floor of markers. cx-home/v#62: that floor held only BELOW the
// line, so a mark of 1-2 ms got one marker while every held mutator waited —
// and a parallel mark's work reads n x its wall, so a stop that once crossed
// the line stayed on one marker: template-render on 20 mutators (code.md §7.3)
// ran 1,172 of 1,738 cycles on one marker (1.3 ms mean mark, 4.7 s of stops in
// a 5.8 s run, 6.0 s wall against Python's 0.87 s). The floor now holds on
// both sides of the line, and grows with the held mutators: a quarter of them,
// at least four (vgc_mark_held_floor), at most the free CPUs — for a marked set
// at or over the several-thread floor (`marked` against vgc_headroom_floor_lo,
// 4 MB, the line vgc_pace_answer draws). Under it a stop plans as cx-home/v#56
// did (four markers at most under the line, one per ms over it): a server's k
// handlers hold ~k threads over a sub-MB mark of ~50-100 us, whose work times
// the held threads crosses the line, and the quarter fielded seven markers at
// k=28 where four did — the pool grown and woken every stop for a mark one
// marker finishes (hello-http k=28 C=256: peak +1.4-5.0 MB over the head, CPU
// per request 32-34 us against 28-30, misc-epic-65). template-render and
// json-codec at k=16..28 mark 5-14 MB and keep the quarter.
// The quarter also needs the cycle to pace as several allocating threads
// (`several`, vgc_paced_one false): a server paced as one thread runs a small
// goal over a 3-4 MB marked set, which crosses 4 MB on many stops, and the
// quarter of its 87 held handlers fielded 21 markers on 1,879 of 3,763 stops
// (http-json-echo k=28 C=256, VGC_GCTRACE=2 trace of a2c8c5f15): requests/s
// ~76k against the head's ~110k (misc-epic-70). The batch rows pace as several.
// https://github.com/cx-home/cx-core-code/issues/324: a weighed stop paced as one
// keeps the four-marker floor on both sides of the line (vgc_mark_one_over_line).
fn vgc_mark_plan_count(cfg int, work u64, line u64, live int, free int, wide bool, target int, marked u64, several bool) int {
	if cfg <= 1 {
		return 1
	}
	mut floor := 1
	// https://github.com/cx-home/cx-core-code/issues/297: a held stop whose mark is
	// over the line takes the held floor at any marked size. fannkuch-redux 11
	// [par 28] (~3 MB marked, a 1-2.5 ms mark) planned one marker per ms of work
	// under the 4 MB line — 1-2 markers on 60 % of its stops while 27 held cores
	// idled: stack scan 703 us + mark 1,693 us on one marker, 470 + 502 on four,
	// 394 + 348 on seven (dev2, VGC_GCTRACE=2 at a 24 MB goal). A server's sub-MB
	// mark stays under the line and plans as before.
	over := vgc_mark_held_over_line && line > 0 && work >= line
	mut held_over := false
	mut held_full := false
	if free >= 2 && several && (marked >= vgc_headroom_floor_lo || over) {
		floor = vgc_mark_held_floor(live, free)
		held_over = over && marked < vgc_headroom_floor_lo
		// https://github.com/cx-home/cx-private/issues/2040: more held mutators than free
		// CPUs — every free core is a held mutator's, idle through the stop
		held_full = vgc_mark_held_full && live > free
	} else if work < line || (vgc_mark_one_over_line && !several && free >= 2 && line > 0) {
		// under the several-thread floor (`marked`, a server's sub-MB mark) the stop
		// plans as cx-home/v#56 did: a held stop under the line, four markers at most
		// https://github.com/cx-home/cx-core-code/issues/324: a weighed stop paced as
		// one thread (`several` false, free >= 2) keeps that floor OVER the line too.
		// It held only under it, so 600 us of work fielded four markers and 1.9 ms
		// one, and a four-marker mark whose recorded work (markers x wall) landed
		// between one line and two put the stop on one marker for good — the trap
		// cx-home/v#62 closed for a stop paced as several. cx's built w26: gc 5 344 us
		// on four markers = 1,376 us, then one marker on a 1.6-1.9 ms mark for 155 of
		// 156 collections of 2M rows; the plain run's four-marker mark took 518 us
		// (2,072 us) and it kept two to four: gen 1M 2,177-2,199 ms against
		// 2,131-2,133 (pbm1-n324m1); four markers on every collection 2,093-2,096 at
		// 2.25 s of CPU against 2.17 (pbm1-n324gz). From four lines up the plan is one
		// marker per line as before. VGC_MARK_ONE_OVER_LINE=0: as before.
		if free < 2 {
			return 1
		}
		floor = if free < 4 { free } else { 4 }
	}
	mut total := cfg
	if wide && live >= total {
		total = vgc_mark_wide_total(total, live, free, marked)
	}
	mut by_work := if line == 0 { total } else { int(work / line) }
	if by_work < floor {
		by_work = floor
	}
	if by_work < total {
		total = by_work
	}
	pre := total
	if target > 0 && target < total {
		total = target
		// the back-off (vgc_mark_adapt) judges a probe by its markers' CPU, but
		// the held mutators' cores idle through the stop either way: a held
		// stop over the line keeps its floor (fannkuch-redux 11 [par 28] at
		// a 24 MB goal: one marker on 424 of 880 stops, cx-core-code#297)
		if held_over && total < floor {
			total = floor
		}
		// https://github.com/cx-home/cx-private/issues/2040: a stop holding more mutators
		// than the free CPUs keeps the plan before the target, at most its held floor:
		// the back-off saves the markers' CPU on a loaded box, and here the only load is
		// the held mutators, whose cores idle through the stop either way. json-codec 1 MB
		// [par 56] on dev2 (58 held, 380-410 MB marked) marked every stop on two markers
		// (a lost start-up probe's 32-cycle target: the whole run), 56-69 ms of mark each.
		if held_full && total < floor {
			total = if pre < floor { pre } else { floor }
		}
	}
	return if total < 1 { 1 } else { total }
}

// vgc_mark_held_floor (cx-home/v#62): the markers a stop that holds `live`
// mutators fields at least, given `free` CPUs: a quarter of the held mutators
// (Go's background mark takes a quarter of its Ps), at least four, at most the
// free CPUs and vgc_max_markers.
fn vgc_mark_held_floor(live int, free int) int {
	mut n := live / 4
	if n < 4 {
		n = 4
	}
	if n > free {
		n = free
	}
	if n > vgc_max_markers {
		n = vgc_max_markers
	}
	return n
}

// vgc_mark_wide_total answers the markers a stop may field when it holds `live`
// mutators and the box leaves `free` CPUs (vgc_stop_weighed_cpus: the held
// mutators' CPUs count as free; 0 on a busy box or below the line): the
// configured `cfg`, or one per free CPU up to one per held mutator plus the
// collector, at most vgc_max_markers. The stop holds every mutator, so their
// cores would idle through the mark: 28 xlsx parses in one process marked 8 GB
// of parse results in a 650-920 ms stop with the eight configured markers and
// 410 ms with sixteen (cx-examples#403). The previous mark's work still bounds
// the count (vgc_mark_plan: one marker per vgc_mark_par_min_ns of it).
// cx-private#1923: the `marked` set bounds the widening too, one marker per
// vgc_mark_wide_per_marker of it. A parallel mark's work reads its markers
// times its wall, so the work bound above never pulls a widened pool back:
// json-codec 1 MB at k=56 (170-511 MB marked a cycle, 56 held parses) fielded
// 28 markers on every cycle, each mostly idle on an emptied grey set — k=56's
// CPU per unit 12,400 us against 9,100 with the configured eight, at the same
// wall. The xlsx parses' 8 GB still widen to every free CPU.
const vgc_mark_wide_per_marker = u64(64) * 1024 * 1024

fn vgc_mark_wide_total(cfg int, live int, free int, marked u64) int {
	mut n := live + 1
	if free < n {
		n = free
	}
	by_marked := marked / vgc_mark_wide_per_marker
	if by_marked < u64(n) {
		n = int(by_marked)
	}
	if n > vgc_max_markers {
		n = vgc_max_markers
	}
	return if n > cfg { n } else { cfg }
}

// Grow the pool to total - 1 threads (the collector is the other one), before
// the world stops; returns the count the pool can actually field.
fn vgc_pool_ensure(total int) int {
	want := total - 1
	// a thread created now has seen every generation up to the current one;
	// this cycle's advance (vgc_pool_run) is the first it drains
	C.vgc_atomic_store_u32(&vgc_mark_spawn_gen, C.vgc_atomic_load_u32(&vgc_mark_go))
	for vgc_mark_pool_n < want {
		if C.vgc_start_thread_rc(vgc_mark_worker_main) != 0 {
			break
		}
		vgc_mark_pool_n++
	}
	// cx-home/v#68: wait here, while the mutators still run, until every pool
	// thread has ARRIVED (taken its slot in vgc_mark_worker_main). pthread_create
	// returns before the thread runs, and a start can need a lock a mutator holds
	// (ASan's thread registry: its pthread_create and thread-exit hooks lock it, and
	// the new thread's start locks it too). The world stops right after this plan;
	// a mutator stopped holding that lock left the thread unable to start, and
	// vgc_pool_run's join, which counts every thread in vgc_mark_pool_n, spun on it
	// for good (the soundness gate's workers4_20k on the sanitizer build, 18 min).
	// A thread past its arrival needs only the generation's atomics.
	for C.vgc_atomic_load_u32(&vgc_mark_pool_next) < u32(vgc_mark_pool_n) {
		C.vgc_yield()
	}
	if vgc_mark_pool_n + 1 < total {
		return vgc_mark_pool_n + 1
	}
	return total
}

// cx-home/v#16 (fable-v16): this cycle's walker count for clear / count /
// sweep. One walker per quarter of vgc_walk_min_spans (2048 spans, ~0.12 ms
// of serial walk on 16 KB pages), from four at the floor up to the configured
// count; one walker in a fork child, under the diagnostic builds whose sweep
// writes shared forensic tables, while an address is watched, and while the
// walks' own adaptation is backing off or the box is oversubscribed (a loaded
// box: vgc_walk_adapt, vgc_box_busy). The mark's back-off is the mark's: a
// short mark says nothing about a long table.
fn vgc_walk_plan() int {
	mut cfg := vgc_walk_workers_cfg
	if cfg < 0 {
		cfg = vgc_mark_workers_cfg
	}
	if cfg <= 1 || vgc_mark_forked || vgc_watch_addr != 0 || vgc_walk_min_spans == 0 {
		return 1
	}
	$if vgc_keysweep ? {
		return 1
	}
	$if vgc_passive ? {
		return 1
	}
	$if vgc_birthcheck ? {
		return 1
	}
	mut nsp := u64(vgc_heap.nspans)
	if vgc_minor_this_cycle && vgc_oq_on != 0 && vgc_minor_walk_last < nsp {
		nsp = vgc_minor_walk_last // https://github.com/cx-home/v/issues/155: what a minor's walks read
	}
	mut weighed := false
	if nsp < vgc_walk_min_spans {
		// cx-home/v#56: a table below the line walks on four walkers when the
		// stop holds enough mutators that the table times their count reaches
		// it (vgc_stop_weighed_cpus), as the mark
		if vgc_stop_weighed_cpus(nsp, vgc_walk_min_spans) < 2 {
			return 1
		}
		weighed = true
	}
	mut free_cpus := 1 << 20 // VGC_WALK_LOAD_GATE=0: the configured count, uncapped
	if vgc_walk_load_gate {
		if C.vgc_box_busy(vgc_walk_ncpu) != 0 {
			return 1 // the pool would wait on a preempted walker at every join
		}
		free_cpus = C.vgc_box_free_cpus(vgc_walk_ncpu,
			int(C.vgc_atomic_load_u32(&vgc_heap.live_threads)))
	}
	mut total := int(nsp / (vgc_walk_min_spans / 4))
	if weighed {
		total = 4
	}
	if total > cfg {
		total = cfg
	}
	// no more walkers than the CPUs the rest of the box leaves free: a walker
	// without a core holds its chunk through the join (cx-home/v#16)
	if total > free_cpus {
		total = free_cpus
	}
	if vgc_walk_n_target > 0 && vgc_walk_n_target < total {
		total = vgc_walk_n_target
	}
	if total <= 1 {
		return 1
	}
	return vgc_pool_ensure(total)
}

// After the sweep: did this cycle's walkers pay off? The three walks' ns per
// table span with one walker is remembered (a running mean); a parallel cycle
// no cheaper than nine tenths of it — walkers that got no core, or one
// preempted holding a chunk through the join — halves the count for the next
// 32 parallel cycles (64, 128 ... 1024 while the retries keep not paying),
// then the plan's count is tried again (the mark's rule, vgc_mark_adapt, on
// the walks' own clock).
fn vgc_walk_adapt(walked_ns u64) {
	rate := walked_ns / (u64(vgc_heap.nspans) + 1)
	// cx-home/v#52: as the mark's (vgc_mark_adapt) — the back-off counts down
	// on every cycle, so one halved to a single walker ends too
	if vgc_walk_backoff > 0 {
		vgc_walk_backoff--
		if vgc_walk_backoff == 0 {
			vgc_walk_n_target = 0
		}
	}
	if vgc_minor_this_cycle && vgc_oq_on != 0 {
		return // https://github.com/cx-home/v/issues/155: its walks do not read the table the rate divides by
	}
	if vgc_walk_nworkers_cur <= 1 {
		vgc_walk_rate1 = if vgc_walk_rate1 == 0 { rate } else { (vgc_walk_rate1 * 7 + rate) / 8 }
		return
	}
	if vgc_walk_backoff > 0 || vgc_walk_n_target > 0 {
		return
	}
	if vgc_walk_rate1 > 0 && rate * 10 > vgc_walk_rate1 * 9 {
		mut n := vgc_walk_nworkers_cur / 2
		if n < 1 {
			n = 1
		}
		vgc_walk_n_target = n
		vgc_walk_backoff = vgc_walk_backoff_len
		if vgc_walk_backoff_len < 1024 {
			vgc_walk_backoff_len *= 2
		}
		return
	}
	vgc_walk_backoff_len = 32 // a parallel cycle that paid: the next back-off is short again
}

// After the count: did this cycle's markers pay off? The cost per marked KB
// with one marker is remembered (a running mean); a parallel cycle no cheaper
// than nine tenths of it — a loaded box where the markers get no cores, or one
// preempted marker holding the cycle's tail — halves the marker count for the
// next 32 parallel cycles, then the configured count is tried again.
fn vgc_mark_adapt(marked u64) {
	// cx-home/v#56 lever 11: a minor cycle takes no part — its mark covers the
	// young set and the dirty cards, not the marked set the rate divides by
	// (a 0.3 ms minor over 49 MB sticky-marked read a rate no full meets,
	// and the full's parallel probes lost against it); a minor's markers
	// come from its own work record (vgc_mark_last_work), without a probe.
	if vgc_minor_this_cycle {
		return
	}
	kb := marked / 1024 + 1
	rate := vgc_mark_last_ns / kb
	// cx-private#1910 cut 1: a concurrent cycle's mark is its middle, run
	// beside the mutators, so it is slower per KB than a stop-the-world mark
	// of the same heap; a parallel probe is judged against the single-marker
	// baseline of its own kind. One baseline for both let a probe of one kind
	// meet the other kind's baseline: the door's first parallel probe landing
	// on a concurrent cycle lost against the start-up's stop-the-world rate,
	// the plan halved to one marker for 32 cycles and never ramped (0 of 189
	// cycles at eight markers against bump H's 158, its stop-the-world cycles
	// marking 62 MB in 20 ms, pause p99 26-28 ms against 5-11).
	mut cm := false
	$if vgc_concurrent ? {
		cm = vgc_cm_this_cycle
	}
	// cx-home/v#52: the back-off counts down on EVERY cycle, the one-marker
	// cycles included. It counted only parallel ones, so a lost two-marker
	// probe (halved to one) was a back-off that never ended: the stores-mt
	// driver at eight threads stayed on one marker for the whole run in three
	// runs of five (a 6 ms middle against 1.1 ms, 570 ms against 220).
	if vgc_mark_backoff > 0 {
		vgc_mark_backoff--
		if vgc_mark_backoff == 0 {
			vgc_mark_n_target = 0
		}
	}
	if vgc_mark_nworkers_cur <= 1 {
		if cm {
			vgc_mark_rate1_cm = if vgc_mark_rate1_cm == 0 {
				rate
			} else {
				(vgc_mark_rate1_cm * 7 + rate) / 8
			}
		} else {
			vgc_mark_rate1 = if vgc_mark_rate1 == 0 { rate } else { (vgc_mark_rate1 * 7 + rate) / 8 }
		}
		// cx-home/v#52: a probe judged against a baseline the start-up's small
		// heap set (145 ns/KB at 6 MB marked against 275 at 22 MB, the same
		// one marker) lost at two markers with 160 and backed off for 32
		// cycles of 275; once the one-marker cycles of the back-off move the
		// baseline past the probe's rate, the probe won after all and the
		// back-off ends
		if vgc_mark_backoff > 0 && vgc_mark_lost_rate > 0 && vgc_mark_lost_cm == cm {
			b1 := if cm { vgc_mark_rate1_cm } else { vgc_mark_rate1 }
			if vgc_mark_lost_rate * 10 <= b1 * 9 {
				vgc_mark_backoff = 0
				vgc_mark_n_target = 0
				vgc_mark_lost_rate = 0
			}
		}
		return
	}
	if vgc_mark_backoff > 0 || vgc_mark_n_target > 0 {
		return
	}
	base := if cm { vgc_mark_rate1_cm } else { vgc_mark_rate1 }
	if base > 0 && rate * 10 > base * 9 {
		mut n := vgc_mark_nworkers_cur / 2
		if n < 1 {
			n = 1
		}
		vgc_mark_n_target = n
		vgc_mark_backoff = 32
		vgc_mark_lost_rate = rate
		vgc_mark_lost_cm = cm
	}
}

// Drain the grey set with every marker of this cycle. Mutators are stopped; the
// pool threads run vgc_drain_mark_parallel for the same generation and the
// collector takes slot 0. The collector returns only when every pool thread
// has reported the cycle done, so no marker ever touches the queue outside
// this stop.
fn vgc_parallel_mark() {
	n := vgc_mark_nworkers_cur
	vgc_heap.gc_nworkers = n
	if n <= 1 {
		if vgc_minor_scan_on {
			vgc_minor_scan(0)
		}
		vgc_drain_mark_work(0)
		return
	}
	vgc_work_flush_local(0) // the roots go to the shared list, so the pool starts with work
	vgc_pool_run(vgc_pool_phase_mark, n)
}

// Run one phase of this cycle on the pool (cx-home/v#16): publish the phase
// and its thread count, advance the generation, take slot 0, and return only
// when every pool thread has reported the phase done — so no pool thread
// touches the heap outside this stop, and the next phase starts on a joined
// pool. Each phase of a cycle is one generation.
// cx-home/v#68's hook: the lock a starting pool thread waits on (a test mutator
// holds it most of the time; a stop that catches it holding keeps it held).
pub fn vgc_test_lock_hold() {
	C.vgc_atomic_store_u32(&vgc_test_lock, 1)
}

pub fn vgc_test_lock_release() {
	C.vgc_atomic_store_u32(&vgc_test_lock, 0)
}

fn vgc_pool_run(phase u32, n int) {
	vgc_pool_phase = phase
	vgc_pool_phase_n = n
	C.vgc_atomic_store_u32(&vgc_mark_idle, 0)
	C.vgc_atomic_store_u32(&vgc_mark_done, 0)
	_ = C.vgc_atomic_add_u32(&vgc_mark_go, 1)
	C.vgc_mark_wake(&vgc_mark_go)
	vgc_pool_phase_run(phase, 0, n)
	if C.vgc_atomic_load_u32(&vgc_mark_done) >= u32(vgc_mark_pool_n) {
		return
	}
	// the join: slot 0 waits for the pool threads (a wait — cx-home/v#42)
	wcpu := vgc_wait_cpu_begin()
	mut spins := 0
	for C.vgc_atomic_load_u32(&vgc_mark_done) < u32(vgc_mark_pool_n) {
		spins++
		if spins > 256 {
			C.vgc_yield()
		} else {
			C.vgc_cpu_pause()
		}
	}
	vgc_wait_cpu_end(wcpu)
}

// One thread's share of a phase.
fn vgc_pool_phase_run(phase u32, slot int, n int) {
	if phase == vgc_pool_phase_mark {
		vgc_drain_mark_parallel(slot, n)
	} else if phase == vgc_pool_phase_clear {
		vgc_walk_clear(slot, n)
	} else if phase == vgc_pool_phase_count {
		vgc_walk_count(slot, n)
	} else if phase == vgc_pool_phase_sweep {
		vgc_walk_sweep(slot, n)
	} else if phase == vgc_pool_phase_rescan {
		vgc_rescan_walk(slot, n)
	} else if phase == vgc_pool_phase_roots_data {
		vgc_roots_data_slice(slot, n)
	} else if phase == vgc_pool_phase_roots_stacks {
		vgc_roots_stacks_slice(slot, n)
	}
}

// A pool thread: never registered, holds no mutator roots, allocates nothing
// from the heap. It waits on the generation, drains the cycle it was woken for
// (every pool thread is a marker of every parallel cycle), reports done.
fn vgc_mark_worker_main() {
	if vgc_test_pool_arrive {
		// cx-home/v#68's hook (VGC_TEST_POOL_ARRIVE): arrive only while no mutator
		// holds vgc_test_lock
		for C.vgc_atomic_load_u32(&vgc_test_lock) != 0 {
			C.vgc_yield()
		}
	}
	slot := int(C.vgc_atomic_add_u32(&vgc_mark_pool_next, 1)) // 1-based; the collector is 0
	// the generation at creation, not 0: a pool that grows after cycle G starts
	// its new threads at G, so they wait for G+1 (vgc_mark_spawn_gen above). The
	// collector cannot move it on before this read: the next plan runs only after
	// this cycle's collector has counted this thread done.
	mut seen := C.vgc_atomic_load_u32(&vgc_mark_spawn_gen)
	for {
		// The phases of one cycle follow each other within microseconds (clear,
		// then the root scan, mark, count, sweep): spin a little for the next
		// generation before sleeping on it, so a cycle pays one wake, not four.
		mut sp := 0
		for sp < 8192 && C.vgc_atomic_load_u32(&vgc_mark_go) == seen {
			C.vgc_cpu_pause()
			sp++
		}
		C.vgc_mark_wait(&vgc_mark_go, seen)
		g := C.vgc_atomic_load_u32(&vgc_mark_go)
		if g == seen {
			continue
		}
		seen = g
		ph := vgc_pool_phase
		n := vgc_pool_phase_n
		if slot < n {
			vgc_pool_phase_run(ph, slot, n)
		}
		_ = C.vgc_atomic_add_u32(&vgc_mark_done, 1)
	}
}

// Scan one grey object: every word conservatively. NOTE: precise per-span ptrmap
// scanning is UNSOUND here and was removed — a span serves one size CLASS, but
// real workloads pack many different TYPES (and conservative ptrmap==0
// allocations) into the same size class. The span records only the FIRST typed
// alloc's ptrmap (vgc_malloc_typed_opts "first typed allocation wins") and
// applies it to every object, so any object whose real pointer layout differs
// has live child pointers skipped -> reclaimed-while-reachable (observed as
// corrupted results under a deep alloc-heavy serial fold). Conservative
// scanning finds every pointer (may over-retain, never under-retains).
@[inline]
// VGC_ScanCur is what a drain loop carries from one grey object to the next
// (https://github.com/cx-home/v/issues/134 slice V4; vgc_mark_scan_obj): the
// arena the last pointer resolved in — its base, the bytes its page map
// covers, the map — and the objects and bytes drained since the last
// vgc_meter_drain_flush (VGC_GCTRACE=2's drain line).
struct VGC_ScanCur {
mut:
	abase  usize
	acover usize
	amap   &&VGC_Span = unsafe { nil }
	objs   u64
	bytes  u64
}

// vgc_meter_drain_flush adds a drain loop's own counts to marker w's counters
// (vgc_meter_drain's first two) and clears them.
@[noinline; vgc_no_wb]
fn vgc_meter_drain_flush(mut cur VGC_ScanCur, w int) {
	if cur.objs != 0 {
		vgc_mtr_w[w * 8] += cur.objs
		vgc_mtr_w[w * 8 + 1] += cur.bytes
		cur.objs = 0
		cur.bytes = 0
	}
}

// vgc_meter_drain_rest: vgc_meter_drain's permanent and one-object-span counts
// for an object whose first two counts are in a VGC_ScanCur.
@[noinline]
fn vgc_meter_drain_rest(span &VGC_Span, obj_addr usize, w int) {
	o := w * 8
	sz := u64(span.elem_size)
	if span.perm != 0 && span.perm_bits != unsafe { nil } && span.elem_size != 0
		&& C.vgc_bitmap_get(span.perm_bits, u32((obj_addr - span.base) / usize(span.elem_size))) != 0 {
		vgc_mtr_w[o + 2]++
		vgc_mtr_w[o + 3] += sz
	}
	if span.nelems == 1 {
		vgc_mtr_w[o + 4]++
		vgc_mtr_w[o + 5] += sz
	}
}

// vgc_mark_new: vgc_shade from its allocation test on, for a slot whose mark
// bit read clear (vgc_mark_scan_obj's word loop): an allocated slot is marked
// (atomically when the cycle has more than one marker or a mutator may set
// the same byte) and, when it may hold pointers, queued.
@[noinline]
fn vgc_mark_new(span &VGC_Span, obj_idx u32, w int) {
	if span.alloc_bits == unsafe { nil } || C.vgc_bitmap_get(span.alloc_bits, obj_idx) == 0 {
		return
	}
	mut was := 0
	$if vgc_concurrent ? {
		was = C.vgc_bitmap_test_and_set_atomic(span.mark_bits, obj_idx)
	} $else {
		was = if vgc_mark_nworkers_cur > 1 {
			C.vgc_bitmap_test_and_set_atomic(span.mark_bits, obj_idx)
		} else {
			C.vgc_bitmap_test_and_set(span.mark_bits, obj_idx)
		}
	}
	if was == 0 && !span.noscan {
		vgc_work_put(span.base + usize(obj_idx) * usize(span.elem_size), w)
	}
}

// vgc_mark_scan_obj scans one grey object for a drain loop: every word is
// answered as vgc_shade answers it (vgc_mark_scan_obj_full reads each word
// through vgc_shade itself), at a fifth of the instructions a pointer word
// (https://github.com/cx-home/v/issues/134 slice V4: 161 before in
// bench/parallel-alloc/vgc_drain_word_test.v). What it does not repeat a word:
//  - the arena of the last pointer is held in cur (and in three locals while
//    an object is read): a word into the same arena finds its span by a
//    subtraction, a compare and one load of the arena's page map. An arena's
//    base, size and map never change once the arena is published and no
//    arena is ever released, so they stay true from object to object; the
//    slot itself is ACQUIRE-loaded as vgc_find_span loads it. Any other word
//    takes vgc_shade's own tests — the closure range, the arenas' hull — and
//    vgc_find_arena, the full search, whose arena is held from then on. A
//    closure's address lies in no arena, so the arena test may come first;
//  - the mark bit is read before the allocation bit: a word naming a marked
//    slot is done whatever the allocation bit says (vgc_shade would test the
//    allocation bit, then find the mark set and do nothing, or find the slot
//    free and do nothing). A slot not marked yet goes to vgc_mark_new: the
//    allocation test, the set and vgc_work_put, as in vgc_shade;
//  - VGC_GCTRACE=2's count of the drained objects is kept in cur and added
//    to the marker's counters when the drain loop ends (vgc_meter_drain_flush).
// A -d vgc_cm_verify or -d vgc_rootdiag build and VGC_GCTRACE=3 (whose
// pointer counts are vgc_shade's) read every object through
// vgc_mark_scan_obj_full.
// @[vgc_no_wb]: the only stores here are into cur, a local of the drain loop
// (the stack of a marker, never a heap object) — the barrier's gate on each
// was a card call an object.
@[vgc_no_wb]
fn vgc_mark_scan_obj(obj_addr usize, w int, mut cur VGC_ScanCur) {
	$if vgc_cm_verify ? {
		vgc_mark_scan_obj_full(obj_addr, w)
		return
	}
	$if vgc_rootdiag ? {
		vgc_mark_scan_obj_full(obj_addr, w)
		return
	}
	tr := vgc_gctrace
	if tr >= 3 {
		vgc_mark_scan_obj_full(obj_addr, w)
		return
	}
	mut abase := cur.abase
	mut acover := cur.acover
	mut amap := cur.amap
	ooff := obj_addr - abase
	span := if ooff < acover {
		unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&amap[ooff / vgc_page_size]))))) }
	} else {
		vgc_find_span(voidptr(obj_addr))
	}
	if span == unsafe { nil } || span.noscan {
		return
	}
	obj_size := usize(span.elem_size)
	if tr >= 2 {
		cur.objs++
		cur.bytes += u64(obj_size)
		if span.perm != 0 || span.nelems == 1 {
			vgc_meter_drain_rest(span, obj_addr, w)
		}
	}
	hi := obj_addr + obj_size
	if obj_size < sizeof(usize) {
		return
	}
	last := hi - sizeof(usize) // a word at addr <= last ends by hi
	alo := vgc_arena_lo
	alen := vgc_arena_hi - alo
	mut addr := (obj_addr + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	for addr <= last {
		mut val := C.vgc_load_word(addr)
		addr += sizeof(usize)
		mut off := val - abase
		if off >= acover {
			// not in the arena of the last pointer (or no pointer yet)
			if val - vgc_closure_lo < vgc_closure_len {
				// cx-home/v#105: a closure slot keeps its context
				val = vgc_closure_ctx_of(val)
			}
			if val - alo >= alen {
				continue
			}
			ai := vgc_find_arena(val)
			if ai < 0 {
				continue
			}
			a := vgc_arena_at(ai)
			abase = a.base
			acover = (a.size / vgc_page_size) * vgc_page_size
			amap = a.page_span
			off = val - abase
			if off >= acover {
				continue
			}
		}
		wspan := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&amap[off / vgc_page_size]))))) }
		if wspan == unsafe { nil } || !wspan.in_use {
			continue
		}
		es := usize(wspan.elem_size)
		if es == 0 {
			continue
		}
		obj_idx := u32((val - wspan.base) / es)
		if obj_idx >= wspan.nelems {
			continue
		}
		mbits := wspan.mark_bits
		if mbits == unsafe { nil } || C.vgc_bitmap_get(mbits, obj_idx) != 0 {
			continue
		}
		vgc_mark_new(wspan, obj_idx, w)
	}
	cur.abase = abase
	cur.acover = acover
	cur.amap = amap
}

// vgc_mark_scan_obj_full: one grey object, every word through vgc_shade (the
// verifier's, the root diagnostic's and VGC_GCTRACE=3's path).
fn vgc_mark_scan_obj_full(obj_addr usize, w int) {
	span := vgc_find_span(voidptr(obj_addr))
	if span == unsafe { nil } || span.noscan {
		return
	}
	obj_size := usize(span.elem_size)
	if vgc_gctrace >= 2 {
		vgc_meter_drain(span, obj_addr, w)
	}
	$if vgc_cm_verify ? {
		// the holder of a watched word: the grey object whose words name a
		// watched address (0x191a its address, 0x191b its span's permanence —
		// bit 0 the span holds permanent objects, bit 1 this object is one —
		// with the class index and the pass, 0x191c the word's offset)
		if vgc_cmv_watch_hi != 0 {
			mut a := obj_addr & ~(usize(sizeof(usize)) - 1)
			for a + sizeof(usize) <= obj_addr + obj_size {
				val := C.vgc_load_word(a)
				if val >= vgc_cmv_watch_lo && val < vgc_cmv_watch_hi {
					oi := u32((obj_addr - span.base) / usize(span.elem_size))
					mut pf := u64(0)
					if span.perm != 0 {
						pf |= 1
					}
					if span.perm_bits != unsafe { nil } && oi < span.nelems
						&& C.vgc_bitmap_get(span.perm_bits, oi) != 0 {
						pf |= 2
					}
					C.vgc_say(0x191a, u64(obj_addr))
					C.vgc_say(0x191b,
						pf | u64(span.class_idx) << 8 | u64(vgc_cmv_in_verify) << 16 | u64(span.elem_size) << 24)
					C.vgc_say(0x191c, u64(a - obj_addr))
				}
				a += sizeof(usize)
			}
		}
	}
	$if vgc_cm_verify ? {
		// https://github.com/cx-home/v/issues/132: the re-mark (one marker) at a
		// permanent object with a shadow — a word equal to its shadow is followed
		// only to a permanent object or one the cycle marked (vgc_cmv_shadow_of
		// doc); https://github.com/cx-home/v/issues/150: at any object with a
		// shadow under the young regime. The cycle's own mark writes the shadow.
		if vgc_cmv_in_verify == 0 {
			vgc_cmv_shadow_obj(span, obj_addr, obj_addr + obj_size)
		} else if span.elem_size != 0 && obj_addr >= span.base {
			oi := u32((obj_addr - span.base) / usize(span.elem_size))
			perm := span.perm != 0 && span.perm_bits != unsafe { nil } && oi < span.nelems
				&& C.vgc_bitmap_get(span.perm_bits, oi) != 0
			if perm || (vgc_young_mode != 0 && oi < span.nelems) {
				start := (obj_addr + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
				sh := vgc_cmv_shadow_of(span, start, false)
				if sh != unsafe { nil } {
					mut a := start
					mut k := 0
					for a + sizeof(usize) <= obj_addr + obj_size {
						val := C.vgc_load_word(a)
						if val != 0 {
							if unsafe { sh[k] } == 1 && vgc_cmv_fh_word(val) {
								// https://github.com/cx-home/v/issues/121 S1f: the word's
								// target was freed by the program and is on hold — the
								// shadow as a scan would write it now, nothing followed
								unsafe {
									sh[k] = val
								}
								vgc_cmv_fh_words++
							} else if val == unsafe { sh[k] } {
								left := vgc_cmv_stale
								vgc_cmv_perm_only = 1
								vgc_shade(val, w)
								vgc_cmv_perm_only = 0
								if vgc_cmv_stale != left && left < 40 {
									C.vgc_say(0x191e, u64(obj_addr))
									C.vgc_say(0x191f, u64(a - obj_addr))
									C.vgc_say(0x1925, u64(span.elem_size))
								}
							} else {
								vgc_shade(val, w)
							}
						}
						a += sizeof(usize)
						k++
					}
					return
				}
			}
		}
	}
	vgc_scan_range(obj_addr, obj_addr + obj_size, w)
}

// Drain the mark work queue on one marker (translated from Go's gcDrain()).
fn vgc_drain_mark_work(w int) {
	mut cur := VGC_ScanCur{}
	for {
		obj_addr := vgc_work_get(w)
		if obj_addr == 0 {
			break
		}
		vgc_mark_scan_obj(obj_addr, w, mut cur)
	}
	vgc_meter_drain_flush(mut cur, w)
}

// Drain as one of n markers. A marker whose local buffer and the shared list
// are both empty counts itself idle and spins (yielding the core after a
// while); the cycle's grey set is empty when every marker is idle (new work
// comes only from a marker that is not), and a marker seeing the shared list
// refilled leaves the idle count to take it. A marker holding more than
// vgc_work_balance_min entries while others idle and the shared list is empty
// publishes the older half (Go's gcWork.balance; cx-home/v#56 lever 13), so
// neither a tree's short grey stack nor the tail of a cycle is one marker's walk.
// A minor's mark begins with its scans (vgc_minor_scan): a marker in them is not idle, so no other
// one ends the phase before the last piece is read.
fn vgc_drain_mark_parallel(w int, n int) {
	if vgc_minor_scan_on {
		vgc_minor_scan(w)
	}
	mut cur := VGC_ScanCur{}
	for {
		obj_addr := vgc_work_get(w)
		if obj_addr != 0 {
			vgc_mark_scan_obj(obj_addr, w, mut cur)
			vgc_mark_objs[w * 16]++
			if C.vgc_atomic_load_u32(&vgc_mark_idle) > 0
				&& unsafe { voidptr(vgc_heap.work_full) } == unsafe { nil } {
				vgc_work_balance(w)
			}
			continue
		}
		_ = C.vgc_atomic_add_u32(&vgc_mark_idle, 1)
		// slot 0 (the collecting thread) waiting for the other markers is a
		// wait (cx-home/v#42); the pool threads' clocks are not the pacer's
		wcpu := if w == 0 { vgc_wait_cpu_begin() } else { u64(0) }
		mut spins := 0
		for {
			if C.vgc_atomic_load_u32(&vgc_mark_idle) >= u32(n) {
				vgc_wait_cpu_end(wcpu)
				vgc_meter_drain_flush(mut cur, w)
				return
			}
			if unsafe { voidptr(vgc_heap.work_full) } != unsafe { nil } {
				_ = C.vgc_atomic_sub_u32(&vgc_mark_idle, 1)
				break
			}
			spins++
			if spins > 256 {
				C.vgc_yield()
			} else {
				C.vgc_cpu_pause()
			}
		}
		vgc_wait_cpu_end(wcpu)
	}
}

// Precise pointer scanning: use the pointer bitmap to scan only
// word offsets known to contain pointers. Much faster than conservative.
fn vgc_scan_precise(obj_addr usize, ptrmap u64, ptr_words u8) {
	mut mask := ptrmap
	word_size := sizeof(usize)
	for mask != 0 {
		// Find lowest set bit (next pointer offset)
		mut bit := u8(0)
		mut m := mask
		// Count trailing zeros to find the bit position
		if m & 0xFFFFFFFF == 0 {
			bit += 32
			m >>= 32
		}
		if m & 0xFFFF == 0 {
			bit += 16
			m >>= 16
		}
		if m & 0xFF == 0 {
			bit += 8
			m >>= 8
		}
		if m & 0xF == 0 {
			bit += 4
			m >>= 4
		}
		if m & 0x3 == 0 {
			bit += 2
			m >>= 2
		}
		if m & 0x1 == 0 {
			bit += 1
		}
		// Read the pointer at this offset
		ptr_addr := obj_addr + usize(bit) * word_size
		val := C.vgc_load_word(ptr_addr)
		if val != 0 {
			vgc_shade(val, 0)
		}
		// Clear this bit and continue
		mask &= mask - 1
	}
}

// ============================================================
// Work queue (translated from Go's mgcwork.go)
// ============================================================

// The grey set (cx-home/v#16): each marker pushes to and pops from its own
// current buffer (vgc_mark_local[w], 256 slots); a full one is published to the
// shared work_full list and an empty one taken from work_empty (or carved),
// both under work_lock, so the lock is taken once per 256 objects, not per
// pointer. One marker pays the same.
@[inline]
fn vgc_work_put(addr usize, w int) {
	mut buf := unsafe { &VGC_WorkBuf(voidptr(vgc_mark_local[w])) }
	if buf == unsafe { nil } || buf.nobj >= 256 {
		C.vgc_mutex_lock(&vgc_heap.work_lock)
		if buf != unsafe { nil } {
			unsafe {
				buf.next = vgc_heap.work_full
				vgc_heap.work_full = buf
			}
		}
		mut nb := vgc_heap.work_empty
		if nb != unsafe { nil } {
			unsafe {
				vgc_heap.work_empty = nb.next
			}
		} else {
			nb = vgc_workbuf_carve()
		}
		C.vgc_mutex_unlock(&vgc_heap.work_lock)
		if nb == unsafe { nil } {
			vgc_mark_local[w] = 0
			return
		}
		unsafe {
			nb.nobj = 0
			nb.next = nil
		}
		vgc_mark_local[w] = usize(voidptr(nb))
		buf = nb
	}
	unsafe {
		buf.obj[buf.nobj] = addr
		buf.nobj++
	}
}

// Pop from the marker's buffer; when it is empty, trade it for a full one from
// the shared list. 0 = nothing local and nothing shared (the marker's empty
// buffer stays its current one).
fn vgc_work_get(w int) usize {
	mut buf := unsafe { &VGC_WorkBuf(voidptr(vgc_mark_local[w])) }
	if buf != unsafe { nil } && buf.nobj > 0 {
		unsafe {
			buf.nobj--
			return buf.obj[buf.nobj]
		}
	}
	C.vgc_mutex_lock(&vgc_heap.work_lock)
	mut fb := vgc_heap.work_full
	if fb != unsafe { nil } {
		unsafe {
			vgc_heap.work_full = fb.next
		}
		if buf != unsafe { nil } {
			unsafe {
				buf.next = vgc_heap.work_empty
				vgc_heap.work_empty = buf
			}
		}
	}
	C.vgc_mutex_unlock(&vgc_heap.work_lock)
	if fb == unsafe { nil } {
		return 0
	}
	unsafe {
		fb.next = nil
	}
	vgc_mark_local[w] = usize(voidptr(fb))
	unsafe {
		fb.nobj--
		return fb.obj[fb.nobj]
	}
}

// Move half of the marker's local buffer (when it holds more than
// vgc_work_balance_min entries) into a buffer published on the shared list,
// for the idle markers — the OLDER half, the bottom of the stack.
// cx-home/v#56 lever 13: a depth-first mark of a tree holds one pending child
// a level, so its grey stack is about the tree's depth and never fills a
// 256-entry buffer: the balance is the only way the other markers get any of
// it. It shared only from 64 entries, and handed out the newest half: a
// binary tree of 19 levels was walked by one marker while the others spun
// (vgc_mark_balance_test: mshare 100 at two markers, 99 at four), and
// binary-trees 18 marked its 32 MB at the one-marker time, 12–13 ms against
// the old collector's 6.3–9.2. Go's gcWork.balance shares from more than four
// (mgcwork.go); the older half is the work pushed first — in a depth-first
// walk the siblings nearest the root, the largest subtrees — so an idle
// marker takes a large share in one hand-off and the busy one keeps the
// small, recent entries it is about to pop.
fn vgc_work_balance(w int) {
	mut buf := unsafe { &VGC_WorkBuf(voidptr(vgc_mark_local[w])) }
	if buf == unsafe { nil } || buf.nobj <= vgc_work_balance_min {
		return
	}
	C.vgc_mutex_lock(&vgc_heap.work_lock)
	mut nb := vgc_heap.work_empty
	if nb != unsafe { nil } {
		unsafe {
			vgc_heap.work_empty = nb.next
		}
	} else {
		nb = vgc_workbuf_carve()
	}
	if nb == unsafe { nil } {
		C.vgc_mutex_unlock(&vgc_heap.work_lock)
		return
	}
	half := buf.nobj / 2
	unsafe {
		for i in 0 .. half {
			nb.obj[i] = buf.obj[i]
		}
		for i in half .. buf.nobj {
			buf.obj[i - half] = buf.obj[i]
		}
		nb.nobj = half
		buf.nobj -= half
		nb.next = vgc_heap.work_full
		vgc_heap.work_full = nb
	}
	C.vgc_mutex_unlock(&vgc_heap.work_lock)
}

// Publish the marker's current buffer to the shared list (the collector's root
// buffer before the pool starts), so the first pool thread to look finds work.
fn vgc_work_flush_local(w int) {
	mut buf := unsafe { &VGC_WorkBuf(voidptr(vgc_mark_local[w])) }
	if buf == unsafe { nil } {
		return
	}
	C.vgc_mutex_lock(&vgc_heap.work_lock)
	if buf.nobj > 0 {
		unsafe {
			buf.next = vgc_heap.work_full
			vgc_heap.work_full = buf
		}
	} else {
		unsafe {
			buf.next = vgc_heap.work_empty
			vgc_heap.work_empty = buf
		}
	}
	C.vgc_mutex_unlock(&vgc_heap.work_lock)
	vgc_mark_local[w] = 0
}

// ============================================================
// Write barrier (translated from Go's gcWriteBarrier / wbBufFlush)
// ============================================================

// Write barrier: called when a pointer field is written during mark phase.
// Uses Dijkstra-style insertion barrier - shade the new pointer.
fn vgc_write_barrier(new_val voidptr) {
	if C.vgc_atomic_load_u32(&vgc_heap.wb_enabled) == 0 {
		return
	}
	if new_val == unsafe { nil } {
		return
	}
	// Shade the new pointer (mark it grey)
	vgc_shade(usize(new_val), 0)
}

// vgc_wb_store is the concurrent-mark write barrier emitted by codegen (and
// called by the builtin bulk mutators) immediately BEFORE a pointer store into a
// possibly-heap location. It is a card / "dirty-span" insertion barrier: it marks
// the target object's span DIRTY (one idempotent atomic byte store), and the
// collector re-scans every dirty span at mark-termination (vgc_rescan_dirty_spans).
// Re-scanning the span conservatively shades every heap pointer its objects now
// hold — a superset of the Dijkstra insertion barrier (which shades exactly the
// newly-stored referent) — so it closes the "hide a white behind a black" hazard.
//
// Why dirty-span (not immediate shade) and why BEFORE the store: this collector
// suspends mutators with OS-level mach suspend, NOT cooperative safepoints, so a
// mutator can be frozen MID-BARRIER. An immediate-shade barrier that enqueues the
// new value to the mark queue can lose the enqueue if frozen between the slot
// write and the count bump (-> silent live reclamation). The dirty mark is a
// single store and is emitted BEFORE the pointer store, so: frozen before the
// dirty mark -> the pointer store also has not run -> no hazard; frozen after the
// dirty mark -> the span is dirty and will be re-scanned. Proven in
// bench/parallel-alloc/cm_barrier_proto.c (hazard 3: dirty-after+freeze is
// provably unsound, dirty-before is sound under every freeze).
//
// The barrier never touches the mark work queue, so during the concurrent middle
// the queue stays collector-exclusive. Off-cycle (wb_enabled == 0) it is a single
// atomic load + return; under the default build (no `vgc_concurrent` define)
// codegen emits NO calls at all, so the STW collector stays byte-identical.
//
// @[export] (not @[markused]): the only callers are codegen-emitted C (the
// per-store barrier in assign.v) + the builtin bulk mutators, so `-skip-unused`
// would otherwise prune it (it is unreferenced in the V call graph) — leaving the
// emitted `vgc_wb_store(...)` calls undeclared. Export forces retention and emits
// an early prototype under the exact C name codegen uses.
// cx-home/v#15 lever 2: wb_enabled is a mode word. Bit 0 is the concurrent
// middle (every scan span a store targets is dirtied, as above); bit 1 is the
// permanent generation's regime (vgc_perm_on, from the promotion cycle on):
// a store into a PERMANENT span dirties it in and out of a cycle, and codegen
// calls this barrier before AND after the store (assign.v
// gen_cm_write_barrier), so a dirty bit the collector cleared between the two
// calls — a cycle that ran while the right-hand side was evaluated, or a
// mutator suspended between the call and its store — is set again after the
// store landed and the next cycle re-scans the span. Off-cycle and before the
// promotion it is a single atomic load + return; the dirty bit is read before
// it is written, so a span already dirty costs no store.
@[export: 'vgc_wb_store']
pub fn vgc_wb_store(obj voidptr) {
	$if vgc_concurrent ? {
		$if vgc_wb_count ? {
			C.vgc_atomic_add_u64(&vgc_wb_calls, 1)
		}
		mode := C.vgc_atomic_load_u32(&vgc_heap.wb_enabled)
		if mode == 0 {
			return
		}
		if obj == unsafe { nil } {
			return
		}
		if (mode & 1) == 0 {
			// the permanent or the young regime alone: the page's card, set when
			// not set (vgc_young_mode doc); the stop reads it as the span's dirty
			// bit. The card is found from the address by one shift (cx-home/v#56
			// lever 10: the tables by chunk, vgc_chunk_cards) — no arena lookup
			// on this path, in or out of line.
			vgc_card_mark(usize(obj))
			return
		}
		span := vgc_find_span(obj)
		if span != unsafe { nil } && span.in_use && !span.noscan {
			if (mode & 1) != 0 || span.perm != 0 {
				if C.vgc_atomic_load_u32(&span.dirty) == 0 {
					unsafe {
						C.vgc_atomic_store_u32(&(&VGC_Span(span)).dirty, 1)
					}
				}
			}
		}
	}
}

// cx-core-code#392 K1: the dirty mark is one BIT for 64 B of heap (a
// granule, 1 << vgc_wb_gran_shift), eight granules a card byte (512 B,
// 1 << vgc_wb_card_shift), 16 bytes an 8 KB page, 128 KB a 64 MB chunk
// (vgc_chunk_cards_n). Before, one byte marked a whole page, so one store into
// any object of a permanent span — or a young object's first stores in one of
// its free slots — re-scanned every permanent object of the span (the design's
// probe: no store into a permanent object at all re-scanned 79,727 of 80,000
// a cycle). The gate (cgen's vgc_wb_gate_card, the native header's) tests the
// bit of the address it is given and calls vgc_wb_store when it is clear;
// the stop reads a page dirty when any of its bits is set (vgc_cards_take, the
// minor cycle's vgc_minor_cards), and a plain stop-the-world cycle re-scans
// only the permanent objects that overlap a set bit (vgc_cards_take_sel).
const vgc_wb_gran_shift = 6
const vgc_wb_gran = usize(1) << vgc_wb_gran_shift
const vgc_wb_card_shift = vgc_wb_gran_shift + 3
// the card bytes of one 8 KB page, and the words they make
const vgc_page_card_bytes = usize(1) << (vgc_page_shift - vgc_wb_card_shift)
const vgc_page_card_words = int(vgc_page_card_bytes / 8)
// the granules of one page
const vgc_page_grans = vgc_page_size >> vgc_wb_gran_shift

// vgc_page_cards_any: any bit set in the page's cards at c (8-aligned)
@[inline]
fn vgc_page_cards_any(c &u8) bool {
	w := unsafe { &u64(voidptr(c)) }
	mut any := u64(0)
	for i in 0 .. vgc_page_card_words {
		any |= unsafe { w[i] }
	}
	return any != 0
}

// vgc_page_cards_zero clears the page's cards at c
@[inline]
fn vgc_page_cards_zero(c &u8) {
	w := unsafe { &u64(voidptr(c)) }
	for i in 0 .. vgc_page_card_words {
		unsafe {
			w[i] = 0
		}
	}
}

// vgc_card_ptr is the card byte of addr's 512 B — a byte in its chunk's table
// (cx-home/v#56 lever 10), the bit of its 64 B granule in it
// (vgc_card_bit) — or nil when no arena touches that chunk.
@[inline]
fn vgc_card_ptr(addr usize) &u8 {
	t := C.vgc_chunk_cards_of(addr)
	if t == unsafe { nil } {
		return unsafe { nil }
	}
	return unsafe { &u8(voidptr(usize(t) + ((addr >> vgc_wb_card_shift) & (vgc_chunk_cards_n - 1)))) }
}

@[inline]
fn vgc_card_bit(addr usize) u8 {
	return u8(1) << ((addr >> vgc_wb_gran_shift) & 7)
}

// vgc_card_mark sets the bit of the granule addr lies in, when it is not set
// (the barrier's one idempotent atomic byte or).
@[inline]
fn vgc_card_mark(addr usize) {
	card := vgc_card_ptr(addr)
	if card != unsafe { nil } {
		m := vgc_card_bit(addr)
		if (unsafe { *card } & m) == 0 {
			_ = C.vgc_atomic_fetch_or_u8(card, m)
		}
	}
}

// Drain at most `budget` grey objects, returning the number actually scanned.
// Used by GC-assist: a mutator that allocates during the concurrent mark pays
// down a proportional slice of mark work so allocation cannot outrun marking
// (Go's gcAssist model). Returns 0 when the grey set is empty (mark is keeping up).
fn vgc_drain_mark_work_n(budget int) int {
	mut done := 0
	for done < budget {
		obj_addr := vgc_work_get(0)
		if obj_addr == 0 {
			break
		}
		span := vgc_find_span(voidptr(obj_addr))
		if span == unsafe { nil } || span.noscan {
			continue
		}
		obj_size := usize(span.elem_size)
		$if vgc_cm_verify ? {
			vgc_cmv_shadow_obj(span, obj_addr, obj_addr + obj_size)
		}
		vgc_scan_range(obj_addr, obj_addr + obj_size, 0)
		done++
	}
	return done
}

// ============================================================
// Mark-closure verifier (DEBUG, -d vgc_verify) — soundness oracle.
// ============================================================
//
// Invariant a correct tracing collector must hold at mark termination: every
// object reachable from a MARKED (live) object is itself MARKED. If a marked
// object holds a pointer to an allocated-but-UNMARKED object, the about-to-run
// sweep will reclaim a live object -> use-after-free. This pass walks the whole
// heap once and reports every such violation. It runs entirely while the world
// is stopped (right before sweep), so it adds latency but introduces NO new race
// and does NOT change mutator/collector interleaving — the residual UAF survives
// instrumentation precisely because per-word probes shift that interleaving;
// this oracle cannot, by construction.
//
// SCAN referrer  => the real mark scanned this object yet left a child unmarked:
//                   a mark-fixpoint / work-queue-drop bug (definite).
// NOSCAN referrer => the object was allocated noscan but holds a live pointer:
//                   a noscan-misclassification candidate. (Conservative caveat:
//                   noscan bytes are not real pointers, so a value that merely
//                   *looks* like a heap pointer can false-positive; confirm via
//                   the object's size class / recorded type.)
fn vgc_verify_mark_closure() {
	vgc_verify_mark_closure_n(true)
}

// vgc_verify_mark_closure_n walks the heap as vgc_verify_mark_closure says and
// answers the violation count; report=false prints nothing (cx-home/v#105 R4's
// selftest counts the violations one changed mark bit makes).
fn vgc_verify_mark_closure_n(report bool) int {
	mut violations := 0
	mut scan_viol := 0
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span == unsafe { nil } || !span.in_use || span.elem_size == 0 {
			continue
		}
		if span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil } {
			continue
		}
		$if vgc_closlean ? {
			// #145 deep-fix A: LEAN closure check — skip NOSCAN referrer spans. They
			// produced 100% false positives (stale recycled-tail bytes misread as
			// pointers; killed by full-slot zerofill) and SCAN-type violations were
			// already 0. Scanning only SCAN spans removes the dominant cost (text/buffer
			// noscan spans are the bulk of the heap) so the check is cheap enough to run
			// every GC WITHOUT collapsing throughput -> it can coexist with the bf1 UAF
			// oracle. If this stays 0 while bf1 fires => the swept-live victim is
			// unreachable from the marked set = a ROOT miss (mark closure is sound).
			if span.noscan {
				continue
			}
		}
		for oi in 0 .. span.nelems {
			// Only marked + allocated objects are live referrers.
			if C.vgc_bitmap_get(span.alloc_bits, oi) == 0 {
				continue
			}
			if C.vgc_bitmap_get(span.mark_bits, oi) == 0 {
				continue
			}
			obj_addr := span.base + usize(oi) * usize(span.elem_size)
			end := obj_addr + usize(span.elem_size)
			mut addr := obj_addr
			for addr + sizeof(usize) <= end {
				mut val := C.vgc_load_word(addr)
				// cx-home/v#105 R4: a closure word reaches its context, as in vgc_shade
				if val - vgc_closure_lo < vgc_closure_len {
					val = vgc_closure_ctx_of(val)
				}
				if val >= vgc_arena_lo && val < vgc_arena_hi {
					tspan := vgc_find_span(voidptr(val))
					if tspan != unsafe { nil } && tspan.in_use && tspan.elem_size != 0
						&& tspan.alloc_bits != unsafe { nil } && tspan.mark_bits != unsafe { nil } {
						tidx := u32((val - tspan.base) / usize(tspan.elem_size))
						if tidx < tspan.nelems && C.vgc_bitmap_get(tspan.alloc_bits, tidx) != 0
							&& C.vgc_bitmap_get(tspan.mark_bits, tidx) == 0 {
							// Marked referrer -> allocated-but-unmarked referent: closure broken.
							if report && violations < 40 {
								C.vgc_verify_report(u64(if span.noscan { 1 } else { 0 }),
									u64(obj_addr), u64(span.elem_size), u64(addr - obj_addr), u64(
									tspan.base + usize(tidx) * usize(tspan.elem_size)),
									u64(tspan.elem_size))
							}
							violations++
							if !span.noscan {
								scan_viol++
							}
						}
					}
				}
				addr += sizeof(usize)
			}
		}
	}
	if report && violations > 0 {
		// tag 0xC105 = "CLOS(ure)" total; tag 0x5CA0 = SCAN-only (definite-bug) subset.
		C.vgc_say(0xc105, u64(violations))
		C.vgc_say(0x5ca0, u64(scan_viol))
	}
	return violations
}

// vgc_rootfind_active gates the per-region scan: enumerate is only invoked when
// the closure verifier found NOTHING (so any swept-while-live object is a pure
// root miss worth locating). Reset by the caller each cycle.
__global vgc_rootfind_count = u32(0)
__global vgc_segdump_done = false

// vgc_rootfind_region is the C-callback target of vgc_rootfind_enumerate: scan a
// writable, non-arena memory region [lo,hi) for pointers to allocated-but-
// UNMARKED GC objects (objects sweep is about to free). Each such pointer is a
// root the collector's mark MISSED. Classify the holder: inside a registered
// thread's live [stack_lo,stack_hi] (STACKMISS — the stack scan should have
// covered it) vs EXTERNAL (libc heap / anon mmap / TLS / a data segment
// vgc_data_segments does not enumerate — memory the GC never scans).
@[export: 'vgc_rootfind_region']
fn vgc_rootfind_region(lo usize, hi usize, kind int) {
	mut addr := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	for addr + sizeof(usize) <= hi {
		// Per-WORD arena exclusion: if the referrer location itself is GC-arena
		// memory, this is an in-arena (heap→heap) reference — the transitive case
		// the mark-closure verifier already covers, NOT an external root. (Region-
		// level exclusion is too coarse: a /proc/maps mapping can straddle the
		// arena bound.) Only NON-arena holders are true missed roots.
		// cx-home/v#105 R4: the closure range's metadata pages hold every slot's
		// context, a dead slot's too until it is reclaimed — bookkeeping, not a root
		if (addr >= vgc_arena_lo && addr < vgc_arena_hi) || addr - vgc_closure_lo < vgc_closure_len {
			addr += sizeof(usize)
			continue
		}
		mut val := C.vgc_load_word(addr)
		// cx-home/v#105 R4: a closure word held outside the heap reaches its context
		if val - vgc_closure_lo < vgc_closure_len {
			val = vgc_closure_ctx_of(val)
		}
		if val >= vgc_arena_lo && val < vgc_arena_hi {
			span := vgc_find_span(voidptr(val))
			if span != unsafe { nil } && span.in_use && span.elem_size != 0
				&& span.alloc_bits != unsafe { nil } && span.mark_bits != unsafe { nil } {
				// Skip val == span.base: the GC's own span registry (allspans / span
				// structs) holds every span's base pointer; those are bookkeeping, not
				// mutator roots, and would otherwise flood the report.
				if val != span.base {
					tidx := u32((val - span.base) / usize(span.elem_size))
					if tidx < span.nelems && C.vgc_bitmap_get(span.alloc_bits, tidx) != 0
						&& C.vgc_bitmap_get(span.mark_bits, tidx) == 0 {
						mut in_stack := 0
						for i in 0 .. vgc_heap.ncaches {
							c := unsafe { vgc_cache(i) }
							if c.registered && c.stack_lo > 0 && c.stack_hi > c.stack_lo
								&& addr >= c.stack_lo && addr < c.stack_hi {
								in_stack = 1
								break
							}
						}
						if vgc_rootfind_count < 80 {
							C.vgc_rootfind_report(u64(addr), in_stack, u64(span.base +
								usize(tidx) * usize(span.elem_size)), u64(span.elem_size),
								u64(kind))
						}
						vgc_rootfind_count++
					}
				}
			}
		}
		addr += sizeof(usize)
	}
}

// ============================================================
// Sweep phase (translated from Go's mgcsweep.go)
// ============================================================

// Sweep all spans synchronously.
fn vgc_do_sweep() {
	$if vgc_passive ? {
		// #58 SWEEP-TIME coverage re-check: mark-time coverage (0x57ab) is not
		// enough — a peer that un-parks MID-GC mutates between mark and sweep
		// (the where-is-it forensic found victim pointers on frozen stacks that
		// mark never saw => written after mark). Any registered non-self peer
		// that is neither self-parked nor acked-suspended AT SWEEP START is the
		// leaker: 0x57ac + slot index.
		swp_self := C.vgc_get_cache_idx()
		for ci in 0 .. vgc_heap.ncaches {
			cc := unsafe { vgc_cache(ci) }
			if !cc.registered || ci == swp_self || cc.mach_port == 0 {
				continue
			}
			parked_now := C.vgc_atomic_load_u32(&vgc_cache(ci).stopped) != 0
				&& cc.park_seq == C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq)
			if !parked_now && C.vgc_slot_is_acked(ci) == 0 {
				C.vgc_say(0x57ac, u64(u32(ci)))
			}
		}
	}
	$if vgc_keysweep ? {
		unsafe { C.memset(&vgc_ks_tab[0], 0, usize(sizeof(usize)) * usize(vgc_ks_cap)) }
		vgc_ks_count = 0
		vgc_ks_overflow = 0
	}
	$if vgc_cm_verify ? {
		vgc_cmv_fh_sweep() // https://github.com/cx-home/v/issues/121 S1f
		vgc_cmv_shadow_sweep() // https://github.com/cx-home/v/issues/150
	}
	// cx-home/v#16: the per-span bit work on the pool, then the verdicts
	// (recycle / relink) applied here, by this thread, in slot order.
	C.vgc_atomic_store_u32(&vgc_walk_active, 1)
	// https://github.com/cx-home/v/issues/155: with the regime armed the next cycle may be a minor
	vgc_oq_take = vgc_minor_skip && vgc_young_on != 0 && vgc_young_minors > 0
	for w in 0 .. vgc_max_markers {
		vgc_walk_sum[w * 16 + 3] = 0
		vgc_walk_sum[w * 16 + 4] = 0
	}
	vgc_walk_run(vgc_pool_phase_sweep)
	mut oq_kept := u64(0)
	vgc_minor_walk_last = 0
	for w in 0 .. vgc_max_markers {
		vgc_minor_walk_last += vgc_walk_sum[w * 16 + 3]
		oq_kept += vgc_walk_sum[w * 16 + 4]
	}
	if vgc_oq_take {
		C.vgc_atomic_add_u64(&vgc_oq_bytes, oq_kept)
		vgc_oq_on = 1
	}
	if vgc_minor_this_cycle {
		vgc_minor_sweep_spans += vgc_minor_walk_last
	}
	C.vgc_atomic_store_u32(&vgc_walk_active, 0)
	t_walked := C.vgc_now_ns()
	vgc_ph_swalk_ns = t_walked - vgc_ph[6]
	vgc_walk_sweep_apply()
	vgc_ph_sapply_ns = C.vgc_now_ns() - t_walked
	$if vgc_cm_verify ? {
		vgc_cmv_fh_swept() // https://github.com/cx-home/v/issues/121 S1f
	}
	$if vgc_keysweep ? {
		// #58 FORENSIC (world still stopped, sweep just freed): does any REGISTERED
		// thread's scanned window STILL hold a word pointing into an object this
		// sweep freed (scan-class, keys-array-sized)? A hit is the smoking gun for
		// a mark-pipeline miss — the root was VISIBLE at sweep time yet its object
		// was reclaimed — with the exact holder word address. No hits while the
		// DEAD-KEYS interpreter probe still fires means the roots were NOT on any
		// stack during the GC (a stale env copy written after the fact).
		if vgc_ks_count > 0 {
			ks_self := C.vgc_get_cache_idx()
			for ti in 0 .. vgc_heap.ncaches {
				if ti == ks_self {
					// The COLLECTOR's own frames evolved since its mark-time snapshot
					// (sweep locals legitimately reference freed objects) — skip self;
					// only the frozen mutators' windows are meaningful here.
					continue
				}
				tc := unsafe { vgc_cache(ti) }
				if !tc.registered || tc.stack_lo == 0 || tc.stack_hi <= tc.stack_lo {
					continue
				}
				mut w := (tc.stack_lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
				for w + sizeof(usize) <= tc.stack_hi {
					val := C.vgc_load_word(w)
					if val >= vgc_arena_lo && val < vgc_arena_hi {
						if vgc_ks_lookup(val) {
							C.vgc_say(0x5ee9, u64(w)) // holder word (on a scanned stack!)
							C.vgc_say(0x5eea, u64(val)) // the freed object it points to
							C.vgc_say(0x5eeb, u64(u32(ti))) // holder thread cache idx
						}
					}
					w += sizeof(usize)
				}
			}
			if vgc_ks_overflow != 0 {
				C.vgc_say(0x5eec, u64(vgc_ks_overflow)) // candidates dropped (buffer full)
			}
		}
	}
	// cx #360: return long-cold pooled spans' pages to the OS (aged + budgeted;
	// see vgc_pool_trim). After the sweep so this cycle's fresh empties are
	// pooled (and start aging) before the walk. An explicit gc_collect() cycle
	// instead returns the WHOLE pool (cx #52; see vgc_force_collect_release_os).
	// #1892: a frag gate deferred an arena carve to this collection — merge the
	// pool's adjacent free spans first, so the retried request finds its run
	// (and the trim below sees the merged spans).
	// cx-home/v#14: an in-arena carve beside an idle pool asked for the idle
	// runs only (spans pooled by an earlier sweep and not re-popped since); a
	// frag-gate request merges everything and covers it.
	vgc_idle_defrag_merged_kb = 0
	// cx-private#2040: a defrag or a whole-pool trim reshapes the pool — the
	// candidates noted above may be merged or cold, so none is handed back
	if C.vgc_atomic_load_u32(&vgc_defrag_pending) != 0
		|| C.vgc_atomic_load_u32(&vgc_idle_defrag_pending) != 0
		|| C.vgc_atomic_load_u32(&vgc_eager_trim_pending) != 0 {
		vgc_own_n = 0
	}
	if C.vgc_atomic_load_u32(&vgc_defrag_pending) != 0 {
		C.vgc_atomic_store_u32(&vgc_defrag_pending, 0)
		C.vgc_atomic_store_u32(&vgc_idle_defrag_pending, 0)
		vgc_idle_defrag_merged_kb = vgc_pool_defrag(0) / 1024
	} else if C.vgc_atomic_load_u32(&vgc_idle_defrag_pending) != 0 {
		C.vgc_atomic_store_u32(&vgc_idle_defrag_pending, 0)
		vgc_idle_defrag_merged_kb = vgc_pool_defrag(vgc_idle_defrag_age) / 1024
	}
	if C.vgc_atomic_load_u32(&vgc_eager_trim_pending) != 0 {
		C.vgc_atomic_store_u32(&vgc_eager_trim_pending, 0)
		vgc_pool_trim_all()
	} else {
		vgc_pool_trim()
	}
	C.vgc_atomic_store_u32(&vgc_heap.sweep_done, 1)
}

// Sweep a single span: free unmarked objects.
// Translated from Go's mspan.sweep() in mgcsweep.go.
// cx-home/v#16: split into the per-span bit work (vgc_sweep_span_bits, run by
// any walker) and the list work its verdict asks for (vgc_sweep_span_apply,
// the collector only). This serial form is what vgc_sweep_finish uses.
fn vgc_sweep_span(span &VGC_Span) {
	vgc_sweep_span_apply(span, vgc_sweep_span_bits(span))
}

// The bit work of one span's sweep: clear the garbage bits, fix alloc_count
// and the free_index hint, and return the verdict — recycle (empty, not
// acquired this cycle), relink (survivors and free slots, off every list) or
// nothing. Touches only this span.
fn vgc_sweep_span_bits(span &VGC_Span) u8 {
	if span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil } {
		return vgc_walk_tag_none
	}
	// #58 ROOT CAUSE (quiet half — the workers8 sweep-while-live UAF): a mutator
	// can be SIGNAL-FROZEN (async-suspend STW stops threads at ARBITRARY PCs)
	// inside the allocation fast path BETWEEN its atomic alloc-bit claim and the
	// point where the new object's address exists in any scannable location
	// (registers/stack). During that window the slot is alloc=1/mark=0 — to this
	// sweep it is indistinguishable from garbage — so the bit was CLEARED under
	// the in-flight claim; the resumed thread completed the claim and handed out
	// a slot the allocator would hand out AGAIN => two live owners => torn
	// structs / bit-clear reads (the 0xbf1 oracle) / string_clone segfaults.
	// alloc-black cannot close this: it is phase-gated at the claim, and the
	// freeze happens BEFORE the cycle starts (the mark-bit wipe at cycle start
	// likewise erases any pre-set mark). The airtight invariant instead: every
	// span a mutator can be mid-claim in RIGHT NOW is exactly the set stamped
	// sweep_gen == gc_cycle (cache-resident spans + the tiny-cursor owner via
	// vgc_protect_cached_spans; freshly acquired spans via span_init/central_get).
	// Skip sweeping those spans entirely this cycle. Their garbage is reclaimed
	// one cycle late, and the delay is self-limiting: unreclaimed slots keep
	// their alloc bits, so the span fills, gets evicted from the cache, loses its
	// stamp, and the NEXT sweep reclaims it normally.
	if span.sweep_gen == u32(vgc_heap.gc_cycle) {
		return vgc_walk_tag_none
	}
	// cx-home/v#37: a span in flight to its owner — popped from a list, not yet
	// in the owner's slot — however many cycles the owner is off-CPU. (The
	// stamp above covered that window for one sweep only.)
	if C.vgc_atomic_load_u32(&span.inflight) != 0 {
		return vgc_walk_tag_none
	}

	// Sweep using byte-level operations for speed
	nbytes := (span.nelems + 7) / 8
	mut freed := u32(0)
	mut new_free_index := span.nelems // will be set to lowest freed index

	// DIAGNOSTIC: compute the watched object's bit position within this span (if any).
	mut watch_byte := u32(0xffffffff)
	mut watch_bit := u8(0)
	if vgc_watch_addr != 0 && span.elem_size != 0 && vgc_watch_addr >= span.base
		&& vgc_watch_addr < span.base + usize(span.nelems) * usize(span.elem_size) {
		w_idx := u32((vgc_watch_addr - span.base) / usize(span.elem_size))
		watch_byte = w_idx >> 3
		watch_bit = u8(1) << (w_idx & 7)
	}

	// https://github.com/cx-home/v/issues/124: a span with no allocated,
	// unmarked slot (a permanent span's usual state: alloc_bits == perm_bits
	// == mark_bits) has nothing for the byte loop to do — every byte's garbage
	// is 0, so it frees nothing, drops no candidate and moves no hint; the
	// watched object's verdict still takes the loop
	if watch_byte == u32(0xffffffff) {
		if vgc_perm_settled(span) {
			return vgc_sweep_span_tag(span)
		}
		if C.vgc_bits_andnot_any(span.alloc_bits, span.mark_bits, nbytes) == 0 {
			vgc_perm_settle(span, nbytes)
			return vgc_sweep_span_tag(span)
		}
	}
	for b in 0 .. nbytes {
		alloc_byte := unsafe { span.alloc_bits[b] }
		mark_byte := unsafe { span.mark_bits[b] }
		// allocated but not marked = garbage
		garbage := alloc_byte & ~mark_byte
		$if vgc_concurrent ? {
			// cx-home/v#15: a swept candidate leaves the epoch (its slot's next
			// occupant is born after vgc_set_permanent)
			// https://github.com/cx-home/v/issues/128: the field is read once (a
			// vgc_set_permanent on another thread nils it under a sweep outside a stop)
			sweep_cand := span.perm_cand
			if garbage != 0 && sweep_cand != unsafe { nil } {
				unsafe {
					cp := &u8(voidptr(usize(sweep_cand) + usize(b)))
					*cp = *cp & ~garbage
				}
			}
		}
		if b == watch_byte {
			// DIAGNOSTIC (per-span, cheap): record this cycle's mark/sweep verdict
			// for the watched object. marked = its mark bit is set at sweep time;
			// swept = it was allocated-but-unmarked and is being freed now.
			if (mark_byte & watch_bit) != 0 {
				vgc_watch_marked = 1
			}
			if (garbage & watch_bit) != 0 {
				vgc_watch_swept = 1
				// RECLAMATION CYCLE CAUGHT: emit this cycle's root-scan localizers so
				// we see exactly why the watched object was not marked. All-zero
				// (in_stack/in_reg/in_spawn/rng_cov) ⇒ NO scanned root held it = a
				// genuine root-scan miss; nonzero with marked==0 ⇒ a root held it but
				// the mark dropped it. byte0=in_stack byte1=in_reg byte2=in_spawn
				// byte3=rng_cov (each = thread idx+1, or 0).
				roots := u64(vgc_watch_in_stack & 0xff) | (u64(vgc_watch_in_reg & 0xff) << 8) | (u64(vgc_watch_in_spawn & 0xff) << 16) | (u64(vgc_watch_rng_cov & 0xff) << 24)
				C.vgc_say(0x5eed, roots) // SWEEP-of-watched: localizer bitfield
				$if cx_watch_keytext ? {
					// #145 deep-fix A: on a captured-but-swept verdict (a scanned root
					// held this buffer yet it is being freed unmarked) dump the buffer
					// TEXT (still mapped under -d vgc_nosweep) so the exact victim key is
					// named. Rare (only the watched obj, only when root-held) -> no
					// collector slowdown, non-masking.
					if roots != 0 {
						n := if span.elem_size < u32(24) { span.elem_size } else { u32(24) }
						C.vgc_say(0x5e1d, roots) // duplicate to flag the rooted-victim case
						C.write(2, c'[watch-rooted-swept] ', usize(21))
						C.write(2, voidptr(vgc_watch_addr), usize(n))
						C.write(2, c'\n', usize(1))
					}
				}
			}
		}
		if garbage != 0 {
			freed += u32(C.vgc_popcount8(garbage))
			$if vgc_keysweep ? {
				// #58 forensic: record every scan-class keys-array-sized object this
				// sweep frees, for the post-sweep registered-window rescan. Keys
				// arrays of the victim-class small maps live in the 128-192B classes
				// (DenseArray init cap 8 x 16B string structs + one 1.125x expand).
				// The wider nets overflowed the candidate buffer every cycle (the
				// heap is goal-sized, not floor-sized), silently voiding the negative
				// verdict. Precision beats breadth here.
				if !span.noscan && span.elem_size >= u32(128) && span.elem_size <= u32(192) {
					for kbit in 0 .. 8 {
						if garbage & (u8(1) << kbit) != 0 {
							koi := u32(b) * 8 + u32(kbit)
							if koi < span.nelems {
								vgc_ks_insert(span.base + usize(koi) * usize(span.elem_size))
							}
						}
					}
				}
			}
			$if vgc_passive ? {
				$if !vgc_nosweep ? {
					// #63/#145 PASSIVE: record each freed SMALL noscan buffer (the
					// map-key char-buffer victim class) at its TRUE freeing GC into the
					// swept-log for GOLD correlation. PURELY PASSIVE — alloc bits are
					// still cleared below (no retention), so the crash/UAF is preserved.
					// Bit-loop only over small noscan spans, bounded STW cost.
					if span.noscan && span.elem_size <= u32(32) {
						for bit in 0 .. 8 {
							if garbage & (u8(1) << bit) != 0 {
								oi := u32(b) * 8 + u32(bit)
								if oi < span.nelems {
									vgc_slog_record(span.base + usize(oi) * usize(span.elem_size),
										span.elem_size)
								}
							}
						}
					}
				}
			}
			// Clear the garbage bits from the alloc bitmap. ATOMIC AND of exactly
			// ~garbage (NOT a plain write-back of `alloc_byte & mark_byte`): the
			// plain store publishes a value computed from a byte read earlier in
			// this loop, so any claim (vgc_span_alloc_obj's atomic OR) that lands
			// between that read and this store is silently ERASED — the object is
			// born with its bit verified set, then reads dead within the same GC
			// cycle with no sweep or free in between (#57/#58/#63/#145 lineage;
			// proven by the birth-certificate forensic: birth_dcyc==0, 0xa110==0,
			// free-ring silent). Under a truly stopped world the two forms are
			// identical; when any mutator is still running (however it slipped the
			// STW net), the atomic AND clears only the swept bits and cannot eat a
			// concurrent claim. Defense-in-depth with zero extra cost.
			$if vgc_birthcheck ? {
				vgc_bw_check(usize(span.alloc_bits) + usize(b), garbage, 0xc1ea2)
			}
			$if vgc_sweep_plain ? {
				// A/B isolation switch: the historical plain write-back.
				unsafe {
					span.alloc_bits[b] = alloc_byte & mark_byte
				}
			} $else {
				unsafe {
					_ = C.vgc_atomic_fetch_and_u8(&u8(voidptr(usize(span.alloc_bits) + usize(b))),
						~garbage)
				}
			}
			// Track lowest freed index for free_index hint
			base_idx := b * 8
			if u32(base_idx) < new_free_index {
				new_free_index = u32(base_idx)
			}
		}
	}

	if freed > 0 {
		unsafe {
			(&VGC_Span(span)).alloc_count -= freed
			if new_free_index < span.free_index {
				(&VGC_Span(span)).free_index = new_free_index
			}
		}
	}

	// If span is completely empty, recycle it to the free span pool. But FIRST
	// unlink it from any central partial/full list it is on — vgc_put_free_span
	// reuses span.next for the free_spans chain, so recycling a still-linked span
	// would splice free_spans into the central list and a later vgc_central_get_span
	// would traverse a garbage node -> wild span -> SIGSEGV. Safe to touch the
	// central lists here: vgc_gc_start holds every central[].lock across the cycle.
	//
	// sweep_gen GUARD: never reclaim a span ACQUIRED this same GC cycle. A mutator
	// that just got a fresh/recycled span (vgc_span_alloc/central_get_span set
	// span.sweep_gen = gc_cycle) but was suspended mid-vgc_span_init — after
	// mark_bits=mmap, with alloc_count still 0 and the span already in allspans —
	// would otherwise look "empty" here and be freed (mark_bits munmap'd, base
	// decommitted); on resume the mutator's span_init memset hits the freed page ->
	// SIGSEGV. Giving an in-flight span a one-cycle grace closes that window (a span
	// genuinely emptied this cycle is reclaimed on the next, a bounded delay).
	return vgc_sweep_span_tag(span)
}

// vgc_perm_settled: the span is a settled permanent span (VGC_Span.perm_settled,
// which every acquisition takes away before it stamps the span: see
// vgc_settled_bits) and is not in flight. (Not its stamp: a released
// acquisition lowers sweep_gen to gc_cycle - 1, vgc_span_release_acquisition.)
@[inline]
fn vgc_perm_settled(span &VGC_Span) bool {
	return span.perm_settled != 0 && span.perm != 0 && C.vgc_atomic_load_u32(&span.inflight) == 0
}

// https://github.com/cx-home/v/issues/124: the settled spans by slot (beside
// inuse_bits): the clear (unless it starts from zero), the count and the sweep
// walk inuse_bits & ~vgc_settled_bits, and the count adds vgc_settled_bytes,
// the settled spans' marked bytes. A bit is set only by vgc_perm_settle (the
// sweep, under the stop) and cleared by vgc_perm_unsettle, which every event
// that ends the state calls before it changes the span: each acquisition stamp
// (the #58 invariant: a mutator claims slots only in a span stamped since the
// last stop), the cache protection's stamp, an explicit free, a promotion into
// the span, its return to the pool and its re-initialisation.
__global vgc_settled_bits = &u8(unsafe { nil })
__global vgc_settled_bytes = u64(0)

// https://github.com/cx-home/v/issues/124 (the permanent re-scan): the QUIET
// spans by slot, a subset of vgc_settled_bits — settled spans whose last
// re-scan visit found their flags clear, no card set and young_bits empty, so
// the visit selected nothing and wrote nothing. While the bit holds, a re-scan
// with vgc_quiet_ok walks inuse_bits & ~vgc_quiet_bits and never reads the span:
// - cards: vgc_quiet_cards_drop walks the carved extent's card tables word by
//   word before the walk and drops the bit of every span a set card lies in;
// - young_bits: written only by a visit (the re-scan's permanent-span paths);
// - born: set only by the alloc-black hook, an allocation in the span, which an
//   acquisition stamp precedes (vgc_perm_unsettle drops the bit), and by
//   vgc_test_span_born (drops it);
// - dirty: set by the collector's promotion, deferred and named passes (each
//   drops the bit) and by the barrier while wb_enabled bit 0 is on (the
//   concurrent middle, from stop 1 to stop 2, and a barrier call a mutator was
//   stopped in lands after stop 2): the termination re-scan skips nothing, and
//   stop 2 (and a forked child) clears vgc_quiet_ok, so the first re-scan after
//   it visits every span and re-takes each bit.
// A visit sets the bit (vgc_perm_settled spans) or clears it; vgc_perm_unsettle
// clears it with the settled bit. The verifier build reads every quiet span's
// flags, cards and young_bits instead of skipping it (0x1248).
__global vgc_quiet_bits = &u8(unsafe { nil })
__global vgc_quiet_ok = false
__global vgc_rescan_quiet = false

@[inline]
fn vgc_perm_quiet_drop(span &VGC_Span) {
	if vgc_quiet_bits != unsafe { nil } {
		C.vgc_atomic_fetch_and_u8(unsafe { &vgc_quiet_bits[span.slot >> 3] }, ~u8(1 << (span.slot & 7)))
	}
}

// vgc_quiet_cards_drop (the re-scan's set-up, under the stop): every span a set
// card lies in leaves the quiet set, so the walk visits it and takes its cards.
// A quiet span is permanent, so only the permanent range [vgc_perm_lo,
// vgc_perm_hi) is read (the barrier's gate relies on the same bound), and a
// zero 512-byte block of cards (256 KB of heap) is passed by one memcmp with a
// zero page.
__global vgc_zero_cards = &u8(unsafe { nil })

fn vgc_quiet_cards_drop() {
	if vgc_perm_hi <= vgc_perm_lo {
		return
	}
	if vgc_zero_cards == unsafe { nil } {
		vgc_zero_cards = &u8(C.vgc_os_alloc(512))
	}
	for i in 0 .. vgc_arenas_count() {
		mut base := unsafe { vgc_heap.arenas[i].base }
		mut end := base + unsafe { vgc_heap.arenas[i].used }
		if base < vgc_perm_lo {
			base = vgc_perm_lo
		}
		if end > vgc_perm_hi {
			end = vgc_perm_hi
		}
		mut a := base
		for a < end {
			pe := vgc_cards_piece(a, end)
			t := C.vgc_chunk_cards_of(a)
			if t != unsafe { nil } {
				cbase := a & ~((usize(1) << 26) - 1)
				lo := (a >> vgc_wb_card_shift) & (vgc_chunk_cards_n - 1)
				hi := ((pe - 1) >> vgc_wb_card_shift) & (vgc_chunk_cards_n - 1)
				mut k := lo
				for k <= hi {
					if (k & 511) == 0 && k + 511 <= hi && vgc_zero_cards != unsafe { nil }
						&& unsafe { C.memcmp(voidptr(usize(t) + k), vgc_zero_cards, 512) } == 0 {
						k += 512
						continue
					}
					if (k & 7) == 0 && k + 7 <= hi
						&& unsafe { *&u64(voidptr(usize(t) + k)) } == 0 {
						k += 8
						continue
					}
					if unsafe { t[k] } != 0 {
						span := vgc_find_span(voidptr(cbase + (k << vgc_wb_card_shift)))
						if span != unsafe { nil } {
							vgc_perm_quiet_drop(span)
							// one lookup a span, not one a card: on to the span's end
							send := span.base + usize(span.npages) * vgc_page_size
							if send >= pe {
								break
							}
							nk := (send >> vgc_wb_card_shift) & (vgc_chunk_cards_n - 1)
							if nk > k {
								k = nk
								continue
							}
						}
					}
					k++
				}
			}
			a = pe
		}
	}
}

// vgc_oq_drop takes the span out of those a minor's count and sweep pass by (vgc_oq_bits; any
// thread). The thread whose store clears the bit takes the bytes away. They are read before that
// store: a stop between the store and the subtraction may set the bit again with new bytes, and the
// sum must lose the old ones.
@[noinline]
fn vgc_oq_drop(span &VGC_Span) {
	p := unsafe { &vgc_oq_bits[span.slot >> 3] }
	m := u8(1) << (span.slot & 7)
	if unsafe { *p } & m == 0 {
		return
	}
	n := span.oq_bytes
	if C.vgc_atomic_fetch_and_u8(p, ~m) & m != 0 {
		C.vgc_atomic_sub_u64(&vgc_oq_bytes, n)
	}
}

// vgc_oq_drop_all (STW, a full cycle's start, before its marks are cleared)
fn vgc_oq_drop_all() {
	if vgc_oq_on == 0 {
		return
	}
	unsafe { C.memset(vgc_oq_bits, 0, usize((vgc_heap.nspans + 7) / 8)) }
	C.vgc_atomic_store_u64(&vgc_oq_bytes, 0)
	vgc_oq_on = 0
}

// vgc_oq_verify (-d vgc_cm_verify, a minor's count): a span with the bit is in use, no thread took
// it since the last stop, it holds no allocated object without a mark, and its marks are the bytes
// kept. A mutator a stop held inside vgc_free, between its call of vgc_perm_unsettle and its clear of
// the bits, leaves fewer marks than were counted: the span is read again at the next full.
fn vgc_oq_verify() {
	if vgc_oq_on == 0 {
		return
	}
	for i in 0 .. vgc_heap.nspans {
		if unsafe { vgc_oq_bits[i >> 3] } & (u8(1) << (i & 7)) == 0 {
			continue
		}
		span := unsafe { vgc_heap.allspans[i] }
		mut why := u64(0)
		if span == unsafe { nil } || !span.in_use || span.mark_bits == unsafe { nil } {
			why = 1
		} else if span.sweep_gen == u32(vgc_heap.gc_cycle)
			|| C.vgc_atomic_load_u32(&span.inflight) != 0 {
			why = 2
		} else {
			nb := (span.nelems + 7) / 8
			if C.vgc_bits_andnot_any(span.alloc_bits, span.mark_bits, nb) != 0 {
				why = 3
			} else if u64(C.vgc_bits_popcount(span.mark_bits, nb)) * u64(span.elem_size) > span.oq_bytes {
				why = 4
			}
		}
		if why != 0 {
			vgc_oq_bad++
			C.vgc_say(0x1251, u64(i) << 8 | why)
			if vgc_verify_fatal {
				C.abort()
			}
		}
	}
}

// vgc_perm_unsettle ends the span's settled state (any thread; the one that
// takes perm_settled from 1 to 0 clears the bit and the bytes).
@[inline]
fn vgc_perm_unsettle(span &VGC_Span) {
	if vgc_oq_on != 0 {
		vgc_oq_drop(span) // https://github.com/cx-home/v/issues/155
	}
	if span.perm_settled != 0 {
		mut exp := u32(1)
		if C.vgc_atomic_cas_u32(unsafe { &(&VGC_Span(span)).perm_settled }, &exp, 0) {
			vgc_perm_quiet_drop(span)
			C.vgc_atomic_fetch_and_u8(unsafe { &vgc_settled_bits[span.slot >> 3] },
				~u8(1 << (span.slot & 7)))
			C.vgc_atomic_sub_u64(&vgc_settled_bytes, u64(span.settled_n) * u64(span.elem_size))
		}
	}
	// https://github.com/cx-home/v/issues/134 (slice V1): the span's settled
	// pages, by EVERY caller and after the flag — not by the thread that won
	// the flag alone, and whatever the flag read. A thread that reads the flag
	// 0 may run before the winner has cleared the bytes (an explicit free on
	// one thread, an acquisition on another); it clears them itself here. So
	// whoever returns from this call leaves no byte of the span set, and only
	// then stamps the span or changes a bit of it; and a span handed out
	// (every acquisition calls this with the span's final base and pages)
	// starts with none, whatever its pages held before.
	vgc_spages_clear(span)
}

// vgc_spages_clear zeroes the settled-page bytes of the span's pages that
// are set (plain byte stores: a byte is one page's; outside a stop every
// writer writes 0, and vgc_perm_settle writes 1 under a stop only).
@[inline]
fn vgc_spages_clear(span &VGC_Span) {
	$if vgc_spage_teeth ? {
		// TEETH KNOB (testing only): the bytes stay set. vgc_perm_word_test's
		// free-slot arm must then abort in the verifier build (0x1349).
		return
	}
	p0 := C.vgc_spage_ptr(span.base)
	if span.npages <= 1 {
		if p0 != unsafe { nil } && unsafe { *p0 } != 0 {
			unsafe {
				*p0 = 0
			}
		}
		return
	}
	vgc_spages_clear_many(span)
}

@[noinline]
fn vgc_spages_clear_many(span &VGC_Span) {
	for k in 0 .. usize(span.npages) {
		p := C.vgc_spage_ptr(span.base + k * vgc_page_size)
		if p != unsafe { nil } && unsafe { *p } != 0 {
			unsafe {
				*p = 0
			}
		}
	}
}

// vgc_perm_settled_page reports whether the page p lies in carries the
// settled-page byte (https://github.com/cx-home/v/issues/134 slice V1; tests).
pub fn vgc_perm_settled_page(p voidptr) bool {
	b := C.vgc_spage_ptr(usize(p))
	return b != unsafe { nil } && unsafe { *b } != 0
}

// vgc_perm_settle (the sweep, a span with nothing to free): a permanent span
// whose alloc_bits, perm_bits and mark_bits are equal is settled at this cycle.
fn vgc_perm_settle(span &VGC_Span, nbytes u32) {
	$if vgc_concurrent ? {
		if span.perm == 0 || span.perm_bits == unsafe { nil } || vgc_perm_clear_zero {
			return
		}
		if C.vgc_bits_eq3(span.alloc_bits, span.perm_bits, span.mark_bits, nbytes) == 0 {
			return
		}
		if span.class_idx == 0 && span.noscan {
			return
		}
		if span.perm_settled != 0 || vgc_settled_bits == unsafe { nil } {
			return
		}
		unsafe {
			mut sp := &VGC_Span(span)
			sp.settled_n = C.vgc_bits_popcount(span.mark_bits, nbytes)
			sp.settled_cycle = u32(vgc_heap.gc_cycle)
			C.vgc_atomic_add_u64(&vgc_settled_bytes, u64(sp.settled_n) * u64(span.elem_size))
			C.vgc_atomic_fetch_or_u8(&vgc_settled_bits[span.slot >> 3], u8(1 << (span.slot & 7)))
			// https://github.com/cx-home/v/issues/134 (slice V1): the span's
			// pages are settled pages from here (under the stop; the flag last)
			for k in 0 .. usize(span.npages) {
				p := C.vgc_spage_ptr(span.base + k * vgc_page_size)
				if p != nil {
					*p = 1
				}
			}
			C.vgc_atomic_store_u32(&sp.perm_settled, 1)
		}
	}
}

// vgc_sweep_span_tag is a swept span's verdict for the serial tail
// (vgc_sweep_span_apply), from its count after the bit work.
@[inline]
fn vgc_sweep_span_tag(span &VGC_Span) u8 {
	if span.alloc_count == 0 && span.npages > 0 && span.sweep_gen != u32(vgc_heap.gc_cycle) {
		return vgc_walk_tag_recycle
	}
	if span.alloc_count > 0 && span.alloc_count < span.nelems && span.on_central == 0
		&& span.class_idx != 0 {
		return vgc_walk_tag_relink
	}
	return vgc_walk_tag_none
}

// The list work of one span's sweep, by the collector after the walk's join
// (cx-home/v#16): an empty span leaves its central list and goes to the pool;
// a partial span off every list is relinked onto its class's partial list.
// The conditions were decided in vgc_sweep_span_bits; the comments below are
// the serial sweep's, and still hold: the collector holds every central lock
// and free_spans_lock across the cycle.
fn vgc_sweep_span_apply(span &VGC_Span, tag u8) {
	if C.vgc_atomic_load_u32(&vgc_walk_active) != 0 {
		C.vgc_say(0x3a1e, u64(span.slot)) // list work inside the walk
		C.abort()
	}
	if tag == vgc_walk_tag_recycle {
		mut mspan := unsafe { &VGC_Span(span) }
		if mspan.on_central != 0 {
			sc := int(mspan.class_idx) * 2 + if mspan.noscan { 1 } else { 0 }
			unsafe {
				if mspan.prev != nil {
					mspan.prev.next = mspan.next
				} else if mspan.on_central == 1 {
					vgc_heap.central[sc].partial = mspan.next
				} else {
					vgc_heap.central[sc].full = mspan.next
				}
				if mspan.next != nil {
					mspan.next.prev = mspan.prev
				}
				mspan.on_central = 0
				mspan.next = nil
				mspan.prev = nil
			}
		}
		// cx-private#2040: a size class's span (not a large object's) is a
		// candidate to go back to the slot that last took it (vgc_owner_stash_hand)
		owned := mspan.class_idx != 0 && mspan.own_p1 != 0
		vgc_put_free_span(mut mspan)
		if owned {
			vgc_owner_stash_note(mspan)
		}
		return
	}

	// cx #360: a swept small span that still has BOTH survivors and free slots is
	// re-linked onto its class's central partial list, so allocation refills from
	// its free slots (vgc_central_get_span pops partial first) instead of carving
	// fresh arena space. NOTHING else repopulates central.partial: the mcache
	// drop-when-full path (B18) deliberately returns nothing, so before this
	// relink any span evicted with >=1 survivor was stranded until fully empty —
	// one 16 B long-lived object pinned an entire 8 KB span out of circulation
	// (512x amplification), which is how a flat ~25 MB live set stranded hundreds
	// of MB of committed spans and ratcheted arenas/RSS monotonically (#360).
	// SAFE HERE: the collector holds every central[].lock across the cycle (taken
	// in vgc_gc_start before the world stopped), so the list op is exclusive; the
	// span passed the sweep_gen guard above, so it is NOT mcache-resident (those
	// are stamped by vgc_protect_cached_spans and returned early) and not freshly
	// acquired this cycle; on_central==0 means it has no list membership to
	// corrupt. A span already on partial (on_central==1, relinked by an earlier
	// cycle and not yet popped) keeps its place. Large spans (class_idx 0,
	// nelems 1) never qualify — alloc_count>0 means they are full — but the
	// class_idx guard makes the exclusion explicit.
	if tag == vgc_walk_tag_relink {
		sc := int(span.class_idx) * 2 + if span.noscan { 1 } else { 0 }
		if sc < 136 {
			mut pspan := unsafe { &VGC_Span(span) }
			unsafe {
				pspan.next = vgc_heap.central[sc].partial
				pspan.prev = nil
				if pspan.next != nil {
					pspan.next.prev = pspan
				}
				vgc_heap.central[sc].partial = pspan
				pspan.on_central = 1
			}
		}
	}
}

// Ensure all sweeping from previous cycle is done
fn vgc_sweep_finish() {
	if C.vgc_atomic_load_u32(&vgc_heap.sweep_done) == 0 && vgc_heap.gc_cycle > 0 {
		// Sweep any remaining spans
		for vgc_heap.sweep_idx < vgc_heap.nspans {
			idx := vgc_heap.sweep_idx
			vgc_heap.sweep_idx = idx + 1
			span := unsafe { vgc_heap.allspans[idx] }
			if span != unsafe { nil } && span.in_use {
				vgc_sweep_span(span)
			}
		}
		C.vgc_atomic_store_u32(&vgc_heap.sweep_done, 1)
	}
}

// ============================================================
// GC Pacer (translated from Go's mgcpacer.go gcController)
// ============================================================

// Count total marked bytes across all spans using byte-level popcount
fn vgc_count_marked() u64 {
	// cx-home/v#16: on the pool when the table is large (vgc_walk_count)
	for w in 0 .. vgc_max_markers {
		vgc_walk_sum[w * 16] = 0
		vgc_walk_sum[w * 16 + 1] = 0
		vgc_walk_sum[w * 16 + 2] = 0
	}
	$if vgc_cm_verify ? {
		vgc_oq_verify()
	}
	vgc_walk_run(vgc_pool_phase_count)
	mut total := C.vgc_atomic_load_u64(&vgc_oq_bytes) // the spans the walk passed by
	mut large_noscan := u64(0)
	for w in 0 .. vgc_max_markers {
		total += vgc_walk_sum[w * 16]
		large_noscan += vgc_walk_sum[w * 16 + 1]
		if vgc_minor_this_cycle {
			vgc_minor_count_spans += vgc_walk_sum[w * 16 + 2]
		}
	}
	vgc_marked_large_noscan = large_noscan // https://github.com/cx-home/cx-private/issues/2052
	// https://github.com/cx-home/v/issues/124: the settled spans the walk skipped
	settled := C.vgc_atomic_load_u64(&vgc_settled_bytes)
	$if vgc_cm_verify ? {
		vgc_settled_verify(settled)
	}
	return total + settled
}

// https://github.com/cx-home/v/issues/124, the verifier build: every span the
// settled bitmap names is still settled by the descriptor's own test (no
// acquisition stamp past its cycle, none in flight), its alloc_bits, perm_bits
// and mark_bits are equal, its count is settled_n, and the bytes sum to the
// running total. A failure says 0x124x and aborts.
fn vgc_settled_verify(settled u64) {
	if vgc_settled_bits == unsafe { nil } {
		return
	}
	mut sum := u64(0)
	for i in 0 .. vgc_heap.nspans {
		if (unsafe { vgc_settled_bits[i >> 3] } & u8(1 << (i & 7))) == 0 {
			continue
		}
		span := unsafe { vgc_heap.allspans[i] }
		// stamped since the last stop = acquired: vgc_perm_unsettle ran first
		if span == unsafe { nil } || !span.in_use || !vgc_perm_settled(span)
			|| span.sweep_gen == u32(vgc_heap.gc_cycle) {
			C.vgc_say(0x1241, u64(i))
			if span != unsafe { nil } {
				C.vgc_say(0x1245,
					u64(span.perm_settled) | u64(span.perm) << 8 | u64(span.in_use) << 16 | u64(C.vgc_atomic_load_u32(&span.inflight)) << 24)
				C.vgc_say(0x1246, u64(span.sweep_gen) << 32 | u64(span.settled_cycle))
				C.vgc_say(0x1247, u64(vgc_heap.gc_cycle))
			}
			C.abort()
		}
		nb := (span.nelems + 7) / 8
		if C.vgc_bits_eq3(span.alloc_bits, span.perm_bits, span.mark_bits, nb) == 0
			|| C.vgc_bits_popcount(span.mark_bits, nb) != span.settled_n {
			C.vgc_say(0x1242, u64(span.base))
			C.abort()
		}
		sum += u64(span.settled_n) * u64(span.elem_size)
	}
	if sum != settled {
		C.vgc_say(0x1243, sum)
		C.vgc_say(0x1244, settled)
		C.abort()
	}
}

// Adaptation thresholds for the #71 adaptive headroom (see the vgc_headroom
// doc block): grow when the cycle cost exceeds ~1/10 (10%) of the mutator time
// since the previous cycle, shrink below ~1/50 (2%). The dead band between them
// prevents flapping; x2 steps traverse min..ceiling in a handful of cycles.
// The band is deliberately TIME-generous (boehm-like: space stays proportional
// unless GC time is severe). A tighter 2%-grow trigger measured WORSE on both
// axes: on a dev-build (-O0) reactor under loopback hammer (pause ~3-5ms) it
// rode the many-threaded ceiling to ~1.1 GB RSS, and on the t=4 pure-alloc
// bench the 768 MB equilibrium it picked was slower than a pinned 256 MB
// (12.07 vs 11.09 Mops/s) — headroom growth stops paying once the pause is
// span-walk-dominated, so demanding <2% overhead just burns space for nothing.
const vgc_overhead_grow_div = u64(10)
const vgc_overhead_shrink_div = u64(50)

// Update the GC trigger point for the next cycle. Runs under STW, right after
// sweep — the only writer of next_gc / headroom / cycle timestamps.
// Goal = marked + max(headroom, marked * GOGC/100), clamped to the soft limit.
// The GOGC term is Go's gcControllerState.endCycle() proportional growth (it
// dominates for large live sets — unchanged behavior). The headroom term is
// the cx #71 adaptive replacement for the old fixed 256 MB absolute floor +
// check-time per-thread additive: it decides how much DEAD transient growth a
// small-live-set program accumulates between backstop cycles, sized by what
// collections actually cost here and now rather than by a static guess.
// The registered threads that allocated since the previous cycle (their
// alloc_gen stamp is this cycle's number; the world is stopped here).
fn vgc_alloc_threads() int {
	mut n := 0
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		// https://github.com/cx-home/cx-core-code/issues/414: and a tenth of the largest thread's bytes
		if c.registered && c.alloc_gen == u32(vgc_heap.gc_cycle)
			&& vgc_acct_share(c.stop_bytes, vgc_acct_stop_top, vgc_acct_share_div) {
			n++
		}
	}
	return n
}

// vgc_limit_step is the CPU limiter's next shift (cx-examples#403; vgc_update_trigger): at
// the soft limit (`limited`), a cycle whose collector time `pause` x `div` reached the
// mutators' wall time `interval` doubles the budget (shift + 1, at most 4: the live set),
// one under 1/8 of it halves it (shift - 1), one between keeps it; under the limit it is
// 0. The cycles past the limit stop the world, so the mutators lose the whole pause:
// div 4 (vgc_cpu_limit_div) steps up at a fifth of the wall time stopped, where div 1
// waited for half — twelve parses past 2 GB sat at 40 % stopped, each cycle just under it.
fn vgc_limit_step(shift u32, limited bool, pause u64, interval u64, div u64) u32 {
	if !limited {
		return 0
	}
	if pause * div >= interval {
		return if shift < 4 { shift + 1 } else { shift }
	}
	if pause * 8 < interval && shift > 0 {
		return shift - 1
	}
	return shift
}

// vgc_limit_selftest checks vgc_limit_step (bench/parallel-alloc/vgc_limit_test.v):
// 0 = ok, else the number of the first failed case.
pub fn vgc_limit_selftest() u32 {
	// a collector as costly as the mutators doubles the budget, up to the live set
	if vgc_limit_step(0, true, 200, 100, 1) != 1 {
		return 1
	}
	if vgc_limit_step(3, true, 100, 100, 1) != 4 {
		return 2
	}
	if vgc_limit_step(4, true, 500, 100, 1) != 4 {
		return 3
	}
	// a cheap cycle halves it back; one between keeps it
	if vgc_limit_step(2, true, 10, 100, 1) != 1 {
		return 4
	}
	if vgc_limit_step(0, true, 10, 100, 1) != 0 {
		return 5
	}
	if vgc_limit_step(2, true, 50, 100, 1) != 2 {
		return 6
	}
	// under the limit the budget is marked/16 again
	if vgc_limit_step(3, false, 500, 100, 1) != 0 {
		return 7
	}
	// the first cycle has no interval yet: its pause alone reads as costly
	if vgc_limit_step(0, true, 5, 0, 1) != 1 {
		return 8
	}
	// div 4: a collector at a quarter of the mutators' time doubles it, under 1/8 halves
	if vgc_limit_step(2, true, 25, 100, 4) != 3 {
		return 9
	}
	if vgc_limit_step(2, true, 20, 100, 4) != 2 {
		return 10
	}
	if vgc_limit_step(2, true, 10, 100, 4) != 1 {
		return 11
	}
	if vgc_limit_step(4, true, 30, 100, 4) != 4 {
		return 12
	}
	return 0
}

// vgc_pace_one_thread says whether this cycle paces as ONE allocating thread (the quarter,
// vgc_one_thread_pct; cx-home/v#56). nt, the threads stamped as allocating this cycle
// (vgc_alloc_threads, ~1 MB each), two or more, means several, as the head reads it.
// Otherwise acct, the threads that allocated vgc_acct_flush_min (64 KB) or more since the last
// stop (vgc_acct_threads), and prev, that count at the stop before, decide when they agree: a
// count reaches several when it is two or more, whatever the live mutators (`live`, kept for
// the trace); both there: several; neither: one. One reading on the other side keeps was_one, the previous
// cycle's answer. The first collection, whose cycle is the program's start-up
// (cx-core-code#123), is one.
// cx-home/v#62: the stamp alone read 20 mutators as one thread, because the quarter's budget
// (marked/4, ~1.4 MB on a 5.4 MB live set) split 20 ways keeps every worker under the 1 MB
// stamp: template-render on 20 mutators paced ~1,500 of 1,852 cycles at goal = marked + ~1.5 MB.
// A batch runs its k workers over 64 KB every cycle (k of k+2 threads): the 64 KB count reads it
// as several. A server holds every thread it runs (87 at http-json-echo k=28 C=256) and only a
// few cross 64 KB between stops (at most 7 of 87, 3 of 39, 2 of 15, 2 of 6 in VGC_GCTRACE's pace
// lines). Held to half the live mutators the count never read a server as several, and the
// quarter paced it: http-json-echo at C=128 on dev2 (27 threads, 4-12 over 64 KB between stops)
// ran ~330 collections a second on a ~2 MB goal and its p99 read 2.34-2.54 ms against Python's
// 1.60 (cx-private#1869, misc-epic-91/-92/-95); two or more over 64 KB at two stops running is
// several whatever the live count. A stamp held to half the live mutators too
// (a2c8c5f15, 88fdac947) kept a server at the quarter: http-json-echo k=12 C=256 ran 6,347
// collections against the head's 1,966 for the same requests, at ~80k requests/s against
// 101-113k and 42-44 us of CPU per request against 34-37 (misc-epic-71). A single 64 KB reading
// flips on a passing state: json-codec at k=1 read its driver and its one worker over 64 KB in
// the one cycle of the hand-over (a 5 MB goal: the peak 12.3 -> 15.2 MB), and a back-to-back
// stop under 20 mutators reads few threads over 64 KB (template-render's headroom
// 256 MB -> 1.4 MB in one cycle). Several allocating threads keep GOGC=100, as the doc at
// vgc_one_thread_pct says; the stamp still decides the per-thread scaling (cx-home/v#16,
// cx-private#1916).
// vgc_scale_threads answers the threads the per-thread headroom scales by (cx-home/v#16:
// the flat cap x ceil(n / 4), the floor x n; vgc_update_trigger). nt is the ~1 MB stamp's
// count; acct and prev the threads over 64 KB at this stop and the stop before; last this
// answer at the cycle before. Two or more over 64 KB at both stops: the larger of the two
// counts; at neither: nt; one reading on the other side keeps last (vgc_pace_one_thread's
// rule) — never under nt. cx-private#2040: the stamp fed itself — once the goal is small,
// 28 batch workers each allocate a few hundred KB between two stops, the stamp counts none,
// the floor is not scaled and the goal stays small; and one stop that reads few threads over
// 64 KB (a back-to-back stop: 5 of 28, or 0 of 16) cut a 256 MB headroom to 11-16 MB in one
// cycle. template-render at [par 28] on dev2 (V 377e4407eb): 24 of the 68 cycles paced with
// 14+ workers over 64 KB at both stops ran under 32 MB of headroom (pace nt=0 acct=28), 17
// more after one low reading; 183 ms of its 0.97 s stopped. A server's few threads over 64 KB
// at a stop (2-7 of 87; vgc_pace_one_thread's doc) scale it by those few.
// vgc_pace_due answers whether a collection whose phase CAS this thread just won is still due
// (cx-core-code#133). A paced call (vgc_maybe_gc) read heap_live >= next_gc before it got here;
// several threads read it at about the same moment, one wins the CAS and collects, and a thread
// that read the trigger before that cycle's stop resumes after it and wins the CAS again — a
// cycle with nothing allocated since the last (pace acct=0), whose few-microsecond interval the
// overhead band read as the collector costing over 10 % of the mutators' time: the headroom
// doubled and the per-thread floor uncapped (doubleselect 100000, 6 allocating threads, a 2 MB
// live set: goal 9 -> 17 MB, peak 28-44 MB against Python 3.12's 24.4). So the winner re-reads
// the trigger against the goal the last cycle set, as Go's gcStart re-tests its trigger after
// taking the start lock, and stands down when it is no longer met. A forced collection
// (vgc_force_collect: gc_collect, the OOM retry) sets vgc_force_full first and runs; when a
// cycle that began after the request consumed the flag, that cycle was the one asked for (the
// flag's own rule: beside a cycle in flight it holds for the next one). VGC_PACE_RECHECK=0: the
// call runs, as before.
fn vgc_pace_due() bool {
	if !vgc_pace_recheck || vgc_heap.gc_cycle == 0 {
		return true
	}
	if C.vgc_atomic_load_u32(&vgc_force_full) != 0 {
		return true
	}
	if C.vgc_atomic_load_u64(&vgc_heap.heap_live) >= C.vgc_atomic_load_u64(&vgc_heap.next_gc) {
		return true
	}
	vgc_pace_stood_down++
	return false
}

// vgc_acct_share says whether a thread whose bytes since the last stop are `bytes` counts as an
// allocating thread beside the thread that allocated most in that interval (`top`): at least
// top / div (https://github.com/cx-home/cx-core-code/issues/414). A fold, seal or checkpoint beside
// one writer allocates a few percent of the interval's bytes and the process keeps the one-thread
// headroom; eight real mutators are each within a tenth of the largest and still count as eight;
// a server's few busy threads are compared with each other, not with its parked ones. div 0 =
// every thread over the floor counts (VGC_ACCT_SHARE_DIV=0). Pacing only: it moves when a
// collection starts.
@[inline]
fn vgc_acct_share(bytes u64, top u64, div u64) bool {
	return div == 0 || bytes * div >= top
}

// vgc_acct_two: a thread's bytes over the last two intervals (https://github.com/cx-home/v/issues/123)
// — this interval's `cur` and the one before's `prev`; a thread that allocated nothing in this
// interval reads 0 (it does not count, and an exited thread's old bytes do not raise the top).
@[inline]
fn vgc_acct_two(cur u64, prev u64) u64 {
	if cur == 0 {
		return 0
	}
	return cur + prev
}

// vgc_acct_stop_max: the most bytes one thread allocated over the last two intervals
// (vgc_acct_two of gen_bytes + alloc_delta and prev_bytes), read under the stop before its fold
// zeroes them.
fn vgc_acct_stop_max() u64 {
	mut top := u64(0)
	for ci in 0 .. vgc_heap.ncaches {
		b := unsafe { vgc_acct_two(vgc_cache(ci).gen_bytes + vgc_cache(ci).alloc_delta, vgc_cache(ci).prev_bytes) }
		if b > top {
			top = b
		}
	}
	return top
}

// vgc_apart_stop and vgc_apart_next say whether the allocating threads do work of their own or take
// turns (https://github.com/cx-home/cx-platform-agent/issues/117). Threads that hand work to each
// other over a channel both pass the 64 KB count, but one runs while the other waits, and the
// garbage grows at one thread's pace. Counted as two, cx's agent loop and its helper took 12 MB of
// headroom over a 3 MB live set, for 2.
//
// A stop shows work of their own in two ways. Either the threads ran at the same time: the time
// they were not parked, summed (vgc_run_pct), is pct percent of the interval or more. A thread
// that waits for a core is not parked, so two side by side read 200 on a busy box too; the process
// must have used half a core, for a thread that blocks outside a GC-safe region reads as running.
// Or they mostly waited: under a quarter of a core each, and under nine tenths of one in all, and
// the time they were not parked says so too (under a quarter of the interval each), or they
// blocked outside a region (pct or more). Two or three threads with one of them out of its wait at
// every moment take turns, however little CPU the process got: on a box with more runnable threads
// than cores, cx's agent program read run=95 to 100 at cores=4 to 70, and paced by its number for
// want of a core. Four or more that take turns on such a box still read as waiting, as before.
//
// One stop is a sample, and the several-thread headroom lasts at least vgc_pace_exit_stops stops, so
// the answer is a score: up by one for such a stop, down by two for another, and from
// vgc_apart_line on the threads pace by their number, as before. In 155 runs of cx's agent program
// (28 cores, load 13 to 40) such stops came at most three or six in a row, by the two ways; in
// programs that run in parallel, 24 and more.
//
// Below the line the threads pace as one. What that changes: the headroom's thread counts
// (vgc_pace_threads, nt and nts in vgc_update_trigger), the flush of the counted threads
// (vgc_acct_flush_cur) and how the blocked rule reads them. The slow threads' flush, the stashes,
// the shared spans and the lifts go by vgc_acct_threads. A smaller headroom costs collections: such
// a program pays CPU for memory, as one thread doing the work alone does.
const vgc_apart_line = 8
const vgc_apart_start = 8 // at the line: threads apart from the start count at their first stop

@[inline]
fn vgc_apart_stop(run_pct u64, cores_pct u64, counted int, pct u64) bool {
	if run_pct >= pct && cores_pct >= 50 {
		return true
	}
	few := 25 * u64(counted)
	in_turns := counted < 4 && run_pct >= few && run_pct < pct
	return cores_pct < 90 && cores_pct < few && !in_turns
}

@[inline]
fn vgc_apart_next(score int, apart bool) int {
	if apart {
		return if score < 2 * vgc_apart_line { score + 1 } else { score }
	}
	return if score > 2 { score - 2 } else { 0 }
}

// vgc_run_pct is the time the allocating threads (vgc_acct_threads' rule) were not parked in a
// GC-safe wait over the interval from vgc_gc_last_end to vgc_gc_t0, summed and in percent of the
// interval; 0 without an interval. World stopped. It is a pacing input and may be off: a thread
// parked for more than 35 minutes reads as running, and the waits during a concurrent cycle's
// middle, which lie past vgc_gc_t0, count as waits of the interval.
fn vgc_run_pct(floor u64) u64 {
	if vgc_gc_t0 <= vgc_gc_last_end {
		return 0
	}
	wall := i64((vgc_gc_t0 - vgc_gc_last_end) / 1000)
	if wall < 1 {
		return 0
	}
	t0 := u32(vgc_gc_t0 / 1000)
	mut run := i64(0)
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		if !c.registered || c.prev_bytes < floor
			|| !vgc_acct_share(c.stop_bytes, vgc_acct_stop_top, vgc_acct_share_div) {
			continue
		}
		mut p := i64(int(if c.parked_open { c.parked_us + t0 } else { c.parked_us }))
		if p < 0 {
			p = 0 // entered while this stop was being made
		}
		if p < wall {
			run += wall - p
		}
	}
	return u64(run * 100 / wall)
}

// vgc_run_reset starts the next interval's count at `now` (ns). World stopped.
fn vgc_run_reset(now u64) {
	for i in 0 .. vgc_heap.ncaches {
		unsafe {
			vgc_cache(i).parked_us = if vgc_cache(i).parked_open { u32(0) - u32(now / 1000) } else { u32(0) }
		}
	}
}

// vgc_apart_selftest checks the rules above (bench/parallel-alloc/vgc_pace_turns_test.v): 0 = ok,
// else the number of the first failed case.
pub fn vgc_apart_selftest() u32 {
	// two that take turns; with a spin now and then
	if vgc_apart_stop(100, 97, 2, 150) || vgc_apart_stop(137, 122, 2, 150) {
		return 1
	}
	// two side by side, on a busy box too
	if !vgc_apart_stop(200, 185, 2, 150) || !vgc_apart_stop(200, 98, 2, 150) {
		return 2
	}
	// two blocked outside a region read as running but use no core: they wait
	if !vgc_apart_stop(212, 4, 2, 150) {
		return 3
	}
	// two and three that take turns on a box with no core free for them; three that mostly wait;
	// four and six on such a box read as waiting, as before
	if vgc_apart_stop(100, 15, 2, 150) || vgc_apart_stop(96, 37, 2, 150)
		|| vgc_apart_stop(99, 4, 3, 150) || !vgc_apart_stop(43, 7, 3, 150)
		|| !vgc_apart_stop(100, 20, 4, 150) || !vgc_apart_stop(130, 40, 6, 150) {
		return 7
	}
	// four that sleep between steps; eight that pass a token
	if !vgc_apart_stop(92, 82, 4, 150) || vgc_apart_stop(95, 97, 8, 150) {
		return 4
	}
	// one stop in ten the other way does not end it
	mut score := vgc_apart_start
	for i in 0 .. 100 {
		score = vgc_apart_next(score, i % 10 != 9)
		if i > 4 && score < vgc_apart_line {
			return 5
		}
	}
	// six in a row between two turns never reach the line
	score = 0
	for i in 0 .. 100 {
		score = vgc_apart_next(score, i % 9 < 6)
		if score >= vgc_apart_line {
			return 6
		}
	}
	return 0
}

// vgc_acct_share_count: the threads of b[0..n] over `floor` that vgc_acct_share counts (the
// stop's count over a list; vgc_acct_share_selftest).
fn vgc_acct_share_count(b &u64, n int, floor u64, div u64) int {
	mut top := u64(0)
	for i in 0 .. n {
		v := unsafe { b[i] }
		if v > top {
			top = v
		}
	}
	mut c := 0
	for i in 0 .. n {
		v := unsafe { b[i] }
		if v >= floor && vgc_acct_share(v, top, div) {
			c++
		}
	}
	return c
}

// vgc_acct_share_selftest checks the share rule (bench/parallel-alloc/vgc_acct_share_test.v):
// 0 = ok, else the number of the first failed case. Bytes in KB, floor 64 KB.
pub fn vgc_acct_share_selftest() u32 {
	mut b := [96]u64{}
	// 100 / 3: the second thread does not count; div 0 counts it as before
	b[0] = 102400
	b[1] = 3072
	if vgc_acct_share_count(&b[0], 2, 64, 10) != 1 {
		return 1
	}
	if vgc_acct_share_count(&b[0], 2, 64, 0) != 2 {
		return 2
	}
	// 100 / 9: under a tenth
	b[1] = 9216
	if vgc_acct_share_count(&b[0], 2, 64, 10) != 1 {
		return 3
	}
	// 100 / 11 and exactly a tenth: both count
	b[1] = 11264
	if vgc_acct_share_count(&b[0], 2, 64, 10) != 2 {
		return 4
	}
	b[1] = 10240
	if vgc_acct_share_count(&b[0], 2, 64, 10) != 2 {
		return 5
	}
	// eight equal shares: eight
	for i in 0 .. 8 {
		b[i] = 2048
	}
	if vgc_acct_share_count(&b[0], 8, 64, 10) != 8 {
		return 6
	}
	// twenty equal shares under the ~1 MB stamp: twenty
	for i in 0 .. 20 {
		b[i] = 512
	}
	if vgc_acct_share_count(&b[0], 20, 64, 10) != 20 {
		return 7
	}
	// 87 / 2: the small one does not count
	b[0], b[1] = 87 * 1024, 2 * 1024
	if vgc_acct_share_count(&b[0], 2, 64, 10) != 1 {
		return 8
	}
	// a server: 2 busy threads of 87, the 85 parked ones under the floor: two
	for i in 0 .. 87 {
		b[i] = if i < 2 { u64(1024) } else { u64(8) }
	}
	if vgc_acct_share_count(&b[0], 87, 64, 10) != 2 {
		return 9
	}
	// one thread alone, and none over the floor
	b[0] = 4096
	if vgc_acct_share_count(&b[0], 1, 64, 10) != 1 {
		return 10
	}
	b[0] = 32
	if vgc_acct_share_count(&b[0], 1, 64, 10) != 0 {
		return 11
	}
	// https://github.com/cx-home/v/issues/123, over two intervals (vgc_acct_share_count2; b = this
	// interval, p = the one before). Short after long (store 158 none, [gc 1105]): the writer 4 MB
	// then 128 KB, a helper 0 then 96 KB — one interval counts both, two count the writer alone
	mut p := [96]u64{}
	b[0] = 128
	b[1] = 96
	p[0] = 4096
	p[1] = 0
	if vgc_acct_share_count(&b[0], 2, 64, 10) != 2 {
		return 12
	}
	if vgc_acct_share_count2(&b[0], &p[0], 2, 64, 10) != 1 {
		return 13
	}
	// eight equal threads over two intervals still count eight
	for i in 0 .. 8 {
		b[i] = 2048
		p[i] = 2048
	}
	if vgc_acct_share_count2(&b[0], &p[0], 8, 64, 10) != 8 {
		return 14
	}
	// a thread that starts this interval (nothing before) at half the writer's counts already
	b[1] = 2048
	p[1] = 0
	if vgc_acct_share_count2(&b[0], &p[0], 2, 64, 10) != 2 {
		return 15
	}
	// the writer idle this interval (0) with 4 MB before reads 0: the helper is the only one
	b[0] = 0
	p[0] = 4096
	b[1] = 96
	p[1] = 0
	if vgc_acct_share_count2(&b[0], &p[0], 2, 64, 10) != 1 {
		return 16
	}
	// div 0 = as before: every thread over the floor in this interval counts
	b[0] = 8
	b[1] = 96
	if vgc_acct_share_count2(&b[0], &p[0], 2, 64, 0) != 1 {
		return 17
	}
	b[0] = 80
	if vgc_acct_share_count2(&b[0], &p[0], 2, 64, 0) != 2 {
		return 18
	}
	return 0
}

// vgc_acct_share_count2: as vgc_acct_share_count over two intervals (the fold's rule,
// https://github.com/cx-home/v/issues/123): b[i] this interval, p[i] the one before; the top is the
// largest vgc_acct_two, a thread counts when b[i] is over `floor` and its vgc_acct_two shares.
fn vgc_acct_share_count2(b &u64, p &u64, n int, floor u64, div u64) int {
	mut top := u64(0)
	for i in 0 .. n {
		v := unsafe { vgc_acct_two(b[i], p[i]) }
		if v > top {
			top = v
		}
	}
	mut c := 0
	for i in 0 .. n {
		cur := unsafe { b[i] }
		if cur >= floor && vgc_acct_share(unsafe { vgc_acct_two(b[i], p[i]) }, top, div) {
			c++
		}
	}
	return c
}

fn vgc_scale_threads(nt int, acct int, prev int, last int) int {
	mut n := nt
	if acct > 1 && prev > 1 {
		n = acct
		if prev > n {
			n = prev
		}
	} else if acct > 1 || prev > 1 {
		n = last
	}
	if n < nt {
		n = nt
	}
	return n
}

// vgc_scale_threads_selftest checks vgc_scale_threads (bench/parallel-alloc/
// vgc_many_workers_pause_test.v): 0 = ok, else the number of the first failed case.
pub fn vgc_scale_threads_selftest() u32 {
	// the stamp counted none of 28 workers over 64 KB at two stops
	if vgc_scale_threads(0, 28, 28, 0) != 28 {
		return 1
	}
	// a back-to-back stop that read 5 of 28: the larger count
	if vgc_scale_threads(0, 5, 28, 28) != 28 {
		return 2
	}
	// one that read none of 16: the answer before stands
	if vgc_scale_threads(0, 0, 16, 16) != 16 {
		return 3
	}
	// the first reading of several after one thread: the answer before (the stamp's)
	if vgc_scale_threads(0, 28, 1, 0) != 0 {
		return 4
	}
	// neither stop read several: the stamp's count
	if vgc_scale_threads(1, 0, 0, 9) != 1 {
		return 5
	}
	// never under the stamp's count
	if vgc_scale_threads(12, 4, 3, 0) != 12 {
		return 6
	}
	if vgc_scale_threads(3, 1, 28, 0) != 3 {
		return 7
	}
	// a server: few over 64 KB at two stops
	if vgc_scale_threads(0, 2, 7, 1) != 7 {
		return 8
	}
	return 0
}

// vgc_pace_exit answers whether a cycle paces as one allocating thread, given `one`, the counts'
// answer (vgc_pace_one_thread), was_one, the previous cycle's answer, and quiet, the stops in a
// row that read one thread (vgc_pace_quiet_next): after several, the quarter comes back only at
// k quiet stops in a row (https://github.com/cx-home/cx-platform-store/issues/29). The counts'
// own rule leaves several at the second agreeing quiet stop. A columnar store's put-docs batch
// (the interpreter thread and 2-4 workers: part write, lineage seal) under the quarter (headroom
// = marked / 4, ~1.5 MB on a 6 MB live set) has intervals so short that the workers stay under
// 64 KB between stops; two quiet stops come at once, the quarter comes back, and its short
// intervals keep it: VGC_GCTRACE=2 read one=1 in 272 of 306 cycles (fields rows) and 411 of 440
// (attrs rows), and which shape escaped through the overhead band changed from run to run (attrs
// 196 cycles, then 440, same binary), so the fields/attrs ratio read 1.13-1.30 against a bar of
// 1.10. At VGC_ONE_THREAD_PCT=100 both paced alike (147 / 187 cycles): 1.077 wall, 1.088 user.
// Entering several is unchanged (two agreeing readings; one burst keeps one), so a program that
// runs one allocating thread never pays it; a program that ran several pays at most k cycles of
// GOGC=100 after its last worker stops. k <= 2 is the counts' own rule. VGC_PACE_EXIT_STOPS sets k.
// Graded by vgc_pace_exit_selftest (bench/parallel-alloc/vgc_pace_exit_test.v).
fn vgc_pace_exit(one bool, was_one bool, quiet int, k int) bool {
	if !one || was_one {
		return one
	}
	return quiet >= k || k <= 2
}

// vgc_pace_quiet_next is the quiet-stop count after a stop that stamped nt threads and counted
// acct over 64 KB (vgc_pace_exit): one more when both are at most one, else 0.
fn vgc_pace_quiet_next(quiet int, nt int, acct int) int {
	if nt <= 1 && acct <= 1 {
		return quiet + 1
	}
	return 0
}

fn vgc_pace_one_thread(nt int, acct int, prev int, live int, was_one bool, cycle u64) bool {
	if cycle == 0 {
		return true
	}
	if nt > 1 {
		return false
	}
	several := acct > 1
	// cx-home/v#56: the start-up collection (cycle 0) answers one whatever it counts, so its count is
	// no stop before for cycle 1 to agree with (csv-aggregate: 2 of 2 at start-up, 2 of 3 at gc 1).
	several_prev := cycle > 1 && prev > 1
	if !several && !several_prev {
		return true
	}
	if several && several_prev {
		return false
	}
	return was_one
}

// vgc_one_lift_next answers (runs, lifted) after a cycle (https://github.com/cx-home/v/issues/94;
// vgc_one_thread_lift doc, vgc_d_vgc.c.v): runs counts the band's readings in a row over its grow
// line (a tenth) while one allocating thread paced at the quarter (`at_term`); at
// vgc_one_lift_after of them the pacer is lifted. Lifted, the readings are the quarter-equivalent
// ones (vgc_one_lift_reading: the cost x the lift factor, cx-core-code#396) and runs counts them
// in a row under the grow line: at vgc_one_lift_after of them, or one under the shrink line
// (`cheap`), the lift ends; so one quarter reading decides the state, whatever the start. Lifted
// holds through cycles that paced as several (a put-docs batch's workers come and go).
fn vgc_one_lift_next(runs int, lifted bool, at_term bool, expensive bool, cheap bool) (int, bool) {
	if cheap {
		return 0, false
	}
	if !at_term {
		return 0, lifted
	}
	if lifted {
		// cx-core-code#396: runs counts the scaled readings in a row under the grow line; at
		// vgc_one_lift_after of them the lift ends, as that many over it began it
		if expensive {
			return 0, true
		}
		n := runs + 1
		if n >= vgc_one_lift_after {
			return 0, false
		}
		return n, true
	}
	if !expensive {
		return 0, false
	}
	n := runs + 1
	if n >= vgc_one_lift_after {
		return 0, true
	}
	return n, false
}


// vgc_one_lift_reading answers (expensive, cheap) for the one-thread lift's rule
// (vgc_one_lift_next) from a cycle's cost and mutator interval: over the band's grow line (a
// tenth) and not blocked, or under its shrink line (a fiftieth) or blocked. `lifted` / `k`: the
// pacer is lifted, k the lift factor over the quarter (vgc_one_lift_k).
fn vgc_one_lift_reading(cost u64, interval u64, lifted bool, k u64, blocked bool) (bool, bool) {
	// cx-core-code#396: lifted, the reading is the quarter-equivalent one (the cost x k): both
	// lines read the reading the quarter would have taken, so one number decides the state
	c := if lifted { cost * k } else { cost }
	over := c * vgc_overhead_grow_div > interval
	return over && !blocked, blocked || (!over && c * vgc_overhead_shrink_div < interval)
}

// vgc_one_lift_k is the lift factor over the quarter at `marked`: the lifted bound's percent of
// marked (vgc_one_lift_pct_at) over the quarter's (vgc_one_thread_pct), at least 1.
fn vgc_one_lift_k(marked u64) u64 {
	q := if vgc_one_thread_pct > 0 { vgc_one_thread_pct } else { u64(25) }
	k := vgc_one_lift_pct_at(marked) / q
	return if k < 1 { u64(1) } else { k }
}

// vgc_one_lift_history_selftest checks that the one-thread lift's state is a function of the
// program's reading, not of its history (https://github.com/cx-home/cx-core-code/issues/396,
// bench/parallel-alloc/vgc_one_lift_history_test.v): for a quarter reading r (cost over interval
// at the quarter) and a lift factor k, a lifted pacer reads r / k; driven 20 readings from both
// start states with the reading each state takes, both must end in the same state and keep it
// over the last 10. 0 = ok, else 100 x the r case (1-5) + 10 x the k case (1-3) + the start that
// moved (1 not lifted, 2 lifted) or 9 for two different ends.
pub fn vgc_one_lift_history_selftest() u32 {
	interval := u64(1000000)
	rs := [u64(30000), 50000, 90000, 120000, 200000] // r = 0.03, 0.05, 0.09, 0.12, 0.2 of it
	ks := [u64(2), 4, 8]
	for ri, rq in rs {
		for ki, k in ks {
			mut ends := [false, false]
			for si in 0 .. 2 {
				mut runs := 0
				mut lifted := si == 1
				mut last10 := lifted
				for step in 0 .. 20 {
					cost := if lifted { rq / k } else { rq }
					exp, cheap := vgc_one_lift_reading(cost, interval, lifted, k, false)
					runs, lifted = vgc_one_lift_next(runs, lifted, true, exp, cheap)
					if step == 9 {
						last10 = lifted
					} else if step > 9 && lifted != last10 {
						return u32(100 * (ri + 1) + 10 * (ki + 1) + si + 1)
					}
				}
				ends[si] = lifted
			}
			if ends[0] != ends[1] {
				return u32(100 * (ri + 1) + 10 * (ki + 1) + 9)
			}
		}
	}
	return 0
}
// vgc_one_lift_applies says whether the one-thread lift (https://github.com/cx-home/v/issues/94,
// RULING 94-CARVE (b): the carve allowance of an expensive ONE-thread program) is this stop's to
// take, for `live` live mutators of which the stop counted `acct` past 64 KB: not when eight or
// more are live and none was counted — that is many slow threads, which the pacer reads as one
// (vgc_pace_one_thread) because it counts nobody. VGC_ONE_LIFT_MANY=1 is the head (the lift
// whatever the live count).
//
// https://github.com/cx-home/cx-examples/issues/249: cx's mandelbrot at N = 16,000 starts 28
// [par] workers a map, 250 maps a run. At each start the workers' first allocations pass a
// ~300 KB goal three times in 2 ms — three stops of 30 threads over a 1 ms interval read
// expensive — and the lift carried the headroom 304 -> 609 -> 1,218 KB while the workers'
// start-up data was live (marked 1.3 -> 2.4 MB): the run's peak resident memory fell at a map's
// start (5 ms sampler). The knob off / on, one binary, x3 interleaved (dev2 arm64 interpreted):
// 13.39 / 14.33 / 13.22 MB -> 12.53 / 12.59 / 13.00 (bar 14.08), collections 1,854-2,016 ->
// 2,244-2,494 (VGC_ONE_THREAD_LIFT=0 on levers 1 + 2, k3a.out). put-docs (v#94: one interpreter thread, 2-4 workers in bursts, five live) and a
// counted thread among idle ones keep the lift.
fn vgc_one_lift_applies(live u64, acct int) bool {
	return vgc_one_lift_many || live < vgc_acct_flush_slow_threads || acct != 0
}

// vgc_many_fast_rate answers whether `cold` objects carved from the classes' shared spans over
// `interval` ns of mutator time is many fast threads' rate (https://github.com/cx-home/v/issues/136;
// vgc_many_fast_rate_ms doc, vgc_d_vgc.c.v): `per_ms` objects a millisecond or more, and at
// least `least` objects (a short interval's few objects are no rate).
@[inline]
fn vgc_many_fast_rate(cold u64, interval u64, per_ms u64, least u64) bool {
	if per_ms == 0 || interval == 0 || cold < least {
		return false
	}
	return cold * 1000000 >= per_ms * interval
}

// vgc_many_fast_count: the set readings among a history's twelve.
fn vgc_many_fast_count(hist u32) int {
	mut n := 0
	mut h := hist & u32(0xfff)
	for h != 0 {
		n += int(h & 1)
		h >>= 1
	}
	return n
}

// vgc_many_fast_step answers (history, expensive run, cheap run, state) after one unforced
// collection with `live` live mutators of which the stop counted `acct` past 64 KB. `fast`: the
// shared spans' rate over the interval (vgc_many_fast_rate); `expensive` / `cheap`: the lift's
// reading of the collection (vgc_one_lift_reading). `need` / `run`: the fast readings among twelve
// and the expensive readings in a row that enter the state; `quiet`: the cheap readings in a row
// that leave it. Fewer than eight live: nothing kept, no state (the cx-examples#249 rules do not
// apply to them). Two or more counted: as it was (those rules are off by themselves).
fn vgc_many_fast_step(hist u32, exp_run int, cheap_run int, state bool, live u64, acct int, fast bool, expensive bool, cheap bool, need int, run int, quiet int) (u32, int, int, bool) {
	if live < vgc_acct_flush_slow_threads || need <= 0 {
		return 0, 0, 0, false
	}
	if acct > 1 {
		return hist, exp_run, cheap_run, state
	}
	bit := if fast { u32(1) } else { u32(0) }
	h := ((hist << 1) | bit) & u32(0xfff)
	e := if expensive { exp_run + 1 } else { 0 }
	c := if cheap { cheap_run + 1 } else { 0 }
	if state {
		// in the state no object comes from a shared span, so the rate reads nothing: only
		// cheap collections in a row say that the threads are slow now
		if c >= quiet {
			return 0, 0, 0, false
		}
		return h, e, c, true
	}
	return h, e, c, vgc_many_fast_count(h) >= need || (run > 0 && e >= run)
}

// vgc_many_fast_note takes one collection into the state (vgc_update_trigger; the world may
// run: the per-class counts are hints); `skip`: a forced collection or the start-up one. VGC_GCTRACE=1 prints the state's changes and
// each new largest reading from two fast readings among twelve or five expensive ones in a row
// up (mandelbrot 16000's row is read by that line).
fn vgc_many_fast_note(live u64, acct int, interval u64, expensive bool, cheap bool, skip bool) {
	mut cold := u64(0)
	for ci in 0 .. 136 {
		unsafe {
			cold += u64(vgc_heap.central[ci].cold_n)
			vgc_heap.central[ci].cold_n = 0
		}
	}
	if skip {
		// a forced collection or the start-up one is no reading; its objects are dropped so
		// the next reading counts its own interval's
		return
	}
	fast := vgc_many_fast_rate(cold, interval, vgc_many_fast_rate_ms, vgc_many_fast_least)
	was := vgc_many_fast
	h, e, c, now := vgc_many_fast_step(vgc_many_fast_hist, vgc_many_fast_exp_run, vgc_many_fast_cheap_run,
		was, live, acct, fast, expensive, cheap, vgc_many_fast_min, vgc_many_fast_run, vgc_many_fast_quiet)
	vgc_many_fast_hist = h
	vgc_many_fast_exp_run = e
	vgc_many_fast_cheap_run = c
	vgc_many_fast = now
	if now && !was {
		vgc_many_fast_entered++
	}
	n := vgc_many_fast_count(h)
	mut newmax := false
	if !was && n > vgc_many_fast_max {
		vgc_many_fast_max = n
		newmax = n >= 2
	}
	if !was && e > vgc_many_fast_max_run {
		vgc_many_fast_max_run = e
		newmax = newmax || e >= 5
	}
	if vgc_gctrace >= 1 && (now != was || newmax) {
		C.vgc__ws(c'[gc ')
		C.vgc__wdec(u64(vgc_heap.gc_cycle))
		C.vgc__ws(c'] many-fast state=')
		C.vgc__wdec(u64(int(now)))
		C.vgc__ws(c' fast=')
		C.vgc__wdec(u64(n))
		C.vgc__ws(c'of12 expensive-run=')
		C.vgc__wdec(u64(e))
		C.vgc__ws(c' shared=')
		C.vgc__wdec(cold)
		C.vgc__ws(c' interval=')
		C.vgc__wdec(interval / 1000)
		C.vgc__ws(c'us live=')
		C.vgc__wdec(live)
		C.vgc__ws(c' entered=')
		C.vgc__wdec(vgc_many_fast_entered)
		C.vgc__ws(c'\n')
	}
}

// vgc_many_fast_probe answers (the state, how often it was entered, the most fast readings
// among twelve and the longest run of expensive readings outside the state) since the start.
pub fn vgc_many_fast_probe() (bool, u64, int, int) {
	return vgc_many_fast, vgc_many_fast_entered, vgc_many_fast_max, vgc_many_fast_max_run
}

// vgc_many_fast_selftest checks vgc_many_fast_rate / vgc_many_fast_step
// (bench/parallel-alloc/vgc_many_fast_state_test.v): 0 = ok, else the number of the first
// failed case.
pub fn vgc_many_fast_selftest() u32 {
	ms := u64(1000000)
	// the stalled runs (dev2, 28 workers): sql-roundtrips 4,522 objects in 1.45 ms, the test's
	// fixture 13,500 in 4 ms
	if !vgc_many_fast_rate(4522, 1450 * 1000, 2000, 1024) || !vgc_many_fast_rate(13500, 4 * ms, 2000, 1024) {
		return 1
	}
	// mandelbrot 16000: 13,060 objects in 22.5 ms (its median), 48,164 in 37 ms (its largest
	// count), 1,300 a ms (its 99th percentile)
	if vgc_many_fast_rate(13060, 22500 * 1000, 2000, 1024) || vgc_many_fast_rate(48164, 37 * ms, 2000, 1024)
		|| vgc_many_fast_rate(13000, 10 * ms, 2000, 1024) {
		return 2
	}
	// a short interval's few objects are no rate; no clock, no rate; the switch
	if vgc_many_fast_rate(500, 100 * 1000, 2000, 1024) || vgc_many_fast_rate(5000, 0, 2000, 1024)
		|| vgc_many_fast_rate(5000, ms, 0, 1024) {
		return 3
	}
	// four fast readings enter the state, three do not
	mut h := u32(0)
	mut e := 0
	mut c := 0
	mut st := false
	for i in 0 .. 4 {
		if st {
			return 4
		}
		h, e, c, st = vgc_many_fast_step(h, e, c, st, 30, 0, true, false, false, 4, 8, 4)
		_ = i
	}
	if !st {
		return 5
	}
	// in the state: readings that are neither fast nor cheap keep it; three cheap ones in a
	// row keep it; the fourth leaves it with nothing kept
	for _ in 0 .. 40 {
		h, e, c, st = vgc_many_fast_step(h, e, c, st, 30, 0, false, false, false, 4, 8, 4)
	}
	if !st {
		return 6
	}
	for _ in 0 .. 3 {
		h, e, c, st = vgc_many_fast_step(h, e, c, st, 30, 0, false, false, true, 4, 8, 4)
	}
	if !st {
		return 7
	}
	h, e, c, st = vgc_many_fast_step(h, e, c, st, 30, 0, false, false, true, 4, 8, 4)
	if st || h != 0 || e != 0 || c != 0 {
		return 8
	}
	// mandelbrot: one fast reading in a thousand, expensive readings four in a row at most
	// (a map's start), map after map: never the state
	for i in 0 .. 3000 {
		h, e, c, st = vgc_many_fast_step(h, e, c, st, 30, 0, i % 1000 == 0, i % 9 < 4, false, 4, 8, 4)
		if st {
			return 9
		}
	}
	// eight expensive readings in a row enter it with no fast reading (a box whose lock is
	// slower than the rate's line); seven do not
	h, e, c, st = 0, 0, 0, false
	for i in 0 .. 8 {
		if st {
			return 10
		}
		h, e, c, st = vgc_many_fast_step(h, e, c, st, 30, 1, false, true, false, 4, 8, 4)
		_ = i
	}
	if !st {
		return 11
	}
	// a stop that counted the workers changes nothing; fewer than eight live end it
	h, e, c, st = vgc_many_fast_step(h, e, c, st, 30, 28, false, false, true, 4, 8, 4)
	if !st {
		return 12
	}
	h, e, c, st = vgc_many_fast_step(h, e, c, st, 7, 0, true, true, false, 4, 8, 4)
	if st || h != 0 {
		return 13
	}
	// the switch (need 0): never
	for _ in 0 .. 20 {
		h, e, c, st = vgc_many_fast_step(h, e, c, st, 30, 0, true, true, false, 0, 8, 4)
	}
	if st {
		return 14
	}
	return 0
}

// vgc_one_lift_many_selftest checks vgc_one_lift_applies
// (bench/parallel-alloc/vgc_one_lift_many_threads_test.v): 0 = ok, else the number of the first
// failed case.
pub fn vgc_one_lift_many_selftest() u32 {
	saved := vgc_one_lift_many
	defer {
		vgc_one_lift_many = saved
	}
	vgc_one_lift_many = false
	// mandelbrot: 30 live mutators, none counted: not one allocating thread
	if vgc_one_lift_applies(30, 0) || vgc_one_lift_applies(8, 0) {
		return 1
	}
	// put-docs (v#94): five live, and one thread alone: the lift
	if !vgc_one_lift_applies(5, 0) || !vgc_one_lift_applies(1, 0) || !vgc_one_lift_applies(7, 1) {
		return 2
	}
	// one counted thread among idle ones is one allocating thread: the lift
	if !vgc_one_lift_applies(30, 1) {
		return 3
	}
	// the knob: the head
	vgc_one_lift_many = true
	if !vgc_one_lift_applies(30, 0) {
		return 4
	}
	return 0
}

// vgc_one_lift_selftest checks vgc_one_lift_next (bench/parallel-alloc/vgc_one_thread_cost_test.v):
// 0 = ok, else the number of the first failed case.
// vgc_flat_cap_mult is the flat cap's multiplier for nts allocating threads on ncpu cores
// (vgc_headroom_oversub doc, vgc_d_vgc.c.v): x ceil(nts / 4), at most x4 (cx-home/v#16); past
// the core count (on four cores or more), when `oversub`, x ceil(4 x nts / ncpu).
fn vgc_flat_cap_mult(nts int, ncpu int, oversub bool) u64 {
	if nts <= 4 {
		return 1
	}
	mut mult := u64((nts + 3) / 4)
	if mult > 4 {
		mult = 4
	}
	if oversub && ncpu >= 4 && nts > ncpu {
		over := u64((4 * nts + ncpu - 1) / ncpu)
		if over > mult {
			mult = over
		}
	}
	return mult
}

// vgc_climb_jumps says whether an expensive cycle takes the headroom straight to its ceiling
// (vgc_headroom_climb doc, vgc_d_vgc.c.v): more allocating threads than cores, on four cores or more.
fn vgc_climb_jumps(nts int, ncpu int, on bool) bool {
	return on && ncpu >= 4 && nts > ncpu
}

// vgc_climb_busy_enough says whether the program kept at least a quarter of the cores busy over a mutator
// interval (vgc_climb_busy doc, vgc_d_vgc.c.v; https://github.com/cx-home/v/issues/101): cpu_ns is
// the process's CPU time over the interval_ns of wall time. True when the rule is off, when the
// process clock was not read (0), or when no interval was measured.
fn vgc_climb_busy_enough(cpu_ns u64, interval_ns u64, ncpu int, on bool) bool {
	if !on || cpu_ns == 0 || interval_ns == 0 || ncpu < 1 {
		return true
	}
	return cpu_ns * 4 >= interval_ns * u64(ncpu)
}

// vgc_mutators_blocked says whether nts allocating threads were blocked over a mutator interval
// (vgc_pace_blocked doc, vgc_d_vgc.c.v; https://github.com/cx-home/cx-private/issues/2037 M3):
// cpu_ns, the process's CPU time over interval_ns of wall, under a quarter of a core per thread.
// False when the rule is off, under two threads, or when the process clock or the interval was
// not read.
fn vgc_mutators_blocked(cpu_ns u64, interval_ns u64, nts int, on bool) bool {
	if !on || nts < 2 || cpu_ns == 0 || interval_ns == 0 {
		return false
	}
	return cpu_ns * 4 < interval_ns * u64(nts)
}

// vgc_pace_blocked_selftest checks vgc_mutators_blocked (bench/parallel-alloc/
// vgc_pace_blocked_mutators_test.v): 0 = ok, else the number of the first failed case.
pub fn vgc_pace_blocked_selftest() u32 {
	ms := u64(1000 * 1000)
	// W2: 64 writers, 2 cores' worth over the interval
	if !vgc_mutators_blocked(2 * 10 * ms, 10 * ms, 64, true) {
		return 1
	}
	// just under a quarter of a core each (15 of 64 cores' worth): blocked; a quarter: not
	if !vgc_mutators_blocked(15 * 10 * ms, 10 * ms, 64, true)
		|| vgc_mutators_blocked(16 * 10 * ms, 10 * ms, 64, true) {
		return 2
	}
	// cx-private#1910's http-json-echo k=8: ~8 cores' worth over 10 allocating threads
	if vgc_mutators_blocked(8 * 10 * ms, 10 * ms, 10, true) {
		return 3
	}
	// cx-private#2040's batch: 28 busy workers
	if vgc_mutators_blocked(28 * 10 * ms, 10 * ms, 28, true) {
		return 4
	}
	// one allocating thread: the one-thread pacer's own rules, untouched
	if vgc_mutators_blocked(1 * ms, 10 * ms, 1, true) {
		return 5
	}
	// the writers' start: 64 over 64 KB, 177 ms of CPU over a 32 ms interval
	if !vgc_mutators_blocked(177 * ms, 32 * ms, 64, true) {
		return 7
	}
	// VGC_PACE_BLOCKED=0, the process clock not read, no interval: as the head
	if vgc_mutators_blocked(2 * 10 * ms, 10 * ms, 64, false)
		|| vgc_mutators_blocked(0, 10 * ms, 64, true) || vgc_mutators_blocked(5 * ms, 0, 64, true) {
		return 6
	}
	return 0
}

// vgc_pace_one_cost answers the cycle cost the pacer's band reads (vgc_update_trigger):
// `pause` is the collecting thread's time in the cycle, `mark_wall` the mark's wall time on
// `markers` markers, `work` the markers' summed time (markers x wall), `est1` the mark's
// one-marker estimate (the one-marker rate times the marked set; 0 = no rate yet), `one`
// whether the stop paces as one allocating thread.
// https://github.com/cx-home/cx-core-code/issues/324: for a stop paced as one, a mark that
// ran on several markers counts as one marker would have run it — the estimate when a rate
// is known and under the summed time, else the summed time — in place of its wall time.
// The band read the collecting thread's time alone, so the same collection read cheaper
// the more markers it fielded, and the headroom followed: cx's built w26 (11 MB marked)
// climbed to its 22.9 MB cap on one marker (a 2.25 ms cycle, over 10 % of the interval at
// 8 and at 16 MB) and stayed at the 8 MB floor on four (0.85 ms, 8 %): 396 collections in
// 2M rows against 156, the markers' gain taken back (pbm1-n324c2). The markers' CPU is
// the program's cost as the stop is; a marker shortens the stop, it does not make the
// collection cheap. A one-marker cycle, a stop paced as several (the servers and batch
// rows: their band, floor caps and climb are untouched) and VGC_PACE_ONE_WORK=0 read the
// pause, as before.
fn vgc_pace_one_cost(pause u64, mark_wall u64, markers int, work u64, est1 u64, one bool, on bool) u64 {
	if !on || !one || markers <= 1 || mark_wall == 0 {
		return pause
	}
	mut eq := work
	if est1 > 0 && est1 < eq {
		eq = est1
	}
	if eq <= mark_wall {
		return pause
	}
	return pause + (eq - mark_wall)
}

// vgc_pace_one_cost_selftest checks vgc_pace_one_cost (bench/parallel-alloc/
// vgc_pace_one_cost_test.v): 0 = ok, else the number of the first failed case.
// https://github.com/cx-home/cx-core-code/issues/324: a stop paced as one allocating thread
// reads its mark as one marker would have run it, so markers shorten the stop and never the
// headroom. The numbers are cx's built w26 on pbm1 (pbm1-n324m1, pbm1-n324c2): 11 MB marked,
// a 1.9 ms mark on one marker in a 2.12 ms cycle, 0.63 ms on four in a 0.85 ms cycle, a
// 10 ms mutator interval at 8 MB of headroom.
pub fn vgc_pace_one_cost_selftest() u32 {
	us := u64(1000)
	interval := 10000 * us
	one_marker := vgc_pace_one_cost(2120 * us, 1900 * us, 1, 1900 * us, 0, true, true)
	// 1: one marker reads its pause, and that reads over the band's grow line
	if one_marker != 2120 * us || one_marker * vgc_overhead_grow_div <= interval {
		return 1
	}
	// 2: the same mark on four markers, no one-marker rate yet: the markers' summed time
	// stands for the mark (850 - 630 + 2,520 us) and reads over the grow line as well —
	// the pause alone (850 us, 8.5 %) sat inside the band and left the headroom at its floor
	four := vgc_pace_one_cost(850 * us, 630 * us, 4, 2520 * us, 0, true, true)
	if four != 2740 * us || four * vgc_overhead_grow_div <= interval {
		return 2
	}
	// 3: with the one-marker rate known and under the summed time, the estimate stands for
	// the mark: the four-marker cycle reads exactly what the one-marker cycle read
	if vgc_pace_one_cost(850 * us, 630 * us, 4, 2520 * us, 1900 * us, true, true) != one_marker {
		return 3
	}
	// 4: an estimate over the summed time is not used
	if vgc_pace_one_cost(850 * us, 630 * us, 4, 2520 * us, 4000 * us, true, true) != four {
		return 4
	}
	// 5: equal work on 1..8 markers never reads cheaper than on one
	work := 1900 * us
	for n in 2 .. 9 {
		wall := work / u64(n)
		c := vgc_pace_one_cost(220 * us + wall, wall, n, wall * u64(n), 0, true, true)
		if c + u64(n) < one_marker {
			return 5
		}
	}
	// 6: a stop paced as several allocating threads reads its pause, as before
	if vgc_pace_one_cost(850 * us, 630 * us, 4, 2520 * us, 1900 * us, false, true) != 850 * us {
		return 6
	}
	// 7: VGC_PACE_ONE_WORK=0: the pause
	if vgc_pace_one_cost(850 * us, 630 * us, 4, 2520 * us, 1900 * us, true, false) != 850 * us {
		return 7
	}
	// 8: no mark measured, or summed time not over the wall: the pause
	if vgc_pace_one_cost(850 * us, 0, 4, 2520 * us, 0, true, true) != 850 * us
		|| vgc_pace_one_cost(850 * us, 630 * us, 4, 600 * us, 0, true, true) != 850 * us {
		return 8
	}
	return 0
}

// vgc_climb_hr is the headroom after the ceiling hr_max is known: hr_max on a jump, else hr.
fn vgc_climb_hr(hr u64, hr_max u64, jump bool) u64 {
	if jump && hr < hr_max {
		return hr_max
	}
	return hr
}

// vgc_climb_selftest checks vgc_climb_jumps / vgc_climb_hr (bench/parallel-alloc/vgc_headroom_climb_test.v):
// 0 = all hold, else the first failing check.
pub fn vgc_climb_selftest() u32 {
	if !vgc_climb_jumps(56, 28, true) || !vgc_climb_jumps(29, 28, true) {
		return 1 // past the core count: the jump
	}
	if vgc_climb_jumps(28, 28, true) || vgc_climb_jumps(8, 28, true) || vgc_climb_jumps(1, 28, true) {
		return 2 // at or under it: the doubling
	}
	if vgc_climb_jumps(56, 28, false) {
		return 3 // VGC_HEADROOM_CLIMB=0
	}
	if vgc_climb_jumps(16, 2, true) || vgc_climb_jumps(16, 0, true) {
		return 4 // under four cores (or none read)
	}
	mb := u64(1024 * 1024)
	if vgc_climb_hr(16 * mb, 512 * mb, true) != 512 * mb {
		return 5 // to the ceiling
	}
	if vgc_climb_hr(16 * mb, 512 * mb, false) != 16 * mb {
		return 6
	}
	if vgc_climb_hr(600 * mb, 512 * mb, true) != 600 * mb {
		return 7 // never raises past hr; the clamp below lowers it
	}
	// https://github.com/cx-home/v/issues/101: the program kept a quarter of the cores busy over
	// the interval (ns of process CPU against ns of wall x cores)
	ms := u64(1000 * 1000)
	if !vgc_climb_busy_enough(28 * 10 * ms, 10 * ms, 28, true)
		|| !vgc_climb_busy_enough(7 * 10 * ms, 10 * ms, 28, true) {
		return 8 // every core, and exactly a quarter of them: busy
	}
	if vgc_climb_busy_enough(2 * 10 * ms, 10 * ms, 28, true)
		|| vgc_climb_busy_enough(6 * 10 * ms, 10 * ms, 28, true) {
		return 9 // 64 sleeping writers' 2 cores' worth, and just under a quarter: the doubling
	}
	if !vgc_climb_busy_enough(2 * 10 * ms, 10 * ms, 28, false) {
		return 10 // VGC_CLIMB_BUSY=0: the thread count alone
	}
	if !vgc_climb_busy_enough(0, 10 * ms, 28, true) || !vgc_climb_busy_enough(5 * ms, 0, 28, true) {
		return 11 // the process clock not read, or no interval measured: as before
	}
	return 0
}

// vgc_flat_cap_mult_selftest checks vgc_flat_cap_mult (bench/parallel-alloc/vgc_flat_cap_oversub_test.v):
// 0 = all hold, else the first failing check.
pub fn vgc_flat_cap_mult_selftest() u32 {
	if vgc_flat_cap_mult(1, 28, true) != 1 || vgc_flat_cap_mult(4, 28, true) != 1 {
		return 1
	}
	if vgc_flat_cap_mult(8, 28, true) != 2 || vgc_flat_cap_mult(16, 28, true) != 4 {
		return 2
	}
	if vgc_flat_cap_mult(28, 28, true) != 4 {
		return 3 // at the core count: the x4 of cx-home/v#16
	}
	if vgc_flat_cap_mult(56, 28, true) != 8 || vgc_flat_cap_mult(29, 28, true) != 5 {
		return 4 // past it: x ceil(4 x threads / cores)
	}
	if vgc_flat_cap_mult(56, 28, false) != 4 {
		return 5 // VGC_HEADROOM_OVERSUB=0: x4 everywhere
	}
	if vgc_flat_cap_mult(20, 12, true) != 7 {
		return 6
	}
	if vgc_flat_cap_mult(16, 2, true) != 4 || vgc_flat_cap_mult(16, 0, true) != 4 {
		return 7 // under four cores (or none read): the x4 of cx-home/v#16
	}
	return 0
}

pub fn vgc_one_lift_selftest() u32 {
	// one reading over the line is not a lift (a noisy cycle)
	r1, l1 := vgc_one_lift_next(0, false, true, true, false)
	if r1 != 1 || l1 {
		return 1
	}
	// two in a row lift
	_, l2 := vgc_one_lift_next(1, false, true, true, false)
	if !l2 {
		return 2
	}
	// a reading between the lines breaks the run and keeps the state
	r3, l3 := vgc_one_lift_next(1, false, true, false, false)
	if r3 != 0 || l3 {
		return 3
	}
	// cx-core-code#396: lifted, one scaled reading under the grow line holds the lift, two in a row
	// end it, and a reading over the line starts the count again
	r4, l4 := vgc_one_lift_next(0, true, true, false, false)
	_, l4b := vgc_one_lift_next(1, true, true, false, false)
	r4c, l4c := vgc_one_lift_next(1, true, true, true, false)
	if r4 != 1 || !l4 || l4b || r4c != 0 || !l4c {
		return 4
	}
	// a cheap reading ends the lift
	r5, l5 := vgc_one_lift_next(5, true, true, false, true)
	if r5 != 0 || l5 {
		return 5
	}
	// several threads (or the switch off) neither lift nor end it
	r6, l6 := vgc_one_lift_next(1, false, false, true, false)
	if r6 != 0 || l6 {
		return 6
	}
	_, l7 := vgc_one_lift_next(0, true, false, true, false)
	if !l7 {
		return 7
	}
	// the lifted bound's low clamp (vgc_one_lift_lo): half the floor under the small-live
	// bound, never under the one-thread clamp; the full floor at or over the bound
	mb := u64(1024 * 1024)
	if vgc_small_live_bound > 0 {
		if vgc_one_lift_lo(mb) != vgc_headroom_floor_lo / 2 && vgc_one_lift_lo(mb) != vgc_headroom_floor_lo1 {
			return 8
		}
		if vgc_one_lift_lo(0) < vgc_headroom_floor_lo1 {
			return 9
		}
	}
	if vgc_one_lift_lo(vgc_small_live_bound) != vgc_headroom_floor_lo || vgc_one_lift_lo(4 * mb) != vgc_headroom_floor_lo {
		return 10
	}
	return 0
}

// vgc_acct_flush_slow_for answers the per-thread accounting flush for `live` live mutators at
// most one of which allocated vgc_acct_flush_min (64 KB) in the interval the stop ended (`acct`
// 0 or 1; the counted one keeps the flush already set, vgc_acct_fast_idx), given
// the cycle's `budget` (goal - marked) and the flush `cur` the other rules set: budget / (2 x
// live), at least vgc_acct_flush_slow_min (4 KB), never over cur — the threads together hide
// half the budget at most. Fewer than vgc_acct_flush_slow_threads (8) live mutators, a stop that
// counted two allocating threads or more, or VGC_ACCT_FLUSH_SLOW=0: cur.
//
// https://github.com/cx-home/cx-examples/issues/249: the scaled flush (cx-home/v#56) is for
// threads the stop counted (acct > 1); with none counted every thread flushed at 1 MB, on the
// rule that one allocating thread hides one flush. cx's mandelbrot at N = 16,000 runs 28 [par]
// workers that each allocate under 64 KB of small objects between two stops (acct=0 at every
// stop) and a 48 KB list a row: the trigger saw the lists alone. An interval in which few rows
// began ran 77-142 ms against the usual ~32, the workers' unflushed bytes piled up beside a
// ~0.6 MB headroom, and the peak resident memory moved with it (13.6-14.4 MB a run, 16.0-16.2
// in one run in twelve; Python 3.12 13.41 MB, bar 14.08; dev2 arm64 interpreted).
fn vgc_acct_flush_slow_for(budget u64, live u64, acct int, cur u64) u64 {
	if vgc_acct_flush_slow == 0 || live < vgc_acct_flush_slow_threads || acct > 1 || live == 0 {
		return cur
	}
	mut f := budget / (2 * live)
	if f < vgc_acct_flush_slow_min {
		f = vgc_acct_flush_slow_min
	}
	return if f < cur { f } else { cur }
}

// vgc_acct_flush_slow_selftest checks vgc_acct_flush_slow_for
// (bench/parallel-alloc/vgc_acct_flush_slow_threads_test.v): 0 = ok, else the number of the first
// failed case.
pub fn vgc_acct_flush_slow_selftest() u32 {
	if vgc_acct_flush_slow == 0 {
		return 0
	}
	mb := u64(1) << 20
	kb := u64(1024)
	// mandelbrot: 30 live, none counted, a 600 KB budget: 10 KB a thread
	if vgc_acct_flush_slow_for(600 * kb, 30, 0, mb) != 10 * kb {
		return 1
	}
	// a stop that counted its workers keeps the flush the other rules set
	if vgc_acct_flush_slow_for(600 * kb, 30, 2, mb) != mb || vgc_acct_flush_slow_for(600 * kb, 30, 28, 64 * kb) != 64 * kb {
		return 2
	}
	// one counted thread among 30 (mandelbrot's main thread between two maps): the others
	// flush as slow threads
	if vgc_acct_flush_slow_for(600 * kb, 30, 1, mb) != 10 * kb {
		return 6
	}
	// fewer than eight live mutators: the head
	if vgc_acct_flush_slow_for(600 * kb, 7, 0, mb) != mb || vgc_acct_flush_slow_for(600 * kb, 1, 0, mb) != mb {
		return 3
	}
	// never under 4 KB, never over the flush already set
	if vgc_acct_flush_slow_for(256 * kb, 110, 0, mb) != 4 * kb || vgc_acct_flush_slow_for(512 * mb, 8, 0, mb) != mb {
		return 4
	}
	// eight live at a 4 MB budget: 256 KB
	if vgc_acct_flush_slow_for(4 * mb, 8, 0, mb) != 256 * kb {
		return 5
	}
	return 0
}

fn vgc_update_trigger() {
	marked := C.vgc_atomic_load_u64(&vgc_heap.heap_marked)
	gc_percent := u64(vgc_heap.gc_percent)

	$if !windows {
		if vgc_test_stall_us > 0 {
			C.usleep(u32(vgc_test_stall_us))
		}
	}
	now := C.vgc_now_ns()
	// The adaptive floor (cx-home/v#14; vgc_headroom_adaptive_floor doc):
	// clamp(2 x marked, lo, live_floor). hr_min follows it below 8 MB.
	mut afloor := vgc_headroom_live_floor
	mut hr_min := vgc_headroom_min
	// The threads that allocated this cycle (cx-home/v#16), read here because
	// the floor depends on it (cx-home/v#14 below). Never on the first
	// collection (cx-core-code#123: its cycle is the program's start-up).
	mut nt := 1
	if vgc_headroom_per_thread && vgc_heap.gc_cycle > 0 {
		nt = vgc_alloc_threads()
	}
	// https://github.com/cx-home/cx-platform-agent/issues/117: threads that take turns are one here
	mut turns_cpu := u64(0)
	if vgc_gc_proc_cpu_end != 0 && vgc_gc_proc_cpu_t0 > vgc_gc_proc_cpu_end {
		turns_cpu = vgc_gc_proc_cpu_t0 - vgc_gc_proc_cpu_end
	}
	mut turns_wall := u64(0)
	if vgc_gc_t0 > vgc_gc_last_end {
		turns_wall = vgc_gc_t0 - vgc_gc_last_end
	}
	run_pct := vgc_run_pct(vgc_acct_flush_min)
	cores_pct := if turns_wall > 0 { turns_cpu * 100 / turns_wall } else { u64(0) }
	nt_all := nt
	counted := if vgc_acct_threads > nt_all { vgc_acct_threads } else { nt_all }
	if counted > 1 && vgc_heap.gc_cycle > 0 && turns_wall > 0 {
		vgc_apart = vgc_apart_next(vgc_apart, vgc_apart_stop(run_pct, cores_pct, counted, vgc_turns_pct))
	}
	turns := vgc_turns_pct > 0 && vgc_heap.gc_cycle > 0 && counted > 1 && vgc_apart < vgc_apart_line
	vgc_pace_threads_prev = vgc_pace_threads
	vgc_pace_threads = vgc_acct_threads
	if turns {
		if nt > 1 {
			nt = 1
		}
		if vgc_pace_threads > 1 {
			vgc_pace_threads = 1
		}
	}
	// cx-private#2040: the per-thread scaling below reads the threads that allocated
	// (vgc_scale_threads), not the ~1 MB stamp alone; nt stays the stamp for the trace
	mut nts := nt
	mut nts_all := nt_all
	if vgc_headroom_per_thread && vgc_heap.gc_cycle > 0 {
		nts = vgc_scale_threads(nt, vgc_pace_threads, vgc_pace_threads_prev, vgc_scale_last)
		nts_all = vgc_scale_threads(nt_all, vgc_acct_threads, vgc_acct_threads_prev, vgc_scale_last_all)
	}
	vgc_scale_last = nts
	vgc_scale_last_all = nts_all
	// cx-home/v#62: one allocating thread is one by both counts (vgc_pace_one_thread)
	// https://github.com/cx-home/v/issues/94: a burst within the window stands as the stop before
	pcyc := u64(vgc_heap.gc_cycle)
	pprev := vgc_pace_prev_window(vgc_pace_threads_prev, pcyc, vgc_pace_several_at, vgc_pace_enter_window)
	counts_one := vgc_pace_one_thread(nt, vgc_pace_threads, pprev,
		int(C.vgc_atomic_load_u32(&vgc_heap.live_threads)), vgc_paced_one, pcyc)
	if vgc_pace_threads > 1 && pcyc > 0 {
		vgc_pace_several_at = pcyc
	}
	// https://github.com/cx-home/cx-platform-store/issues/29: after several, k quiet stops in a
	// row before the quarter comes back (vgc_pace_exit)
	vgc_pace_quiet = vgc_pace_quiet_next(vgc_pace_quiet, nt, vgc_pace_threads)
	one := vgc_heap.gc_cycle == 0 || vgc_pace_exit(counts_one, vgc_paced_one, vgc_pace_quiet, vgc_pace_exit_stops)
	vgc_paced_one = one
	vgc_trace_pace_nt = nt
	vgc_trace_cores = cores_pct
	vgc_trace_run = run_pct
	vgc_trace_pace_one = one
	if vgc_headroom_adaptive_floor && !vgc_headroom_pinned && vgc_headroom_live_pct > 0 {
		// cx-home/v#14, cx-private#1886: ONE allocating thread paces to Go's
		// GOGC=100 goal, clamp(1 x marked, vgc_headroom_floor_lo1, live_floor),
		// so a 1-2 MB live set runs a 3-4 MB goal, not 5-6 MB (3x marked under
		// the 4 MB clamp): fasta 19.5 -> 17.4 MB (Python 8.8), pi-digits
		// 25.0 -> 18.8 (9.8), json-codec 66-74 -> 59.5 (32-36), at about twice
		// the collections of a cycle that costs 0.45-0.6 ms. Several allocating
		// threads keep clamp(vgc_several_base_pct % of marked,
		// vgc_headroom_floor_lo, live_floor) as
		// the base the per-thread scaling multiplies (integrator ruling
		// 2026-10-11T08:19:47Z: that scaling is bounded by the live set only
		// after the cx-private#1910 cycle-cost work).
		mut f := marked * vgc_several_base_pct / 100
		mut lo := vgc_several_floor_lo(marked, vgc_small_live_threads_now())
		if one {
			lo = vgc_headroom_floor_lo1
			if vgc_one_thread_small(marked) {
				f = vgc_one_thread_term(marked)
			}
		}
		if f < lo {
			f = lo
		}
		if f < afloor {
			afloor = f
		}
		if hr_min > afloor {
			hr_min = afloor
		}
	}
	if !vgc_headroom_pinned {
		// Cycle cost vs mutator progress. pause = this cycle (t0 stamped at the
		// winning gc_phase CAS, so it includes the stop protocol + mark + sweep);
		// interval = mutator wall time between the previous cycle's end and this
		// cycle's start. Monotonic clock, but guard the subtractions anyway — a
		// zero pause/interval just falls into the shrink/grow branch harmlessly.
		mut pause := u64(0)
		if vgc_gc_t0 != 0 && now > vgc_gc_t0 {
			pause = now - vgc_gc_t0
		}
		mut interval := u64(0)
		if vgc_gc_t0 > vgc_gc_last_end {
			interval = vgc_gc_t0 - vgc_gc_last_end
		}
		// cx-home/v#42: the cost is the collecting thread's CPU time over the
		// cycle (it runs every phase and marks as slot 0 of the pool), not its
		// wall time: on a busy box the stop, the wakes and the collector's own
		// slices wait for a core, and a 4.5 ms pause read 65-70 ms with no
		// extra work — the band then bought headroom (RSS) and the gates stood
		// down for load the program did not make. The interval stays the
		// mutators' wall time (an idle server's interval is idle, and GC that
		// is cheap against it is cheap). Go's GC CPU limiter has this shape:
		// the collector's CPU, not its wall time. No CPU clock (Windows) or
		// VGC_PACER_WALL=1: the wall pause, as before.
		// https://github.com/cx-home/v/issues/94: the lift off the one-thread quarter reads
		// only this clock (vgc_one_thread_lift doc)
		mut cpu_read := false
		if vgc_pacer_wall == 0 && vgc_gc_cpu_t0 != 0 {
			cpu_now := C.vgc_thread_cpu_ns()
			if cpu_now > vgc_gc_cpu_t0 {
				cpu_read = true
				// the waits' spin is the box's contention, not the cycle's work
				// (FreeBSD CI: 179-790 ms of CPU spun waiting for descheduled
				// markers and parkers in cycles whose work is ~3 ms)
				mut cpu := cpu_now - vgc_gc_cpu_t0
				if vgc_gc_wait_cpu < cpu {
					cpu -= vgc_gc_wait_cpu
				} else {
					cpu = 0
				}
				if cpu < pause {
					pause = cpu
				}
			}
		}
		vgc_gate_last_pause = pause
		vgc_gate_last_interval = interval
		mut hr := vgc_headroom
		// https://github.com/cx-home/v/issues/101: the process's CPU over the mutator interval
		mut mut_cpu := u64(0)
		if vgc_gc_proc_cpu_end != 0 && vgc_gc_proc_cpu_t0 > vgc_gc_proc_cpu_end {
			mut_cpu = vgc_gc_proc_cpu_t0 - vgc_gc_proc_cpu_end
		}
		// https://github.com/cx-home/cx-core-code/issues/324: paced as one, the band reads the
		// mark as one marker would have run it (vgc_pace_one_cost); the gates above keep the pause
		mut cost := pause
		if one && vgc_mark_nworkers_cur > 1 {
			mut mwall := vgc_mark_last_ns
			mut mwork := vgc_mark_last_work_ns
			mut est1 := u64(0)
			if vgc_minor_this_cycle {
				mwall = vgc_minor_mark_last_ns
				mwork = vgc_minor_mark_last_work_ns
			} else {
				mut rate1 := vgc_mark_rate1
				$if vgc_concurrent ? {
					if vgc_cm_this_cycle {
						rate1 = vgc_mark_rate1_cm
					}
				}
				// https://github.com/cx-home/v/issues/125: this mark's markers were the hot rule's
				rate1 = vgc_hot_rate1(rate1, vgc_mark_rate1, vgc_mark_rate1_cm, vgc_hot_pooled)
				est1 = rate1 * (marked / 1024 + 1)
			}
			cost = vgc_pace_one_cost(pause, mwall, vgc_mark_nworkers_cur, mwork, est1, one,
				vgc_pace_one_work)
		}
		over := cost * vgc_overhead_grow_div > interval
		// https://github.com/cx-home/cx-private/issues/2037 M3: a reading while the allocating
		// threads were blocked reads cheap: the floor's cap holds and hr halves (vgc_pace_blocked
		// doc). The threads: the scaling's count or, when more, those over 64 KB at this stop, those
		// that take turns too.
		mut nblk := nts_all
		if vgc_acct_threads > nblk {
			nblk = vgc_acct_threads
		}
		blocked := vgc_headroom_per_thread && vgc_heap.gc_cycle > 0
			&& vgc_mutators_blocked(mut_cpu, interval, nblk, vgc_pace_blocked)
		if blocked {
			vgc_pace_blocked_count++
		}
		// threads that take turns wait for each other, not for time or IO: their dear reading holds
		// hr where it is, and the one-thread lift below may take it
		turns_blocked := blocked && turns
		// https://github.com/cx-home/v/issues/155: a held interval (vgc_young_hold) is not the band's
		// own: it moves the headroom neither way
		mut held := vgc_young_held
		$if vgc_young_hold_band ? {
			held = false
		}
		expensive := over && !blocked && !held
		cheap := !held && ((blocked && !(turns_blocked && over)) || (!over && cost * vgc_overhead_shrink_div < interval))
		if expensive {
			hr *= 2 // GC overhead > ~2%: buy throughput with space
			vgc_headroom_floor_capped = false
		} else if cheap {
			hr /= 2 // GC overhead < ~0.25%: collections are cheap, collect eagerly
			vgc_headroom_floor_capped = true
		}
		// https://github.com/cx-home/cx-private/issues/2040: past the core count an expensive
		// reading takes hr to the ceiling below (vgc_headroom_climb doc, vgc_d_vgc.c.v)
		// https://github.com/cx-home/v/issues/101: and only when the program kept a quarter of
		// the cores busy over the interval the reading covers (vgc_climb_busy doc)
		climb := expensive && vgc_headroom_per_thread && vgc_heap.gc_cycle > 0
			&& vgc_climb_jumps(nts, vgc_walk_ncpu, vgc_headroom_climb)
			&& vgc_climb_busy_enough(mut_cpu, interval, vgc_walk_ncpu, vgc_climb_busy)
		// https://github.com/cx-home/v/issues/94: one allocating thread's lift off the
		// quarter (vgc_one_thread_lift doc, vgc_d_vgc.c.v). A forced cycle (gc_collect, an
		// OOM retry) is not a reading of the mutator's cost: its pause sits against the
		// interval since the cycle before, and two gc_collect() calls in a row read as two
		// expensive cycles — which lifted the headroom to 4 MB over an empty heap, so the
		// next requests carved fresh pages instead of collecting into a defragmenting sweep
		// (bench/parallel-alloc/vgc_pool_defrag_test.v, cx-private#1892). A forced cycle
		// ends the lift (the head's pacing until two unforced readings lift it again): the
		// program asked for a collection, and a lift carried over from the cycles before
		// it would leave the same 4 MB over the heap it just emptied.
		// cx-examples#249: many slow threads are not one allocating thread (vgc_one_lift_applies)
		// cx-core-code#396: the lift reads its own reading of the cycle (vgc_one_lift_reading)
		lift_k := if vgc_one_lifted { vgc_one_lift_k(marked) } else { u64(1) }
		lexp, lcheap := vgc_one_lift_reading(cost, interval, vgc_one_lifted, lift_k,
			blocked && !turns_blocked)
		lift_live := u64(C.vgc_atomic_load_u32(&vgc_heap.live_threads))
		// https://github.com/cx-home/v/issues/136: many fast threads (vgc_many_fast_min doc,
		// vgc_d_vgc.c.v) — the same reading, so a lifted pacer is judged as the quarter would read
		// a concurrent cycle's mutators ran, and carved, through the cycle itself
		mut carve_ns := interval
		if vgc_cm_this_cycle && now > vgc_gc_t0 {
			carve_ns += now - vgc_gc_t0
		}
		vgc_many_fast_note(lift_live, vgc_acct_threads, carve_ns, lexp, lcheap, vgc_own_forced
			|| vgc_heap.gc_cycle == 0)
		lift_one := vgc_many_fast || vgc_one_lift_applies(lift_live, vgc_acct_threads)
		if vgc_own_forced {
			vgc_one_lift_runs, vgc_one_lifted = 0, false
		} else {
			vgc_one_lift_runs, vgc_one_lifted = vgc_one_lift_next(vgc_one_lift_runs,
				vgc_one_lifted, one && vgc_one_thread_small(marked) && vgc_one_thread_lift
				&& vgc_headroom_adaptive_floor && cpu_read && lift_one, lexp, lcheap)
		}
		// Ceiling = a flat, deliberately SMALL cap (see the vgc_headroom_cap doc:
		// growing past it measured as pure space burn on every workload probed —
		// the pause is span-walk-dominated up there, so more headroom does not
		// reduce the overhead ratio). Floor = vgc_headroom_min (8 MB default).
		mut hr_max := vgc_headroom_cap
		// cx-core-code#123: nt is 1 on the first collection (read above). Its
		// cycle is the program's start-up (the runtime and the program loading
		// on the main thread before the work moves to its own threads), so two
		// threads that each flushed a start-up megabyte doubled the second
		// cycle's floor to 8 MB, and that cycle's free pool stayed resident.
		if vgc_headroom_per_thread && vgc_heap.gc_cycle > 0 {
			// cx-home/v#16: the threads that allocated this cycle scale the flat
			// cap too — x ceil(nt / 4), at most x4 (eight threads: 128 MB; the
			// reference, Python's multiprocessing, spends eight heaps); past the
			// core count x ceil(4 x nt / cores) (vgc_flat_cap_mult,
			// https://github.com/cx-home/cx-private/issues/2040)
			hr_max *= vgc_flat_cap_mult(nts, vgc_walk_ncpu, vgc_headroom_oversub)
		}
		if hr_max > vgc_heap_soft_limit {
			hr_max = vgc_heap_soft_limit
		}
		if vgc_headroom_live_pct > 0 {
			mut live_cap := marked * vgc_headroom_live_pct / 100
			if one && vgc_one_thread_small(marked) {
				term := vgc_one_thread_term(marked)
				if term < live_cap {
					live_cap = term
				}
			}
			mut floor := afloor
			if vgc_headroom_per_thread && nts > 1 {
				// cx-home/v#16: floor x the threads that allocated this cycle —
				// cx-private#1910 (integrator ruling 08:19:47Z 10-11): only up to
				// 4 x the marked set WHILE the collections are cheap. The
				// per-thread headroom is a grace for threads that each flush a
				// working set; past 4 x live it is idle space (xap#20 at 10k TLS:
				// 18-38 MB marked carried 128-192 MB of it) — but only where the
				// cycles cost the mutator nothing. The cap bites once the band
				// above read the overhead under ~0.25 % (collections are cheap)
				// and lifts once it read over ~2 % (the full per-thread floor
				// is the bound again, so hr doubles back up to it); in between
				// the last reading stands. An unconditional cap held the k=8
				// http-json-echo (2 MB marked, 10 allocating threads: a 3 ms
				// stop every cycle, the mark too small for the concurrent
				// cycle) to 8 MB of headroom against 32-40: 2.5-2.8x the
				// collections and 79k -> 57-62k req/s on a quiet box
				// (cx-private#1910 PERF-EVID, 2026-10-11).
				floor *= u64(nts)
				// https://github.com/cx-home/cx-core-code/issues/297: under the live
				// floor a cap holds on every cycle — fannkuch-redux 12 [par 28]
				// keeps ~3 MB marked, and its stops of 28 mutators never read cheap,
				// so the uncapped 6 MB x 28 rode the goal to ~195 MB and peak RSS to
				// 310 MB (Python's largest pool process: 19.8 MB). The cap is then
				// vgc_headroom_thread_live_x x marked (8: the measured trade) in both
				// band states: the band's 4 x on a cheap reading made the cap flap
				// between 4 x and 8 x on a loaded box (the CPU-timed pause shrinks
				// against a stretched wall interval), and 4 x costs the #2040 shape
				// 1.26x its wall (vgc_many_workers_pause_test: 230 cycles, never
				// past 64 MB). 0: the band's cap alone, as the head.
				thread_live_cap := vgc_headroom_thread_live_x > 0
					&& marked < vgc_headroom_live_floor
				if vgc_headroom_floor_capped || thread_live_cap {
					mut cap := marked * 4
					if thread_live_cap {
						cap = marked * vgc_headroom_thread_live_x
					}
					if cap < afloor {
						cap = afloor
					}
					if floor > cap {
						floor = cap
					}
				}
			}
			if live_cap < floor {
				live_cap = floor
			}
			// https://github.com/cx-home/v/issues/94: a lifted one-thread pacer is bounded
			// by clamp(vgc_one_lift_pct x marked, vgc_one_lift_lo(marked),
			// vgc_headroom_live_floor), not the quarter: GOGC=200, the bounded carve
			// allowance of RULING 94-CARVE (b) (vgc_one_lift_pct doc, vgc_d_vgc.c.v);
			// the low clamp is vgc_headroom_floor_lo, half of it under the small-live
			// bound (https://github.com/cx-home/cx-examples/issues/249, vgc_one_lift_lo)
			if vgc_one_lifted && one && vgc_one_thread_small(marked) && lift_one {
				mut lift := marked * vgc_one_lift_pct_at(marked) / 100
				lift_lo := vgc_one_lift_lo(marked)
				if lift < lift_lo {
					lift = lift_lo
				}
				if lift > vgc_headroom_live_floor {
					lift = vgc_headroom_live_floor
				}
				if live_cap < lift {
					live_cap = lift
				}
			}
			if hr_max > live_cap {
				hr_max = live_cap
			}
		}
		hr = vgc_climb_hr(hr, hr_max, climb)
		if hr < hr_min {
			hr = hr_min
		}
		if hr > hr_max {
			hr = hr_max
		}
		// https://github.com/cx-home/v/issues/155: the stop that leaves the young regime. The band above
		// read the minors' stops as what this process's collections cost and climbed on them, at this
		// stop too: the headroom goes back to the arming stop's (vgc_young_arm_headroom)
		if vgc_young_left {
			vgc_young_left = false
			$if !vgc_young_keep_headroom ? {
				if hr > vgc_young_arm_headroom && vgc_young_arm_headroom >= hr_min {
					hr = vgc_young_arm_headroom
				}
			}
			vgc_young_left_headroom = hr
		}
		vgc_headroom = hr
	}
	vgc_gc_last_end = now
	vgc_run_reset(now)
	vgc_gc_proc_cpu_end = C.vgc_process_cpu_ns()

	// https://github.com/cx-home/cx-private/issues/2052: the marked bytes in large
	// pointer-free spans count at vgc_large_noscan_pct %, the rest at GOGC %
	// (vgc_large_noscan_pct doc, vgc_d_vgc.c.v)
	mut lns := vgc_marked_large_noscan
	if lns > marked {
		lns = marked
	}
	mut extra := (marked - lns) * gc_percent / 100
	if vgc_large_noscan_pct < gc_percent {
		extra += lns * vgc_large_noscan_pct / 100
	} else {
		extra += lns * gc_percent / 100
	}
	// one allocating thread: the GOGC term at vgc_one_thread_pct (cx-home/v#56)
	if one && vgc_one_thread_small(marked) && vgc_headroom_adaptive_floor && !vgc_headroom_pinned {
		extra = vgc_one_thread_term(marked) * gc_percent / 100
	}
	if extra < vgc_headroom {
		extra = vgc_headroom
	}
	extra = vgc_big_live_extra(extra, marked, vgc_scale_last, one)
	// a program's floor under the goal (gc_set_goal_floor_mb,
	// https://github.com/cx-home/cx-core-code/issues/324): over the terms above, under the clamps below
	extra = vgc_goal_floor_extra(extra, marked, vgc_goal_floor_bytes)
	// a program's floor under the growth itself (gc_set_headroom_floor_mb,
	// https://github.com/cx-home/v/issues/125): never under an operator's pin, and never lifting the
	// goal over the floor's cap (gc_set_headroom_floor_cap_mb)
	extra = vgc_headroom_floor_extra(extra, vgc_headroom_floor_under(vgc_prog_headroom_floor,
		marked, vgc_prog_headroom_cap), vgc_headroom_pinned)
	mut goal := marked + extra
	// a program's flat budget in place of the terms above (gc_set_flat_budget_mb, vgc_flat_goal,
	// https://github.com/cx-home/cx-platform-store/issues/99): the smaller of the last two marked
	// sets + B; the clamps below stay, the minimum-progress budget for all but an early goal
	flat := vgc_flat_budget_bytes
	mut flat_early := false
	if flat > 0 {
		goal, flat_early = vgc_flat_goal(marked, vgc_flat_prev_marked, flat, vgc_flat_early)
		vgc_flat_prev_marked = marked
		vgc_flat_early = flat_early
	}
	// the grow gate's credit (cx-private#1916, vgc_d_vgc.c.v)
	vgc_grow_gate_credit += vgc_grow_gate_rate_pct * 10
	if vgc_grow_gate_credit > 2000 {
		vgc_grow_gate_credit = 2000
	}
	// A grow-gate probe that found the cycle's allocation mostly live gives the
	// next cycle the budget it cut (cx-home/v#7, vgc_d_vgc.c.v).
	if vgc_grow_gate_probe_armed {
		vgc_grow_gate_probe_armed = false
		pm := vgc_grow_gate_probe_marked
		pl := vgc_grow_gate_probe_live
		pg := vgc_grow_gate_probe_goal
		if flat == 0 && pg > pl && pl > pm && marked > pm && (marked - pm) * 2 >= pl - pm {
			goal += pg - pl
		}
	}
	// Clamp to the soft heap limit: the backstop must keep firing well before the
	// physical arena ceiling regardless of how large the marked set gets (#57/#71).
	if goal > vgc_heap_soft_limit {
		goal = vgc_heap_soft_limit
	}
	// Clamp to the effective PHYSICAL capacity too (cx-private#937). The soft
	// limit is a fixed 2 GB default deliberately NOT derived from the arena
	// ceiling — but when VGC_MAX_ARENAS lowers the physical capacity BELOW the
	// soft limit, an unclamped goal (marked + the GOGC term) can exceed what
	// the arenas can ever hold: paced collection then never engages, and every
	// allocation past capacity rides the span-exhaustion force-collect — the
	// fragmentation-sensitive lane (measured: 143 MB live under a 4-arena
	// 256 MB cap paced to a 286 MB goal, and a 2 MB large alloc died in
	// vgc_alloc_large after retry). Pace to 7/8 of capacity so the backstop
	// fires before the wall; the cx #272 minimum-progress budget below still
	// lifts the goal for live sets AT the cap, so they overshoot by marked/16
	// and hit the honest hard wall instead of livelocking.
	phys_cap := u64(vgc_max_arenas_eff) * u64(vgc_arena_size)
	if phys_cap > 0 {
		pace_cap := phys_cap - phys_cap / 8
		if goal > pace_cap {
			goal = pace_cap
		}
	}
	// Guaranteed progress under the clamp (cx #272): once the marked set reaches
	// the soft limit, a clamped goal sits AT or BELOW heap_live, so every
	// allocation-side pacing check fires a full collection — a mutator livelock,
	// not pacing (measured: marked 594 MB vs a 512 MB limit ran 3286 back-to-back
	// cycles, 99.6% of wall time paused, on a workload that completes in ~1 s
	// unclamped). The soft limit is a pacing target, not a hard cap (the hard cap
	// stays the physical arena ceiling + span-exhaustion force-collect), so when
	// the live set alone exceeds it, overshoot by a minimum mutator budget —
	// 1/16th of the live set (Go's GOMEMLIMIT keeps an analogous minimum headroom
	// under its limit) with the adaptive floor as the small-heap lower bound.
	// Goals already more than that budget under the limit are untouched.
	// The collector's CPU limit past the soft limit (cx-examples#403): Go's GC CPU limiter
	// lets the heap pass GOMEMLIMIT rather than spend more than half the CPU collecting.
	// Twelve parses holding 475 MB each crossed 2 GB with marked/16 budgets: 20 cycles
	// marking 2-4 GB apiece, 150-240 ms each with every mutator stopped, 42 s of CPU for
	// 18 s of work. So while the live set holds the goal at its minimum budget, a cycle
	// whose collector time reached the mutators' wall time since the previous cycle
	// (vgc_gate_last_pause / _interval, the overhead band above) doubles the next
	// budget, up to the live set itself (shift 4); a cycle under 1/8 of it halves it
	// back; a goal under the limit again resets it.
	vgc_limit_shift = vgc_limit_step(vgc_limit_shift, vgc_cpu_limit && goal < marked + marked / 16
		&& !vgc_headroom_pinned && !flat_early, vgc_gate_last_pause, vgc_gate_last_interval, vgc_cpu_limit_div)
	mut min_budget := (marked / 16) << vgc_limit_shift
	if min_budget < hr_min {
		min_budget = hr_min
	}
	if goal < marked + min_budget && !flat_early {
		goal = marked + min_budget
	}
	// cx-home/v#56 step 2: a full cycle records its marked set and its goal —
	// the bound of the minors that follow (vgc_minor_plan: full once the sticky
	// marked set reaches the goal). The stop-the-world full sets vgc_full_marked
	// here (before this only the concurrent cycle did, so the "marked doubled"
	// full never ran under the default regime).
	if !vgc_minor_this_cycle {
		goal = vgc_young_hold(marked, goal, hr_min)
		vgc_full_marked = marked
		vgc_full_goal = goal
	}
	// cx-home/v#56 lever 8: when the next cycle runs inside the full cycle's
	// headroom (vgc_minor_next: a minor by the plan vgc_minor_plan makes at
	// its start, or the full that closes the run of minors — whatever closes
	// it), its trigger is its share of that headroom — the minors share (full goal - full
	// marked) by allocation, at least hr_min each — not the full goal: a
	// minor at twice the sticky marked set let the young garbage fill the
	// heap to that goal between two stops (binary-trees 18 after its stretch
	// tree: eight minors at 262–272 MB marked, goal 525–545, 13 arenas and
	// 270 MB of pool at 49 MB live; measure/collector-epic-80's F traces;
	// young/wave.v: 96 MB of young garbage over 48 MB live ran minors=1 at a
	// 107 MB peak). The full cycle's rules are unchanged: its goal is the
	// pacer's, recorded above, and the minors run inside it.
	// vgc_young_wave_test.v.
	// https://github.com/cx-home/v/issues/118: the run stays inside the full cycle's goal
	// (vgc_young_run_cap doc, vgc_d_vgc.c.v). The share's floor is hr_min — a quarter of the
	// STICKY marked set for one allocating thread, which every minor's promotions raise — so
	// it is held at half the full's headroom (one minor always fits a run), and a trigger the
	// share would carry to the full goal or past it is held AT that goal, never under the
	// pacer's minimum progress (a sixteenth of the marked set); the cycle that runs there is
	// the full that closes the run (vgc_run_close, read by vgc_minor_plan). Before, nothing
	// held a run's triggers: young/budget.v (5 MB live, full goal 7,017 KB) triggered at
	// 6,211, 8,692 and 11,402 KB and peaked at 11 MB against 7 with the regime off, under
	// every pacing knob.
	vgc_run_close = false
	if vgc_minor_next(marked) {
		room := vgc_full_goal - vgc_full_marked
		mut share := room / u64(vgc_young_minors)
		mut share_lo := hr_min
		if vgc_young_run_cap && share_lo > room / 2 {
			share_lo = room / 2
		}
		if share < share_lo {
			share = share_lo
		}
		share = vgc_goal_floor_extra(share, marked, vgc_goal_floor_bytes)
		share = vgc_headroom_floor_extra(share, vgc_headroom_floor_under(vgc_prog_headroom_floor,
			marked, vgc_prog_headroom_cap), vgc_headroom_pinned)
		mut next := marked + share
		if vgc_young_run_cap && next >= vgc_full_goal {
			next = vgc_full_goal
			if next < marked + marked / 16 {
				next = marked + marked / 16
			}
			vgc_run_close = true
		}
		if next < goal {
			goal = next
		}
		// https://github.com/cx-home/v/issues/118: the run's next trigger against the full
		// cycle's goal, in KB (the cycle line prints whole MB)
		if vgc_gctrace >= 2 {
			C.vgc__ws(c'[gc ')
			C.vgc__wdec(u64(vgc_heap.gc_cycle))
			C.vgc__ws(c'] run full_marked=')
			C.vgc__wdec(u64(vgc_full_marked / 1024))
			C.vgc__ws(c'KB full_goal=')
			C.vgc__wdec(u64(vgc_full_goal / 1024))
			C.vgc__ws(c'KB marked=')
			C.vgc__wdec(u64(marked / 1024))
			C.vgc__ws(c'KB share=')
			C.vgc__wdec(u64(share / 1024))
			C.vgc__ws(c'KB next=')
			C.vgc__wdec(u64(goal / 1024))
			C.vgc__ws(c'KB close=')
			C.vgc__wdec(u64(int(vgc_run_close)))
			C.vgc__ws(c'\n')
		}
	}
	C.vgc_atomic_store_u64(&vgc_heap.next_gc, goal)
	// cx-home/v#56: the per-thread accounting flush follows the budget when
	// more than one thread allocated 64 KB or more this cycle (vgc_acct_threads,
	// counted at the stop's fold; alloc_gen's ~1 MB stamp misses a short pass's
	// workers). One allocating thread hides at most one flush (the pacer
	// triggers at most 1 MB late) and a smaller flush only adds its collections
	// (fasta 1M: 527 -> 773, summed pause 56 -> 80 ms).
	vgc_acct_flush_late = vgc_acct_flush
	if vgc_acct_flush_div > 0 && goal > marked {
		mut lf := (goal - marked) / vgc_acct_flush_div
		if lf < vgc_acct_flush_min {
			lf = vgc_acct_flush_min
		}
		if lf < vgc_acct_flush {
			vgc_acct_flush_late = lf
		}
	}
	vgc_acct_flush_cur = vgc_acct_flush
	if vgc_acct_flush_div > 0 && vgc_acct_threads > 1 && goal > marked {
		mut f := (goal - marked) / vgc_acct_flush_div
		// threads that take turns reach the trigger as one does, and a finer flush only adds
		// collections; together they still hide half the budget at most
		if vgc_pace_threads < 2 {
			tf := (goal - marked) / (2 * u64(vgc_acct_threads))
			if tf > f {
				f = tf
			}
		}
		if f < vgc_acct_flush_min {
			f = vgc_acct_flush_min
		}
		if f < vgc_acct_flush {
			vgc_acct_flush_cur = f
		}
	}
	// cx-examples#249: many slow threads (vgc_acct_flush_slow_for)
	flush_counted := vgc_acct_flush_cur // the one counted thread keeps this flush
	slow_live := u64(C.vgc_atomic_load_u32(&vgc_heap.live_threads))
	if goal > marked {
		sf := vgc_acct_flush_slow_for(goal - marked, slow_live, vgc_acct_threads, vgc_acct_flush_cur)
		if sf < vgc_acct_flush_cur {
			vgc_acct_flush_cur = sf
		}
		// the threads that register before the next stop: as many as the gate's count at least
		lf := vgc_acct_flush_slow_for(goal - marked, if slow_live > vgc_acct_flush_slow_threads {
			slow_live
		} else {
			vgc_acct_flush_slow_threads
		}, 0, vgc_acct_flush_late)
		if lf < vgc_acct_flush_late {
			vgc_acct_flush_late = lf
		}
	}
	// cx-private#2040: every registered thread flushes at this cycle's flush (a late
	// thread's lower one ends here), read from its own slot by vgc_acct_alloc
	for li in 0 .. vgc_heap.ncaches {
		unsafe {
			vgc_cache(li).flush_at = if li == vgc_acct_fast_idx { flush_counted } else { vgc_acct_flush_cur }
		}
	}
}

// ============================================================
// Heap usage reporting
// ============================================================

// vgc_total_allocated is the bytes the program has allocated since it started: the flushed
// count plus every thread's un-flushed delta (vgc_acct_alloc flushes about every 1 MB), so a
// meter reading a window smaller than a flush sees what was allocated, not what was flushed —
// a racy read of each slot, exact once the threads are quiet (gc_total_allocated, cx-home/v#56).
fn vgc_total_allocated() u64 {
	mut all := C.vgc_atomic_load_u64(&vgc_heap.total_alloc)
	for ci in 0 .. vgc_heap.ncaches {
		all += unsafe { vgc_cache(ci).alloc_delta }
	}
	return all
}

// vgc_thread_allocated is the bytes the calling thread has allocated since it registered: its
// flushed share plus its un-flushed delta, both in its own slot (gc_thread_allocated,
// cx-home/v#62). A thread with no slot reads the process-wide count.
fn vgc_thread_allocated() u64 {
	idx := C.vgc_get_cache_idx()
	if idx < 0 {
		return vgc_total_allocated()
	}
	return unsafe { vgc_cache(idx).alloc_flushed + vgc_cache(idx).alloc_delta }
}

// https://github.com/cx-home/v/issues/125 V4a: the collection's memory line at
// VGC_GCTRACE=2 (a diagnostic; nothing reads it back). inuse0 = the in-use span
// pages when the collection starts, since0 = the bytes the program allocated
// between the last collection's end and this one's start (what passed the
// trigger), since1 = the same at this collection's end (a concurrent mark's
// mutators allocate beside it), inuse1 = the in-use span pages after the sweep,
// committed = carved arena bytes less the cold pool (vgc_committed_above_goal's
// figure), pool = the hot pool after the trim.
__global vgc_tm_inuse0 = u64(0)
__global vgc_tm_since0 = u64(0)

fn vgc_tm_inuse() u64 {
	mut n := u64(0)
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span != unsafe { nil } && span.in_use {
			n += u64(span.npages) * u64(vgc_page_size)
		}
	}
	return n
}

// https://github.com/cx-home/v/issues/125 V5a: the split of "in-use span pages
// less marked, after the sweep" (a diagnostic at VGC_GCTRACE=2; nothing reads it
// back). One walk of allspans after the sweep, under the stop (the trace is
// written before the cycle's bump, so gc_cycle is the swept cycle):
//   mk     = marked bytes in in-use spans (mark bits x slot size; settled spans'
//            settled_n) — the count's own figure, births of a concurrent middle
//            included (heap_marked is that less the births)
//   fi     = (i) free slots of swept small-object spans that still hold a marked
//            object, with the three classes holding the most (elem size: KB)
//   tail   = a small-object span's pages past its last slot (span rounding)
//   lr     = (iii) a marked large object's span pages past the object
//   sk / skm = spans the sweep skipped (acquisition stamp sweep_gen == the swept
//            cycle, or in flight to an owner): their bytes not marked / marked
//   skf    = of sk, the small-object slots free in the span (alloc bit clear:
//            never handed out since the span was taken); sk - skf - tail and
//            rounding of those spans = dead objects the stamp keeps a cycle
//   nreg   = registered thread caches
//   ch     = (iv) the free and dead slots of spans a thread cache slot (or a
//            class's shared span) holds — a part of sk, the stamp's main source
//   em     = swept spans in use with nothing marked (expected 0)
// and (ii), slot size less requested size, is 0 here by construction: the count
// counts slot sizes, so the rounding sits inside mk. inuse1 = mk + fi + tail +
// lr + sk + em exactly. The interval's span acquisitions since the last
// collection: from central.partial (pp: spans, ppkb: their free slots' KB) and
// fresh (pf: spans, pfkb: their slots' KB, pooled or carved), and the spans on
// central.partial after the sweep (np).
__global vgc_tm_pp = u64(0)
__global vgc_tm_ppb = u64(0)
__global vgc_tm_pf = u64(0)
__global vgc_tm_pfb = u64(0)
__global vgc_tm_cls = [136]u64{}

fn vgc_tm_span_marked(span &VGC_Span) u64 {
	if span.mark_bits == unsafe { nil } {
		return 0
	}
	mut count := if vgc_perm_settled(span) {
		span.settled_n
	} else {
		C.vgc_bits_popcount(span.mark_bits, (span.nelems + 7) / 8)
	}
	if count > span.nelems {
		count = span.nelems
	}
	return u64(count)
}

fn vgc_tm_split_emit() {
	cyc := u32(vgc_heap.gc_cycle) // the swept cycle: the trace runs before the bump
	mut mk := u64(0)
	mut fi := u64(0)
	mut tail := u64(0)
	mut lr := u64(0)
	mut sk := u64(0)
	mut skm := u64(0)
	mut em := u64(0)
	mut nfi := u64(0)
	mut skf := u64(0) // of sk: small-object slots never handed out (or freed and not reused)
	for k in 0 .. 136 {
		vgc_tm_cls[k] = 0
	}
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span == unsafe { nil } || !span.in_use {
			continue
		}
		pages := u64(span.npages) * u64(vgc_page_size)
		cnt := vgc_tm_span_marked(span)
		marked := cnt * u64(span.elem_size)
		mk += marked
		skipped := span.sweep_gen == cyc || C.vgc_atomic_load_u32(&span.inflight) != 0
		if skipped {
			skm += marked
			sk += pages - marked
			if span.class_idx != 0 && span.alloc_bits != unsafe { nil } {
				mut na := C.vgc_bits_popcount(span.alloc_bits, (span.nelems + 7) / 8)
				if na > span.nelems {
					na = span.nelems
				}
				skf += u64(span.nelems - na) * u64(span.elem_size)
			}
			continue
		}
		if span.class_idx == 0 {
			if cnt > 0 {
				lr += pages - marked
			} else {
				em += pages
			}
			continue
		}
		slots := u64(span.nelems) * u64(span.elem_size)
		if cnt == 0 {
			em += pages
			continue
		}
		t := if pages > slots { pages - slots } else { u64(0) }
		tail += t
		unmarked := slots - marked
		fi += unmarked
		nfi++
		if span.class_idx < 136 {
			vgc_tm_cls[span.class_idx] += unmarked
		}
	}
	// (iv): the cache slots' spans (and each class's shared span), stamped by
	// vgc_protect_cached_spans: their bytes past what is marked
	mut ch := u64(0)
	mut nch := u64(0)
	mut nreg := u64(0)
	for sc in 0 .. 136 {
		s := vgc_heap.central[sc].shared
		if s != unsafe { nil } && s.in_use {
			ch += u64(s.npages) * u64(vgc_page_size) - vgc_tm_span_marked(s) * u64(s.elem_size)
			nch++
		}
	}
	for ci in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(ci) }
		if !c.registered {
			continue
		}
		nreg++
		for sc in 0 .. 136 {
			s := vgc_cache_span(c, sc)
			if s != unsafe { nil } && s.in_use {
				ch += u64(s.npages) * u64(vgc_page_size) - vgc_tm_span_marked(s) * u64(s.elem_size)
				nch++
			}
		}
	}
	mut np := u64(0)
	for sc in 0 .. 136 {
		mut p := vgc_heap.central[sc].partial
		for p != unsafe { nil } && np < 1000000 {
			np++
			p = p.next
		}
	}
	C.vgc__ws(c'[gc ')
	C.vgc__wdec(u64(vgc_heap.gc_cycle))
	C.vgc__ws(c'] split mk=')
	C.vgc__wdec(mk / 1024)
	C.vgc__ws(c'KB fi=')
	C.vgc__wdec(fi / 1024)
	C.vgc__ws(c'KB nfi=')
	C.vgc__wdec(nfi)
	C.vgc__ws(c' tail=')
	C.vgc__wdec(tail / 1024)
	C.vgc__ws(c'KB lr=')
	C.vgc__wdec(lr / 1024)
	C.vgc__ws(c'KB sk=')
	C.vgc__wdec(sk / 1024)
	C.vgc__ws(c'KB skm=')
	C.vgc__wdec(skm / 1024)
	C.vgc__ws(c'KB skf=')
	C.vgc__wdec(skf / 1024)
	C.vgc__ws(c'KB ch=')
	C.vgc__wdec(ch / 1024)
	C.vgc__ws(c'KB nch=')
	C.vgc__wdec(nch)
	C.vgc__ws(c' dself=')
	C.vgc__wdec(vgc_stop_drained_self)
	C.vgc__ws(c' dpark=')
	C.vgc__wdec(vgc_stop_drained_park)
	C.vgc__ws(c' qw=')
	C.vgc__wdec(vgc_stop_quar_walked)
	C.vgc__ws(c' ql=')
	C.vgc__wdec(vgc_stop_quar_logged)
	C.vgc__ws(c' qn=')
	C.vgc__wdec(vgc_stop_quar_claimed)
	C.vgc__ws(c' nreg=')
	C.vgc__wdec(nreg)
	C.vgc__ws(c' em=')
	C.vgc__wdec(em / 1024)
	C.vgc__ws(c'KB np=')
	C.vgc__wdec(np)
	C.vgc__ws(c' pp=')
	C.vgc__wdec(C.vgc_atomic_load_u64(&vgc_tm_pp))
	C.vgc__ws(c' ppkb=')
	C.vgc__wdec(C.vgc_atomic_load_u64(&vgc_tm_ppb) / 1024)
	C.vgc__ws(c' pf=')
	C.vgc__wdec(C.vgc_atomic_load_u64(&vgc_tm_pf))
	C.vgc__ws(c' pfkb=')
	C.vgc__wdec(C.vgc_atomic_load_u64(&vgc_tm_pfb) / 1024)
	// the three classes whose partly-live spans hold the most free slots
	C.vgc__ws(c' top=')
	for _ in 0 .. 3 {
		mut best := -1
		for k in 0 .. 136 {
			if vgc_tm_cls[k] > 0 && (best < 0 || vgc_tm_cls[k] > vgc_tm_cls[best]) {
				best = k
			}
		}
		if best < 0 {
			break
		}
		C.vgc__wdec(u64(C.vgc_get_class_size(best)))
		C.vgc__ws(c':')
		C.vgc__wdec(vgc_tm_cls[best] / 1024)
		C.vgc__ws(c'KB,')
		vgc_tm_cls[best] = 0
	}
	C.vgc__ws(c'\n')
	C.vgc_atomic_store_u64(&vgc_tm_pp, 0)
	C.vgc_atomic_store_u64(&vgc_tm_ppb, 0)
	C.vgc_atomic_store_u64(&vgc_tm_pf, 0)
	C.vgc_atomic_store_u64(&vgc_tm_pfb, 0)
}

fn vgc_tm_note_start() {
	vgc_tm_inuse0 = vgc_tm_inuse()
	all := vgc_total_allocated()
	vgc_tm_since0 = if all > vgc_heap.total_alloc_at_gc { all - vgc_heap.total_alloc_at_gc } else { u64(0) }
}

fn vgc_tm_emit() {
	mut carved := u64(0)
	for i in 0 .. vgc_heap.narenas {
		carved += u64(vgc_heap.arenas[i].used)
	}
	cold := vgc_heap.pool_trimmed_bytes
	committed := if carved > cold { carved - cold } else { u64(0) }
	all := vgc_total_allocated()
	since1 := if all > vgc_heap.total_alloc_at_gc { all - vgc_heap.total_alloc_at_gc } else { u64(0) }
	C.vgc__ws(c'[gc ')
	C.vgc__wdec(u64(vgc_heap.gc_cycle))
	C.vgc__ws(c'] mem inuse0=')
	C.vgc__wdec(vgc_tm_inuse0 / 1024)
	C.vgc__ws(c'KB since0=')
	C.vgc__wdec(vgc_tm_since0 / 1024)
	C.vgc__ws(c'KB since1=')
	C.vgc__wdec(since1 / 1024)
	C.vgc__ws(c'KB inuse1=')
	C.vgc__wdec(vgc_tm_inuse() / 1024)
	C.vgc__ws(c'KB committed=')
	C.vgc__wdec(committed / 1024)
	C.vgc__ws(c'KB pool=')
	C.vgc__wdec(vgc_heap.pool_bytes / 1024)
	C.vgc__ws(c'KB goal=')
	C.vgc__wdec(C.vgc_atomic_load_u64(&vgc_heap.next_gc) / 1024)
	C.vgc__ws(c'KB tmarked=')
	C.vgc__wdec(C.vgc_atomic_load_u64(&vgc_heap.heap_marked) / 1024)
	C.vgc__ws(c'KB\n')
}

fn vgc_heap_usage() (usize, usize, usize, usize, usize) {
	live := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
	// Count actual in-use span pages as heap size
	mut in_use_bytes := usize(0)
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span != unsafe { nil } && span.in_use {
			in_use_bytes += usize(span.npages) * vgc_page_size
		}
	}
	free_bytes := if in_use_bytes > usize(live) { in_use_bytes - usize(live) } else { usize(0) }
	// cx-private#1796: GCHeapUsage's Boehm meanings — unmapped_bytes is what the
	// pool trim returned to the OS (the cold, decommitted spans), never the
	// lifetime allocation count; bytes_since_gc is what the program allocated
	// since the last completed collection, never the collection count.
	// The per-thread un-flushed deltas (vgc_acct_alloc flushes every ~1 MB)
	// are counted too, so a reader sees what was allocated, not what was
	// flushed — a racy read of each slot, exact once the threads are quiet.
	all := vgc_total_allocated()
	since := if all > vgc_heap.total_alloc_at_gc { all - vgc_heap.total_alloc_at_gc } else { u64(0) }
	return in_use_bytes, free_bytes, usize(live), usize(vgc_heap.pool_trimmed_bytes), usize(since)
}

fn vgc_memory_use() usize {
	mut total := usize(0)
	for i in 0 .. vgc_heap.narenas {
		total += vgc_heap.arenas[i].used
	}
	return total
}

// vgc_cache_layout answers where the cache records sit and where the fields a
// root word can name lie in one record (cx-home/v#51 diagnostic): a
// -d vgc_rootdiag line of kind caches gives the word's address, and this
// turns it into a slot and a field. A diagnostic read; it allocates its answer.
pub fn vgc_cache_layout() string {
	mut chunks := []string{}
	for ci in 0 .. C.vgc_ncache_chunks() {
		chunks << '0x${u64(usize(C.vgc_cache_chunk(ci))).hex()}'
	}
	return 'chunks=${chunks.join(',')} slots=${vgc_cache_chunk_slots} rec=${sizeof(VGC_Cache)} alloc=${__offsetof(VGC_Cache, alloc)} tiny=${__offsetof(VGC_Cache, tiny)} safe_regs=${__offsetof(VGC_Cache, safe_regs)} ncaches=${vgc_heap.ncaches}'
}

// the mask on the addresses vgc_orphan_holders keeps (no user-space address)
const vgc_oh_mask = usize(u64(0x5a5a000000000000))

// vgc_orphan_holders answers, for the allocated objects of one object size that
// no address in `known` points into (the caller's live set, sorted or not),
// every word that holds an address inside one: in the data segments, the cache
// slots, the suspend records, each registered thread's stack from the last
// collection's stack pointer to its top (offsets below the top, as
// -d vgc_rootdiag reports them; this function's own frames sit at the smallest
// offsets), the pins, and the scanned heap objects. The cx-home/v#51 evidence:
// which word keeps the span one run holds over the other. The addresses this
// function keeps are stored masked, so its own arrays hold none.
// A diagnostic read for a quiet heap (no collection running) on the calling
// thread; it allocates its answer.
pub fn vgc_orphan_holders(known []usize, size u32) string {
	mut ks := known.clone()
	ks.sort(a < b)
	mut orphans := []usize{}
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span == unsafe { nil } || !span.in_use || span.elem_size != size
			|| span.alloc_bits == unsafe { nil } {
			continue
		}
		for idx in 0 .. span.nelems {
			if C.vgc_bitmap_get(span.alloc_bits, idx) == 0 {
				continue
			}
			o := span.base + usize(idx) * usize(span.elem_size)
			mut lo := 0
			mut hi := ks.len
			for lo < hi {
				mid := (lo + hi) / 2
				if ks[mid] < o {
					lo = mid + 1
				} else {
					hi = mid
				}
			}
			if lo < ks.len && ks[lo] < o + usize(size) {
				continue
			}
			if orphans.len < 16 {
				orphans << (o ^ vgc_oh_mask)
			}
		}
	}
	if orphans.len == 0 {
		return 'none'
	}
	mut out := []string{}
	for om in orphans {
		o := om ^ vgc_oh_mask
		mut hs := []string{}
		first := unsafe { *(&u8(voidptr(o))) }
		pay := unsafe { *(&u8(voidptr(o + 8))) }
		vgc_root_holders(mut hs, '', o, size)
		mut objs := []usize{}
		mut osz := []u32{}
		for i in 0 .. vgc_heap.nspans {
			span := unsafe { vgc_heap.allspans[i] }
			if span == unsafe { nil } || !span.in_use || span.noscan || span.elem_size == 0
				|| span.alloc_bits == unsafe { nil } {
				continue
			}
			for idx in 0 .. span.nelems {
				if C.vgc_bitmap_get(span.alloc_bits, idx) == 0 {
					continue
				}
				h := span.base + usize(idx) * usize(span.elem_size)
				n0 := hs.len
				vgc_holders_in(mut hs, if span.has_ptrmap { 'heap-p' } else { 'heap-c' }, h, h +
					usize(span.elem_size), h, o, size)
				if hs.len > n0 && objs.len < 4 {
					objs << (h ^ vgc_oh_mask)
					osz << span.elem_size
				}
			}
		}
		// one level up: who holds a heap object that holds the orphan
		for j, hm in objs {
			h := hm ^ vgc_oh_mask
			vgc_root_holders(mut hs, '0x${u64(h).hex()}<', h, osz[j])
		}
		out << '0x${u64(o).hex()} b0=${first} b8=${pay} [${vgc_orphan_state(o)}] by ${if hs.len == 0 {
			'nothing'
		} else {
			hs.join(',')
		}}'
	}
	return out.join('; ')
}

// vgc_orphan_state answers why the sweep left the object at `o` allocated
// (cx-home/v#51): its mark bit from the last cycle (m=1: a root or an object
// reached it), the span's sweep stamp against the cycle (sg=), its in-flight
// claim (if=), whether it sits on a central list (oc=), its fill (ac=n/N),
// and the mutator slots whose cache holds the span (c=slot.class, or c=- when
// none) and whose tiny cursor sits in it (t=slot). A span the sweep skipped
// (cached, in flight, stamped this cycle) keeps every object it holds, marked
// or not.
fn vgc_orphan_state(o usize) string {
	sp := vgc_find_span(voidptr(o))
	if sp == unsafe { nil } {
		return 'no span'
	}
	span := &VGC_Span(sp)
	idx := u32((o - span.base) / usize(span.elem_size))
	m := if span.mark_bits != unsafe { nil } { C.vgc_bitmap_get(span.mark_bits, idx) } else { -1 }
	mut cached := []string{}
	mut tiny := []string{}
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		for sc in 0 .. 136 {
			if unsafe { c.alloc[sc] } == vgc_cache_span_id(span) {
				cached << '${i}.${sc}${if c.registered { '' } else { 'x' }}'
			}
		}
		if c.tiny != 0 && c.tiny >= span.base
			&& c.tiny < span.base + usize(span.npages) * vgc_page_size {
			tiny << '${i}'
		}
	}
	return 'm=${m} sg=${span.sweep_gen}/${vgc_heap.gc_cycle} if=${C.vgc_atomic_load_u32(&span.inflight)} oc=${span.on_central} ac=${span.alloc_count}/${span.nelems} c=${if cached.len == 0 {
		'-'
	} else {
		cached.join('+')
	}}${if tiny.len == 0 {
		''
	} else {
		' t=' + tiny.join('+')
	}}'
}

// vgc_root_holders appends the root words (data segments, cache slots, suspend
// records, registered stacks, pins) holding an address inside [o, o + size).
fn vgc_root_holders(mut hs []string, pre string, o usize, size u32) {
	for k in 0 .. vgc_nseg {
		if vgc_seg_lo[k] > 0 && vgc_seg_hi[k] > vgc_seg_lo[k] {
			vgc_holders_in(mut hs, '${pre}data${k}', vgc_seg_lo[k], vgc_seg_hi[k], vgc_seg_lo[k],
				o, size)
		}
	}
	mut left := vgc_heap.ncaches
	for ci in 0 .. C.vgc_ncache_chunks() {
		if left <= 0 {
			break
		}
		n := if left < vgc_cache_chunk_slots { left } else { vgc_cache_chunk_slots }
		base := usize(C.vgc_cache_chunk(ci))
		vgc_holders_in(mut hs, '${pre}caches', base, base + usize(n) * usize(sizeof(VGC_Cache)),
			base, o, size)
		left -= n
	}
	for ci in 0 .. C.vgc_ncache_chunks() {
		mut slo := usize(0)
		mut shi := usize(0)
		if C.vgc_susp_chunk_bounds(ci, &slo, &shi) != 0 {
			vgc_holders_in(mut hs, '${pre}suspend', slo, shi, slo, o, size)
		}
	}
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		if !c.registered || c.stack_lo == 0 || c.stack_hi <= c.stack_lo {
			continue
		}
		vgc_holders_in(mut hs, '${pre}stack${i}', c.stack_lo, c.stack_hi, c.stack_hi, o, size)
	}
	for k in 0 .. vgc_npins {
		p := usize(unsafe { vgc_pins[k] })
		if p >= o && p < o + usize(size) {
			hs << '${pre}pin${k}'
		}
	}
}

// vgc_holders_in appends one "kind+offset=value-offset" entry per word of
// [lo, hi) that holds an address inside [o, o + size); offsets are from `rel`
// (a range's start, or a stack's top).
fn vgc_holders_in(mut hs []string, kind string, lo usize, hi usize, rel usize, o usize, size u32) {
	mut a := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	for a + sizeof(usize) <= hi {
		v := C.vgc_load_word(a)
		if v >= o && v < o + usize(size) && hs.len < 24 {
			off := if rel > a { i64(rel - a) } else { i64(a - rel) }
			hs << if kind.starts_with('heap') {
				'${kind}${vgc_find_span(voidptr(a)).elem_size}+${off}@0x${u64(a).hex()}=+${v - o}'
			} else {
				'${kind}+${off}@0x${u64(a).hex()}=+${v - o}'
			}
		}
		a += sizeof(usize)
	}
}

// ============================================================
// Owner-affine reuse of swept spans (cx-private#2040)
// ============================================================

// The sweep recycles an empty span into the one global pool, and the next
// refill of any thread takes it: at 16 allocating threads 94 % of reused
// spans had last been written by ANOTHER thread (dev2, M3 Ultra: 5 cores an
// L2), and the first stores into each object waited on lines another
// cluster held — 1.75-1.84x the cycles per allocation of one thread
// (vgc_alloc_scale_test). The sweep notes each recycled size-class span with
// its last taker (VGC_Span.own_p1); at the end of the stop, after the trim,
// the defrag and the trace line saw the whole free set, the spans still
// pooled hot at their size go into their taker's stash (VGC_Cache.tpool) —
// the state a refill batch leaves them in — so its next refills reuse lines
// its own core last wrote. vgc_tpool_drain_stw returns every stash to the
// pool at the next stop, as before.
// Who gets spans: the collector's own thread and threads self-parked at the
// poll this stop (an allocating thread). Not a thread inside a safe region
// (cov_safe: a parked worker — cx-home/v#36's 10,000 idle workers would each
// hold spans no one else may use) and not a mach-suspended straggler (it may
// be frozen inside its own pop).
// Not after a forced cycle (gc_collect, vgc_collect_and_retry_span): its
// caller wants the swept spans in the pool.
// How much: the cycle's headroom (goal - marked: what the threads will
// allocate before the next trigger) at most in all, and at most its share
// per thread (headroom / the threads that allocated this cycle) — a stash
// never holds more than its thread will carve from it before the next stop.

const vgc_own_cap = 8192

__global vgc_own_cand = [8192]usize{}
__global vgc_own_n = int(0)
// this stop's bytes handed to slot i (i < vgc_own_slots; a slot past it gets none):
// a side table, not a VGC_Cache field (the slot stays nine 128-byte lines)
const vgc_own_slots = 4096

__global vgc_own_tally = [4096]u64{}
__global vgc_owner_stash_on = u64(1)
__global vgc_own_forced = false // this cycle was forced (gc_collect, an OOM retry)
// statistics (the VGC_GCTRACE=2 phase line's evidence; collector-written)
__global vgc_own_handed = u64(0) // spans handed back, all cycles
__global vgc_own_seen = u64(0) // candidates noted, all cycles

// vgc_owner_stash_note records a span the sweep just pooled (collector only,
// under the stop with free_spans_lock held).
@[inline]
fn vgc_owner_stash_note(span &VGC_Span) {
	if vgc_owner_stash_on == 0 || vgc_own_n >= vgc_own_cap || span.npages == 0
		|| span.npages >= u32(vgc_pool_merge_min) || span.npages > u32(vgc_tpool_max_pages) {
		return
	}
	vgc_own_cand[vgc_own_n] = usize(voidptr(span))
	vgc_own_n++
}

// vgc_owner_stash_hand moves the noted spans that are still pooled hot at
// their size into their last taker's stash (see the block comment above).
// Under the stop, free_spans_lock held, before the resume.
fn vgc_owner_stash_hand(self_idx int) {
	n := vgc_own_n
	vgc_own_n = 0
	if n == 0 || vgc_owner_stash_on == 0 || vgc_own_forced {
		return
	}
	vgc_own_seen += u64(n)
	goal := C.vgc_atomic_load_u64(&vgc_heap.next_gc)
	marked := C.vgc_atomic_load_u64(&vgc_heap.heap_marked)
	if goal <= marked {
		return
	}
	mut left := goal - marked
	nthreads := if vgc_acct_threads > 1 { u64(vgc_acct_threads) } else { u64(1) }
	share := left / nthreads
	seq := C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq)
	for i in 0 .. n {
		mut sp := unsafe { &VGC_Span(voidptr(vgc_own_cand[i])) }
		o := int(sp.own_p1) - 1
		if o < 0 || o >= vgc_heap.ncaches || o >= vgc_own_slots || !sp.pooled || sp.in_use || sp.decommitted
			|| sp.npages == 0 || sp.npages > u32(vgc_tpool_max_pages) {
			continue
		}
		// a stash serves size classes: small arenas' spans only (cx-home/v#58,
		// as vgc_get_free_span_cached's refill)
		if vgc_span_kind(sp) != vgc_kind_small {
			continue
		}
		sz := u64(sp.npages) * u64(vgc_page_size)
		if sz > left {
			break
		}
		mut c := unsafe { vgc_cache(o) }
		if !c.registered {
			continue
		}
		if o != self_idx {
			parked := C.vgc_atomic_load_u32(&vgc_cache(o).stopped) != 0 && c.park_seq == seq
			if !parked || c.cov_safe || c.cov_susp {
				continue
			}
		}
		if vgc_own_tally[o] + sz > share {
			continue
		}
		vgc_pool_unlink(mut sp)
		unsafe {
			sp.next = c.tpool[sp.npages]
			c.tpool[sp.npages] = sp
		}
		c.tpool_n++
		vgc_own_tally[o] += sz
		left -= sz
		vgc_own_handed++
	}
	$if vgc_own_stats ? {
		if vgc_heap.gc_cycle % 64 == 0 {
			C.vgc__ws(c'vgc_own cycle=')
			C.vgc__wdec(u64(vgc_heap.gc_cycle))
			C.vgc__ws(c' seen=')
			C.vgc__wdec(u64(vgc_own_seen))
			C.vgc__ws(c' handed=')
			C.vgc__wdec(u64(vgc_own_handed))
			C.vgc__ws(c' headroom=')
			C.vgc__wdec(u64(goal - marked))
			C.vgc__ws(c' threads=')
			C.vgc__wdec(u64(vgc_acct_threads))
			C.vgc__ws(c'\n')
		}
	}
	// the tally is this stop's only: zero the slots it touched
	for i in 0 .. n {
		sp := unsafe { &VGC_Span(voidptr(vgc_own_cand[i])) }
		o := int(sp.own_p1) - 1
		if o >= 0 && o < vgc_own_slots {
			vgc_own_tally[o] = 0
		}
	}
}
