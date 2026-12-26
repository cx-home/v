// vgc_d_vgc.c.v - V Garbage Collector: Core types, heap, and allocation
// Translated from Go's runtime GC (golang/go src/runtime/malloc.go, mheap.go, mspan.go, mcache.go, mcentral.go)
// Concurrent tri-color mark-and-sweep garbage collector with size-class allocation.

@[has_globals]
module builtin

#flag -I @VEXEROOT/thirdparty/vgc
// cx #743: `-d vgc_suspend_signal=N` overrides the suspend-signal number for
// the signal-suspension paths (linux default SIGRTMIN+6; darwin only under
// -DVGC_SIGNAL_SUSPEND, default SIGXCPU — the darwin DEFAULT is signal-free
// mach suspension). 0 = keep the platform default.
#flag -DVGC_SUSPEND_SIGNAL_D=$d('vgc_suspend_signal', 0)
#include "vgc_platform.h"

// vgc starts its own threads and reads each thread's stack bounds
// (pthread_create, pthread_attr_getstack). On the BSDs those live in libthr,
// not libc, so the link names it — without it every vgc program, the
// bootstrap's own probes included, fails to link on FreeBSD (cx-private#1008's
// CI run found it). linux glibc >= 2.34 and macOS carry them in libc.
$if freebsd || openbsd || netbsd || dragonfly {
	#flag -lpthread
}

// C interop declarations for platform header
fn C.vgc_get_cache_idx() int
fn C.vgc_set_cache_idx(idx int)
fn C.vgc_atomic_load_u32(ptr &u32) u32
fn C.vgc_atomic_store_u32(ptr &u32, val u32)
fn C.vgc_usleep(us u32) // usleep, or Sleep under msvc (cx-home/v#22)
fn C.vgc_alloc_try_enter() int // coarse-alloc re-entrancy guard (-d vgc_coarse_alloc)
fn C.vgc_alloc_exit()
fn C.vgc_atomic_load_u64(ptr &u64) u64
fn C.vgc_atomic_store_u64(ptr &u64, val u64)
fn C.vgc_atomic_add_u64(ptr &u64, val u64) u64
fn C.vgc_atomic_sub_u64(ptr &u64, val u64) u64
fn C.vgc_atomic_sub_u32(ptr &u32, val u32) u32
fn C.vgc_atomic_fetch_or_u8(ptr &u8, val u8) u8
fn C.vgc_atomic_fetch_and_u8(ptr &u8, val u8) u8
fn C.vgc_atomic_add_u32(ptr &u32, val u32) u32
fn C.vgc_atomic_cas_u32(ptr &u32, expected &u32, desired u32) bool
fn C.vgc_atomic_cas_u64(ptr &u64, expected &u64, desired u64) bool
fn C.vgc_atomic_exchange_u32(ptr &u32, val u32) u32
fn C.vgc_atomic_fence()
fn C.vgc_cpu_pause()
fn C.vgc_os_alloc(size usize) voidptr
fn C.vgc_os_free(ptr voidptr, size usize)
fn C.vgc_os_reserve(size usize) voidptr // cx-home/v#56 lever 7: the nursery's range

// cx-home/cx-core-code#282: arena bases a multiple of vgc_page_size (vgc_platform.h)
fn C.vgc_os_alloc_aligned(size usize, align usize) voidptr
fn C.vgc_os_reserve_aligned(size usize, align usize) voidptr
fn C.vgc_os_alloc_at_aligned(size usize, at usize, align usize) voidptr
fn C.vgc_os_commit(ptr voidptr, size usize) int
fn C.vgc_os_decommit(ptr voidptr, size usize)
fn C.vgc_os_page() usize
fn C.vgc_os_recommit(ptr voidptr, size usize) // undo decommit before reuse (cx #360)
fn C.vgc_get_sp() voidptr
// cx-home/v#92: the conservative scans' uninstrumented word reads and ASan's
// fake-stack frames (vgc_platform.h, VGC_NO_ASAN doc)
fn C.vgc_load_word(a usize) usize
fn C.vgc_load_word_u(a usize) usize
fn C.vgc_asan_on() int
fn C.vgc_asan_note_thread(idx int)
fn C.vgc_asan_fake_frame(idx int, v usize, beg &usize, end &usize) int
fn C.vgc_get_stack_bounds(lo &usize, hi &usize) int
fn C.vgc_bitmap_get(bits &u8, idx u32) int
fn C.vgc_bitmap_set(bits &u8, idx u32)
fn C.vgc_bitmap_clear(bits &u8, idx u32)
fn C.vgc_bitmap_test_and_set(bits &u8, idx u32) int
fn C.vgc_bitmap_test_and_set_atomic(bits &u8, idx u32) int
fn C.vgc_start_thread_rc(f voidptr) int
fn C.vgc_mark_wait(flag &u32, val u32)
fn C.vgc_mark_wake(flag &u32)
fn C.vgc_ncpu() int
fn C.vgc_box_busy(ncpu int) int
fn C.vgc_box_free_cpus(ncpu int, own int) int
fn C.vgc_yield()
fn C.vgc_perturb_draw(permille u32, seed u64, gen u64) int
fn C.vgc_popcount8(x u8) int
fn C.vgc_bits_popcount(p &u8, nbytes u32) u32 // https://github.com/cx-home/v/issues/124
fn C.vgc_bits_any(p &u8, nbytes u32) int
fn C.vgc_bits_andnot_any(a &u8, m &u8, nbytes u32) int
fn C.vgc_bits_eq3(a &u8, b &u8, c &u8, nbytes u32) int
fn C.vgc_ctz8(x u8) int // lowest set bit of a non-zero byte (cx-home/v#15)
fn C.vgc_ctz64(x u64) int // lowest set bit of a non-zero word (cx-private#1910: the pool summary)
fn C.vgc_size_class(size u32) u8
fn C.vgc_get_class_size(cls int) u32
fn C.vgc_get_class_npages(cls int) u32
fn C.vgc_get_class_nobjs(cls int) u32
fn C.vgc_init_size_tables()
fn C.vgc_start_ladder_on() int // 1 while the size tables answer the start-up ladder (vgc_platform.h)
fn C.vgc_mutex_lock(lk &u32)
fn C.vgc_mutex_unlock(lk &u32)
fn C.vgc_start_thread(f voidptr)
fn C.vgc_install_thread_exit(idx int)
fn C.vgc_park_spill(stop_flag &u32, stop_seq &u32, stopped_count &u32, my_stopped &u32, my_park_seq &u32, range_lo &usize, range_hi &usize, spill_hi &usize, stack_base usize)
fn C.vgc_wake_flag_waiters(flag &u32) // cx-private#1893: wake parkers sleeping on gc_stop_flag
fn C.vgc_spill_regs(regs &usize, reg_max int) usize // cx-private#1886: own registers + SP
fn C.vgc_safe_enter_spill(my_safe &u32, range_lo &usize, range_hi &usize, stack_base usize, entry_regs &usize, reg_save &usize, reg_max int) // cx #316 safe regions
fn C.vgc_safe_region_enter_capture() // the safe region's entry: its callee-saved registers, then vgc_safe_region_enter_with
fn C.vgc_safe_exit_handshake(my_safe &u32, stop_flag &u32)
fn C.vgc_stop_flag_raise(stop_flag &u32)
fn C.vgc_thread_self_port() u32

// cx-home/v#28: the stop-the-world is two passes over the slots — request a
// suspend of every straggler (a mach thread_suspend, a signal, a SuspendThread),
// then settle each (wait for its ack / capture its register file) — so the
// per-thread scheduling latency of an ack is paid once per cycle, not once per
// thread. Both take the SLOT INDEX: the suspend record is the slot's own
// (vgc_susp_at, chunked beside the caches), no table search.
fn C.vgc_suspend_request(idx int, t u32) int // 1 = requested; 0 = target gone (skip safely)
fn C.vgc_suspend_settle(idx int, t u32) int // 1 = target acked/parked, registers captured; 0 = gone
fn C.vgc_resume_slot(idx int, t u32)
fn C.vgc_cache_chunk(ci int) voidptr // chunk ci of the mutator slot table (cx-home/v#27)
fn C.vgc_ncache_chunks() int
fn C.vgc_susp_reset_all() // cx-private#1910: the fork child's suspend records, cleared
fn C.vgc_susp_chunk_bounds(ci int, lo &usize, hi &usize) int // chunk ci's suspend records to the high-water mark (scanned by vgc_mark_roots)
fn C.vgc_cache_chunks_ensure(idx int, slot_size usize) int // 1 = slot idx's cache + suspend records are addressable
fn C.vgc_thread_regs(idx int, sp_out &usize, regs &usize, max int) int
fn C.vgc_run_gc_spilled(range_lo &usize, range_hi &usize, spill_hi &usize, stack_base usize)
fn C.vgc_preheap_guard_once() // cx-home/v#90: guard the free pages the thread's pre-heap words name, before the heap's first mapping
fn C.vgc_preheap_guarded() int
fn C.vgc_clear_dead_stack(limit_lo usize, limit_hi usize) // cx-home/v#51: zero the dead stack below the caller
fn C.vgc_clear_caller_dead_stack() // cx-home/v#102: the same, called first from an entry frame with no locals
fn C.vgc_num_cpus() int
fn C.vgc_phys_mem() u64 // physical RAM in bytes; 0 = unknown (cx #282 default ceiling)

// Optional diagnostic trace ring — no-ops unless built with `-cflags -DVGC_DIAG`.
fn C.vgc_trace(ev int, slot int, a u64, b u64)
fn C.vgc_trace_init()
fn C.vgc_say(tag u64, v u64) // loud one-line stderr note (used by the span-registry abort)
fn C.vgc_ull(v u64) u64 // u64 as unsigned long long, the type %llu reads (u64 is unsigned long on LP64 Linux/BSD)
fn C.vgc_keep_alive(p voidptr) // cx-home/v#97: p is in a register or a stack word up to here (vgc_platform.h)
fn C.vgc_ra0() voidptr // #58 freering: __builtin_return_address(0) of the calling V fn
fn C.vgc_ra1() voidptr // #58 freering: one frame up (the codegen free/drop site)
fn C.vgc_ra2() voidptr // #58 freering: two frames up
fn C.vgc_ra_anchor() voidptr // #58 freering: text-segment anchor for ASLR slide
fn C.vgc_ss_unknown_set(v f64)
fn C.vgc_real_sp() usize // actual SP register (see vgc_platform.h)
fn C.vgc_captured_regs_contain(val usize) int // #58 forensic: parked-regs search
fn C.vgc_slot_is_acked(idx int) int // #58 forensic: is this slot parked in the suspend handler?
fn C.vgc_gctrace_line(cycle u64, marked u64, goal u64, narenas u64, nspans u64, lthreads u64, headroom_kb u64, pause_us u64, pool_kb u64, trimmed_kb u64, merged_kb u64) // VGC_GCTRACE=1 per-cycle line
fn C.vgc_gctrace_pace(cycle u64, nt u64, acct u64, prev u64, live u64, cores u64, run u64, paced u64, one u64) // VGC_GCTRACE=2 pace line, stop-safe
fn C.vgc_gctrace_unseen(cycle u64, kb u64, max_kb u64, flush_kb u64) // VGC_GCTRACE=2 unseen line, stop-safe
fn C.vgc_gctrace_lfree(cycle u64, n u64, kb u64, pooled u64) // VGC_GCTRACE=2 lfree line, stop-safe
fn C.vgc_gctrace_gate(cycle u64, probe u64, marked u64, live u64, goal u64) // VGC_GCTRACE=1 grow-gate line (cx-private#1916)
fn C.vgc_gctrace_carve(cycle u64, npages u64, new_arena u64, arena_idx u64, pool_kb u64, trimmed_kb u64, hot_max u64, cold_max u64, over_max u64, phot u64, pcold u64, ptail u64, fhot u64, fcold u64, ftail u64) // VGC_GCTRACE=3 carve line (cx-home/v#58); the pool and the tails by arena kind at its end
fn C.vgc_gctrace_split(cycle u64, npages u64, from_pages u64, cap u64, kind u64) // VGC_GCTRACE=3 split line (cx-home/v#58): kind 0 pooled, 1 oversized, 2 stash, 3 a kept run's tail, 4 a plain kept run's tail for a small request
fn C.vgc_gctrace_cm(cycle u64, stop1_us u64, middle_us u64, stop2_us u64, rescan_us u64, rescan_spans u64, rescan_objs u64, missed u64, born_kb u64, cut u64, stop1_spans u64, stop1_objs u64) // VGC_GCTRACE=2 concurrent-cycle line (cx-private#1910; stop1_*: cx-home/v#107 S1t)
fn C.vgc_gctrace_perm(cycle u64, spans u64, kb u64, dirty_spans u64, dirty_objs u64, young_objs u64, rescan_us u64, missed u64, promoted u64) // VGC_GCTRACE=2 permanent-generation line (cx-home/v#15)
fn C.vgc_gctrace_young(cycle u64, cards u64) // VGC_GCTRACE=2 young-regime line (cx-home/v#56 step 1)
fn C.vgc_gctrace_minor(cycle u64, n u64, spans u64, objs u64, missed u64) // VGC_GCTRACE=2 minor-cycle line (cx-home/v#56 step 2)
fn C.vgc_gctrace_phases(cycle u64, stw_us u64, clear_us u64, susp_us u64, data_us u64, stacks_us u64, mark_us u64, count_us u64, sweep_us u64, tail_us u64, seg_kb u64, spans_in_use u64, markers u64, walkers u64, swalk_us u64, sapply_us u64, mshare u64) // VGC_GCTRACE=2 per-cycle phase line (cx-home/v#15, cx-home/v#16 markers, walkers, cx-home/v#56 the busiest marker's share)
fn C.vgc_verify_report(kind u64, referrer_addr u64, referrer_size u64, off u64, referent_addr u64, referent_size u64) // mark-closure verifier (-d vgc_verify)
fn C.vgc_rootfind_enumerate(arena_lo u64, arena_hi u64) // /proc/self/maps root-finder (-d vgc_verify)
fn C.vgc_rootfind_report(referrer u64, in_stack int, target u64, tsz u64, kind u64) // root-finder hit reporter
fn C.abort()

fn C.vgc_addr_map_register(base usize, size usize, arena_idx int)

// cx-home/v#56 lever 10: the cards by chunk (vgc_chunk_cards in vgc_platform.h)
fn C.vgc_chunk_cards_register(base usize, size usize) int
fn C.vgc_os_alloc_at(size usize, at usize) voidptr
fn C.strtoull(s &char, endp &&char, base int) u64
fn C.vgc_chunk_cards_of(addr usize) &u8
// https://github.com/cx-home/v/issues/134 (slice V1): the settled pages, a byte
// a heap page after each chunk's cards (VGC_CHUNK_SPAGES in vgc_platform.h)
fn C.vgc_spage_ptr(addr usize) &u8
fn C.vgc_spage_in(addr usize) int
fn C.vgc_perm_words_skip(a usize, hi usize, alo usize, alen usize, clo usize, clen usize) usize
fn C.vgc_chunk_count() int
fn C.vgc_chunk_base_at(n int) usize
fn C.vgc_chunk_table_at(n int) &u8
fn C.vgc_chunk_cards_table() voidptr
fn C.vgc_addr_to_arena2(addr usize) int
fn C.vgc_static_tables(los &usize, his &usize) int
fn C.vgc_touched_ranges(lo usize, hi usize, los &usize, his &usize, max int) int // cx-home/v#15
fn C.vgc_stack_candidates(a usize, hi usize, alo usize, ahi usize, out &usize, cap int, next &usize) int // cx-home/v#56 lever 16
fn C.vgc_stack_candidates2(a usize, hi usize, alo usize, ahi usize, blo usize, bhi usize, out &usize, cap int, next &usize) int // cx-home/v#105 R5
fn C.vgc_addr_to_arena(addr usize) int

// ============================================================
// Constants (translated from Go's runtime constants)
// ============================================================

const vgc_page_shift = 13 // cgen's inline gate carries it as VGC_WB_PAGE_SHIFT (vgc_wb_card_test.v)
// cx-home/v#56 lever 10: the cards of one 64 MB chunk (VGC_ADDR_SHIFT - vgc_page_shift; VGC_CHUNK_CARDS in vgc_platform.h, VGC_WB_CHUNK_MASK + 1 in cgen's gate)
const vgc_chunk_cards_n = usize(1) << (26 - 6 - 3)
const vgc_page_size = 8192
const vgc_max_small_size = u32(32768) // objects > this are "large"
const vgc_num_classes = 68
const vgc_num_span_classes = 136 // 68 * 2 (scan + noscan variants)
// The arena size in MB: a plain literal, so the consts derived from it are C
// constants that hold their values in _vinit's window too (vgc_frame_pages).
const vgc_arena_mb = 64
const vgc_arena_size = usize(vgc_arena_mb) * 1024 * 1024 // 64MB per arena
const vgc_pages_per_arena = vgc_arena_size / vgc_page_size
// free_spans pool bound: spans of 1..vgc_max_pooled_pages pages (INCLUSIVE — the
// free_spans array carries 8193 slots so a fully-coalesced 64 MB arena pools too)
// are recyclable by exact size; anything larger (oversized single-object arenas)
// goes on the free_oversized list (cx #360 — previously npages >= 8192 was never
// pooled at all, so every swept-empty oversized buffer leaked its committed
// pages). 8192 pages * 8 KB = 64 MB = one full arena (#52/#57: the old
// 32-page/256 KB bound silently leaked larger transients).
const vgc_max_pooled_pages = 8192
// Coalescing participation floor (pages). Size-CLASS spans (1..~10 pages) have a
// stable per-size population once the sweep relinks partial spans (#360 commit 1):
// exact-fit serves them with zero pool churn, and letting them coalesce measured
// as pure thrash — every cycle merged the freed small spans into big blocks that
// the next cycle's demand split straight back (descriptor + page-repoint traffic
// per span), which pushed the t4 hot_loop equilibrium from 44 MB back to ~151 MB.
// Only spans of >= this many pages (large/varied-npages objects — the population
// whose exact-fit misses actually ratchet the arena bump, cx #277/#283) merge;
// both merge participants must qualify, so small per-size pools are never
// depleted from the side either.
const vgc_pool_merge_min = 16
// cx-home/v#58: a freed run of this many pages or more joins a COLD pooled
// neighbour at its free — the run is returned to the OS first (the trim's
// decommit, two cycles early) so the two states agree and the region is one
// run. Without it a frame freed beside a trimmed frame stayed a separate hot
// run until its own trim, and a request the two together would have served
// carved an arena while 25–176 MB sat pooled in runs under the request
// (measure/collector-epic-64, the carve lines). 128 pages = 1 MB at 8 KB
// pages: the frames are thousands of pages, the size-class spans far under.
const vgc_pool_cold_merge_min = 128
// Architectural arena-count ceiling: 1024 x 64 MB = 64 GB of heap address
// capacity (cx #282; was 64 = 4 GB). Cheap to compile in because VGC_Arena no
// longer embeds its page->span map (see the struct): the static arenas table
// costs ~32 B per slot (~32 KB total), and per-arena map memory is only paid
// when an arena is actually created. The DEFAULT effective ceiling is NOT this
// constant — vgc_init derives it from physical RAM (see vgc_max_arenas_eff);
// VGC_MAX_ARENAS can raise it up to here or lower it to [1].
const vgc_max_arenas = 1024
// Floor for the RAM-derived default ceiling: never below the historical
// 64-arena (4 GB) capacity, however small the machine reports.
const vgc_default_min_arenas = 64
// cx-home/v#27 / v#28 / cx-core-code#116: the mutator slot table has no fixed
// cap. Slots live in chunks of vgc_cache_chunk_slots VGC_Cache records, each
// chunk one vgc_os_alloc (zero-filled, never freed; ~96 KB), reached through
// vgc_cache_chunk(idx >> shift)[idx & mask] (vgc_cache; the pointer table is a C static, see VGC_Heap). The top-level
// table holds vgc_max_cache_chunks pointers (32 KB of BSS): 262,144 slots, more
// than any supported kernel lets one process hold (macOS 16,384, FreeBSD 1,500
// by default, Linux threads-max on a 64 GB box ~500k but RLIMIT_NPROC far
// below) — it is a bound on the pointer table, never one a program reaches
// before the OS refuses the thread. Every per-slot walk (park-wait count,
// suspend, root scan, resume, the mark_roots scan of the slots themselves)
// runs to vgc_heap.ncaches, the high-water mark, so a program with eight
// threads pays for eight slots and one with ten thousand pays for ten
// thousand — not for a fixed 1,024 x 1.5 KB array in the scanned data segment.
const vgc_cache_chunk_shift = 6
const vgc_cache_chunk_slots = 1 << vgc_cache_chunk_shift
const vgc_cache_chunk_mask = vgc_cache_chunk_slots - 1
const vgc_max_cache_chunks = 4096
// #58 -d vgc_spcheck shadow tables (diagnostic only): the first 1,024 slots.
const vgc_spchk_slots = 1024
// cx #316: words captured per safe-region register snapshot. Sized to hold
// every callee-saved register setjmp spills on every supported target
// (darwin arm64 = 24 words of jmp_buf, darwin x86_64 = 19, glibc x86_64 = 8
// registers + the mask flag, glibc aarch64 = 22 registers + the flag, Win64 =
// 32 words); vgc_spill_regs copies the first words of the jmp_buf and
// zero-fills the tail so unused slots shade nothing. The safe region's entry
// snapshot (VGC_ENTRY_REGS, VGC_ENTRY_WORDS = this) takes 18 words on arm64
// and 5-7 on x86-64 plus the caller's frame-pointer word, setjmp's first words
// elsewhere. It lives in every thread's record for the thread's whole life
// (vgc_safe_region_record_size_test): the snapshot is taken where the
// registers are still the caller's (vgc_safe_region_enter's first statement),
// so no frame words need copying behind it.
// cx-home/v#77: 32, not 40 — what glibc's jmp_buf holds past its 23rd word
// is the signal mask (128 B), which plain setjmp there does not even save
// and which is never a root; 64 B a thread off the slot.
const vgc_safe_spill_words = 32
const vgc_tiny_size = 16 // tiny allocator threshold (no-pointer objects < 16 bytes)

// GC phases (translated from Go's _GCoff, _GCmark, _GCmarktermination)
const vgc_phase_off = u32(0)
const vgc_phase_mark = u32(1)
const vgc_phase_mark_term = u32(2)
const vgc_phase_sweep = u32(3)

// ============================================================
// Core types (translated from Go's mspan, mheap, mcache, mcentral)
// ============================================================

// VGC_Span represents a run of contiguous pages containing objects of one size class.
// Translated from Go's runtime.mspan.
struct VGC_Span {
mut:
	base       usize // start address of the span
	npages     u32   // number of pages in this span
	elem_size  u32   // size of each object in bytes
	nelems     u32   // number of elements (objects) in the span
	class_idx  u8    // size class index (0 for large objects)
	noscan     bool  // true if objects contain no pointers (noscan variant)
	in_use     bool  // true if span is allocated to a size class
	has_ptrmap bool  // true if ptrmap is valid (precise scanning available)
	is_tiny    bool  // true if the tiny allocator carved a packed block from this span
	// cx-home/v#58: the pooled span held one large object of a size asked
	// for more than once (vgc_large_demand), or is a piece of one (a split's
	// remainder, a run merged from one): a request under half its size splits
	// it only once no arena tail serves the request — see vgc_pool_split_cap.
	// A pooled run of cache spans, or a once-asked size's span, is split freely.
	large_born bool
	// https://github.com/cx-home/v/issues/134 V3: a born-permanent span
	// (vgc_pborn_span); cleared by vgc_span_init
	pborn bool
	// (multiple independently-allocated sub-objects share one slot; an individual
	// free must NOT reclaim such a slot — see vgc_free / the tiny allocator).
	// Pointer bitmap: bit N = word offset N contains a pointer.
	// Covers objects up to 512 bytes (64 words on 64-bit).
	// For larger objects, falls back to conservative scanning.
	ptrmap u64
	// Number of pointer words in the object (for precise scanning)
	ptr_words u8
	// Allocation bitmaps (translated from Go's allocBits/gcmarkBits)
	alloc_bits  &u8 = unsafe { nil } // 1 = allocated
	mark_bits   &u8 = unsafe { nil } // 1 = marked (used during GC)
	alloc_count u32 // number of currently allocated objects
	free_index  u32 // hint: scan from here for free slot
	// Sweep generation (translated from Go's sweepgen)
	sweep_gen u32
	// cx-home/v#37: the in-flight claim. Set (atomic) where a span leaves a
	// list for a mutator — the central pop (vgc_central_get_span, under the
	// class lock), the pool or stash pop and the carve (vgc_span_alloc_once) —
	// and cleared by the owner once the span is somewhere the collector reads:
	// after the mcache slot store (vgc_span_release_acquisition, a release
	// store) or, for a large span, once its object is set up
	// (vgc_alloc_large). The sweep skips a span with the bit set
	// (vgc_sweep_span_bits), so the window between the pop and the slot store
	// is covered however long the owner is off-CPU; the one-cycle stamp
	// (sweep_gen = gc_cycle, kept beside it) covered that window for exactly
	// one sweep, and an owner preempted across a whole cycle — a 4-vCPU runner
	// with 25 runnable threads and a forced cycle every 2 ms — came back to a
	// span the next sweep had relinked onto central.partial (a second thread
	// then popped it, the owner filled it, vgc_span_alloc_obj answered nil)
	// or recycled to the pool (its pages handed out twice).
	inflight u32
	// Concurrent mark (vgc_concurrent): set to 1 by the write barrier
	// (vgc_wb_store) when any object in this span is mutated during the
	// concurrent mark; the collector conservatively re-scans every dirty span at
	// mark-termination (vgc_rescan_dirty_spans), then clears it. Unused (always 0)
	// under the default STW build.
	dirty u32
	// cx-private#1910 (vgc_concurrent): set by vgc_alloc_black_hook when an
	// object is born in this scan span during the concurrent mark; the span is
	// re-scanned at termination (alloc-gray) and the flag cleared there.
	born u32
	// cx-home/v#15 (vgc_concurrent): the permanent generation. perm is set when
	// this span holds objects promoted by vgc_perm_promote (the live set of the
	// promotion cycle, the interpreter's start-up structures); perm_bits (one
	// bit per slot, a 136-byte buffer from vgc_perm_bits_alloc) names them. The
	// clear walk starts every cycle's mark bits from perm_bits instead of zero,
	// so a permanent object is black from the start and is never traced; the
	// pointers it holds into later generations are found by the dirty re-scan
	// (vgc_wb_store dirties a permanent span on every store, in and out of a
	// cycle, and vgc_rescan_dirty_spans runs in every cycle's stop). The 136
	// bytes after perm_bits are the span's young_bits: the permanent objects
	// that hold a pointer to a NON-permanent object as of the last re-scan —
	// those are scanned again at every stop (a young object referenced only
	// from a permanent one must be found at every cycle), the rest of the span
	// only when a store dirtied it.
	perm      u32
	perm_bits &u8 = unsafe { nil }
	// cx-home/v#15: the epoch's candidates — the span's alloc_bits as
	// vgc_set_permanent found them (one bit per slot: allocated before the
	// embedder's call). The promotion cycle promotes the MARKED candidates
	// only, so what the program allocates after the call is never made
	// permanent. A slot the sweep or vgc_free reclaims leaves the set (its next
	// occupant is not a candidate); a recycled span has none.
	perm_cand &u8 = unsafe { nil }
	// https://github.com/cx-home/v/issues/124: a SETTLED permanent span — at
	// the sweep of cycle settled_cycle its alloc_bits, perm_bits and mark_bits
	// were equal (every allocated object permanent and pre-marked, nothing to
	// free), settled_n slots set. While it holds (vgc_perm_settled) the clear
	// walk's pre-mark would copy perm_bits over equal mark_bits, the count
	// would read settled_n and the sweep would free nothing, so each skips the
	// span's bitmaps (vgc_settled_bits). Taken away (vgc_perm_unsettle) by: an
	// acquisition, before its stamp (the #58 invariant: a mutator claims slots
	// only in a span stamped since the last stop), the cache protection's
	// stamp, an explicit free (vgc_free, before it touches a bit), a promotion
	// into the span, its return to the pool, its re-initialisation.
	perm_settled  u32
	settled_cycle u32
	settled_n     u32
	// https://github.com/cx-home/v/issues/155 slice 5: the marked bytes while the span's vgc_oq_bits
	// bit is set
	oq_bytes u64
	// Linked list pointers — SHARED between the central partial/full lists and the
	// free_spans recycle list (a span is on at most one at a time).
	next &VGC_Span = unsafe { nil }
	prev &VGC_Span = unsafe { nil }
	// cx-home/v#108: while pooled, the span is also linked among the pooled spans
	// of its own arena kind on its list (vgc_pool_kind_head / vgc_pool_over_head),
	// so a request finds a span of its kind without stepping over the others.
	// pkind is the kind noted at the push (vgc_pool_kind_note).
	knext &VGC_Span = unsafe { nil }
	kprev &VGC_Span = unsafe { nil }
	pkind u8
	// Which central list this span is currently linked on: 0=none, 1=partial, 2=full.
	// The sweep MUST unlink a span from its central list before recycling it via
	// vgc_put_free_span (which reuses `next`); otherwise the central list's `next`
	// chain is hijacked into free_spans -> a later vgc_central_get_span traverses a
	// garbage node -> returns a wild span -> SIGSEGV in the allocation memset.
	on_central u8
	slot       u32 // this descriptor's index in vgc_heap.allspans (cx-home/v#15)
	// cx #360 free-span pool state. `pooled` is true exactly while the span sits on
	// a free_spans[npages] list (or the oversized list) — it is what the coalescer
	// trusts when a page_span neighbor lookup lands on this descriptor, so it is
	// set/cleared ONLY under free_spans_lock. `pool_gen` is the gc_cycle at pooling
	// time (the decommit trim's age input). `decommitted` marks spans whose data
	// pages were returned to the OS while pooled; the pool only coalesces spans of
	// EQUAL decommit state (a merged span must have one truthful flag), and the
	// pop path recommits (vgc_os_recommit) before handing a decommitted span out.
	pooled      bool
	decommitted bool
	// cx-private#2040: the cache slot + 1 that last took this span for a size
	// class (vgc_cache_get_span); 0 = none or a slot past u16. The sweep hands a
	// recycled small span back to that slot's stash (vgc_owner_stash_hand).
	// u16 fills the padding before pool_gen: the descriptor keeps its size.
	own_p1 u16
	pool_gen    u32
	// INLINE allocation / mark bitmaps. The max objects per span across all size
	// classes is 1024 (vgc_class_nobjs[1]) -> 128 bytes; large spans use 1 byte.
	// Inlining (vs a per-bitmap mmap) avoids rounding each ~128-byte bitmap up to a
	// full page — that wasted gigabytes of RSS and forced a per-span mmap+munmap
	// every pool/reuse (munmap's cross-core TLB shootdowns dominated GC wall-clock).
	// alloc_bits / mark_bits point into these buffers; the span struct never moves.
	alloc_buf [136]u8
	mark_buf  [136]u8
}

// VGC_Cache is a per-thread allocation cache.
// Translated from Go's runtime.mcache - eliminates lock contention on hot path.
// cx-home/v#16 (fable-v16): one thread's slot must own its cache lines. The
// struct is 1528 bytes, so without the alignment adjacent slots share a line
// at every boundary, and WHICH fields share depends on the BSS layout of the
// whole program: one layout (the pinB base) put the boundary between two
// thread's cold fields; another (two kilobytes more of globals) put thread
// i's per-allocation alloc_delta/live_delta writes on the line thread i+1
// reads its alloc[0..13] span pointers from — hot_loop t4 fell from 15 to 9
// Mops/s with no code on the fast path changed, and t1 was unaffected. 128
// bytes is Apple Silicon's line; it rounds the slot to 1536 bytes and
// aligns vgc_heap.caches. With it the per-thread accounting is what it
// claims to be: no shared line on the allocation fast path.
@[aligned: 128]
struct VGC_Cache {
mut:
	// One span per span class (68 scan + 68 noscan), named by its allspans slot
	// + 1 (0 = none; vgc_cache_span / vgc_cache_span_id). cx-home/v#77: a slot
	// a span keeps for life (cx-home/v#15), so the u32 names the same
	// descriptor a pointer would at half the bytes: 544 B a thread instead of
	// 1,088, every one of them resident for every live thread.
	alloc [136]u32
	// Tiny allocator for objects < 16 bytes without pointers
	// Translated from Go's mcache.tiny
	tiny        usize
	tiny_offset usize
	tiny_allocs usize
	// Thread info
	registered bool
	// https://github.com/cx-home/cx-platform-agent/issues/117: the microseconds this thread has
	// spent in GC-safe waits since the last stop, modulo 2^32 (vgc_run_pct). While `parked_open`
	// (inside a region) the entry's time is subtracted and the exit's not yet added. The owner writes
	// both; the collector reads and resets them with the world stopped. A thread the stop catches
	// between the two writes misreads until the next stop's reset. In the padding: the slot
	// is held to nine lines (vgc_thread_slot_size_test)
	parked_open bool
	parked_us   u32
	stack_base usize // fixed stack boundary for this thread
	stack_lo   usize // lowest stack address (for root scanning)
	stack_hi   usize // highest stack address
	// cx-home/v#66: the top of the spilled-register jmp_buf the trampoline that last set
	// [stack_lo, stack_hi] put at its bottom (vgc_run_gc_spilled, vgc_park_spill), 0 when
	// another path set the range. [stack_lo, spill_hi) is scanned at aligned words only.
	spill_hi usize
	// Registration-time TRUE stack bounds of the underlying OS thread (cx #743).
	// A registered thread suspended while running on a FOREIGN stack (a host
	// runtime's green-thread stack, e.g. a Go M executing goroutine code between
	// libcx calls) reports an SP outside these; the scan range must then NOT be
	// re-derived from that SP (see vgc_refresh_stack_range_for_sp). 0/0 when the
	// platform cannot report bounds (validation disabled, prior behavior).
	stack_limit_lo usize
	stack_limit_hi usize
	thread_id      u64
	stopped        u32 // 1 if stopped for GC
	// Which stop-cycle this park belongs to (== gc_stop_seq at park time). A
	// stale `stopped==1` from the PREVIOUS cycle is a soundness trap: a parker
	// waking from GC-1 (its spin exited when the flag briefly dropped) still
	// reads stopped==1 when back-to-back GC-2's suspend loop inspects it — GC-2
	// then counts it covered while it wakes and RUNS through mark+sweep. The
	// collector must trust stopped only when park_seq matches the current
	// gc_stop_seq; anything else is a straggler and gets signal-suspended.
	// (#57/#58/#63/#145: the mid-GC mutator the forensics kept catching.)
	park_seq  u32
	mach_port u32 // OS thread handle for OS-level suspend-the-world (darwin)
	// GC-safe blocking region (cx #316): 1 while this thread is parked/blocked
	// inside gc_safe_region_enter/exit. The cooperative collector treats a safe
	// thread as already stopped — no park wait, no mach suspend/resume — and
	// takes its roots from the ENTRY-time [stack_lo, stack_hi] prefix plus the
	// safe_regs snapshot below. Level-triggered (no seq needed, unlike stopped/
	// park_seq): safe==1 means the recorded state is valid RIGHT NOW and stays
	// valid until exit, and exit's Dekker handshake (store safe=0, THEN load
	// gc_stop_flag) makes a waking thread either visible as a straggler or
	// blocked until the world resumes — there is no stale-flag window.
	safe u32 // atomic
	// Callee-saved register snapshot taken at region entry (setjmp words copied
	// OFF-STACK — the enter frame dies before the blocking call, so an on-stack
	// spill would be overwritten; see vgc_safe_enter_spill). Shaded by
	// vgc_scan_suspended_roots for safe-covered threads; also conservatively
	// covered by the vgc_heap data-segment scan.
	safe_regs [vgc_safe_spill_words]usize
	// Per-thread heap accounting (Go per-P style). The alloc/free fast path bumps
	// these THREAD-PRIVATE counters (no shared atomic), flushing into the global
	// heap_live/total_alloc only every ~vgc_acct_flush bytes. This removes the
	// global-atomic cacheline contention that made alloc-heavy MP anti-scale
	// (R2-E-FINDINGS.md): balanced alloc/free keeps live_delta near zero, so the
	// hot path never touches a shared line. Only this thread writes its own slot;
	// the collector reads/resets all slots under STW.
	live_delta  i64 // un-flushed (allocated - freed) bytes by this thread
	alloc_delta u64 // un-flushed total-allocated bytes by this thread
	// cx-home/v#62: the bytes of this thread's alloc_delta already flushed into total_alloc,
	// so alloc_flushed + alloc_delta is this thread's monotone count (gc_thread_allocated);
	// written by the owner at its flush and by the collector at a stop, as alloc_delta is
	alloc_flushed u64
	alloc_gen   u32 // the collection cycle this thread last allocated in (cx-home/v#16: the pacer counts allocating threads)
	gen_bytes   u64 // flushed bytes this thread allocated since the last stop (alloc_gen's ~1 MB)
	// https://github.com/cx-home/cx-core-code/issues/414: gen_bytes + alloc_delta as the last stop
	// read them (the interval it ended) plus prev_bytes (https://github.com/cx-home/v/issues/123:
	// the share reads the last two intervals); vgc_alloc_threads compares it with vgc_acct_stop_top
	stop_bytes u64
	// https://github.com/cx-home/v/issues/123: this thread's bytes in the interval before the last
	// stop's (the fold shifts them), so a short interval reads beside the one before it
	prev_bytes u64
	// cx-home/v#77: a thread registered after a stop that left the one-thread
	// 1 MB flush in force flushes at the cycle's scaled flush instead
	// (vgc_acct_flush_late) until the next stop.
	// cx-private#2040: flush_at is this thread's whole threshold -- vgc_acct_flush_cur,
	// or vgc_acct_flush_late when lower (a late thread) -- set at its registration and at
	// every stop, so vgc_acct_alloc reads no global: vgc_acct_flush_cur's line is
	// shared with counters other threads write, and 16 allocating threads each waited
	// on it once per allocation (dev2 profile: vgc_acct_alloc+84, 4.6 % of [par 16] json)
	flush_at u64
	// cx-private#1910: bytes of the objects this thread's alloc-black hook marked
	// during the concurrent middle (the cycle's births), flushed into
	// vgc_cm_born every vgc_cm_born_flush bytes; summed and reset at the
	// termination stop. The pacer nets them out of the marked set.
	born_delta u64
	// cx-home/v#27: the free-slot list is threaded through the slots (an exited
	// thread's slot names the next reclaimed one as index+1; 0 = end — vgc_heap
	// is a zero-initialized global, so 0 must mean empty), so slot reuse is O(1)
	// and needs no second table sized to a cap.
	next_free_p1 int
	// cx-home/v#28: this cycle's per-slot STW decisions, written only by the
	// collector under cache_lock (they replaced the [vgc_max_threads] arrays
	// vgc_safe_cov and susp): cov_safe = covered by its safe-region snapshot,
	// cov_req = a suspend was requested in pass 1, cov_susp = the suspend was
	// acked in pass 2 (the authoritative resume set).
	cov_safe bool
	cov_req  bool
	cov_susp bool
	// https://github.com/cx-home/cx-platform-store/issues/99: set once the
	// thread's function has returned (vgc_thread_finish, from the spawn
	// wrapper's vgc_spawn_root_remove). The thread is still registered — it is
	// stopped with the world as before — but it has no roots left beyond the
	// one vgc_thread_finish keeps: its stack and registers are not scanned. The exit
	// path's frames lie over the dead frames of the thread's work, and their
	// unwritten words kept what the work dropped (a merge worker's 360 k-node
	// graph, ~60 MB) for the first collection after it. Cleared at registration.
	finished bool
	// https://github.com/cx-home/v/issues/134 V3: this thread's allocations are
	// born permanent (vgc_perm_route)
	pborn_route bool
	// cx-home/v#36: gc_cycle + 1 at this thread's last safe-region cache flush
	// (vgc_safe_cache_flush): a thread that parks often flushes once per cycle.
	flush_gen u32
	// cx-private#1910: this thread's stash of free spans by page count — index =
	// npages (1..vgc_tpool_max_pages, every size class's span size), singly
	// linked through span.next. A stashed span is in the same state as one in
	// flight between vgc_get_free_span and vgc_span_init: in_use=false (the
	// walks skip it), pooled=false (the coalescer ignores it), on no list and
	// not in pool_bytes. The owner pops without a lock; the refill takes
	// free_spans_lock ONCE for up to vgc_tpool_batch spans; the collector
	// returns a parked or safe thread's stash to the pool at every stop
	// (vgc_tpool_drain_stw) and the exit callback returns the rest — a
	// mach-suspended straggler may be frozen inside its own pop, so its stash
	// is left to it (at most 26 pages = 208 KB).
	tpool   [11]&VGC_Span
	tpool_n int
	// refill statistics (cx-private#1910 evidence; slow path only)
	pool_refills    u64 // vgc_get_free_span_cached calls
	pool_lock_takes u64 // of which took free_spans_lock
	// https://github.com/cx-home/v/issues/114 Y6: the last pointer-bearing
	// object the alloc-black hook marked for this thread under the young
	// regime, stored inverted (~address: the caches are scanned as roots, and
	// the word must keep nothing alive). The hook writes it before it sets the
	// mark bit; every cycle's end notes the object for the next minor
	// (vgc_young_age_note). 0 = none. The slot stays inside nine 128-byte lines.
	young_born_last usize
	// cx-home/v#77: objects this thread has carved per class from the class's
	// shared span (vgc_cold_alloc); at vgc_cold_warm the class is warm and takes
	// a private span. A reused slot keeps its counts (its next thread starts warm).
	// Two bits a class, four classes a byte (vgc_cold_count / vgc_cold_bump):
	// a count never passes vgc_cold_warm (2), and 34 B instead of 136 keeps the
	// slot at nine 128-byte lines (vgc_thread_slot_size_test).
	cold [34]u8
}

// cx-private#1910: the stash covers the size classes' span sizes (vgc_class_npages
// is at most 10 pages); larger requests take the locked path as before.
const vgc_tpool_max_pages = 10

// How many exact-fit spans one lock take moves into the stash: four 1- and
// 2-page spans (a thread's working set of small classes refills from the
// stash three times in four), two 3- and 4-page spans, one above (the lock
// take is then the span itself, as before) — for one allocating thread.
// cx-private#2040: with T threads (the larger of the live mutators and
// vgc_acct_threads, the threads that allocated since the last stop — the live
// count serves the first cycle, before any stop counted) the batch is
// x min(4 x T, 16); a stash fills only when its thread refills, so an idle
// thread never takes a batch. k fast
// threads took the one free_spans_lock every ~32 KB each, and a pure-V loop of
// small pointer nodes on dev2 read 20 threads / 1 thread = 2.45x the CPU per
// unit (sys 1.7 of 4.7 s) against 1.12x as 20 processes; x16 read 1.76x,
// x64 1.58x, x256 2.6x (the lock then held through a long pop); the cap is
// x16, because a stash is part of vgc_thread_headroom_live_test's 1.5 MB a
// worker and x64 read 71.0 MB of growth there against its 69.0 MB bar (28
// threads, dev2). One thread
// keeps the four; a stash returns to the pool at every stop
// (vgc_tpool_drain_stw), so a batch holds spans for one cycle at most.
// Only a thread that has itself allocated vgc_tpool_batch_min bytes (1 MB, its
// monotone count alloc_flushed + alloc_delta — the arena owner's rule,
// vgc_arena_owner_me) takes the scaled batch: a short thread — a thread per
// request that allocates a few KB and exits, or threads started together that
// touch a few cold classes — keeps the one-thread four. The scaled batch from
// any thread's first take carved 4,440 KB against
// vgc_thread_exit_returns_spans_test's 3,596 KB bound (2,000 spawned threads)
// on dev1 under its 8-job suite; a slow start per lock take read
// vgc_cold_class_pack_five_test 16.0x against its 10x (each cold class's first
// span is a take of its own, so the fifth class took x16).
// VGC_POOL_BATCH_THREADS=0 keeps the one-thread batch at any count;
// VGC_POOL_BATCH_MIN_KB sets the threshold (0: every thread scales).
const vgc_tpool_batch_mul_max = 16

__global vgc_tpool_batch_threads = u64(1)
__global vgc_tpool_batch_min = u64(1024 * 1024)
__global vgc_tpool_batch_budget_div = u64(4)

@[inline]
fn vgc_tpool_batch_mul() int {
	lt := int(C.vgc_atomic_load_u32(&vgc_heap.live_threads))
	t := if lt > vgc_acct_threads { lt } else { vgc_acct_threads }
	if vgc_tpool_batch_threads == 0 || t <= 1 {
		return 1
	}
	// https://github.com/cx-home/cx-examples/issues/249: a few threads over a small live
	// set keep the one-thread four (vgc_small_live; heap_marked is the last collection's,
	// a racy hint) — the lock the batch answers is contended by many fast threads
	// (vgc_pool_batch_threads_test: eight), and cx's four [par] workers over ~1 MB marked
	// held its x16 stash in RSS
	// (t: the larger of the live mutators and the threads that allocated since the last
	// stop — a loaded box deschedules some of eight fast threads between two stops, and
	// the live count keeps them eight)
	if t <= vgc_small_live_threads && vgc_small_live(C.vgc_atomic_load_u64(&vgc_heap.heap_marked)) {
		return 1
	}
	m := 4 * t
	return if m > vgc_tpool_batch_mul_max { vgc_tpool_batch_mul_max } else { m }
}

@[inline]
fn vgc_tpool_batch(npages u32, allocated u64) int {
	// https://github.com/cx-home/cx-examples/issues/249: under the small-live bound the
	// one-thread four (vgc_small_live; heap_marked is the last collection's, a racy hint)
	m := if allocated < vgc_tpool_batch_min { 1 } else { vgc_tpool_batch_mul() }
	one := if npages <= 2 {
		4
	} else if npages <= 4 {
		2
	} else {
		1
	}
	mut n := one * m
	if m > 1 && vgc_tpool_batch_budget_div > 0 {
		n = vgc_tpool_batch_cap(n, one, npages, u64(vgc_stash_threads()), vgc_headroom)
	}
	return n
}

// https://github.com/cx-home/cx-platform-fabric/issues/5: a thread-scaled batch takes at most
// its share of the headroom — the headroom over vgc_tpool_batch_budget_div, over t threads (the
// live mutators or the threads that allocated, as vgc_tpool_batch_mul counts them), in
// npages-page spans, never under the one-thread batch. A server's parked threads count in t
// and keep the x16, so its few allocating threads each took 64 one-page spans a refill and
// carved beside them: cx store-serve under the fabric rows' 3x1 load (27-45 live threads,
// 3-7 allocating, an 8 MB headroom) read 44 MB of peak RSS against 33 MB with the
// one-thread batch. VGC_POOL_BATCH_BUDGET_DIV sets the divisor (0: no bound, the head).
@[inline]
fn vgc_tpool_batch_cap(n int, one int, npages u32, t u64, headroom u64) int {
	if t == 0 || npages == 0 {
		return n
	}
	share := headroom / vgc_tpool_batch_budget_div / t
	mut c := int(share / (u64(npages) * u64(vgc_page_size)))
	if c < one {
		c = one
	}
	return if n > c { c } else { n }
}

// vgc_cache answers slot idx's VGC_Cache (cx-home/v#27). Two dependent loads:
// the chunk pointer (written once, under cache_lock, before any index into the
// chunk is handed out; a thread reaches its own slot after its registration in
// program order, the collector under cache_lock, a suspend handler through its
// own TLS index) and the record. Callers index only slots below ncaches.
@[inline]
fn vgc_cache(idx int) &VGC_Cache {
	return unsafe {
		&(&VGC_Cache(C.vgc_cache_chunk(idx >> vgc_cache_chunk_shift)))[idx & vgc_cache_chunk_mask]
	}
}

// vgc_cache_span answers the span slot c caches for span class sc, nil when
// none (cx-home/v#77: VGC_Cache.alloc holds allspans slot + 1). allspans is
// reserved once at its cap and never moves (VGC_Heap.allspans), and a
// descriptor keeps its slot for life, so the load is as stable as the
// pointer was.
@[inline]
fn vgc_cache_span(c &VGC_Cache, sc int) &VGC_Span {
	i := unsafe { c.alloc[sc] }
	if i == 0 {
		return unsafe { nil }
	}
	return unsafe { vgc_heap.allspans[i - 1] }
}

// vgc_cache_span_ready is the allocation fast path's one read of the slot:
// the span cached for class sc when it still has a free object, else nil
// (the caller then takes vgc_cold_alloc / vgc_cache_get_span, which answer
// the same span in that case — the fast path only skips their calls and
// their second vgc_cache lookup; cx-home/v#77 pays the allspans load here).
@[inline]
fn vgc_cache_span_ready(cache_idx int, sc int) &VGC_Span {
	if cache_idx < 0 {
		return unsafe { nil }
	}
	s := vgc_cache_span(vgc_cache(cache_idx), sc)
	if s != unsafe { nil } && s.alloc_count < s.nelems {
		return s
	}
	return unsafe { nil }
}

// vgc_cache_span_id is what VGC_Cache.alloc stores for span s (0 for nil).
@[inline]
fn vgc_cache_span_id(s &VGC_Span) u32 {
	if s == unsafe { nil } {
		return 0
	}
	return s.slot + 1
}

// vgc_cache_chunk_ensure makes slot idx addressable: allocates its cache chunk
// and its suspend-record chunk if the table has not reached it yet. Under
// cache_lock. False only when the pointer table is exhausted (262,144 slots)
// or the OS refuses the chunk — loud, never silent (0x0ac8).
fn vgc_cache_chunk_ensure(idx int) bool {
	if C.vgc_cache_chunks_ensure(idx, usize(sizeof(VGC_Cache))) == 0 {
		C.vgc_say(0x0ac8, u64(idx))
		return false
	}
	return true
}

// VGC_Central is a central free list for one span class.
// Translated from Go's runtime.mcentral.
struct VGC_Central {
mut:
	lock    u32 // spinlock
	partial &VGC_Span = unsafe { nil } // spans with free objects (swept)
	full    &VGC_Span = unsafe { nil } // spans with no free objects
	// cx-home/v#77: the class's shared span — a thread's first vgc_cold_warm
	// objects of a class are carved here under `lock` instead of in a private
	// span of its own (vgc_cold_alloc). Stamped at every stop as a cache slot
	// is (vgc_protect_cached_spans), never on `partial`.
	shared &VGC_Span = unsafe { nil }
	// 1 while one thread carves the next shared span outside `lock`.
	cold_refill u32
	// https://github.com/cx-home/v/issues/136: the objects carved from the shared span since
	// the last collection, counted under `lock` (vgc_many_fast_rate_ms doc)
	cold_n u32
}

// VGC_Arena tracks a chunk of memory obtained from the OS.
// Translated from Go's heapArena concept.
struct VGC_Arena {
mut:
	base usize
	size usize
	used usize
	// Map from page index to owning span — `size / vgc_page_size` entries (an
	// oversized arena backing a single object larger than vgc_arena_size gets a
	// proportionally larger map, so interior pointers past 64 MB resolve too).
	// OUT-OF-LINE (vgc_os_alloc'd, zero-filled, at arena creation; never freed —
	// arenas are never released), NOT embedded (cx #282): an embedded
	// [8192]&VGC_Span made every VGC_Arena 64 KB, so the [vgc_max_arenas] table
	// at N=1024 would have been ~64 MB of BSS inside vgc_heap — which mark_roots
	// conservatively scanned EVERY cycle when it was written (the mcache tiny cursors
	// in vgc_heap.caches are load-bearing roots; since cx-private #1783 only the
	// caches are scanned, vgc_scan_data_range) — i.e. tens of
	// ms added to every STW pause. Moving the maps out of the scanned segment
	// loses no rooting: the slots hold span DESCRIPTOR pointers only (bump-slab
	// memory OUTSIDE the GC arenas — vgc_shade ignores non-heap addresses).
	// Slot writes/reads keep their RELEASE/ACQUIRE atomics (vgc_span_alloc /
	// vgc_find_span); the map POINTER itself is published by the same narenas
	// RELEASE store that publishes base/size (new arenas), or was already
	// published when the arena was (existing-arena span carves).
	page_span &&VGC_Span = unsafe { nil }
	// owner is the cache index + 1 of the thread whose new spans come off this
	// arena's tail (0: none; vgc_arena_tail_take, cx-examples#403). Two threads
	// carving one arena's tail fault its pages in turn, and first touches of one
	// mapping from many threads serialize in the kernel.
	owner int
	// carve_cycle is the gc_cycle of the owner's last carve from this tail: an
	// owner holds the tail only while it carves (vgc_arena_owner_cycles).
	carve_cycle u64
	// cx-home/v#58: the arena's kind (vgc_kind_plain, vgc_kind_frames,
	// vgc_kind_small), set at the arena's carve from the request that carved
	// it and never changed: a frame arena holds requests of vgc_frame_pages or
	// more whose size recurs and nothing else — its tail and its pooled runs
	// serve such requests only (vgc_frame_request); a small arena holds the
	// requests under the rounding's floor (vgc_large_round_min) and nothing
	// else — a large request never takes its tail or a run of it, and a small
	// request takes nothing of the other kinds (decision 98 (a)); a plain
	// arena holds the rest. Only at the arena ceiling does a request take
	// another kind's tail (vgc_arena_pick), and the frames and the plain
	// requests lend each other a tail or a run before a carve
	// (vgc_span_alloc_once) — never a small one.
	kind u8
	// cx-home/v#56 lever 7: a nursery arena — a chunk of the nursery's reserved
	// range, carved by vgc_nursery_alloc's bump alone: its tail serves no other
	// request (vgc_arena_pick passes it over)
	nursery bool
}

// VGC_WorkBuf is a work buffer for the mark phase.
// Translated from Go's runtime.workbuf.
struct VGC_WorkBuf {
mut:
	nobj int
	obj  [256]usize // pointers to mark
	next &VGC_WorkBuf = unsafe { nil }
}

// VGC_Heap is the global heap.
// Translated from Go's runtime.mheap.
struct VGC_Heap {
mut:
	lock u32 // spinlock
	// Arenas (memory from OS). Dense ~32 B entries (page maps live out-of-line,
	// see VGC_Arena), so the full architectural table is ~32 KB — cheap both as
	// BSS and under the per-cycle mark_roots data-segment scan, and the
	// vgc_find_span hint-miss linear fallback strides cache-friendly entries
	// instead of 64 KB-apart base fields.
	arenas  [vgc_max_arenas]VGC_Arena
	narenas int
	// Central free lists (one per span class)
	central [136]VGC_Central
	// All spans, for iteration during GC. mmap-backed (lazily on first span_alloc),
	// lazily committed by the OS so the reservation costs ~nothing until filled. The
	// pointer is allocated ONCE and never moves, so the collector's lock-free allspans
	// walks (incl. lazy sweep outside STW) never observe a relocated/freed buffer —
	// sidestepping the realloc race that runtime doubling would introduce. Capacity is
	// load-bearing: span reuse + the sweep_gen one-cycle grace make the live span
	// count ~2x the heap-goal working set, and a VGC_NEXT_GC_MB-pinned headroom (or a
	// large marked set via the GOGC term) can push the goal far past the adaptive
	// default, so an alloc-heavy [par] workload needs far more than the old fixed
	// 262144. vgc_span_alloc fails loudly (never silently) past cap.
	allspans &&VGC_Span = unsafe { nil }
	// cx-home/v#15: one bit per allspans slot, set while that span is in use, so
	// the collector's per-cycle walks (clear, sweep, count) visit the in-use
	// descriptors only — pooled spans stay registered (their slots are kept for
	// life, cx #360) but a pi-digits heap with 10,000 registered and 1,000 in-use
	// spans no longer pays three 10,000-descriptor cache-missing walks per cycle.
	inuse_bits   &u8 = unsafe { nil }
	allspans_cap int
	nspans       int
	// Free spans (completely empty, reusable by page count)
	free_spans_lock u32
	// free spans indexed by npages (1..vgc_max_pooled_pages INCLUSIVE, 0=unused;
	// the +1 slot lets a fully-coalesced 64 MB arena — exactly 8192 pages — pool).
	// Doubly-linked per size (cx #360: the coalescer unlinks mid-list). Sized to a
	// full arena so EVERY span that fits in one arena is recyclable. The old [32]
	// bound (256 KB) silently leaked larger transients (e.g. a ~1 MB zstd dst buffer
	// in a streaming-write hot loop): swept empty, but vgc_put_free_span/_get_free_span
	// refused npages>=32, so the span was never pooled and the arena bump pointer
	// (never rewound) kept advancing → unbounded RSS. cx-private #52/#57.
	// A get miss no longer carves: it best-fit SPLITS the smallest larger pooled
	// span, and vgc_put_free_span coalesces same-arena pooled neighbors, so the
	// pool serves varied page counts instead of ratcheting the arena bump on
	// every previously-unseen npages (cx #360; the #277 field deaths were the
	// large-object flavor of that ratchet).
	free_spans [8193]&VGC_Span
	// Tail of each free_spans chain. Push/pop work at the HEAD (LIFO — reuse
	// stays cache-warm), so a chain's age grows monotonically toward the tail;
	// vgc_pool_trim walks tails via .prev and stops at the first young span,
	// which makes aged-span discovery O(work done) instead of O(chain length)
	// (a head walk burned its whole examine budget on young nodes and starved
	// the trim behind any long hot chain). Descriptor pointers only (non-arena
	// slab memory) — same rooting posture as free_spans itself.
	free_spans_tail [8193]&VGC_Span
	// Per hot chain and young gen (slot npages * vgc_pool_trim_age + gen %
	// vgc_pool_trim_age), the last span vgc_pool_push_aged filed with that gen —
	// a hint, never trusted unless it is still pooled, committed, of that size
	// and of the very gen being filed (cx-home/v#11). Descriptor pointers only.
	free_spans_aged_mark [16386]&VGC_Span
	// COLD pool: spans whose data pages the trim decommitted, segregated by size
	// like free_spans. Segregation is load-bearing: while cold spans sat in the
	// main chains, the trim's tail walk re-skipped every previously-decommitted
	// span each cycle and its examine budget starved before reaching committed
	// aged spans (measured: 81 MB of committed pool frozen behind ~2000 cold
	// skips). Membership == span.decommitted. Reuse prefers hot; a cold pop
	// recommits in vgc_span_pop_finish.
	free_spans_cold [8193]&VGC_Span
	// Pooled spans LARGER than one arena (oversized single-object arenas, npages >
	// vgc_max_pooled_pages). First-fit with split on reuse; no coalescing (an
	// oversized arena hosts exactly its one span, so it has no in-arena neighbors).
	// Short by construction, so trim/reuse walk it whole.
	free_oversized &VGC_Span = unsafe { nil }
	// Per-thread caches (cx-home/v#27): the chunk-pointer table lives in C
	// (vgc_cache_chunk / vgc_cache_chunks_ensure in vgc_platform.h), NOT here:
	// _vinit zero-inits this global AFTER builtin's HEAP consts registered the
	// main thread (the heap-init ordering quirk; main's slot is re-registered
	// at its next allocation, vgc_ensure_registered), and a table wiped in
	// between would strand main's TLS index on a nil chunk. The
	// table is not a root (vgc_os_alloc memory is outside the arenas); the
	// chunks are scanned to ncaches by vgc_mark_roots, as the fixed array was.
	ncaches      int // high-water mark of slots ever used
	live_threads u32 // atomic-ish (guarded by cache_lock): currently-registered mutators
	free_head_p1 int // reclaimed slots, threaded through VGC_Cache.next_free_p1 (index+1; 0 = none); reused before growing ncaches
	cache_lock   u32
	// GC state
	gc_phase   u32 // atomic: current GC phase
	gc_enabled u32 // atomic: 1 = GC enabled
	sweep_gen  u32 // current sweep generation
	wb_enabled u32 // atomic: write barrier enabled
	// GC metrics (translated from Go's gcController)
	heap_live   u64 // atomic: bytes of live heap objects (actual object bytes)
	heap_marked u64 // bytes marked in last cycle
	next_gc     u64 // trigger next GC at this heap size
	total_alloc u64 // atomic: total bytes allocated
	// total_alloc as the last completed collection left it — gc_heap_usage's
	// bytes_since_gc is total_alloc minus this (cx-private#1796).
	total_alloc_at_gc u64
	gc_cycle          u64 // number of completed GC cycles
	// GC work queues
	work_full  &VGC_WorkBuf = unsafe { nil }
	work_empty &VGC_WorkBuf = unsafe { nil }
	work_lock  u32
	// GC worker coordination
	gc_workers_done  u32 // atomic
	gc_nworkers      int
	gc_stop_flag     u32 // atomic: tells threads to stop for GC
	gc_stop_seq      u32 // atomic: stop-cycle generation (bumped per STW; see park_seq)
	gc_stopped_count u32 // atomic: threads stopped
	gc_target_stops  u32 // number of threads to stop
	// Sweep state
	sweep_idx  int
	sweep_done u32 // atomic
	// Default GC trigger: collect when heap doubles (GOGC=100 equivalent)
	gc_percent int // like Go's GOGC, default 100
	// Span-descriptor slab (bump allocator for VGC_Span metadata), plus the cx #360
	// descriptor recycle lists. A descriptor absorbed by pool coalescing is zeroed
	// and pushed onto span_meta_pending (STW, sweep context); at the START of the
	// next cycle vgc_span_meta_promote_pending moves pending -> span_meta_free,
	// from which vgc_new_span_desc pops before bumping the slab. The one-cycle
	// grace mirrors the sweep_gen in-flight guard: a mutator signal-frozen inside
	// vgc_free between its vgc_find_span load and its field reads must never see
	// the descriptor REDESCRIBED for different pages within its freeze window
	// (strictly more conservative than the pre-existing same-pages span_init
	// reuse, which re-purposes a pooled span's fields immediately post-resume).
	// Recycled descriptors KEEP their allspans slot (the slot holds the descriptor
	// ADDRESS, which never changes), so nspans — and with it every O(nspans) STW
	// walk — is bounded by the peak simultaneous span count instead of growing
	// monotonically (#360's pause↔headroom feedback fuel). All fields below are
	// guarded by vgc_heap.lock. Bumped under vgc_heap.lock.
	span_meta_cur     usize
	span_meta_end     usize
	span_meta_free    &VGC_Span = unsafe { nil }
	span_meta_pending &VGC_Span = unsafe { nil }
	// Pool occupancy accounting (cx #360; bytes, guarded by free_spans_lock like
	// the lists themselves): pool_bytes = pooled spans whose data pages are still
	// COMMITTED, pool_trimmed_bytes = pooled spans the trim processed onto the
	// cold lists. Feeds the GCTRACE pool=/trimmed= fields and the trim's stop
	// condition. NOTE: what the OS actually reclaims from a trimmed span is its
	// HARDWARE-page-aligned inner subrange (vgc_os_decommit) — on 16 KB-page
	// hardware a lone 8 KB span returns nothing (its inner range is empty), so
	// trimmed= slightly overstates returned bytes there; on 4 KB-page hosts the
	// two are equal.
	pool_bytes         u64
	pool_trimmed_bytes u64
}

// Global heap instance. NOTE: V emits a zero-initializing assignment for this
// global inside `_vinit()` regardless of the source initializer, so vgc_init()
// MUST run AFTER _vinit() (cmain.v) or its gc_enabled/next_gc setup is wiped.
__global vgc_heap = VGC_Heap{}
// Coarse allocator lock (-d vgc_coarse_alloc only): serializes all mutator
// malloc/free/realloc to confirm/baseline the residual allocator data race.
__global vgc_alloc_lock = u32(0)
// cx-private#1923 §2: the schedule-perturbation mode (vgc_perturb). The per-mille of
// perturbation points that yield (0 = off: a point is one load and a branch), the seed
// and its generation (a new one on every vgc_perturb_set reseeds each thread's draw),
// and how many points have yielded since start-up.
__global vgc_perturb_permille = u32(0)
__global vgc_perturb_seed = u64(0)
__global vgc_perturb_gen = u64(0)
__global vgc_perturb_count = u64(0)
// Fast bounds check for pointer validation
__global vgc_arena_lo = usize(0)
__global vgc_arena_hi = usize(0)

// cx-home/v#105: the closure region. Under -d vgc_closure_owned the closure
// runtime takes its slot pages from one reserved range and a closure's context
// is an ordinary collectable object: a word that points at a closure slot in
// [vgc_closure_lo, vgc_closure_lo + vgc_closure_len) shades the context stored
// in the slot's metadata word, one page below it (vgc_closure_ctx_of). The
// range is laid out in pairs of pages, [metadata page | executable page].
__global vgc_closure_lo = usize(0)
__global vgc_closure_len = usize(0)
__global vgc_closure_page = usize(0)
__global vgc_closure_slot = usize(0)

// vgc_closure_region is called by the closure runtime each time it carves a
// page pair from its range (the collector reads only carved pages).
pub fn vgc_closure_region(lo voidptr, len usize, page usize, slot usize) {
	vgc_closure_page = page
	vgc_closure_slot = slot
	vgc_closure_lo = usize(lo)
	C.vgc_atomic_fence()
	vgc_closure_len = len
}

// vgc_closure_pin / vgc_closure_unpin: a context whose closure was handed to C
// (cx-home/v#105 part 5) is a root until closure.release.
pub fn vgc_closure_pin(ctx voidptr) {
	vgc_pin(ctx)
}

pub fn vgc_closure_unpin(ctx voidptr) {
	vgc_unpin(ctx)
}

// vgc_closure_region_bytes answers the carved length of the closure range.
pub fn vgc_closure_region_bytes() u64 {
	return u64(vgc_closure_len)
}

// cx-home/v#106 slice P counters (closure mutex held by every writer): the
// reclaim walks made, the slots they visited, and the collections the closure
// runtime asked for (slots handed out since the last collection began).
__global vgc_closure_walks = u64(0)
__global vgc_closure_walk_slots = u64(0)
__global vgc_closure_asks = u64(0)

// vgc_closure_walk_note counts one reclaim walk over `slots` slots.
pub fn vgc_closure_walk_note(slots u64) {
	vgc_closure_walks++
	vgc_closure_walk_slots += slots
}

// vgc_closure_results answers the collections whose result
// vgc_closure_ctx_freed can read (cx-home/v#106 P1): a collection's sweep is
// eager — vgc_do_sweep runs inside the stop, before gc_cycle moves, on the
// stop-the-world and the concurrent path alike (sweep_done is 1 by then) — so
// every block a completed collection freed reads freed once gc_cycle counts it.
// No lazy sweep is left for a walk to wait on; the count is gc_cycle.
pub fn vgc_closure_results() u64 {
	return C.vgc_atomic_load_u64(&vgc_heap.gc_cycle)
}

// vgc_closure_ask (cx-home/v#106 P2; closure mutex held): the closure runtime
// has handed out its budget of slots since the last collection, so it asks for
// one — heap_live is brought to the trigger and the next allocation check
// (vgc_maybe_gc) collects; the cycle's start stores heap_live back to the marked
// bytes, so the bump does not outlive it (the hook of v-runtime/105-r3pace
// a220285a3a, counted in slots handed out instead of range growth).
pub fn vgc_closure_ask() {
	vgc_closure_asks++
	live := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
	goal := C.vgc_atomic_load_u64(&vgc_heap.next_gc)
	if live < goal {
		C.vgc_atomic_add_u64(&vgc_heap.heap_live, goal - live)
	}
}

// vgc_closure_marked answers the bytes the last collection marked —
// vgc_heap.heap_marked, read atomically (cx-home/v#106 P2m: the closure
// runtime's ask budget is paid for by the heap a collection marks).
pub fn vgc_closure_marked() u64 {
	return C.vgc_atomic_load_u64(&vgc_heap.heap_marked)
}

// vgc_closure_stats answers (collections, collections asked for by the closure
// runtime, reclaim walks, slots visited by walks) — test hooks only.
pub fn vgc_closure_stats() (u64, u64, u64, u64) {
	return vgc_heap.gc_cycle, vgc_closure_asks, vgc_closure_walks, vgc_closure_walk_slots
}

// vgc_closure_ctx_freed answers whether the collector has freed the object
// that began at ctx (cx-home/v#105 part 2): no span holds it, or its
// allocation bit is clear. A slot whose context is freed was unreachable in
// that cycle — reaching the slot shades its context — so the closure runtime
// may reuse the slot. Unsure (the address is now inside another object, a
// lazy sweep has not reached it) answers false: the slot waits.
pub fn vgc_closure_ctx_freed(ctx voidptr) bool {
	a := usize(ctx)
	if a < vgc_arena_lo || a >= vgc_arena_hi {
		return false
	}
	span := vgc_find_span(ctx)
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0
		|| span.alloc_bits == unsafe { nil } {
		return false
	}
	off := a - span.base
	if off % usize(span.elem_size) != 0 {
		return false
	}
	idx := u32(off / usize(span.elem_size))
	return idx < span.nelems && C.vgc_bitmap_get(span.alloc_bits, idx) == 0
}

// vgc_closure_ctx_word answers the first word of the object at ctx when ctx
// lies in a span in use, else 0 (cx-home/v#105 R3: the closure runtime reads a
// context's slot tag through it; a span let go is never read).
pub fn vgc_closure_ctx_word(ctx voidptr) usize {
	a := usize(ctx)
	if a < vgc_arena_lo || a >= vgc_arena_hi {
		return 0
	}
	span := vgc_find_span(ctx)
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0 {
		return 0
	}
	if a + sizeof(usize) > span.base + usize(span.elem_size) * usize(span.nelems) {
		return 0
	}
	return unsafe { *(&usize(ctx)) }
}

// vgc_closure_ctx_of answers the context of the closure slot at addr (0 when
// addr is not a slot's entry or the slot holds none). The caller has checked
// addr - vgc_closure_lo < vgc_closure_len. A metadata word that points back
// into the range is a free-list link, not a context.
@[inline]
fn vgc_closure_ctx_of(addr usize) usize {
	off := addr - vgc_closure_lo
	in_pair := off % (vgc_closure_page * 2)
	if in_pair < vgc_closure_page || (in_pair - vgc_closure_page) % vgc_closure_slot != 0 {
		return 0
	}
	ctx := unsafe { *(&usize(voidptr(addr - vgc_closure_page))) }
	if ctx - vgc_closure_lo < vgc_closure_len {
		return 0
	}
	return ctx
}
// Effective arena-count ceiling. Set by vgc_init: the DEFAULT is derived from
// physical RAM (whole 64 MB arenas, clamped to [vgc_default_min_arenas,
// vgc_max_arenas]) — the hard wall sits where further growth would be swap
// death anyway, and the #277 loud-OOM forensics fire there instead of a
// meaningless-much-later OS kill. VGC_MAX_ARENAS overrides in BOTH directions
// within [1, vgc_max_arenas] (cx #277 lower-only semantics widened by #282):
// lower it so tests can force terminal exhaustion at a small heap in well
// under a second, raise it past RAM for deliberate overcommit. ZERO until
// vgc_init runs: V's _vinit zero-initializes globals regardless of the source
// initializer (see the vgc_heap note above), and spans ARE allocated during
// _vinit, before vgc_init — vgc_span_alloc treats <=0 as "pre-init" and falls
// back to the compiled capacity.
__global vgc_max_arenas_eff = int(0)

// Spawn-argument roots. `spawn f(...)` heap-allocates a thread-argument struct
// (builtin___v_malloc), fills it, and hands it to pthread_create. Between create
// and the child reading it, that struct is reachable from NO scanned root: the
// spawning thread has dropped its local, and the child is not yet vgc-registered
// (it registers lazily on its first allocation, which happens INSIDE the spawned
// fn, after the wrapper has already dereferenced the arg). A collection in that
// window would sweep the live arg struct -> the wrapper reads freed/reused memory.
// (This is the real "bug B" thread-churn defect — not allocator slot-reuse.)
// The spawning thread registers the arg here before pthread_create; the wrapper
// releases it after the call. While registered, the collector shades it (and,
// being a scan object, its referents) every STW cycle.
//
// The root is held for the whole call (the wrapper releases it after the spawned
// fn RETURNS: the child's stack is not scanned until its first allocation, so the
// arg must stay a root while the call can still read it), so the table holds one
// entry per LIVE spawned thread. It was a fixed [1024] array, and the 1025th live
// thread's spawn spun forever in vgc_spawn_root_add waiting for a slot no thread
// would free (cx-core-code#116: a chain of 2,000 parked cx workers hung with ~9
// cores busy). It now grows: a full table is copied into one twice its size
// (vgc_os_alloc, outside the data segment like vgc_pins), the new block is
// published BEFORE the count moves past the old capacity, and the old block is
// never freed — a collector that read the old pointer under STW still reads
// valid memory (the blocks sum to under twice the largest, 8 bytes per thread).
const vgc_spawn_roots_initial = 1024

__global vgc_spawn_roots = &voidptr(unsafe { nil })
__global vgc_spawn_roots_cap = int(0)
__global vgc_nspawn_roots = int(0)
// cx-home/v#37: vgc_inflight_selftest's root for the object it keeps live
__global vgc_inflight_keep = usize(0)
__global vgc_spawn_root_lock = u32(0)

// ============================================================
// Pinner — cgo-safe explicit roots (the Go `runtime.Pinner` analog)
// ============================================================
// A live GC object reachable ONLY from non-GC memory (a libc-malloc'd / anon C
// structure the FFI boundary holds across a call — e.g. the picoev transport
// holding a per-request buffer across an async write) is INVISIBLE to vgc's precise
// root scan (globals + stacks + heap), so the collector reclaims it -> use-after-free
// (cx-private #63, the multi-reactor HTTP residual). Go's GC has the same blind spot
// and forbids it by rule ("C code must not keep a Go pointer after the call returns")
// while offering runtime.Pinner for the legitimate case. This is that primitive:
// vgc_pin(p) adds p to a set the collector SHADES as a root every cycle (so p and
// everything transitively reachable from it survive); vgc_unpin(p) drops one pin.
// The FFI shim pins for exactly the window C holds the pointer. Cheap (a set scan per
// GC), unlike conservatively scanning all of C memory (~44x HTTP slowdown, rejected).
//
// Pins are NOT deduplicated: each vgc_pin adds a slot and each vgc_unpin removes one,
// so N pins of the same object need N unpins (de-facto refcount — safe when distinct
// owners pin a shared object). Concurrency: pin/unpin take vgc_pin_lock
// (mutator-vs-mutator). The collector reads the slots LOCK-FREE under STW (frozen
// mutators): each slot is one aligned usize (no torn read), and unpin's swap-remove
// writes the moved value to its new slot BEFORE shrinking the count, so a frozen
// mid-unpin leaves every still-pinned address present in >=1 slot (at worst shaded
// twice for one cycle — harmless). Same discipline as vgc_spawn_roots.
const vgc_pin_cap = 65536 // max concurrent pins; the table (512 KB) is shaded [0, npins) each GC

// The pin table lives OUTSIDE the data segment (vgc_os_alloc'd on the first pin,
// its pages untouched until used): the collector shades exactly [0, vgc_npins)
// in vgc_mark_roots, so the conservative data-segment scan never needs to walk
// it — as a 512 KB __global it was walked every cycle (cx-home/v#15: the fixed
// per-cycle cost of a small live set was the data-segment scan, 7 MB of which
// were the collector's own tables).
__global vgc_pins = &voidptr(unsafe { nil })
__global vgc_npins = int(0)
__global vgc_pin_lock = u32(0)

// vgc_pin registers p as a root until a matching vgc_unpin. Idempotent on nil.
@[markused]
fn vgc_pin(p voidptr) {
	if p == unsafe { nil } {
		return
	}
	C.vgc_mutex_lock(&vgc_pin_lock)
	if vgc_pins == unsafe { nil } {
		vgc_pins = &voidptr(C.vgc_os_alloc(usize(sizeof(voidptr)) * usize(vgc_pin_cap)))
	}
	if vgc_npins < vgc_pin_cap {
		unsafe {
			vgc_pins[vgc_npins] = p
		}
		// Publish the slot BEFORE bumping the count: the collector reads [0,npins)
		// lock-free under STW and must never observe an uncounted/half-written slot.
		C.vgc_atomic_fence()
		vgc_npins++
	} else {
		// Full ⇒ a pin/unpin leak (cap is far above any real in-flight set). Loud,
		// never silent: an unpinned live root would reintroduce the #63 UAF.
		C.vgc_say(0x9171, u64(usize(p))) // PINNER FULL
	}
	C.vgc_mutex_unlock(&vgc_pin_lock)
}

// vgc_unpin removes ONE pin of p (the most recently added matching slot). No-op if
// p was never pinned / already fully unpinned.
@[markused]
fn vgc_unpin(p voidptr) {
	if p == unsafe { nil } {
		return
	}
	C.vgc_mutex_lock(&vgc_pin_lock)
	mut k := vgc_npins - 1
	for k >= 0 {
		if unsafe { vgc_pins[k] } == p {
			last := vgc_npins - 1
			// Move the last slot into k BEFORE shrinking npins, so the lock-free
			// collector read never loses a still-pinned address mid-unpin.
			unsafe {
				vgc_pins[k] = vgc_pins[last]
			}
			C.vgc_atomic_fence()
			vgc_npins = last
			C.vgc_mutex_unlock(&vgc_pin_lock)
			return
		}
		k--
	}
	C.vgc_mutex_unlock(&vgc_pin_lock)
}

// ============================================================
// Initialization
// ============================================================

// GC pacing knobs. VGC_NEXT_GC_MB pins the pacer headroom (MB) — see the
// adaptive-headroom block below. vgc_base_floor holds that pinned value; since
// the cx #71 adaptive pacer it has no other role (the historic use as a fixed
// 256 MB trigger floor, and the later per-thread additive ceiling on top of it,
// are both retired — see vgc_headroom_cap for why the ceiling is now small and
// flat).
__global vgc_base_floor = u64(256 * 1024 * 1024)
// VGC_GCTRACE=1 enables the per-cycle pacing trace (vgc_gctrace_line): cycle,
// marked, goal, headroom, pause, arenas, spans, the pool's hot and trimmed KB,
// the KB the sweep's defrag merged into runs (cx-home/v#14), live threads.
// VGC_GCTRACE=3 adds a line per carve (the request the pool did not serve,
// with the pool's bytes and its largest hot, cold and oversized spans) and per
// best-fit split (the request, the span it cut, the cap) — cx-home/v#58's
// reading of a batch writer. Permanent observability (GODEBUG=gctrace analog)
// — costs one integer test per cycle when off.
__global vgc_gctrace = u32(0)
// Set by an explicit gc_collect() (vgc_force_collect_release_os) and consumed
// by the next sweep's trim point: that one cycle runs the unbudgeted, age-blind
// vgc_pool_trim_all instead of the aged/budgeted vgc_pool_trim, so an explicit
// collection returns the whole free-span pool to the OS (cx #52). Atomic:
// written by a mutator, read under STW by the collector.
__global vgc_eager_trim_pending = u32(0)
// Flat ceiling for the ADAPTIVE headroom (the pinned VGC_NEXT_GC_MB path is not
// clamped by it). Deliberately small, and deliberately NOT scaled by thread
// count: every probe of the old thread-scaled ceiling (256 MB + 128 MB per
// extra mutator, and before that the multiplicative goal scaling that caused
// the #57 field OOM at a 10 GB trigger) measured as pure space burn — at a
// 4-worker allocate/discard extreme, pinned 64/128/256 MB headrooms were
// throughput-equivalent while RSS scaled with the headroom (151/288/563 MB),
// because past a few tens of MB the cycle cost is span-walk-dominated (walks
// scale WITH the headroom), so extra space stops reducing the overhead ratio.
// A loaded box or a dev (-O0) build made the old ceiling actively harmful: GC
// stayed "expensive" by measurement, so servers rode to 768 MB+ heaps for
// nothing. Big LIVE sets still get a proportional goal via the GOGC term.
__global vgc_headroom_cap = u64(64 * 1024 * 1024)
// The adaptive headroom's LIVE-SET bound (cx-home/v#12, cx-private#1892): the
// headroom may not exceed vgc_headroom_live_pct % of the marked set, never
// below vgc_headroom_min. The time band alone let a small live set ride to the
// flat cap: a parse/emit loop over a 1 MB document marks 15-20 MB and pays a
// 6-7 ms pause per cycle, more than 10 % of a 64 MB interval, so the headroom
// doubled to 64 MB and the goal (84 MB) crossed into a second 64 MB arena —
// peak 153 MB for a 20 MB live set (Python: 42 MB). At 100 % the goal is
// marked + max(headroom ≤ marked, marked × GOGC/100) = 2× the live set, Go's
// GOGC=100 goal, and RSS tracks the live set (the cx #71 intent); the band
// still shrinks the headroom below the bound when cycles are cheap. Measured
// (dev2, the same build): json-codec 1 MB peak 153 → 73 MB, 1 KB 88 → 47 MB.
// VGC_HEADROOM_LIVE_PCT overrides (decimal; 0 removes the bound).
__global vgc_headroom_live_pct = u64(100)
// The GOGC term over large pointer-free objects (https://github.com/cx-home/cx-private/issues/2052):
// a large noscan span's object costs its mark one bit and its sweep one span,
// whatever its size, so the goal grows by vgc_large_noscan_pct % of those bytes,
// not GOGC %: cx's regex-redux substitution chain (one fresh ~25-50 MB string a
// step, the last one dropped) ran 7 cycles at a 2x goal and peaked 246 MB for
// 96-120 MB marked at fasta 2.5 M. vgc_count_marked sums those bytes
// (vgc_marked_large_noscan, the walkers' vgc_walk_sum[w * 16 + 1]).
// VGC_LARGE_NOSCAN_PCT overrides (decimal; GOGC's 100 restores the old goal).
__global vgc_large_noscan_pct = u64(25)
__global vgc_marked_large_noscan = u64(0)
// Whether the per-thread floor (floor x the allocating threads, cx-home/v#16)
// is capped at 4 x the marked set (cx-private#1910): set by the overhead band
// in vgc_update_trigger — true after a cycle read cheap (< ~0.25 % overhead),
// false after one read expensive (> ~2 %). Starts capped.
__global vgc_headroom_floor_capped = true
// The bound's FLOOR: a live set smaller than this still gets this much
// headroom, so a small-live-set program is not driven to a cycle every 8 MB.
// The 8 MB vgc_headroom_min floor measured too low on dev2 (bound at 100 %,
// interleaved A/B against the flat cap, same build): http-json-echo c=128
// 92k → 71k req/s (−22 %) for 120 → 60 MB; json-codec 1 KB ×100k +14 % time
// for 89 → 36 MB; fasta 2.5M +18 % for 101 → 42 MB — every one a tiny live set
// whose per-cycle cost is the stop protocol and the root scan, not the mark,
// so halving the interval buys nothing but pauses. At 32 MB: http c=128 86-87k
// (−6 %) at 85 MB, json 1 KB at parity at 67 MB, fasta 67 MB at +10 %; the 1 MB
// json-codec loop (15-20 MB marked) is the case the bound exists for and
// lands at ~82 MB (Python 42; the flat cap 153) with parse/emit time within
// 5 % of Python on the same box. VGC_HEADROOM_LIVE_FLOOR_MB overrides (decimal;
// a value below vgc_headroom_min is raised to it).
__global vgc_headroom_live_floor = u64(32) * 1024 * 1024
// https://github.com/cx-home/cx-core-code/issues/297: under the live floor, the
// several-threads floor times the allocating threads (cx-home/v#16) is capped at
// this many times the marked set on every cycle (at least the several-threads
// floor afloor), not only while the band reads the collections as cheap
// (vgc_update_trigger). 8 is the measured trade (pbm1, x3 medians, 11-26): cx
// fannkuch-redux 11 [par 28] (~3 MB marked) 256 -> 70.5 MB peak at 1.075x the
// wall; many_workers/render.v (28 workers, ~8.7 MB marked, the cx-private#2040
// template-render shape) 312 -> 121 MB at 1.10x; 4 cost 1.18x / 1.26x, 16 bought
// only ~1.4-1.7x. VGC_HEADROOM_THREAD_LIVE_X=<n>; 0 = the band's cap alone (the
// head's pacing).
__global vgc_headroom_thread_live_x = u64(8)
// The ADAPTIVE floor (cx-home/v#14, cx-private#1886, owner default (c)): the
// bound's floor scales with the live set, clamp(2 x marked, vgc_headroom_floor_lo,
// vgc_headroom_live_floor). A program that keeps 2 MB live paces to a ~6 MB goal
// instead of 2 + 32 MB; a live set of 16 MB or more gets today's 32 MB floor,
// and one of 32 MB or more is bounded by the marked set as before. The 8 MB
// vgc_headroom_min and the minimum-progress budget follow the adaptive floor
// down. VGC_HEADROOM_ADAPTIVE_FLOOR=0 restores the fixed floor;
// VGC_HEADROOM_FLOOR_LO_MB sets the low clamp (decimal MB, default 2: cx-core-code#368 S2'',
// with the 25 % small-heap lift base, vgc_one_lift_base_pct; was 4).
__global vgc_headroom_adaptive_floor = true
__global vgc_headroom_floor_lo = u64(2) * 1024 * 1024
// The several-thread adaptive floor's scale, in percent of the marked set
// (https://github.com/cx-home/v/issues/143 S3, DESIGN-143 part 2): clamp(pct x marked,
// vgc_several_floor_lo, vgc_headroom_live_floor). It is the headroom a program with several
// allocating threads rests at while its collections are cheap, and the base the per-thread
// scaling multiplies. cx-platform-xap 58's program (two threads, 58 % and 42 % of the bytes)
// marks 0.7 to 2.8 MB: at 200 its goal is 3 x the marked set, 8.5 MB at the top, all of it
// resident at the peak; at 100 it is 2 x, where GOGC=100 holds it anyway. A marked set at the
// live floor (32 MB) or over reads the same floor at any percent of 100 or more.
// Default 100 since design-v143b's judgment of the quiet 200 / 150 / 100 table
// (https://github.com/cx-home/v/issues/143#issuecomment-8013276179): xap 58 at 40,000 acts
// within 5 MB of 1,000 on both rounds at 100 only (+3.05 / +3.59 MB; 200 read +6.80 / +4.60),
// at 1.8 x the collections and +3 % user CPU. VGC_SEVERAL_BASE_PCT=200 is the pacing as it was.
// VGC_SEVERAL_BASE_PCT=<n> overrides (a value under 1 is ignored).
__global vgc_several_base_pct = u64(100)

// vgc_several_floor_lo answers the low clamp of the several-thread adaptive floor
// clamp(vgc_several_base_pct % of marked, lo, live_floor) for a cycle that marked `marked` bytes with `threads`
// allocating threads: up to vgc_small_live_threads over a live set under the small-live
// bound (vgc_small_live) take half of vgc_headroom_floor_lo, never under the one-thread
// clamp lo1 (https://github.com/cx-home/cx-examples/issues/249); more threads keep the
// full clamp (cx-private#2040 json-codec 1 KB at k=20 read +5 % CPU per unit at half).
fn vgc_several_floor_lo(marked u64, threads int) u64 {
	if threads <= vgc_small_live_threads && vgc_small_live(marked) {
		half := vgc_headroom_floor_lo / 2
		return if half < vgc_headroom_floor_lo1 { vgc_headroom_floor_lo1 } else { half }
	}
	return vgc_headroom_floor_lo
}

// vgc_one_lift_lo answers the low clamp of a lifted one-thread pacer's bound, clamp(vgc_one_lift_pct
// x marked, lo, vgc_headroom_live_floor) (vgc_one_lift_pct doc): under the small-live bound
// (vgc_small_live, 2 MB marked) half of vgc_headroom_floor_lo, never under the one-thread clamp
// lo1, as the several-thread floor's is (vgc_several_floor_lo); a live set at or over the bound
// keeps the full clamp (https://github.com/cx-home/v/issues/94's put-docs, ~4 MB live, paces as
// before). https://github.com/cx-home/cx-examples/issues/249: with the full clamp whatever the
// live set, cx pi-digits 10,000 (interpreted, 0-1 MB marked, its collections over a tenth of its
// time) rested at 4,096 KB of headroom — 4 x its live set — and read 18.88 MB peak RSS against
// Python 3.12's 16.36 MB (bar 17.18; dev2 arm64, x3), where the 2 MB clamp read 13.20 MB at
// 0.74 s for 0.67 s. VGC_SMALL_LIVE_KB=0: the full clamp (the head's pacing).
fn vgc_one_lift_lo(marked u64) u64 {
	if vgc_small_live(marked) {
		half := vgc_headroom_floor_lo / 2
		return if half < vgc_headroom_floor_lo1 { vgc_headroom_floor_lo1 } else { half }
	}
	return vgc_headroom_floor_lo
}

// The small-live bound (https://github.com/cx-home/cx-examples/issues/249): several
// allocating threads over a live set under it (2 MB marked by the last collection) pay
// for their threads in RSS the live set never needed. cx mandelbrot n=2000 [par 4]
// keeps 0-1 MB marked: the 4 MB low clamp of the several-thread floor and the x16
// stash batch (vgc_tpool_batch_mul) read 15.6-15.9 MB peak RSS against 10.5 MB for one
// thread and Python 3.12's 13.41 MB (dev1/dev2 arm64, interpreted, md5 equal). Under
// the bound the several-thread low clamp halves (2 MB), and at most six allocating
// threads (vgc_small_live_threads) keep the one-thread batch: 13.4-13.7
// MB at the same wall (dev1 x3, the knob arms VGC_HEADROOM_FLOOR_LO_MB=2 +
// VGC_POOL_BATCH_THREADS=0; either alone read 14.8-15.2). The lock contention the batch
// answers (cx-private#2040) is a heap of several MB live; a live set at or over the bound
// keeps both as before. VGC_SMALL_LIVE_KB sets the bound (0: off, the head's pacing).
__global vgc_small_live_bound = u64(2) * 1024 * 1024
// Both halves apply to at most this many threads: the floor's half to the threads that
// allocated over the last two stops (vgc_small_live_threads_now), the batch's to the larger of
// the live mutators and the allocating threads (vgc_tpool_batch_mul): cx's
// [par 4] counts six (VGC_GCTRACE=2 'pace acct=4-5 live=2-6': the four workers, the
// interpreter thread and the runtime's), and the stash batch's lock contention grows
// with the threads (vgc_pool_batch_threads_test's eight, nine live, keep x16).
const vgc_small_live_threads = 6

// https://github.com/cx-home/cx-platform-fabric/issues/5: the threads that allocated over the last two
// stops (vgc_acct_threads, vgc_acct_threads_prev), not the live mutators — a server's parked threads
// allocate nothing, and counting them kept cx fabric-serve (under 1 MB marked, 15 live, a few
// allocating) at the full 4 MB clamp: 17 MB of peak RSS against 14 with the half clamp. The two-stop
// window keeps a thread descheduled across one stop counted. The stash batch's multiplier and its
// headroom bound keep the live count (vgc_stash_threads).
fn vgc_small_live_threads_now() int {
	return if vgc_acct_threads > vgc_acct_threads_prev { vgc_acct_threads } else { vgc_acct_threads_prev }
}

// vgc_stash_threads: the threads that may hold a stash — the larger of the live mutators and the
// threads that allocated since the last stop (vgc_tpool_batch_mul's count; the headroom bound
// divides by it, vgc_tpool_batch_cap)
fn vgc_stash_threads() int {
	lt := int(C.vgc_atomic_load_u32(&vgc_heap.live_threads))
	return if lt > vgc_acct_threads { lt } else { vgc_acct_threads }
}

@[inline]
fn vgc_small_live(marked u64) bool {
	return vgc_small_live_bound > 0 && marked < vgc_small_live_bound
}

// The big-live goal (https://github.com/cx-home/cx-examples/issues/249 binary-trees 21):
// several allocating threads, no more than the CPUs, over a live set of vgc_big_live_bytes
// or more pace the goal at marked + vgc_big_live_pct % of marked, whatever the band. Under
// [par] binary-trees holds 110-190 MB marked with six to eleven allocating threads; the
// GOGC term (100 %) and the per-thread floor (32 MB a thread, to the 3 x 64 MB cap) paced
// it at 2-2.2 x marked, and the band reads its cycles expensive (~19 ms of collector a
// ~240 ms interval), so the floor never capped: 398-407 MB peak RSS against Python 3.12's
// 270.42 MB (bar 283.9). At 40 %: 277.0 MB dev1 (wall +10 %), 277.2 MB dev2 (wall +2.5 %),
// md5 equal; 50 % read 285.1 (dev1). A live set that large leaves each thread its share of
// 40 % of it between two collections (64 MB over 160 MB marked), and the collections it
// adds are the price of the memory, not a thrash: a big live set's cycle cost grows with
// marked, its count with 1 / 0.4. One thread keeps the one-thread pacing (its rows are
// cx-home/v#14's and #94's); a live set under the bound or under 8 MB a thread keeps the
// per-thread floor (vgc_big_live_thread_bytes: cx-private#2040's json-codec), and so do more
// allocating threads than CPUs: json-codec 1 MB at k=56 (401-420 MB marked, 56 threads on 28
// CPUs) read 0.56-0.63 -> 0.88-0.91 s without the floor (Python 0.73).
// VGC_BIG_LIVE_PCT sets the percent (0: off, the head's pacing); VGC_BIG_LIVE_MB the bound.
__global vgc_big_live_pct = u64(40)
__global vgc_big_live_bytes = u64(64) * 1024 * 1024
// ... and at least this much of it a thread: cx-private#2040's json-codec 1 MB holds ~7.3 MB a
// thread (146-149 MB marked at k=20, 401-420 MB at k=56) and read 0.61 -> 1.12-1.22 s at k=20
// under 40 % (dev2, 20 threads on 28 CPUs); binary-trees' lowest [par] cycle holds 9.6 MB a thread.
const vgc_big_live_thread_bytes = u64(8) * 1024 * 1024

fn vgc_big_live_extra(extra u64, marked u64, threads int, one bool) u64 {
	if vgc_big_live_pct == 0 || one || threads <= 1 || threads > vgc_walk_ncpu
		|| marked < vgc_big_live_bytes || marked < u64(threads) * vgc_big_live_thread_bytes {
		return extra
	}
	cap := marked * vgc_big_live_pct / 100
	return if extra > cap { cap } else { extra }
}
// The low clamp of ONE allocating thread's floor, clamp(1 x marked, lo1,
// live_floor) (cx-home/v#14, vgc_update_trigger), and the first collection's
// trigger (cx-home/v#56: start-up is one thread). VGC_HEADROOM_FLOOR_LO1_MB overrides
// (decimal MB, default 1). cx-examples#297: at 2 MB a program whose live set
// is about 1 MB (json-codec 1 KB x100,000: marked 1 MB) paced to a 3 MB goal,
// three times its live set, where the one-thread rule means one; at 1 MB its
// goal is 2 MB: peak RSS 16.3 -> 15.5 MB, cycles 286 -> 316, the time
// unchanged (0.88-0.91 s). A live set of 2 MB or more (csv-aggregate: 3 MB)
// paces as before.
__global vgc_headroom_floor_lo1 = u64(256) * 1024
// One allocating thread's headroom as a percentage of the marked set: the GOGC term, the band's
// live-set cap and the floor's scale for ONE thread (cx-home/v#56, cx-private#1977 L5). At Go's
// 100 a 1.45 MB live set (json-codec 1 KB) paced to a 2.9 MB goal and its garbage up to the goal
// stood resident at every cycle: peak RSS 14.55 MB against Python's 13.84, where a reference-
// counted heap keeps none. At 50 the goal is 1.5x the live set: 13.55 MB, about twice the
// collections of a cycle that costs ~0.12 ms (parse 1 KB ~10 % slower, still above Python's
// rate). At 25 (cx-examples#296, #297) the goal is 1.25x the live set: the 1 MB document
// (marked 11 MB) paced to a 17 MB goal at 50 and its peak read 30.12 MB against Python's 28.70;
// at 25 the goal is 14 MB and the peak 27.6-27.8 MB, 314 cycles of ~0.2 ms for 176 (wall 0.67-0.69 s
// for 0.62-0.64; Python 1.02 s). Several allocating threads keep GOGC=100. VGC_ONE_THREAD_PCT
// overrides (100 restores Go's pacing); the floor below follows it (VGC_HEADROOM_FLOOR_LO1_KB,
// default 256). vgc_one_thread_term applies it. The 2 MB grace that held the term at half of a
// small marked set (ae2bce141: a 1.45 MB live set kept ~300 cycles for 0.36 MB it did not need) is
// gone (cx-home/v#56): csv-aggregate 100 MB, one row live at a time over a 1-2 MB marked set, paced
// its garbage to 0.5-1.2 MB and read 14.34 MB of peak RSS against Python 3.12's 14.11 — the quarter
// is the term at every small size, its floor vgc_headroom_floor_lo1.
__global vgc_one_thread_pct = u64(25)
// https://github.com/cx-home/v/issues/94: ONE allocating thread whose collections cost over the
// band's grow line (a tenth of the mutator interval, vgc_update_trigger) at vgc_one_lift_after
// readings in a row leaves the quarter: the band's doubling may then carry its headroom up to Go's
// GOGC=100 term, clamp(1 x marked, vgc_headroom_floor_lo, vgc_headroom_live_floor) — the one-thread
// goal cx-home/v#14 / cx-private#1886 set before the quarter (cx-home/v#56) — not the fixed 32 MB
// floor nor 2 x marked, whose carve over a small live set v#14 exists to prevent
// (vgc_headroom_live_test holds the band up and reads both: 2 MB live <= 14 MB carved, one thread
// over 8 MB live <= 2.5x) — and a reading under the shrink line (a fiftieth) ends the lift. The quarter's term and its
// floor are both the term, so the band had no room: cx's put-docs (cx-core-data 0ab46d60, ~4 MB
// live, its collections ~20-25 % of its time) paced 375-478 collections at 1-2 MB of headroom
// against 70-81 with the fixed floor, and spent 20-25 % more user CPU; which runs escaped the
// quarter through a worker's stop decided the shape's cost, so the cheaper commit read 7-10 %
// slower than its parent. A mutator whose collections are cheap (json-codec 1 KB: ~0.12-0.2 ms
// a cycle every few ms, under a tenth) keeps the quarter and its peak. The lift reads only the
// collector's CPU clock (cx-home/v#42): a wall-time reading (VGC_PACER_WALL=1, a platform without a
// thread CPU clock) counts the box's contention, and memory is not spent on load the program did
// not make — so the band held up by a stalled collector on the wall clock (vgc_headroom_live_test's
// v#14 / v#56 cases) keeps the quarter as before. VGC_ONE_THREAD_LIFT=0
// restores the head's pacing (vgc_one_thread_cost_test reads both).
__global vgc_one_thread_lift = true
// cx-examples#249: true = the lift applies whatever the live count (the head); false = not for
// eight or more live mutators none of which a stop counted (vgc_one_lift_applies). VGC_ONE_LIFT_MANY.
__global vgc_one_lift_many = false
// https://github.com/cx-home/v/issues/136: many FAST threads. The cx-examples#249 rules (the
// slow-thread flush, no lift for eight or more live threads none of which a stop counted, every
// class on its shared span) are for threads that allocate slowly. Eight or more threads that
// allocate fast under the 256 KB one-thread headroom get ~9 KB each between two stops, so no
// stop counts one (64 KB), the headroom is never raised, and every allocation takes one shared
// span's lock: cx sql-roundtrips at 28 [par] workers ran 2,900 ms for 170 ms in 12 of 27 runs
// (2,714 collections, all at 256 KB; pbm1 dv136a/e1/status.txt).
// What tells the two apart (dev2, 28 workers, probe 0caecda13a, STREAMS state/measure/dv136c):
//   - the objects the threads together carve from the shared spans a millisecond of mutator
//     time: mandelbrot 16000 561-586 (median), 1,220-1,302 (99th percentile), 2,000 or more at
//     1 of 4,021 collections; the stalled runs 3,031-3,477 (median), 2,000 or more at 97-99 %
//     of their collections (sql-roundtrips and the test's fixture alike). The lock's waits do
//     not tell them apart (9 % of mandelbrot's carves, 11-14 % of the stalled runs');
//   - expensive collections in a row (the lift's reading, vgc_one_lift_reading): mandelbrot 5
//     at most (a map's start; 7 among any twelve), stalled sql-roundtrips 600 and more; the
//     fixture's stall on 28 cores reads none (the lock stretches the interval: 0.23 ms of cost
//     against 4 ms), so this reading alone does not find it.
// The state: at the unforced collections with eight or more live mutators and at most one
// counted, vgc_many_fast_min (4) of the last twelve read vgc_many_fast_rate_ms (2,000) shared
// objects a millisecond or more (and vgc_many_fast_least, 1,024, at least), or vgc_many_fast_run
// (12: three times mandelbrot's longest, 5 at load 35-44 on the fix) in a row read expensive. In it the one-thread lift applies (vgc_update_trigger) and no
// class is held on its shared span (vgc_cold_alloc); it ends after vgc_many_fast_quiet (4) cheap
// collections in a row, or with fewer than eight live. The slow-thread flush stays: the pacer
// keeps seeing every thread's bytes. The count of allocating threads is not touched.
// VGC_MANY_FAST_MIN=0 = the head; VGC_MANY_FAST_RATE / VGC_MANY_FAST_RUN set the two lines
// (0: that reading is not taken).
__global vgc_many_fast_min = int(4)
__global vgc_many_fast_rate_ms = u64(2000)
__global vgc_many_fast_least = u64(1024)
__global vgc_many_fast_run = int(12)
__global vgc_many_fast_quiet = int(4)
__global vgc_many_fast_hist = u32(0)
__global vgc_many_fast_exp_run = int(0)
__global vgc_many_fast_cheap_run = int(0)
__global vgc_many_fast = false
__global vgc_many_fast_entered = u64(0)
__global vgc_many_fast_max = int(0)
__global vgc_many_fast_max_run = int(0)
// RULING (OPERATOR) 94-CARVE (b), 07:45 ET 11-27 (https://github.com/cx-home/v/issues/94): the
// bounded carve allowance for an expensive one-thread program. A lifted one-thread pacer (above:
// two readings in a row over the band's tenth) may pace up to vgc_one_lift_pct % of its marked
// set, clamp(pct x marked, vgc_one_lift_lo, vgc_headroom_live_floor) — the low clamp is
// vgc_headroom_floor_lo, half of it under the small-live bound (vgc_one_lift_lo) — GOGC=200 by default,
// where the lift's GOGC=100 term left cx's put-docs (~4 MB live) at a 4 MB headroom and 3-7 % more
// user CPU than VGC_HEADROOM_ADAPTIVE_FLOOR=0 (its 8-32 MB). The band still reaches it only by
// doubling on readings over a tenth, and a reading under a fiftieth ends the lift; a cheap program
// keeps the quarter and a heap over the live floor keeps Go's pacing. The bound is pinned by
// vgc_one_thread_cost_test (d)/(e) and vgc_headroom_live_test (one costly thread over 8 MB live
// <= 3.3x). The further question (a rule without a fixed allowance) is the Backlog issue
// https://github.com/cx-home/v/issues/95. VGC_ONE_LIFT_PCT=<n> (100: the lift before the ruling).
__global vgc_one_lift_pct = u64(200)
// RULING (DISPATCHER, DECIDE-1) 08:12 ET 12-08 (1), https://github.com/cx-home/cx-core-code/issues/368
// C2: the lift is 100 % of marked while marked is under vgc_one_lift_ramp_lo (32 MB), rising
// linearly to vgc_one_lift_pct (200 %) at vgc_one_lift_ramp_hi (64 MB); above it nothing changes,
// so 94-CARVE (b) is amended only below 64 MB. A connector walk (~14 MB marked) rested at 2 x
// marked = 28 MB of headroom: 68 MB peak against Python's 37-45 MB on the same row; at 100 % it
// reads ~14 MB less (pcore368-w1's curve, issuecomment-7517447697). VGC_ONE_LIFT_PCT=<n> set in the
// environment keeps the flat n % at every marked size (vgc_one_lift_flat: the A/B arm).
__global vgc_one_lift_flat = false
// RULING (DISPATCHER, DECIDE-1) 14:45 ET 12-08 (1), cx-core-code#368 / #392: the ramp's base under
// vgc_one_lift_ramp_lo is 50 % of marked, before an epoch as after one (vgc_one_lift_quiet_pct):
// with K1 (#392) the 50 % base puts the walker rows at Python's peak — kit 40.1 MB, trunk 42.3 MB
// against Python's 41.3-41.9 (pcore368-w3, one binary x3, issuecomment-7528669440); 100 % read
// trunk's pre-epoch peak 44.5. VGC_ONE_LIFT_BASE_PCT=<n> (100: the base before the ruling).
// cx-core-code#368 S2'' (design-core368d, issuecomment-7542840741): 25 % (was 50), with the
// quiet base and a 2 MB low headroom clamp (vgc_headroom_floor_lo) — on today's kit (connector
// 32573c1) the a-std walk by name reads walker 35.31 / default 35.89 MB against Python's 36.44 at
// 1.08x / 1.06x instructions (pbm1 x5); the ramp still climbs to 200 % at 64 MB marked.
__global vgc_one_lift_base_pct = u64(25)
const vgc_one_lift_ramp_lo = u64(32) << 20
const vgc_one_lift_ramp_hi = u64(64) << 20

// vgc_one_lift_pct_at answers the lift's percent of MARKED (vgc_one_lift_pct's ramp, above).
@[inline]
fn vgc_one_lift_pct_at(marked u64) u64 {
	if vgc_one_lift_flat || vgc_one_lift_pct <= 100 || marked >= vgc_one_lift_ramp_hi {
		return vgc_one_lift_pct
	}
	// cx-core-code#368 P7 (C5): under a load-quiet epoch the ramp starts at vgc_one_lift_quiet_pct
	// (cx-core-code#392 K3: or a survivor epoch that promoted); before one at vgc_one_lift_base_pct
	mut base := if vgc_one_lift_base_pct < vgc_one_lift_pct {
		vgc_one_lift_base_pct
	} else {
		vgc_one_lift_pct
	}
	if (vgc_quiet_epochs_n > 0 || vgc_survivor_last_kb > 0)
		&& vgc_one_lift_quiet_pct < vgc_one_lift_pct {
		base = vgc_one_lift_quiet_pct
	}
	if marked <= vgc_one_lift_ramp_lo {
		return base
	}
	return base + (vgc_one_lift_pct - base) * (marked - vgc_one_lift_ramp_lo) / (vgc_one_lift_ramp_hi - vgc_one_lift_ramp_lo)
}

// https://github.com/cx-home/cx-core-code/issues/368 P7 (C5), the LOAD-QUIET epoch. An embedder notes
// each long-lived object it builds after its start-up epoch (cx: a forced module def) with
// vgc_note_long_lived. Once the count has risen by vgc_quiet_epoch_min since the last epoch and has
// not moved for vgc_quiet_epoch_cycles collections, the collector takes a vgc_set_permanent epoch at
// that cycle's mark termination (the world stopped, so no allocation races the snapshot) and the
// next stop promotes: the noted objects stop being traced every cycle. At most vgc_quiet_epoch_max
// a process (VGC_QUIET_EPOCH=<n>, 0: none). What the epoch costs: the program's own data live at
// that termination is kept for good, one live set, once (the snapshot and the sweep's candidate
// clearing are vgc_set_permanent's, cx-home/v#15).
__global vgc_ll_count = u64(0)
__global vgc_ll_seen = u64(0)
__global vgc_ll_at_epoch = u64(0)
__global vgc_ll_still = u32(0)
__global vgc_quiet_epochs_n = u32(0)
__global vgc_quiet_epoch_max = u32(2)
__global vgc_quiet_epoch_min = u64(64)
// 2, not 8: a-std's peak is set by the goal the load reaches before the epoch (trunk by path:
// 25 MB by gc 14, the 8-cycle epoch at gc 17); 2 still cycles read trunk walker 47.6 -> 46.0 MB,
// default 55.0 -> 52.4, kit 44.1 -> 43.8 / 51.3 -> 50.5, instructions within noise (x3, dev2,
// measure/pcore368-w2/p7C-c.txt)
__global vgc_quiet_epoch_cycles = u32(2)
// under a load-quiet epoch a collection traces little more than the program's own data, so the
// small-heap lift is vgc_one_lift_quiet_pct of marked under the ramp (VGC_ONE_LIFT_QUIET_PCT=<n>);
// 25, as the base before the epoch (cx-core-code#368 S2'', vgc_one_lift_base_pct; was 50, 75)
__global vgc_one_lift_quiet_pct = u64(25)

// vgc_note_long_lived counts one long-lived object built after the start-up epoch (see above).
@[markused]
pub fn vgc_note_long_lived() {
	C.vgc_atomic_add_u64(&vgc_ll_count, 1)
}

// vgc_quiet_epochs answers the load-quiet epochs taken so far.
pub fn vgc_quiet_epochs() u32 {
	return vgc_quiet_epochs_n
}

// vgc_quiet_epoch_due is the load-quiet epoch's rule, read once a collection at its mark
// termination (the world stopped): the noted count has risen by vgc_quiet_epoch_min since the last
// epoch and stood still for vgc_quiet_epoch_cycles collections, no epoch is pending, and the
// process has epochs left.
fn vgc_quiet_epoch_due() bool {
	// a survivor epoch that promoted takes one of the vgc_quiet_epoch_max (cx-core-code#392 K3)
	if vgc_quiet_epochs_n + vgc_survivor_taken() >= vgc_quiet_epoch_max || vgc_perm_mode == 0
		|| vgc_perm_request {
		return false
	}
	n := C.vgc_atomic_load_u64(&vgc_ll_count)
	if n != vgc_ll_seen {
		vgc_ll_seen = n
		vgc_ll_still = 0
		return false
	}
	if n - vgc_ll_at_epoch < vgc_quiet_epoch_min {
		return false
	}
	vgc_ll_still++
	if vgc_ll_still < vgc_quiet_epoch_cycles {
		return false
	}
	vgc_ll_at_epoch = n
	vgc_ll_still = 0
	vgc_quiet_epochs_n++
	return true
}

// https://github.com/cx-home/cx-core-code/issues/392 K3, the SURVIVOR epoch. After the start-up
// epoch a small heap can hold a stable set born after it (the kit walker row: ~1.8 MB of the
// 1.96 MB its drain traces every collection, the same with in-flight page data four times larger):
// no noted count moves for it, so no quiet epoch takes it. When the non-permanent marked bytes
// (the previous full's marked - the permanent set) have stood within 10 % for
// vgc_survivor_window (16) fulls, at least vgc_survivor_min (1 MB), with marked under
// vgc_survivor_max_marked (32 MB), the collector takes the epoch's snapshot at a full's mark
// termination (the world stopped, as the quiet epoch) and decides vgc_survivor_delay (16)
// collections LATER, at a full's mark termination: a candidate that died in between has left the
// epoch (the sweep clears a swept candidate's bit, vgc_free a freed one's), so the candidates
// still marked lived 16 collections; when their bytes are at most a quarter of the permanent
// set's, the next stop promotes them (vgc_perm_request: the promotion cycle, stop-the-world, its
// full mark traces every pointer the promoted objects hold), otherwise the snapshot is dropped.
// At most vgc_survivor_epoch_max (1) a process, and it is one of the quiet epochs: RULING
// (DISPATCHER, DECIDE-1) 14:21 ET 12-08 accepted it as the second of the two a process
// (vgc_quiet_epoch_max, VGC_QUIET_EPOCH=<n>; a snapshot is taken only while one is left, and one
// that promoted counts against the cap; a dropped snapshot takes none). One that promoted counts for the quiet lift (vgc_one_lift_pct_at). A vgc_set_permanent
// call or a quiet epoch inside the window replaces the snapshot and ends the window (their epoch
// promotes at the next stop, as before). VGC_SURVIVOR_EPOCH=0: none. The window's values are
// byte counts in static storage, never in a collector frame.
__global vgc_survivor_on = 1
__global vgc_survivor_epochs_n = u32(0)
__global vgc_survivor_epoch_max = u32(1)
__global vgc_survivor_at = u64(0)
__global vgc_survivor_np = [16]u64{}
__global vgc_survivor_np_n = u32(0)
__global vgc_survivor_np_i = u32(0)
__global vgc_survivor_last_kb = u64(0)
const vgc_survivor_window = u32(16)
const vgc_survivor_delay = u64(16)
const vgc_survivor_min = u64(1) << 20
const vgc_survivor_max_marked = u64(32) << 20

// vgc_survivor_epochs answers the survivor epochs taken (a snapshot taken counts); 
// vgc_survivor_promoted_kb the bytes the last decision promoted (0: dropped or none yet).
pub fn vgc_survivor_epochs() u32 {
	return vgc_survivor_epochs_n
}

pub fn vgc_survivor_promoted_kb() u64 {
	return vgc_survivor_last_kb
}

// vgc_survivor_taken: 1 once a survivor epoch has promoted (it is then one of the quiet epochs)
@[inline]
fn vgc_survivor_taken() u32 {
	return if vgc_survivor_last_kb > 0 { u32(1) } else { u32(0) }
}

// vgc_survivor_due (a full's mark termination, the world stopped): the snapshot's rule above
fn vgc_survivor_due() bool {
	if vgc_survivor_on == 0 || vgc_survivor_epochs_n >= vgc_survivor_epoch_max
		|| vgc_quiet_epochs_n + vgc_survivor_taken() >= vgc_quiet_epoch_max || vgc_perm_mode == 0 || vgc_perm_on == 0 || vgc_perm_request || vgc_perm_epoch
		|| vgc_survivor_at != 0 {
		return false
	}
	marked := vgc_full_marked
	if marked == 0 || marked >= vgc_survivor_max_marked {
		vgc_survivor_np_n = 0
		return false
	}
	np := if marked > vgc_perm_bytes { marked - vgc_perm_bytes } else { u64(0) }
	vgc_survivor_np[vgc_survivor_np_i] = np
	vgc_survivor_np_i = (vgc_survivor_np_i + 1) % vgc_survivor_window
	if vgc_survivor_np_n < vgc_survivor_window {
		vgc_survivor_np_n++
		return false
	}
	mut lo := u64(1) << 62
	mut hi := u64(0)
	for k in 0 .. int(vgc_survivor_window) {
		v := vgc_survivor_np[k]
		if v < lo {
			lo = v
		}
		if v > hi {
			hi = v
		}
	}
	// (and the set could pass the decision's budget: a snapshot that cannot spends the slot)
	if lo < vgc_survivor_min || hi * 10 > lo * 11 || lo > vgc_perm_bytes / 4 {
		return false
	}
	vgc_survivor_np_n = 0
	return true
}

// vgc_test_one_lift_pct_at answers the one-thread lift at `marked` (test only).
pub fn vgc_test_one_lift_pct_at(marked u64) u64 {
	return vgc_one_lift_pct_at(marked)
}
__global vgc_one_lift_after = int(2)
__global vgc_one_lift_runs = int(0)
__global vgc_one_lifted = false
// https://github.com/cx-home/cx-private/issues/2040: past the core count the flat cap
// (vgc_headroom_cap x ceil(threads / 4), at most x4: cx-home/v#16) scales with the allocating
// threads per core, x ceil(4 x threads / cores) (vgc_flat_cap_mult). Every stop holds all the
// allocating mutators, so with more of them than cores the cycle rate per thread climbs while
// the cap stays flat and the stops dominate: cx's json-codec 1 MB at [par 56] on dev2 (28
// cores, x4 = 256 MB) spent 842-932 ms of stop-the-world pause in a 1.23-1.28 s wall (Python
// 3.12 Pool(56): 0.763 s at a 591-2,276 MB peak); at 384 MB of headroom 0.70 s / 1,019 MB, at
// 512 (x8) 0.66 s / 1,264 MB. At and under the core count the x4 stays (k=28: ~490 MB peak
// against Python's 519-1,228). VGC_HEADROOM_OVERSUB=0 keeps the x4 at any thread count.
__global vgc_headroom_oversub = true
// https://github.com/cx-home/cx-private/issues/2040: past the core count (four cores or more) an
// expensive cycle takes the headroom straight to the cycle's ceiling (vgc_climb_jumps, after every
// live and per-thread cap) instead of doubling it from the 8 MB floor. Each doubling step is a stop
// of every allocating thread, and with more of them than cores the climb was a third of the stops:
// json-codec 1 MB [par 56] on dev2 climbed 8 -> 256/512 MB while the live set grew 1 -> 380 MB (14
// cycles, 587 ms of pause in 1.04-1.12 s; Python 3.12 Pool(56) 0.78 s); pinned at 384 MB, 9 cycles
// and 0.70 s. A cheap reading still halves it. VGC_HEADROOM_CLIMB=0 keeps the doubling.
__global vgc_headroom_climb = true
// https://github.com/cx-home/v/issues/101: the jump is for allocating threads that QUEUE for a
// core — past the core count each stop holds threads that were running or waiting to run, so the
// doubling's stops are the wall. Threads past the core count that are asleep (64 writers on one
// journal, each waiting on a device flush: 1-3 cores' worth of CPU on 28) are not that: one burst
// on one of them (two collections 12 ms apart, a 5 ms pause) read expensive and took the headroom
// 8 -> 86 MB over a 10 MB marked set, the 64 threads carved into it (arenas 21 -> 65, the free
// pool 24 -> 139-177 MB) and peak RSS went 89-118 -> 128-229 MB; the doubling answers that
// reading with 16 MB. So the jump also asks that the PROGRAM kept at least a quarter of the cores
// busy over the mutator interval the reading covers: the process's CPU time between the cycle
// before's end and this cycle's start (vgc_gc_proc_cpu_t0 - vgc_gc_proc_cpu_end) against a
// quarter of the interval x the cores. A quarter, not all of them: the workers of the #2040 shape
// are still starting when their first expensive reading comes, and a box other programs keep
// half busy gives this one half (many_workers/render.v at 56 workers, dev2 at load 17: at a
// half the jump came two doublings late). Where the process clock is not read (0) the jump
// stands as before. VGC_CLIMB_BUSY=0: threads past the core count alone, as the head.
__global vgc_climb_busy = true
// https://github.com/cx-home/cx-private/issues/2037 (DESIGN-2037 M3): an expensive reading while
// the allocating threads were BLOCKED most of the mutator interval reads CHEAP: the per-thread
// floor's cap (vgc_headroom_floor_capped, cx-private#1910) holds and the headroom halves, whatever
// the band read. Blocked: the process's CPU time over the interval (vgc_gc_proc_cpu_t0 -
// vgc_gc_proc_cpu_end, as vgc_climb_busy) under a quarter of a core per allocating thread — the
// larger of vgc_scale_threads' count and the threads over 64 KB at this stop (vgc_acct_threads),
// two or more. The stop at the writers' start reads 64 threads over 64 KB where the stamp has
// 21 of them; a server's few threads over 64 KB (2-7 of 87) leave its count as it was. cx's W2 row holds 64 writers that each wait on their commit ~90 % of the wall: every
// stop finds them asleep (1-3 cores' worth of CPU on 28), the cycle's CPU against the short
// interval reads expensive, the headroom doubled and the cap lifted to the per-thread floor x 64
// under the flat cap's x10 — 2-4x a 90-186 MB marked set (footprint 1,315 MB; 688 MB with
// VGC_HEADROOM_PER_THREAD=0, same ops). A larger interval saves nothing there: the mutators were
// not running, so a stop costs them no work — the collector's cost against them is the cheap
// band's. Set aside (hr and the cap standing) was not enough: the one reading at the writers'
// start (the stamp counts 20 of 64, the spawn ~6 cores busy) doubled hr 64 -> 128 MB over a
// 76 MB marked set, and no later reading ever halved it back (vgc_pace_blocked_mutators_test,
// dev2 12-02: 3 of 6 runs); read cheap on the expensive band alone, the start's two readings (the
// stamp's 21 threads, ~6 cores busy) took it to 256 MB, where the band reads neither and it stood. A server that runs its allocating threads
// (cx-private#1910's http-json-echo k=8: ~8 cores' worth over ~10 threads) and the #2040 batch
// (28 busy workers) still read it. Where the process clock is not read (0) the reading stands.
// VGC_PACE_BLOCKED=0: the head (vgc_pace_blocked_mutators_test.v).
__global vgc_pace_blocked = true
__global vgc_pace_blocked_count = u64(0)
__global vgc_gc_proc_cpu_t0 = u64(0)
__global vgc_gc_proc_cpu_end = u64(0)
// https://github.com/cx-home/cx-private/issues/2040: a stop that holds more mutators than the free
// CPUs keeps its markers through the mark back-off (vgc_mark_plan_count). VGC_MARK_HELD_FULL=0: the
// back-off's target caps it, as before.
__global vgc_mark_held_full = true

// vgc_one_thread_small says whether one allocating thread's percentage paces this cycle: while the
// marked set is under the live floor (vgc_headroom_live_floor, 32 MB). The 50 % term exists for the
// small heap whose garbage up to the goal is resident at the peak (json-codec 1 KB, 1 MB: 1-8 MB
// marked). A heap past the floor keeps Go's pacing: at 100 MB marked the 50 % goal doubled the
// cycles, cost 20 % of the wall and carved a third arena (cx --from=json --to=json on 300k records:
// 2 arenas at GOGC 100, 3 at 50 %), where the arena count is the gate's row (cx-private#1884).
fn vgc_one_thread_small(marked u64) bool {
	return marked < vgc_headroom_live_floor
}

// vgc_one_thread_term is one allocating thread's term in bytes for a marked set under the live
// floor: vgc_one_thread_pct of the marked set, never under vgc_headroom_floor_lo1. The GOGC term,
// the band's live-set cap and the adaptive floor all use it.
fn vgc_one_thread_term(marked u64) u64 {
	mut t := marked * vgc_one_thread_pct / 100
	if t < vgc_headroom_floor_lo1 {
		t = vgc_headroom_floor_lo1
	}
	return t
}

// Parallel mark (cx-home/v#16). The mark phase is the pause: with the
// collector's fixed per-cycle costs gone (v#15) a cycle costs ~0.3 ms per MB
// marked on one thread, and under eight allocating threads a 10 ms mark every
// few ms of mutator time left 60 % of the wall clock stopped. A pool of
// vgc_mark_workers_cfg - 1 persistent, never-registered marker threads drains
// the grey set with the collector; each marker owns a local work buffer and
// trades full/empty buffers through the locked global lists, mark bits are set
// atomically while more than one marker runs, and the pool engages only when
// the previous cycle's mark phase cost at least vgc_mark_par_min_ns (a small
// live set keeps the one-thread path and never wakes a worker). The pool
// threads are created before the world stops (pthread_create under STW could
// wait on a libc lock a stopped mutator holds), hold no mutator roots, allocate
// nothing from the heap, and never register, so suspension never targets them.
// VGC_MARK_WORKERS (count; 0 or 1 = one marker; default min(ncpu, 8)) and
// VGC_MARK_PAR_MIN_US (default 5000, cx-core-code#368 C2; 1000 before) override.
const vgc_max_markers = 32
// VGC_MARK_WORKERS unset: a stop that holds more mutators than the configured
// markers may field one marker per held mutator's CPU (vgc_mark_wide_total).
// VGC_MARK_WIDE=0 keeps the configured count.
__global vgc_mark_wide = true
__global vgc_mark_workers_env = false

__global vgc_mark_workers_cfg = int(-1)
// -1 = decide at init
// RULING (DISPATCHER, DECIDE-1) 08:12 ET 12-08 (1), cx-core-code#368 C2: 5,000 us, not 1,000 — a
// 14 MB heap marks in 1.3-2.0 ms, just over the old line, so each collection woke four markers
// for 2 ms of work (design-core368a: with one marker the 100 % lift costs no measurable CPU)
__global vgc_mark_par_min_ns = u64(5000) * 1000
// cx-home/v#55: the last one-marker mark's CPU time (vgc_mark_work_from_cpu)
__global vgc_mark_last_cpu_ns = u64(0)
// cx-private#1910: the concurrent cycle's selection (vgc_gc_start). VGC_CM: 0 =
// the stop-the-world cycle always, 1 = the concurrent cycle always, 2 (default)
// = concurrent when the last mark's work reached VGC_CM_MIN_US (default 1000
// us, the marker pool's own threshold).
__global vgc_cm_mode = int(2)
__global vgc_cm_min_ns = u64(1000) * 1000
// The selection's feedback (cx-private#1910): a concurrent cycle whose two
// stops together took at least half as long as the last stop-the-world
// cycle's pause lost (its termination re-scan of every span the mutators dirtied
// outweighed the mark it moved out of the stop: stw_scaling T=16, sixteen hot
// allocators, stops 15.7 ms against a 5 ms STW cycle), so the next
// vgc_cm_backoff cycles are stop-the-world and the concurrent cycle is probed
// again after them; a probe that loses doubles the backoff (8 .. 64), one
// that wins resets it. VGC_CM=1 ignores the feedback.
__global vgc_stw_last_pause_ns = u64(0)
// https://github.com/cx-home/v/issues/119: the marked set (bytes) of the stop-the-world full
// whose pause vgc_stw_last_pause_ns holds, written beside it by a stop-the-world full only (not
// a minor). A concurrent cycle over a larger marked set is judged against that pause bounded
// by what the cycle measured for itself (vgc_cm_ref_ns): in a growing heap the only
// stop-the-world full may be the program's first collection at ~1 MB, and a 38 MB concurrent
// cycle's 1 ms of stops 'lost' to its 1.6 ms pause, sending the next full stop-the-world over
// the whole heap (45 ms at 47 MB on pbm1, 93 ms at 54 MB on ardec-dev3).
__global vgc_stw_last_marked = u64(0)
__global vgc_cm_backoff = int(0)
__global vgc_cm_backoff_len = int(8)
// https://github.com/cx-home/v/issues/141 S2: the concurrent cycle's middle, stop 2 and sweep
// run on the collector's driver thread (vgc_cm_bg_main), not on the allocating thread that
// won the phase CAS. That thread ran the whole middle (vgc_cm_drain joins the marker pool and
// waits) — 6-15 ms at 80-120 MB marked on pbm1 for a thread whose own work is ~2 ms
// (cx-platform-store#222: 17 of the 21 commits over 8.6 ms in its r3 read). The driver is no
// mutator (never registered, holds no roots, allocates nothing from the heap, as a pool
// thread): its stop 2 parks the thread that triggered the cycle like any other.
// Opt-in (S2f): VGC_CM_BG=1 or gc_set_cm_bg(true). Off (the default, VGC_CM_BG=0), the
// triggering thread runs the whole cycle, as before: the collector's one-thread heuristics
// read the stop's own thread as the allocating one (the trigger's unseen bytes,
// vgc_acct_large_pub_test; the one-hot pool's pacing, vgc_one_hot_pool_test; the born
// bound's middles, vgc_cm_born_test — pbm1 ds222d/s4), and their rows are read before the
// default moves.
__global vgc_cm_bg_on = int(0)
// 0 not started, 1 the driver runs (waits on vgc_cm_bg_go), 2 could not start (inline from then on)
__global vgc_cm_bg_state = u32(0)
__global vgc_cm_bg_go = u32(0) // the generation the driver waits on, one a handed cycle
__global vgc_cm_bg_busy = u32(0) // 1 from the hand-off until the driver's cycle ends
__global vgc_cm_bg_cpu_carry = u64(0) // the triggering thread's CPU in the plan and stop 1
__global vgc_cm_bg_cycles = u64(0) // cycles the driver ran (vgc_cm_bg_probe)
// https://github.com/cx-home/v/issues/141 S2b: a grow gate whose last full mark took
// vgc_cm_bg_gate_ns or more (VGC_CM_BG_GATE_US, default 2000) pulls the trigger instead of
// forcing an inline collection; vgc_cm_gate_bg_n counts them
__global vgc_cm_bg_gate_ns = u64(2000) * 1000
__global vgc_cm_gate_bg_n = u64(0)
// https://github.com/cx-home/v/issues/141 S2d: the thread that handed the cycle to the driver
// (its cache index, -1 none) and how long the driver's stop 2 waits for it to park
// (VGC_CM_BG_PARK_US, default 1000)
__global vgc_cm_bg_trig = int(-1)
__global vgc_cm_bg_park_ns = u64(1000) * 1000
__global vgc_cm_t_resume1 = u64(0) // stop 1's resume (the middle's start)
// cx-private#1910 cut 1: the concurrent middle's births. Every object the
// alloc-black hook marks during the middle is counted (vgc_cm_born_add: a
// thread-private born_delta, flushed into vgc_cm_born every 256 KB); at
// termination the pacer takes marked - born as the live set (the births are
// floating garbage this cycle could not judge, not growth to double the goal
// on: stw_scaling T=16 read 152-392 MB marked against 82 live, json-codec 24
// against 19) while heap_live keeps the whole marked set (the births count as
// allocation since). The middle is also bounded: once the births reach
// vgc_cm_born_bound (VGC_CM_BORN_PCT of the last live set, default 25, at
// least 4 MB; 0 = unbounded) vgc_cm_cut goes up and every allocating mutator
// waits at its pacer poll until the middle ends (vgc_cm_throttle) — a probe
// costs at most that much floating garbage, and the markers finish the mark.
__global vgc_cm_born = u64(0)
__global vgc_cm_born_bound = u64(0)
__global vgc_cm_born_pct = u64(25)
__global vgc_cm_cut = u32(0)
__global vgc_cm_born_last = u64(0)
__global vgc_cm_cut_last = false
// cx-home/v#15 lever 2: the permanent generation (vgc_concurrent only: it
// rests on the codegen write barrier). VGC_PERM: 0 = off, 1 (default) = the
// live set of the promotion cycle — the first stop-the-world cycle after
// vgc_set_permanent, or VGC_PERM_CYCLE=N's N-th cycle when that is set — is
// promoted. There is no automatic promotion by default (VGC_PERM_CYCLE
// unset or 0): a permanent object is never swept, so whatever the program
// happened to hold at an arbitrary first cycle became immortal — the input
// string of cx-private's bench/repr (+1.0 on the xml/cx/cxel multipliers, the
// loop's fe3095ab6 repr-guard red). Only the embedder knows when its
// long-lived structures are built and nothing else is held; it says so with
// vgc_set_permanent. The promoted set is pre-marked at every clear,
// never traced again, never swept; the pointers it holds into later
// generations are found by the dirty re-scan of its spans (every pointer
// store into a permanent span dirties it, before and after the store —
// vgc_wb_store; see vgc_perm_promote for the soundness argument). A later
// vgc_set_permanent promotes the live set of that cycle on top.
__global vgc_perm_mode = int(1)
__global vgc_perm_cycle = u64(0)
// 0: no automatic promotion (vgc_set_permanent only)
__global vgc_perm_on = u32(0)
__global vgc_perm_request = false
__global vgc_perm_spans = u64(0)
__global vgc_perm_bytes = u64(0)
__global vgc_perm_rescan_ns = u64(0)
__global vgc_perm_promoted_cycle = u64(0)
// the epoch (vgc_set_permanent): the candidate bits of every span in use at
// the call, one 136-byte row per span in one vgc_os_alloc'd block, released
// by the promotion
__global vgc_perm_epoch = false
__global vgc_perm_cand_slab = usize(0)
__global vgc_perm_cand_slab_len = usize(0)
// https://github.com/cx-home/v/issues/128: the rows' mapping outlives the epoch.
// vgc_free (and the sweep) clear a bit through span.perm_cand with no lock; a
// thread that read the field before the epoch's end — suspended by a stop
// between the read and the clear, or racing a vgc_set_permanent on another
// thread — clears it afterwards, so the end of an epoch never unmaps the
// rows: the slab is parked and the next epoch takes it (a late clear then
// costs that epoch one candidate bit: the object stays young). The parked
// slab holds no memory: the drop hands its pages back and keeps the range. A heap that
// outgrew the parked slab maps one of at least twice its length and retires
// the old one, still mapped (the retired bytes sum to less than the newest
// slab's length).
__global vgc_perm_cand_park = usize(0)
__global vgc_perm_cand_park_len = usize(0)
__global vgc_perm_cand_retired = usize(0)
// the address range the permanent spans lie in (vgc_perm_promote): a store
// outside it cannot target a permanent object, so the barrier returns before
// the span lookup — nearly every store of a program whose heap grew past its
// start-up set
__global vgc_perm_lo = usize(0)
__global vgc_perm_hi = usize(0)
// one bit per page of [vgc_perm_lo, vgc_perm_hi): the pages of the permanent
// spans (vgc_perm_promote), so a store into a page no permanent span covers
// returns from the barrier after two loads, without the span lookup
__global vgc_perm_pages = &u64(unsafe { nil })
__global vgc_perm_pages_n = usize(0)
// what the generated C's inline gate tests before calling vgc_wb_store (cgen
// cheaders, vgc_wb_gate): the range [vgc_wb_lo, +vgc_wb_len) a store must land
// in to need the barrier — empty before the promotion, the permanent range
// after it, the whole address space during a concurrent middle (vgc_wb_set).
// vgc_wb_mode mirrors vgc_heap.wb_enabled for vgc_wb_store's own test.
__global vgc_wb_mode = u32(0)
// cx-home/v#56 lever 7: the nursery. Under the young regime (VGC_YOUNG=1) a
// class span — the small objects' spans, where the pointer stores land — is
// carved from a bump over one reserved address range (vgc_nursery_reserve, 16
// GB of PROT_NONE at vgc_init; vgc_nursery_alloc), committed an arena at a
// time: the nursery arenas are ordinary arenas (page map, cards, the address
// map) placed in the range in address order, so every span carved since the
// last stop lies in [vgc_young_lo, vgc_nursery_end) — above the bump the stop
// read (vgc_wb_set: vgc_young_lo = the bump, vgc_young_len = the range above
// it; 0 in a concurrent middle and with no nursery). A span handed out since
// the last stop holds only young objects, and a minor cycle traces young
// objects whole (the cards are read for the OLD objects alone,
// vgc_minor_cards), so a store into such a span needs no card: the generated
// C's gate (cgen vgc_wb_gate, the native header's vgc_native_wb_gate) tests
// the young range first and makes no call for a store into it — before, a
// store outside the hint arena called the barrier every time (the records of
// a fresh batch: two calls per record, bench/parallel-alloc/young/nursery.v),
// a store inside read ~10 instructions. A mutator frozen between that test
// and its store across a stop stores into an object the stop made old: its
// second gate (vgc_wb_epoch, lever 3) calls the barrier after the store and
// sets the card. The bump moves only forward; a freed nursery span is pooled
// as every span is and serves later requests below the bump (old spans:
// the barrier applies). The nursery is exhausted at 16 GB of carves: class
// spans come off the general arenas again from then on.
__global vgc_nursery_base = usize(0)
__global vgc_nursery_end = usize(0)
__global vgc_nursery_next = usize(0)
// the next chunk's address
__global vgc_nursery_cur = int(-1)
// the arena the bump is in
__global vgc_young_lo = usize(0)
__global vgc_young_len = usize(0)
const vgc_nursery_reserve = usize(16) * 1024 * 1024 * 1024

__global vgc_wb_lo = usize(0)
__global vgc_wb_len = usize(0)
// cx-home/v#56 lever 3 (the store's second gate): the stops counted — bumped
// once per stop (vgc_stw_resume, every mutator still parked), so a mutator
// that read it before its first gate knows after its store whether a stop —
// the only reader and clearer of cards and dirty bits — ran in between; the
// generated C's second gate (vgc_wb_epoch_moved, cgen) is made only then.
__global vgc_wb_epoch = usize(0)
__global vgc_perm_len = usize(0)
// the cards: one byte per page, in tables by 64 MB chunk (vgc_chunk_cards,
// lever 10). vgc_wb_store
// sets the page's card (an atomic byte store when it reads 0: a line sixteen
// threads wrote on every ring store cost stw_scaling T=16 -12..-30 %; set once
// per stop it stays shared) before a pointer store the gate let through, and
// after it again only when a stop ran in between (vgc_wb_epoch); the stop reads a permanent span's cards as its dirty bit
// (vgc_cards_take) and clears them. A card of a page no permanent span covers
// is read only by the young regime below.
//
// cx-home/v#56 step 1: the old generation's card barrier (vgc_concurrent
// only; VGC_YOUNG: 0 = off, the default while no minor cycle consumes the
// cards, 1 = on). The young generation's minor cycle will trace from the
// roots, the young objects, and the OLD objects a pointer was stored into
// since the last stop; the last it learns from the permanent generation's
// card barrier widened from the permanent range to every arena: from the end
// of the first cycle on (vgc_young_end, STW) the gate's range is
// [vgc_arena_lo, vgc_arena_hi) (vgc_wb_set, re-read at every stop), so every
// pointer store into a heap object — codegen's and the bulk mutators' — sets
// the card of the page it lands on, in the arena's own table. The soundness
// argument is the permanent regime's (vgc_wb_store): the card is set before
// the store, and again after it by the second barrier call, so a mutator
// frozen between its gate test and its store across the stop that widened
// the range over its target's arena (an arena mapped since the previous stop
// holds only objects born since it, young until the stop that makes them old
// and covers the arena) sets the card the next stop reads; a table is an
// arena's for the arena's life, never replaced, so no barrier call holds a
// stale one. A store into a young object sets a card too (the barrier does
// not know ages: a minor cycle traces young objects whole and reads the cards
// of the old). A full cycle traces every object and ends with every card
// clear (vgc_cards_clear); a store in a concurrent middle dirties the span as
// before (the termination re-scan traces it) and sets no card. The default
// build and VGC_YOUNG=0 are unchanged: the gate stays the permanent range.
__global vgc_young_mode = int(0)
__global vgc_young_on = u32(0)
// the cards the last full cycle found set (VGC_GCTRACE=2)
__global vgc_young_cards_last = u64(0)
// cx-home/v#56 step 2: the minor cycle. Under the young regime, once the first
// full cycle has armed it (vgc_young_on), a cycle the pacer triggers is minor:
// the mark bits stay (every object the last cycle marked is old and stays
// marked: sticky marks), the roots are scanned as usual, and the pointers old
// objects hold to young ones are found through the cards — every span a card
// was set in since the last stop has its old objects (allocated and marked)
// scanned (vgc_minor_cards) — then the grey set drains; the sweep frees what
// is allocated and unmarked, the young garbage only, and a young object that
// survived is marked, which is its promotion. A minor cycle stops the world.
// A full cycle (every mark bit cleared, every card cleared at its end) runs
// when vgc_young_minors minor cycles have run since the last one
// (VGC_YOUNG_MINORS, default 8, 0 = no minor cycle), when the marked set has
// doubled since the last full cycle, when the sticky marked set has reached
// the last full cycle's goal (vgc_full_goal: the full cycle runs on the
// pacer's goal as before the regime and the minors inside its headroom, which
// the promotions consume; before this a run of minors
// promoted the working set live at each stop and carried the goal up to the
// cap of eight: json-codec 1 MB x100 peaked at 33 MB of footprint against
// 20 MB with the regime off; since cx-home/v#118 the cycle whose trigger
// reaches that goal is the full, vgc_young_run_cap), when a promotion into the permanent
// generation is due, while an address is watched, and on an explicit
// gc_collect (vgc_force_full). -d vgc_cm_verify re-marks from zero after a
// minor cycle and counts the objects it missed (missed= on the VGC_GCTRACE=2
// minor line, vgc_cm_verify_missed_count).
__global vgc_young_minors = int(8)
// cx-home/v#56 lever 12: the bound of the live set the regime's minor cycles
// serve. A full cycle whose marked set reads at or over it leaves the regime
// disarmed (vgc_young_end: vgc_young_on 0) — no minor cycle, and the gate
// back to the permanent range at that stop (vgc_wb_regime), so the mutators
// pay no barrier outside a concurrent middle, as with the regime off — until a
// full cycle reads under it again and re-arms it the way the first full
// cycle armed it (every card cleared at that stop, the gate widened under it).
// Both switches happen at a full cycle's end, where every object has been
// traced and every card is clear, so no minor ever reads cards a narrowed
// gate did not keep. Over a large live set the minors' stops cost more than
// the concurrent full cycles they stand in for, and the full's headroom is
// the pacer's anyway: binary-trees 18 (measure/collector-epic-90, levers
// 8–11b, x3 quiet, the old collector A) read cx interpreted 7.56 s against A's
// 5.86 with 589 minors, 582 of them at 32 MB marked or more, and cx native
// 0.61 s against 0.54 (16 of its 22 minors past 32 MB, the barrier on the
// whole run). The bound is the live floor the one-thread pacing switches at
// (vgc_headroom_live_floor, 32 MB): the minors' memory serves the small heap
// whose garbage up to the goal is resident at the peak — csv-aggregate and
// json-codec 1 KB at 1–4 MB marked, the issue's rows. VGC_YOUNG_LIVE_MB sets
// it in MB (0 = no bound: minors at any size).
__global vgc_young_live_max = u64(32) * 1024 * 1024
// https://github.com/cx-home/v/issues/155 slice 2: the young regime armed with no knob. VGC_YOUNG
// unset, a process starts as built (vgc_young_mode 0: no nursery, the gate on the permanent range),
// and a full cycle's end (vgc_young_rule, STW) turns the regime on for the shape it serves: a server
// whose garbage up to the goal and free pool stand well over its marked set. VGC_YOUNG=0 or 1 in the
// environment leaves the rule out (0: never on; 1: on from the start, under vgc_young_live_max).
//
// The shape, read at a full cycle's end (vgc_young_shape): at least vgc_young_arm_live live threads
// and twice as many live as allocated since the last two stops (a pool that mostly waits: the MCP
// door reads 27 to 31 live and 1 to 7 allocating at 1, 100 and 1,000 clients, binary-trees 18 reads
// 10 and 8); vgc_young_arm_min marked or more; the interval the pacer gives and the pool together over
// half the marked set; and the marked set grown by an eighth at most of the bytes allocated since the
// full before. Both ends of that growth are the stop's own count, a concurrent middle's births in it.
//
// While it counts, the goal is held (vgc_young_hold). The shape is read a second time at each full's
// trigger, with the room of the interval to come, and from the first full that shows it until the
// regime is on or the shape fails the goal stored is the tight one, a quarter of the marked set: a
// process about to arm does not carve the wide intervals' spans first, which it would keep. The
// pacer's band reads no held interval, so a process refused goes on with the headroom it had
// (-d vgc_young_no_hold and -d vgc_young_hold_band: the teeth builds).
//
// It arms in TWO stops. The second full in a row with the shape sets vgc_young_mode and reserves the
// nursery; the next one with it sets vgc_young_on. Between the two the hooks the regime needs already
// run: a birth beside a concurrent middle writes its thread's young_born_last, and a free clears the
// mark bit. With both set at one stop, a birth in flight across it would be old, on no list and with
// no card, and the next minor would free what it holds (-d vgc_young_arm_one_stop, the teeth build of
// vgc_young_arm_test.v).
//
// It disarms at a full cycle's end after two runs of minors in a row that promoted over an eighth of
// the bytes allocated (the door: 0.06 to 0.11; binary-trees 18: 0.25 to 0.45) or whose mean mark
// work reached the full's. A promotion is read against the count of the stop before, not against
// heap_marked: a concurrent full takes its middle's births out of that one, and the next minor would
// read them as promoted (the door at 75 MB marked: 0.17 for 0.07). It then waits 8 full cycles before it may arm again, twice as many each
// time. Leaving is free: the disarming stop closes the gate to the permanent range, the next full's end
// clears vgc_young_mode, and from there the process runs as built: fresh spans come off the general
// arenas (the nursery's stay ordinary arenas, their free spans in the pool), objects are born permanent
// again. The headroom goes back to what it was at the arming stop (the minors' stops make the pacer
// climb: vgc_young_arm_headroom). A shape lost between the two arming stops clears the mode at that stop: no minor ran.
// VGC_YOUNG_ANY=1 leaves the thread counts out of the shape (a test's way to arm any program).
// These words count KB, never bytes: a byte count passes through the arenas' addresses
// and would root what lies there (the doc in vgc_scan_data_range).
__global vgc_young_auto = true
const vgc_young_arm_live = u64(8)
const vgc_young_arm_min = u64(16) * 1024 * 1024
// the hold (vgc_young_hold): the goal of the full cycle that just ended was kept tight; and what the
// shape is read from at both its places: the interval the pacer would have given (as-built goal less
// marked), the growth and the allocation over the last one, the allocating threads
__global vgc_young_held = false
__global vgc_young_room_next_kb = u64(0)
__global vgc_young_grew_kb = u64(0)
__global vgc_young_alloc_last_kb = u64(0)
__global vgc_young_allocating = u64(0)
__global vgc_young_any = false
__global vgc_young_shape_runs = int(0)
__global vgc_young_wait = u64(0)
__global vgc_young_wait_next = u64(8)
__global vgc_young_bad_runs = int(0)
__global vgc_young_arms = u64(0)
__global vgc_young_disarms = u64(0)
// the headroom at the last arming stop, and what the last disarming stop left (given back to the first)
__global vgc_young_arm_headroom = u64(0)
__global vgc_young_left_headroom = u64(0)
__global vgc_young_left = false // a disarming stop: its trigger gives the headroom back
__global vgc_young_full_alloc_kb = u64(0) // allocated by the process at the last full cycle's end
__global vgc_young_stop_alloc_kb = u64(0) // the same at the last cycle's end
__global vgc_young_stop_marked_kb = u64(0) // the marked set there, a concurrent middle's births in it
__global vgc_young_run_n = u64(0) // this run's minors, their promotions, allocation and mark work
__global vgc_young_run_promoted_kb = u64(0)
__global vgc_young_run_alloc_kb = u64(0)
__global vgc_young_run_work_us = u64(0)
__global vgc_minor_this_cycle = false
__global vgc_minor_count = u64(0)
__global vgc_minor_cycles = u64(0)
__global vgc_full_marked = u64(0)
__global vgc_full_goal = u64(0)
// https://github.com/cx-home/v/issues/118: a run of minors stays inside the last full cycle's
// goal. Each cycle of a run triggers at the sticky marked set plus its share of the full's
// headroom; a trigger that share would carry to the full cycle's goal or past it is held at
// that goal (never under marked + marked / 16), and the cycle that runs there is the full that
// closes the run (vgc_run_close). The share's floor is at most half the full's headroom. So
// the regime's peak follows the pacer's goal — the one-thread base and the low clamp of
// cx-core-code#368 S2'' — as the regime-off heap does: young/budget.v reads 7 MB against 7
// (x86-64; 11 before, under every knob). What it costs on that program, whose young records
// nearly all survive to the next stop: one minor and one full a run where three cycles ran
// before, twice the cycles. VGC_YOUNG_RUN_CAP=0: the triggers as before.
// vgc_young_minor_test.v (test_no_cycle_of_a_run_triggers_past_the_full_cycles_goal).
__global vgc_young_run_cap = true
__global vgc_run_close = false
// https://github.com/cx-home/v/issues/155 slice 1: a minor cycle reads the old objects a set
// 64-byte granule names (vgc_minor_cards, vgc_rescan_walk); VGC_MINOR_SEL=0: every old object of a
// dirty page and of a dirty permanent span
__global vgc_minor_sel = true
// the old objects of which the last minor's card scan read the last granule's words alone, and the
// bytes it read in all
__global vgc_minor_last_tails = u64(0)
// https://github.com/cx-home/v/issues/155 slice 5: a minor's two scans outside the drain (the old
// objects under a set card, vgc_minor_cards; the objects the last cycle's end noted, those a stack
// names among them, vgc_young_age_scan) are claimed piece by piece by every marker of the mark
// phase, before it drains (vgc_minor_scan). VGC_MINOR_PAR=0: the collecting thread alone, as
// before.
__global vgc_minor_par = true
__global vgc_minor_scan_on = false // this mark phase begins with the scans
__global vgc_minor_card_cursor = u32(0) // the next piece of the arenas' carved extent
__global vgc_minor_age_cursor = u32(0) // the next group of the noted objects
__global vgc_minor_born_n = u64(0) // the births this minor scans
__global vgc_minor_scan_sum = [vgc_walk_sum_len]u64{} // a marker's counts, one stride each
// the bytes the scans read in minors that had two markers or more, by the collecting thread and in all
__global vgc_minor_scan_own = u64(0)
__global vgc_minor_scan_all = u64(0)
// the minors' recorded mark work (vgc_minor_mark_last_work_ns), summed: what their plan reads
__global vgc_minor_work_sum = u64(0)
// https://github.com/cx-home/v/issues/155 slice 5: the spans a minor's count and sweep pass by, by
// slot (beside inuse_bits). A sweep that ends with the young regime armed sets the bit of every span
// it leaves with no allocated object unmarked and that no thread allocates from (no stamp of this
// cycle, not in flight), and keeps the span's marked bytes in the span (oq_bytes) and in the sum
// vgc_oq_bytes. Until the next stop nothing can be born in such a span or die in it but through an
// event that calls vgc_perm_unsettle before it changes the span (the list at vgc_settled_bits), which
// drops the bit here too; so the next minor would count oq_bytes and free nothing. A full cycle
// drops every bit before it clears the marks. VGC_MINOR_SKIP=0: no bit is set.
__global vgc_minor_skip = true
__global vgc_oq_bits = &u8(unsafe { nil })
__global vgc_oq_on = u32(0) // a bit may be set
__global vgc_oq_bytes = u64(0)
__global vgc_oq_bad = u64(0) // -d vgc_cm_verify: the spans whose bit did not hold (vgc_oq_verify)
// the spans the last minor's count and sweep read, over all minors, and the spans in use at them
__global vgc_minor_count_spans = u64(0)
__global vgc_minor_sweep_spans = u64(0)
__global vgc_minor_walk_last = u64(0) // the spans the last minor's sweep read (vgc_walk_plan)
__global vgc_minor_cards_instr = u64(0) // VGC_GCTRACE=2: the collecting thread's instructions in each
__global vgc_minor_age_instr = u64(0)
__global vgc_minor_last_bytes = u64(0)
__global vgc_age_bytes = u64(0)
__global vgc_minor_last_spans = u64(0)
__global vgc_minor_last_objs = u64(0)
// cx-home/v#56 lever 9: the spans whose cards the last minor cycle read
__global vgc_minor_last_visited = u64(0)
__global vgc_force_full = u32(0)
// cx-core-code#133: a paced call re-reads its trigger after it wins the phase CAS
// (vgc_pace_due; VGC_PACE_RECHECK=0 off), and the calls that stood down
__global vgc_pace_recheck = true
__global vgc_pace_stood_down = u64(0)
// cx-home/v#56 lever 10: the gate reads the card through the table of chunk
// tables (vgc_chunk_cards in vgc_platform.h: one byte a page, 8,192 a 64 MB
// chunk, found from the stored-into address by one shift) — any arena's,
// inline; vgc_wb_cards is that table's address, set once at vgc_init and
// never rewritten. Before, the gate read the record of ONE arena (vgc_wb_hp,
// the arena at the range's low end — under the young regime the nursery's
// first, where the young test already answers) and a store into any other
// arena called vgc_wb_store, which resolved the arena out of line
// (vgc_wb_store_slow -> vgc_find_arena: 45 % of binary-trees 18's samples in
// the cx image, measure/bin/collector-epic/w89/profile.md). vgc_wb_calls
// counts the calls made under -d vgc_wb_count (vgc_wb_calls_count).
__global vgc_wb_cards = unsafe { nil }
__global vgc_wb_calls = u64(0)
// the calls that went off the hint record to vgc_wb_store_slow (lever 6)
__global vgc_wb_slow_calls = u64(0)

// vgc_wb_set stores the barrier mode (see vgc_wb_store): bit 0 the concurrent
// middle, bit 1 the permanent regime, bit 2 the young regime.
@[inline]
fn vgc_wb_set(mode u32) {
	C.vgc_atomic_store_u32(&vgc_heap.wb_enabled, mode)
	C.vgc_atomic_store_u32(&vgc_wb_mode, mode)
	// the gate's range (stored under the stop: the resumed mutators read it)
	if (mode & 1) != 0 {
		vgc_wb_lo = 0
		vgc_wb_len = ~usize(0)
	} else if (mode & 4) != 0 {
		vgc_wb_lo = vgc_arena_lo
		vgc_wb_len = vgc_arena_hi - vgc_arena_lo
	} else {
		vgc_wb_lo = vgc_perm_lo
		vgc_wb_len = vgc_perm_len
	}
	// cx-home/v#56 lever 7: the young range — the nursery above its bump as
	// of this stop; empty in a concurrent middle (every store dirties its
	// span there) and without a nursery
	if (mode & 1) != 0 || vgc_nursery_base == 0 || vgc_young_mode == 0 {
		vgc_young_len = 0
	} else {
		mut bump := vgc_nursery_next
		if vgc_nursery_cur >= 0 {
			bump = vgc_heap.arenas[vgc_nursery_cur].base + vgc_heap.arenas[vgc_nursery_cur].used
		}
		vgc_young_lo = bump
		vgc_young_len = vgc_nursery_end - bump
	}
}

// vgc_empty_array_buf is the one buffer every zero-capacity array names
// (cx-home/v#126). A managed array under vgc always names a real buffer, never
// nil (cx #657, the doc at __new_array), and until this issue each empty array
// took a 16-byte block of its own for that: three or four blocks beside every
// parsed element, up to nine beside every compiled tree node. The buffer has
// the shape of an array allocation, the header word and then the data, and
// vgc_empty_array_data answers its data address.
//
// It is the program image's, not the heap's, and that is what makes it last:
//   - no collection can sweep it and free() cannot release it (vgc_free finds
//     no span for the address and returns), so a path that frees an array's
//     buffer without asking whose it is does no harm;
//   - it needs no first use to make it, so no two threads can race to make it
//     and no array made before vgc_init can miss it;
//   - nothing writes it: a zero-capacity array has no slot to store into, and
//     array.v keeps the slice mark off it (mark_buffer_has_slices), so it
//     reads zero for the life of the process and no thread dirties the line
//     another thread's empty arrays name.
__global vgc_empty_array_buf = [2]u64{}

@[inline]
fn vgc_empty_array_data() voidptr {
	return unsafe { voidptr(&u8(&vgc_empty_array_buf[0]) + sizeof(voidptr)) }
}

// vgc_wb_store_into is the bulk mutators' barrier call — array.v's element
// stores and the grow copy, vgc_memdup's fresh object — the young range first
// (cx-home/v#56 lever 7), as the generated C's gate tests it: a store into an
// object of a span carved since the last stop needs no card (the doc at
// vgc_nursery_base), and the value stored at these sites is in hand before
// the test, so a stop between the test and the store finds it on the
// mutator's stack and marks it — the store then lands an old pointer in an
// old object. Then vgc_wb_store as before.
@[inline]
pub fn vgc_wb_store_into(obj voidptr) {
	if usize(obj) - vgc_young_lo < vgc_young_len {
		return
	}
	vgc_wb_store(obj)
}

fn C.vgc_wb_epoch_now() usize
fn C.vgc_wb_epoch_moved(e usize) int

// vgc_wb_epoch_read and vgc_wb_store_after are the hand-written sites' second
// gate (cx-home/v#120), the bulk mutators' form of the generated C's
// (vgc_wb_epoch_now / vgc_wb_epoch_moved, cgen; cx-home/v#56 lever 3). The
// rule for a store vlib makes with no codegen-visible assignment — map.set,
// array.v's insert_many / set_unsafe / set / push / push_many, arrays.copy,
// sync's channel copies:
//
//	e := vgc_wb_epoch_read()   // before the first barrier call
//	vgc_wb_store_into(obj)     // the call before the store
//	... the store (vmemcpy, clone_fn, ...)
//	vgc_wb_store_after(obj, e) // a second call when a stop ran in between
//
// A stop between the first call and the store takes and clears the card the
// call set (vgc_cards_take) and reads an object of the permanent generation
// for the last time until its card is set again: the store then lands a
// pointer no later stop reads, and the young object it names is swept while
// live. map.set's new key is the plain case: the key's clone allocates
// between the call and the stores, and an allocation can start a stop on
// the same thread; with a second thread collecting, any point can. The
// second call is made only when the stop count moved, so a store no stop
// interrupted costs one more load.
@[inline]
pub fn vgc_wb_epoch_read() usize {
	$if vgc_concurrent ? {
		return C.vgc_wb_epoch_now()
	} $else {
		return 0
	}
}

// vgc_wb_store_after makes the second barrier call for obj when a stop ran
// since e (vgc_wb_epoch_read before the first call); the doc above.
@[inline]
pub fn vgc_wb_store_after(obj voidptr, e usize) {
	$if vgc_concurrent ? {
		if C.vgc_wb_epoch_moved(e) != 0 {
			vgc_wb_store_into(obj)
		}
	}
}

// vgc_in_nursery reports whether p lies in the nursery's range (cx-home/v#56
// lever 7's test: a record of a fresh span); false without a nursery.
pub fn vgc_in_nursery(p voidptr) bool {
	return vgc_nursery_base != 0 && usize(p) - vgc_nursery_base < vgc_nursery_reserve
}

// vgc_is_young reports whether p lies in the gate's young range (cx-home/v#56
// lever 7's test): a span carved from the nursery since the last stop.
pub fn vgc_is_young(p voidptr) bool {
	return usize(p) - vgc_young_lo < vgc_young_len
}

// vgc_young_range reports the gate's young range to a test (cx-home/v#56
// lever 7): its low end and its length as of the last stop.
pub fn vgc_young_range() (usize, usize) {
	return vgc_young_lo, vgc_young_len
}

// vgc_wb_calls_count reports the barrier calls made so far under
// -d vgc_wb_count (cx-home/v#56 lever 5's test; 0 in every other build).
pub fn vgc_wb_calls_count() u64 {
	return C.vgc_atomic_load_u64(&vgc_wb_calls)
}

// vgc_wb_slow_calls_count reports the barrier calls that resolved their arena
// out of line — none since lever 10 (the cards by chunk); the count stays for
// lever 6's test. Before: the calls that went off the hint
// record to vgc_wb_store_slow under -d vgc_wb_count (cx-home/v#56 lever 6's
// test; 0 in every other build).
pub fn vgc_wb_slow_calls_count() u64 {
	return C.vgc_atomic_load_u64(&vgc_wb_slow_calls)
}

// vgc_wb_regime is the barrier mode outside a concurrent middle: the
// permanent regime's bit and the young regime's.
@[inline]
fn vgc_wb_regime() u32 {
	return vgc_perm_on * 2 + vgc_young_on * 4
}

// vgc_minor_cycles_count reports the minor cycles run so far (cx-home/v#56
// step 2; 0 with the young regime off).
pub fn vgc_minor_cycles_count() u64 {
	return vgc_minor_cycles
}

// vgc_young_arm_state reports the arming rule (https://github.com/cx-home/v/issues/155 slice 2): the
// mode, whether minors run now, how often the rule armed the regime and how often it disarmed it.
pub fn vgc_young_arm_state() (int, bool, u64, u64) {
	return vgc_young_mode, vgc_young_on != 0, vgc_young_arms, vgc_young_disarms
}

// vgc_minor_last_walk reports the last minor cycle's card scan as the
// collector counted it (cx-home/v#56 lever 9's test): the spans whose cards
// it read, the spans a card was set in and the old objects it scanned.
pub fn vgc_minor_last_walk() (u64, u64, u64) {
	return vgc_minor_last_visited, vgc_minor_last_spans, vgc_minor_last_objs
}

// vgc_minor_scan_share reports the bytes the minors' two scans read outside the drain
// (https://github.com/cx-home/v/issues/155 slice 5), over the minors that had two markers or more:
// by the collecting thread, and in all.
pub fn vgc_minor_scan_share() (u64, u64) {
	return vgc_minor_scan_own, vgc_minor_scan_all
}

// vgc_minor_work_us reports the mark work the minors recorded so far, in one marker's time.
pub fn vgc_minor_work_us() u64 {
	return vgc_minor_work_sum / 1000
}

// vgc_minor_walk_spans reports the spans the minors' counts and sweeps read so far
// (https://github.com/cx-home/v/issues/155 slice 5), and those -d vgc_cm_verify found with a bit
// that did not hold.
pub fn vgc_minor_walk_spans() (u64, u64, u64) {
	return vgc_minor_count_spans, vgc_minor_sweep_spans, vgc_oq_bad
}

// vgc_spans_in_use reports the heap's spans in use (the walk's bound before
// lever 9).
pub fn vgc_spans_in_use() u64 {
	mut n := u64(0)
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span != unsafe { nil } && span.in_use {
			n++
		}
	}
	return n
}

// vgc_full_goal_probe reports the last full cycle's goal, the bound of the
// minor cycles that follow it (cx-home/v#56 step 2; 0 before the first).
pub fn vgc_full_goal_probe() u64 {
	return vgc_full_goal
}

// vgc_stw_last_pause_probe reports the last stop-the-world pause (ns) the
// next concurrent cycle's stops are judged by (cx-private#1910's back-off,
// vgc_stw_last_pause_ns): the last stop-the-world FULL cycle's — a minor
// cycle's stop is not written there (cx-home/v#56 lever 11).
// vgc_cm_bg_probe reports the concurrent cycles the driver thread ran
// (https://github.com/cx-home/v/issues/141 S2; 0 under VGC_CM_BG=0)
pub fn vgc_cm_bg_probe() u64 {
	return C.vgc_atomic_load_u64(&vgc_cm_bg_cycles)
}

pub fn vgc_stw_last_pause_probe() u64 {
	return vgc_stw_last_pause_ns
}

// vgc_cm_ref_ns answers the stop-the-world pause a concurrent cycle's stops are judged by
// (https://github.com/cx-home/v/issues/119, design issuecomment-7570970507): p and m0 the
// last stop-the-world full's pause and marked set, m this cycle's marked set, own this
// cycle's two stops plus its own mark (what a stop-the-world full over the same marked set
// does: roots, count and sweep, plus the mark). Over a marked set no larger than m0 (or with
// no m0) the measured pause is the reference. Over a larger one it is own, never under p: a
// cycle the pause kept concurrent stays concurrent. The pause scaled by the marked sets is
// no measurement in either direction: a start-up full costs 1.6 ms a MB against the steady
// 0.94 (#119: twice too high), and a mark costs 0.058 ms a MB at 8 MB against 0.127 at 93 MB
// (https://github.com/cx-home/v/issues/141, pbm1 ds222b/a1 trace4: 2.5x too low — its back-off
// sent 8 stop-the-world fulls of 11.8-16.0 ms, the whole mark inside the pause, where own
// read 12.2 ms). Over a grown heap the rule reads: back off when the two stops cost as much
// as the mark they moved out of the stop.
fn vgc_cm_ref_ns(p u64, m0 u64, m u64, own u64) u64 {
	if m0 == 0 || m <= m0 {
		return p
	}
	return if own > p { own } else { p }
}

// vgc_cm_ref_selftest checks vgc_cm_ref_ns (bench/parallel-alloc/vgc_cm_ref_rule_test.v):
// 0 = ok, else the number of the first failed row.
pub fn vgc_cm_ref_selftest() u32 {
	us := u64(1000)
	kb := u64(1024)
	mb := 1024 * kb
	// pbm1's red run (pv119c/red-1.out): the scaled pause (~69 ms) is over own
	if vgc_cm_ref_ns(1570 * us, 879 * kb, 38 * mb, 37008 * us) != 37008 * us {
		return 1
	}
	// a marked set no larger than the reference's keeps the measured pause
	if vgc_cm_ref_ns(2000 * us, 4 * mb, 3 * mb, 50000 * us) != 2000 * us {
		return 2
	}
	// a grown heap whose scaled pause (4 ms) is under own: own (https://github.com/cx-home/v/issues/141)
	if vgc_cm_ref_ns(1000 * us, 1 * mb, 4 * mb, 10000 * us) != 10000 * us {
		return 3
	}
	// own under the measured pause: the measured pause
	if vgc_cm_ref_ns(2000 * us, 1 * mb, 8 * mb, 1500 * us) != 2000 * us {
		return 4
	}
	// no marked set beside the pause: the measured pause
	if vgc_cm_ref_ns(2000 * us, 0, 8 * mb, 50000 * us) != 2000 * us {
		return 5
	}
	// https://github.com/cx-home/v/issues/141: pbm1 ds222b/a1 trace4's gc 56 — P 446 us over
	// 8 MB (gc 10), an 81 MB concurrent cycle whose stops read 2,690 us and stops + mark
	// 12,216 us. The stop-the-world fulls that its back-off sent paused 11,849-15,994 us at
	// 93-118 MB: own was right and the pause scaled by the marked sets (~4.5 ms) was 2.5x
	// low. The reference is own, so 2 x 2,690 us does not back off.
	if vgc_cm_ref_ns(446 * us, 8 * mb, 81 * mb, 12216 * us) != 12216 * us {
		return 6
	}
	return 0
}

// vgc_last_full_probe reports the last FULL cycle's mark (ns: the stop-the-world
// mark, or a concurrent cycle's middle), its marked set (bytes, the permanent
// objects included) and the permanent generation's bytes as of its last
// promotion — marked minus permanent is what the cycle had to trace
// (cx-home/v#107 L3, a second epoch).
pub fn vgc_last_full_probe() (u64, u64, u64) {
	return vgc_mark_last_ns, vgc_full_marked, vgc_perm_bytes
}

// vgc_perm_pages_bytes reports the permanent range's page bitmap (bytes); a
// promotion that widens the range replaces it (cx-home/v#107 L3).
pub fn vgc_perm_pages_bytes() u64 {
	return u64(vgc_perm_pages_n) * 8
}

// vgc_cm_verify_missed_count reports the objects -d vgc_cm_verify found
// unmarked after a cycle, in all (0 under other builds).
pub fn vgc_cm_verify_missed_count() u64 {
	return vgc_cm_verify_missed
}

// vgc_card_dirty reports whether the card of the page p lies in is set
// (cx-home/v#56 step 1): a pointer was stored into that page since the last
// stop. False outside the arenas and under the default build.
// vgc_arenas_count reports the arenas carved so far (cx-home/v#58's test:
// a request the pool serves carves none).
pub fn vgc_arenas_count() int {
	return int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
}

// vgc_carved_probe reports the bytes carved from the arenas so far — the
// arena space the heap has touched, which an arena never gives back (cx-home/v#65's
// evidence: the pages a thread per request strands, against the inline run's).
// A diagnostic read for a quiet heap.
pub fn vgc_carved_probe() u64 {
	mut carved := u64(0)
	for i in 0 .. vgc_arenas_count() {
		carved += u64(unsafe { vgc_heap.arenas[i].used })
	}
	return carved
}

pub fn vgc_card_dirty(p voidptr) bool {
	mut dirty := false
	$if vgc_concurrent ? {
		c := vgc_card_ptr(usize(p))
		if c != unsafe { nil } {
			dirty = unsafe { *c } != 0
		}
	}
	return dirty
}

// vgc_cards_dirty counts the set cards of every arena (cx-home/v#56 step 1).
pub fn vgc_cards_dirty() u64 {
	mut n := u64(0)
	$if vgc_concurrent ? {
		n = vgc_cards_count()
	}
	return n
}

// the verifier's full re-mark clears to zero (every object traced)
__global vgc_perm_clear_zero = false

// https://github.com/cx-home/v/issues/107 S4: at a full cycle's termination a
// dirty or born permanent span scans only its permanent and marked objects
// (vgc_rescan_perm_span). On by default (design-v107h 10:23 ET 12-04: the
// issue closes with the fix on); VGC_PERM_TERM_MARKED=0 keeps the old scan of
// every allocated object as a knob.
__global vgc_perm_term_marked = true
// the perm_bits slab: 272-byte buffers (perm_bits + young_bits), bump-carved,
// never returned (a span keeps its buffer across recycling, zeroed by span_init)
__global vgc_perm_slab_cur = usize(0)
__global vgc_perm_slab_end = usize(0)
__global vgc_perm_young_objs = u64(0)

// vgc_perm_bits_alloc hands out one perm_bits + young_bits pair (STW, the collector).
fn vgc_perm_bits_alloc() &u8 {
	nb := usize(272)
	if vgc_perm_slab_cur + nb > vgc_perm_slab_end {
		chunk := usize(64) * 1024
		p := C.vgc_os_alloc(chunk)
		if p == unsafe { nil } {
			return unsafe { nil }
		}
		vgc_perm_slab_cur = usize(p)
		vgc_perm_slab_end = usize(p) + chunk
	}
	r := vgc_perm_slab_cur
	vgc_perm_slab_cur += nb
	return unsafe { &u8(voidptr(r)) }
}

// -d vgc_cm_verify, https://github.com/cx-home/v/issues/132 (the second cause):
// the verifier's shadow of the permanent objects' words.
// A permanent object is never traced; a cycle reads it again only when a gated
// store touched it or its young bit is set (vgc_rescan_perm_span,
// vgc_rescan_perm_span_sel). The verifier's re-mark traces every permanent
// object it reaches, so it also followed a word that named no object when the
// collector last scanned its holder and names one now only because the heap
// has since carved an object at that address: the address of memory the
// program mapped itself and gave back (cx's statement scratch: mmap, munmap at
// the statement's end, the address left in an object the program keeps), an
// integer. No store put it there after the object was born, so it is not a
// reference and no cycle owes the object a mark; the verifier counted it
// missed (fused_stmt_scratch_test: 10 objects, six words of one permanent
// 288-byte object, each naming the first object of a span).
// The shadow separates such a word from a store no barrier covered, which is
// what the re-mark of the permanent objects exists to find. It mirrors a
// permanent span's bytes, a word a word. Where the collector scans a permanent
// object (vgc_scan_perm_obj, under the stop) each word's value is copied, and
// 1 is written instead for a word that names an allocated object outside the
// permanent generation (1 names nothing). The re-mark, at a permanent object
// (vgc_mark_scan_obj), follows a word equal to its shadow only when it names
// a permanent object or one the cycle marked (vgc_cmv_side): unchanged since
// a scan at which it named no young object, it cannot be a reference to one — a store since would have changed
// it, or gone through the barrier, and then the stop's re-scan, which runs
// before the re-mark, wrote the shadow again. Every other word is followed as
// before: one a store changed (a store no barrier covered among them), one
// that named a young object at the scan, and every word of an object never
// scanned (shadow 0; the teeth build of vgc_perm_test scans none).
// https://github.com/cx-home/v/issues/150: under the young regime
// (vgc_young_mode != 0) an old object that is not permanent is in the same
// position — a minor cycle keeps its mark and reads it again only through a
// card, the age list or the birth list, the re-mark traces it whole — so it
// has a shadow too. Every scan a cycle makes of such an object writes it
// (vgc_cmv_shadow_obj): the mark's own (vgc_mark_scan_obj_full), the minor's
// card walk, the age scan, the birth scan and its overflow, the re-scan of a
// dirty or born span; 1 stands for a word that names an allocated object,
// permanent or not. The re-mark reads it by the same rule. With the regime off
// nothing is written for these objects and the re-mark follows every word of
// theirs.
// The block is the span's own, named by vgc_cmv_shadows (one word per allspans
// slot, reserved with the registry): its size in bytes, then the mirror. From
// vgc_os_alloc (zero pages), outside the heap and the data segments, never
// scanned. The initialisation of the span clears it (vgc_cmv_shadow_reset); a
// slot's part is zeroed when the slot is freed (vgc_cmv_shadow_forget at an
// explicit free, vgc_cmv_shadow_sweep), so its next occupant, whose memory may
// still hold the old words (vgc_memdup does not zero-fill), starts with none.
__global vgc_cmv_shadows = &usize(unsafe { nil })

// vgc_cmv_shadow_of answers the shadow of the word at `a` in its span (nil:
// the span has none, and make is false or no memory). Two markers may make a
// span's block at once: one compare-and-swap decides, the loser's is returned.
fn vgc_cmv_shadow_of(span &VGC_Span, a usize, make bool) &usize {
	$if vgc_cm_verify ? {
		if vgc_cmv_shadows == unsafe { nil } || a < span.base {
			return unsafe { nil }
		}
		need := usize(span.npages) * vgc_page_size
		if a - span.base >= need {
			return unsafe { nil }
		}
		pp := unsafe { &u64(voidptr(&vgc_cmv_shadows[span.slot])) }
		mut sh := unsafe { &usize(voidptr(usize(C.vgc_atomic_load_u64(pp)))) }
		if sh == unsafe { nil } {
			if !make {
				return unsafe { nil }
			}
			mut nsh := unsafe { &usize(C.vgc_os_alloc(need + sizeof(usize))) }
			if nsh == unsafe { nil } {
				return unsafe { nil }
			}
			unsafe {
				nsh[0] = need
			}
			mut none_ := u64(0)
			if C.vgc_atomic_cas_u64(pp, &none_, u64(usize(voidptr(nsh)))) {
				sh = nsh
			} else {
				C.vgc_os_free(voidptr(nsh), need + sizeof(usize))
				sh = unsafe { &usize(voidptr(usize(C.vgc_atomic_load_u64(pp)))) }
			}
		}
		if sh == unsafe { nil } || unsafe { sh[0] } < need {
			return unsafe { nil }
		}
		return unsafe { &usize(voidptr(usize(sh) + sizeof(usize) + ((a - span.base) & ~(usize(sizeof(usize)) - 1)))) }
	}
	return unsafe { nil }
}

// vgc_cmv_shadow_obj writes the shadow of the object [lo, hi) of span as a
// cycle's own scan is about to read it (young regime, not a permanent object:
// vgc_scan_perm_obj writes a permanent one's). A word a mutator changes between
// this read and the scan's went through the barrier, and the termination's
// re-scan writes the shadow again.
fn vgc_cmv_shadow_obj(span &VGC_Span, lo usize, hi usize) {
	$if vgc_cm_verify ? {
		if vgc_young_mode == 0 || vgc_cmv_in_verify != 0 || vgc_bl_on != 0 || span.noscan
			|| span.elem_size == 0 || lo < span.base {
			return
		}
		if span.perm != 0 && span.perm_bits != unsafe { nil } {
			oi := u32((lo - span.base) / usize(span.elem_size))
			if oi >= span.nelems || C.vgc_bitmap_get(span.perm_bits, oi) != 0 {
				return
			}
		}
		mut a := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
		mut sh := vgc_cmv_shadow_of(span, a, true)
		if sh == unsafe { nil } {
			return
		}
		mut k := 0
		for a + sizeof(usize) <= hi {
			val := C.vgc_load_word(a)
			unsafe {
				sh[k] = if vgc_cmv_names_object(val) { usize(1) } else { val }
			}
			a += sizeof(usize)
			k++
		}
	}
}

// vgc_cmv_names_object: vgc_shade's tests up to its allocation test — whether
// a word of this value names an allocated object now.
fn vgc_cmv_names_object(word usize) bool {
	$if vgc_cm_verify ? {
		mut val := word
		if val - vgc_closure_lo < vgc_closure_len {
			val = vgc_closure_ctx_of(val) // cx-home/v#105: a closure keeps its context
		}
		if val < vgc_arena_lo || val >= vgc_arena_hi {
			return false
		}
		sp := vgc_find_span(voidptr(val))
		if sp == unsafe { nil } || !sp.in_use || sp.elem_size == 0 {
			return false
		}
		idx := u32((val - sp.base) / usize(sp.elem_size))
		return idx < sp.nelems && sp.alloc_bits != unsafe { nil }
			&& C.vgc_bitmap_get(sp.alloc_bits, idx) != 0 && !vgc_cmv_fh_held(sp, idx)
	}
	return false
}

// vgc_cmv_shadow_forget (an object is freed): its words' shadow is zeroed
// before the slot can be handed out again — the slot's next occupant has no
// shadow until the collector scans it (a shadow word of 0 matches no word the
// re-mark reads: it skips 0).
fn vgc_cmv_shadow_forget(span &VGC_Span, obj_idx u32) {
	$if vgc_cm_verify ? {
		if span.elem_size == 0 || obj_idx >= span.nelems {
			return
		}
		a := span.base + usize(obj_idx) * usize(span.elem_size)
		sh := vgc_cmv_shadow_of(span, a, false)
		if sh != unsafe { nil } {
			mut n := usize(span.elem_size)
			lim := span.base + usize(span.npages) * vgc_page_size
			if a + n > lim {
				n = lim - a
			}
			unsafe { C.memset(voidptr(sh), 0, n) }
		}
	}
}

// vgc_cmv_shadow_sweep (the head of the sweep, under the stop): the shadow of
// every slot the sweep is about to free — allocated and not marked — is zeroed.
// A slot in a span the sweep passes over keeps its object, which then has no
// shadow: its words are followed.
fn vgc_cmv_shadow_sweep() {
	$if vgc_cm_verify ? {
		if vgc_young_mode == 0 || vgc_cmv_shadows == unsafe { nil } {
			return
		}
		for i in 0 .. vgc_heap.nspans {
			if unsafe { vgc_cmv_shadows[i] } == 0 {
				continue
			}
			span := unsafe { vgc_heap.allspans[i] }
			if span == unsafe { nil } || !span.in_use || span.alloc_bits == unsafe { nil }
				|| span.mark_bits == unsafe { nil } {
				continue
			}
			for idx in 0 .. span.nelems {
				if unsafe { span.alloc_bits[idx >> 3] & ~span.mark_bits[idx >> 3] & (u8(1) << (idx & 7)) } != 0 {
					vgc_cmv_shadow_forget(span, idx)
				}
			}
		}
	}
}

// vgc_cmv_shadow_reset: the span is initialised anew; the shadow of the
// objects it held goes. (A self-test's hand-made span is in no allspans slot.)
fn vgc_cmv_shadow_reset(span &VGC_Span) {
	$if vgc_cm_verify ? {
		if vgc_cmv_shadows == unsafe { nil } || span.slot >= u32(vgc_heap.nspans)
			|| voidptr(unsafe { vgc_heap.allspans[span.slot] }) != voidptr(span) {
			return
		}
		sh := unsafe { &usize(voidptr(vgc_cmv_shadows[span.slot])) }
		if sh != unsafe { nil } {
			unsafe {
				vgc_cmv_shadows[span.slot] = 0
				C.vgc_os_free(voidptr(sh), sh[0] + sizeof(usize))
			}
		}
	}
}

// -d vgc_cm_verify, https://github.com/cx-home/v/issues/121 slice S1f (DESIGN-121 (5)
// ruling 10): the verifier and a word whose target the program freed itself.
// An old holder keeps a word that named an object; the program frees the object
// with an explicit free and never reads the word again; a new object takes the
// slot. No store wrote the word, so no cycle owes the newcomer a mark through
// it — but the word's shadow is 1 (it named an allocated object at the holder's
// last scan, vgc_cmv_shadow_of doc), the word differs from it, and the re-mark
// followed it to the newcomer and counted it missed (young/freed_word.v: 31,253
// a run; cx's eval_nest_test 3 runs of 40).
// So, in this build only (the shipped collector executes nothing of it):
//   1. an explicit free of a small or large object puts its slot ON HOLD instead
//      of freeing it (vgc_cmv_fh_take: one bit, vgc_cmv_fh_bits, 136 bytes a span
//      by span.slot). The object stays allocated — no allocation can take the
//      slot — until the sweep of the next cycle whose re-mark has run
//      (vgc_cmv_fh_sweep, under the stop): there its mark bit is cleared and
//      that sweep frees it as garbage. A cycle with no re-mark keeps the hold
//      and marks the object so no sweep takes it early; so does a span that
//      sweep passes over (cache-resident, in flight: vgc_cmv_fh_swept);
//   2. a held slot names no object (vgc_cmv_names_object), and the re-mark, at a
//      word whose shadow is 1 and that names a held slot, writes the word's
//      value into the shadow — what a scan of the holder writes for a word that
//      names no object — and follows nothing (vgc_mark_scan_obj). Once the slot
//      is free and taken again the word equals its shadow and is followed only
//      to an object the cycle marked. The re-mark follows no other word to a
//      held slot either (vgc_shade): the program gave the object up.
// A slot above vgc_cmv_fh_spans spans or 1,088 slots is freed at once, as
// before. VGC_VERIFY_FREE_HOLD=0: every free at once (the
// red arm of vgc_young_freed_word_test).
// What the verifier still sees: a free followed, before the next cycle's end,
// by a store with no gate of a new object's address into the word (the
// newcomer cannot sit in the held slot, so the word changes). What it cannot
// see: a word left naming a freed slot across a whole cycle and THEN written,
// with no gate, with the address of the slot's new occupant (the same value).
const vgc_cmv_fh_spans = u32(262144)

__global vgc_cmv_fh_bits = &u8(unsafe { nil })
__global vgc_cmv_fh_off = false
__global vgc_cmv_fh_live = u64(0)
// slots on hold now (0: no test below reads the table)
__global vgc_cmv_fh_total = u64(0)
__global vgc_cmv_fh_words = u64(0)
// shadow words the re-mark rewrote
__global vgc_cmv_fh_remarked = u32(0)
__global vgc_cmv_fh_pending = u32(0) // this sweep frees the held slots (vgc_cmv_fh_swept)

// vgc_cm_verify_free_held_count reports the explicit frees -d vgc_cm_verify
// put on hold so far (0 under other builds and with VGC_VERIFY_FREE_HOLD=0).
pub fn vgc_cm_verify_free_held_count() u64 {
	return vgc_cmv_fh_total
}

// vgc_cmv_fh_held: the slot is on hold (freed by the program, not yet swept).
@[inline]
fn vgc_cmv_fh_held(span &VGC_Span, obj_idx u32) bool {
	$if vgc_cm_verify ? {
		if vgc_cmv_fh_live == 0 || vgc_cmv_fh_bits == unsafe { nil }
			|| span.slot >= vgc_cmv_fh_spans || obj_idx >= 1088 {
			return false
		}
		return unsafe {
			*(&u8(voidptr(usize(vgc_cmv_fh_bits) + usize(span.slot) * 136 + usize(obj_idx >> 3))))
		} & (u8(1) << (obj_idx & 7)) != 0
	}
	return false
}

// vgc_cmv_fh_word: a word of this value names a slot on hold (vgc_shade's
// tests up to its allocation test, as vgc_cmv_names_object).
fn vgc_cmv_fh_word(word usize) bool {
	$if vgc_cm_verify ? {
		if vgc_cmv_fh_live == 0 {
			return false
		}
		mut val := word
		if val - vgc_closure_lo < vgc_closure_len {
			val = vgc_closure_ctx_of(val)
		}
		if val < vgc_arena_lo || val >= vgc_arena_hi {
			return false
		}
		sp := vgc_find_span(voidptr(val))
		if sp == unsafe { nil } || !sp.in_use || sp.elem_size == 0 {
			return false
		}
		idx := u32((val - sp.base) / usize(sp.elem_size))
		return idx < sp.nelems && vgc_cmv_fh_held(sp, idx)
	}
	return false
}

// vgc_cmv_fh_take (vgc_free, a mutator): puts the allocated slot on hold and
// answers true — the free does nothing more; false: the free goes on as before.
fn vgc_cmv_fh_take(span &VGC_Span, obj_idx u32) bool {
	$if vgc_cm_verify ? {
		if vgc_cmv_fh_off || vgc_cmv_fh_bits == unsafe { nil } || span.slot >= vgc_cmv_fh_spans
			|| obj_idx >= 1088 || obj_idx >= span.nelems || span.mark_bits == unsafe { nil }
			|| span.alloc_bits == unsafe { nil } || span.slot >= u32(vgc_heap.nspans)
			|| voidptr(unsafe { vgc_heap.allspans[span.slot] }) != voidptr(span) {
			return false
		}
		if C.vgc_bitmap_get(span.alloc_bits, obj_idx) == 0 {
			return false
		}
		mask := u8(1) << (obj_idx & 7)
		old := unsafe {
			C.vgc_atomic_fetch_or_u8(&u8(voidptr(usize(vgc_cmv_fh_bits) + usize(span.slot) * 136 +
				usize(obj_idx >> 3))), mask)
		}
		if (old & mask) == 0 {
			_ = C.vgc_atomic_add_u64(&vgc_cmv_fh_live, 1)
			_ = C.vgc_atomic_add_u64(&vgc_cmv_fh_total, 1)
			// the object's own shadow goes at the free, as before the hold
			// (vgc_cmv_shadow_forget; vgc_young_stale_word_selftest step 6)
			vgc_cmv_shadow_forget(span, obj_idx)
			// and it leaves the survivor epoch, as a freed candidate does (vgc_free)
			cand := span.perm_cand
			if cand != unsafe { nil } {
				unsafe {
					_ = C.vgc_atomic_fetch_and_u8(&u8(voidptr(usize(cand) + usize(obj_idx >> 3))),
						~mask)
				}
			}
		}
		return true
	}
	return false
}

// vgc_cmv_fh_sweep (the head of the sweep, under the stop, before
// vgc_cmv_shadow_sweep): after a cycle whose re-mark ran, every held slot
// loses its mark bit — the sweep frees it as it frees garbage, and
// vgc_cmv_shadow_sweep zeroes its shadow; vgc_cmv_fh_swept, after the sweep,
// takes the hold off the slots it freed. After a cycle with no re-mark every
// held slot is marked instead, so that sweep leaves it.
fn vgc_cmv_fh_sweep() {
	$if vgc_cm_verify ? {
		remarked := vgc_cmv_fh_remarked != 0
		vgc_cmv_fh_remarked = 0
		vgc_cmv_fh_pending = 0
		if vgc_cmv_fh_bits == unsafe { nil } || vgc_cmv_fh_live == 0 {
			return
		}
		vgc_cmv_fh_walk(if remarked { 1 } else { 0 })
		if remarked {
			vgc_cmv_fh_pending = 1
		}
	}
}

// vgc_cmv_fh_swept (after the sweep's verdicts, still under the stop): a held
// slot the sweep freed is off hold; one it did not free — its span is resident
// in a thread's cache, in flight, settled — keeps the hold and gets its mark
// bit back, for the next re-marked cycle's sweep.
fn vgc_cmv_fh_swept() {
	$if vgc_cm_verify ? {
		if vgc_cmv_fh_pending == 0 {
			return
		}
		vgc_cmv_fh_pending = 0
		vgc_cmv_fh_walk(2)
	}
}

// the walk over the held slots, by span. how = 0: mark each (no re-mark ran);
// 1: unmark each for the sweep; 2: after the sweep, release the freed ones and
// mark the others again. A held object that is permanent (at its free, or
// promoted since: it is allocated and marked) leaves the permanent generation
// at 1, before the sweep frees its slot.
fn vgc_cmv_fh_walk(how int) {
	$if vgc_cm_verify ? {
		mut n := u32(vgc_heap.nspans)
		if n > vgc_cmv_fh_spans {
			n = vgc_cmv_fh_spans
		}
		mut left := u64(0)
		for i in 0 .. n {
			row := unsafe { &u8(voidptr(usize(vgc_cmv_fh_bits) + usize(i) * 136)) }
			mut any := u64(0)
			for k in 0 .. 17 {
				any |= unsafe { *(&u64(voidptr(usize(row) + usize(k) * 8))) }
			}
			if any == 0 {
				continue
			}
			span := unsafe { vgc_heap.allspans[i] }
			if span == unsafe { nil } || !span.in_use || span.alloc_bits == unsafe { nil }
				|| span.mark_bits == unsafe { nil } || span.elem_size == 0 {
				unsafe { C.memset(voidptr(row), 0, 136) }
				continue
			}
			for idx in 0 .. u32(1088) {
				m := u8(1) << (idx & 7)
				if unsafe { row[idx >> 3] } & m == 0 {
					continue
				}
				if idx >= span.nelems || unsafe { span.alloc_bits[idx >> 3] } & m == 0 {
					unsafe {
						row[idx >> 3] &= ~m // freed: off hold
					}
					continue
				}
				left++
				if how == 1 {
					if span.perm != 0 && span.perm_bits != unsafe { nil }
						&& C.vgc_bitmap_get(span.perm_bits, idx) != 0 {
						// a permanent object leaves the permanent generation
						// before its slot is free, as at an explicit free (vgc_free)
						vgc_perm_unsettle(span)
						unsafe {
							*(&u8(voidptr(usize(span.perm_bits) + usize(idx >> 3)))) &= ~m
							*(&u8(voidptr(usize(span.perm_bits) + 136 + usize(idx >> 3)))) &= ~m
						}
					}
					cand := span.perm_cand
					if cand != unsafe { nil } {
						unsafe {
							*(&u8(voidptr(usize(cand) + usize(idx >> 3)))) &= ~m
						}
					}
					unsafe {
						span.mark_bits[idx >> 3] &= ~m
					}
				} else {
					unsafe {
						span.mark_bits[idx >> 3] |= m
					}
				}
			}
		}
		if how != 1 {
			vgc_cmv_fh_live = left
		}
	}
}

// vgc_cmv_fh_reset: the span is initialised anew; nothing of it is on hold.
fn vgc_cmv_fh_reset(span &VGC_Span) {
	$if vgc_cm_verify ? {
		if vgc_cmv_fh_bits != unsafe { nil } && span.slot < vgc_cmv_fh_spans
			&& span.slot < u32(vgc_heap.nspans)
			&& voidptr(unsafe { vgc_heap.allspans[span.slot] }) == voidptr(span) {
			unsafe { C.memset(voidptr(usize(vgc_cmv_fh_bits) + usize(span.slot) * 136), 0, 136) }
		}
	}
}

@[inline]
fn vgc_young_bits(span &VGC_Span) &u8 {
	return unsafe { &u8(voidptr(usize(span.perm_bits) + 136)) }
}

// vgc_set_permanent asks the collector to promote, at its next
// stop-the-world cycle, what the program allocated BEFORE this call and still
// holds then (cx-home/v#15): an embedder calls it once its long-lived
// structures are built — the interpreter at the end of its start-up. The call
// takes the epoch: a copy of every span's allocation bits (vgc_perm_snapshot),
// so an object born after it — the program's own data, live at the
// promotion cycle or not — is never made permanent (a permanent object is
// never swept). Call it while no collection is in flight and no other thread
// allocates (a racing allocation is at worst left young, or, in a slot the
// lazy sweep of an earlier cycle hands out under the copy, promoted). Under
// VGC_PERM=0 or a build without the concurrent collector it does nothing.
@[markused]
pub fn vgc_set_permanent() {
	$if vgc_concurrent ? {
		if vgc_perm_mode != 0 && vgc_perm_snapshot() {
			vgc_perm_request = true
			vgc_survivor_at = 0 // cx-core-code#392 K3: the caller's epoch replaces a survivor window
		}
	}
}

// vgc_perm_snapshot takes the epoch's candidate bits (vgc_set_permanent);
// false when there is nothing to take or no memory for it. A second call
// before the promotion replaces the first epoch.
fn vgc_perm_snapshot() bool {
	$if vgc_concurrent ? {
		if vgc_heap.allspans == unsafe { nil } {
			return false
		}
		vgc_perm_cand_drop()
		n := vgc_heap.nspans
		if n <= 0 {
			return false
		}
		size := usize(n) * 136
		// https://github.com/cx-home/v/issues/128: the parked slab when the
		// spans fit it, else a new one (the old one stays mapped)
		mut p := unsafe { voidptr(vgc_perm_cand_park) }
		mut plen := vgc_perm_cand_park_len
		if p == unsafe { nil } || plen < size {
			plen = if plen * 2 > size { plen * 2 } else { size }
			p = C.vgc_os_alloc(plen)
			if p == unsafe { nil } {
				return false
			}
			vgc_perm_cand_retired += vgc_perm_cand_park_len
			vgc_perm_cand_park = usize(p)
			vgc_perm_cand_park_len = plen
		}
		mut off := usize(0)
		for i in 0 .. n {
			span := unsafe { vgc_heap.allspans[i] }
			if span == unsafe { nil } || !span.in_use || span.alloc_bits == unsafe { nil }
				|| span.nelems == 0 || span.nelems > 1088 || off + 136 > size {
				continue
			}
			// https://github.com/cx-home/v/issues/134 V3: a born-permanent span
			// takes no part in an epoch — its objects are permanent already, so
			// the promotion would add nothing and only clear its young_bits and
			// dirty it (the next stop would re-read every one of its objects).
			// A young object in its freed slots stays young (always sound).
			if span.pborn {
				continue
			}
			dst := unsafe { &u8(voidptr(usize(p) + off)) }
			// cx-core-code#392 K3: a row is the span's own bitmap length (8-byte
			// aligned), not 136 B flat: a survivor epoch keeps the rows 16
			// collections, and only the bytes written are resident
			off += ((usize(span.nelems) + 7) / 8 + 7) & ~usize(7)
			unsafe {
				C.memcpy(dst, span.alloc_bits, (span.nelems + 7) / 8)
				(&VGC_Span(span)).perm_cand = dst
			}
		}
		vgc_perm_cand_slab = usize(p)
		vgc_perm_cand_slab_len = plen
		vgc_perm_epoch = true
		return true
	} $else {
		return false
	}
}

// vgc_perm_cand_drop ends the epoch: no span names a candidate row. The rows
// stay mapped (the parked slab, vgc_perm_cand_park): a thread that read
// span.perm_cand before this call may still clear a bit in one
// (https://github.com/cx-home/v/issues/128).
fn vgc_perm_cand_drop() {
	$if vgc_concurrent ? {
		if vgc_perm_cand_slab == 0 {
			return
		}
		for i in 0 .. vgc_heap.nspans {
			span := unsafe { vgc_heap.allspans[i] }
			if span != unsafe { nil } && span.perm_cand != unsafe { nil } {
				unsafe {
					(&VGC_Span(span)).perm_cand = nil
				}
			}
		}
		$if !windows {
			// the rows' pages go back to the OS, the range stays mapped
			// (vgc_os_decommit replaces it with untouched zero-fill pages; a late
			// clear touches one of them). Windows' decommit takes the access
			// away, so the parked pages stay as they are there.
			C.vgc_os_decommit(voidptr(vgc_perm_cand_slab), vgc_perm_cand_slab_len)
		}
		vgc_perm_cand_slab = 0
		vgc_perm_cand_slab_len = 0
		vgc_perm_epoch = false
	}
}

// https://github.com/cx-home/v/issues/134 V3 (done-when 5), BORN PERMANENT: an
// object the embedder knows is permanent — cx's module def bodies — is born
// that way, instead of being traced by every collection until a promotion
// carries it. vgc_malloc_permanent(n), or every allocation of a thread between
// vgc_perm_route(true) and vgc_perm_route(false), takes a slot of a span of
// its own class set (vgc_pborn_cur: a fresh span per size class, never in a
// cache slot or on a central list, held in flight (inflight = 1) while it has
// free slots so no sweep relinks it for young objects) and sets the slot's
// permanent bit with its allocation bit: the clear walk pre-marks it from
// then on, the drain never traces it, the sweep never frees it, and no
// promotion carries it or dirties a span for it. Nothing else is promoted.
//
// What it points to. A born object's young_bits bit is set at birth, so every
// stop scans it (vgc_rescan_walk selects young_bits on a clean span) until
// its words are final; its pointer stores from then on take the barrier: the
// span is a permanent span, inside [vgc_perm_lo, vgc_perm_hi) from the first
// stop after its birth (vgc_pborn_stop widens the range there, before the
// stop's end sets the gate), and vgc_perm_on is set at the first birth.
// The one store no barrier covers is the initialisation of a fresh object
// (the struct literal's memdup, the realloc copy, a field store before the
// gate's range covers the span — rule (3) at vgc_perm_promote). An object
// still being initialised is named by its builder's stack or registers at
// every stop until it is finished (https://github.com/cx-home/v/issues/113's
// premise), or its builder is inside this allocator. So a born object is HELD
// (vgc_pborn_hold bit) from birth: at each stop, before the re-scan walk, the
// held objects no stack, register or spill word names — while no thread is
// inside the allocator (vgc_pborn_lock) — are finished: their hold drops and
// this stop scans each once and writes its young_bits bit from that scan
// (exact: no store since its birth went unseen, and every later one takes the
// barrier). A named one stays held, and after the walk its young_bits bit is
// set again (the walk may have re-taken it from words not yet written), so
// the next stop scans it again.
// VGC_PERM_BORN=0, VGC_PERM=0, the young regime's nursery, a large object or
// a build without the concurrent collector: an ordinary young allocation.
__global vgc_pborn_on = -1
__global vgc_pborn_lock = u32(0)
// the current span of each span class (scan and noscan), nil until the first birth
__global vgc_pborn_cur = [136]&VGC_Span{}
// every span ever given a born-permanent bits buffer, with that buffer (an
// entry whose span no longer holds it was recycled: dropped at a stop)
__global vgc_pborn_spans = &&VGC_Span(unsafe { nil })
__global vgc_pborn_bufs = &&u8(unsafe { nil })
__global vgc_pborn_n = u64(0)
__global vgc_pborn_cap = u64(0)
// the extent of every born span (only widened: a stop that read it while a
// mutator was frozen half-way through a widening reads the rest at the next
// one, and the frozen mutator holds vgc_pborn_lock, so no hold drops at that
// stop)
__global vgc_pborn_lo = usize(0)
__global vgc_pborn_hi = usize(0)
__global vgc_pborn_bytes = u64(0)
__global vgc_pborn_objs = u64(0)
// held objects left at the last stop, and the holds that stop dropped
__global vgc_pborn_held = u64(0)
__global vgc_pborn_dropped = u64(0)
__global vgc_pborn_routes = u32(0)
// https://github.com/cx-home/v/issues/134 slice V5: a born object whose hold
// dropped at this stop was read in full by vgc_pborn_stop; the named bits of
// its span hold it from there to the stop's end (vgc_pborn_read_now) and the
// re-scan walk of the same stop does not read it again (vgc_pborn_read_bits).
// VGC_PBORN_ONCE=0: the walk reads it again, as before the slice.
__global vgc_pborn_once = 1
// slice V5 (b): a born span's pages carry the settled-page byte (slice V1's
// map, vgc_spage_in) from the span's birth: every allocated object of a born
// span is permanent — the permanent bit is set with the allocation bit, under
// vgc_pborn_lock, and no other allocation takes a slot of the span — so a
// word of a permanent object that names an address in such a page names a
// permanent object or a free slot, which vgc_scan_perm_obj's full path drops
// too (after a span lookup, a division and two bitmap reads). The bytes are
// set here once, by the thread that holds the fresh span (its acquisition
// cleared them: vgc_perm_unsettle) and cleared by every event that could put
// another object in the span, as a settled span's are (vgc_perm_unsettle:
// an acquisition, an explicit free, a promotion into it).
// The skip also needs every allocated object of the span MARKED in the
// cycle (the sweep frees allocated and unmarked, permanent or not): slice V5b
// — the mark vgc_pborn_alloc sets after the permanent bit, which closes the
// one window that left a born object unmarked (the keeper's read,
// https://github.com/cx-home/v/issues/134#issuecomment-7855779994; the window
// was open with this switch off as well, since the full path drops the same
// word after its lookup). The verifier build checks it before every sweep
// (vgc_pborn_verify_marked). VGC_PBORN_PAGES=0 leaves the byte to the first
// sweep.
__global vgc_pborn_pages = 1
__global vgc_pborn_read_now = false
// a born span was made since the last stop (its pages join the range's bitmap)
__global vgc_pborn_spans_new = false
// the buffers: perm_bits (136) + young_bits (136) + the verifier's shadow
// word (8, vgc_cmv_shadow_of) + hold bits (136) + named bits (136), bump-
// carved from the mutators' own slab (vgc_perm_bits_alloc's is the collector's)
const vgc_pborn_buf_bytes = usize(552)
const vgc_pborn_hold_off = usize(280)
const vgc_pborn_named_off = usize(416)
__global vgc_pborn_slab_cur = usize(0)
__global vgc_pborn_slab_end = usize(0)

fn vgc_pborn_init() {
	e := C.getenv(c'VGC_PERM_BORN')
	vgc_pborn_on = if e != unsafe { nil } && unsafe { e[0] } == `0` { 0 } else { 1 }
	e1 := C.getenv(c'VGC_PBORN_ONCE')
	vgc_pborn_once = if e1 != unsafe { nil } && unsafe { e1[0] } == `0` { 0 } else { 1 }
	e2 := C.getenv(c'VGC_PBORN_PAGES')
	vgc_pborn_pages = if e2 != unsafe { nil } && unsafe { e2[0] } == `0` { 0 } else { 1 }
}

// vgc_malloc_permanent answers n bytes, zeroed, of an object born permanent
// (the doc above); where the generation does not apply, an ordinary object.
@[markused]
pub fn vgc_malloc_permanent(n usize) voidptr {
	p := vgc_pborn_alloc(n, false, true)
	if p != unsafe { nil } {
		return p
	}
	return vgc_malloc(n)
}

// vgc_perm_route(true) sends every later allocation of this thread to
// vgc_malloc_permanent's spans (scan and noscan) until vgc_perm_route(false):
// an embedder's build of code it keeps for the process's life (cx's def
// bodies). What the build allocates and drops in between is kept too.
@[markused]
pub fn vgc_perm_route(on bool) {
	$if vgc_concurrent ? {
		vgc_ensure_registered()
		ci := C.vgc_get_cache_idx()
		if ci < 0 {
			return
		}
		mut c := unsafe { vgc_cache(ci) }
		if c.pborn_route == on {
			return
		}
		c.pborn_route = on
		if on {
			C.vgc_atomic_add_u32(&vgc_pborn_routes, 1)
		} else {
			C.vgc_atomic_sub_u32(&vgc_pborn_routes, 1)
		}
	}
}

// vgc_perm_born_bytes reports the bytes born permanent so far (slot bytes).
pub fn vgc_perm_born_bytes() u64 {
	return C.vgc_atomic_load_u64(&vgc_pborn_bytes)
}

// vgc_perm_rescan_dirt_last reports the permanent objects the last stop's
// re-scan read because their span was dirty (vgc_perm_born_test e).
pub fn vgc_perm_rescan_dirt_last() u64 {
	return vgc_cm_rescan_objs
}

// vgc_perm_born_last reports the held objects the last stop left and the
// holds it dropped.
pub fn vgc_perm_born_last() (u64, u64) {
	return vgc_pborn_held, vgc_pborn_dropped
}

// the allocation paths' test: this thread routes to the born spans
@[inline]
fn vgc_pborn_routed(cache_idx int) bool {
	return cache_idx >= 0 && unsafe { vgc_cache(cache_idx).pborn_route }
}

fn vgc_pborn_buf() &u8 {
	if vgc_pborn_slab_cur + vgc_pborn_buf_bytes > vgc_pborn_slab_end {
		chunk := usize(64) * 1024
		p := C.vgc_os_alloc(chunk)
		if p == unsafe { nil } {
			return unsafe { nil }
		}
		vgc_pborn_slab_cur = usize(p)
		vgc_pborn_slab_end = usize(p) + chunk
	}
	r := vgc_pborn_slab_cur
	vgc_pborn_slab_cur += vgc_pborn_buf_bytes
	return unsafe { &u8(voidptr(r)) }
}

// vgc_pborn_note (under vgc_pborn_lock) adds a span to the list; the entry is
// written before the count, so a stop reads only written entries
fn vgc_pborn_note(span &VGC_Span, buf &u8) bool {
	if vgc_pborn_n == vgc_pborn_cap {
		ncap := if vgc_pborn_cap == 0 { u64(256) } else { vgc_pborn_cap * 2 }
		ns := C.vgc_os_alloc(usize(ncap) * sizeof(voidptr))
		nb := C.vgc_os_alloc(usize(ncap) * sizeof(voidptr))
		if ns == unsafe { nil } || nb == unsafe { nil } {
			return false
		}
		if vgc_pborn_spans != unsafe { nil } {
			unsafe {
				C.memcpy(ns, vgc_pborn_spans, usize(vgc_pborn_n) * sizeof(voidptr))
				C.memcpy(nb, vgc_pborn_bufs, usize(vgc_pborn_n) * sizeof(voidptr))
			}
			// the old lists stay mapped: a stop that read the old pointer may
			// still walk them (a few KB, at most log2 of the spans times)
		}
		vgc_pborn_spans = unsafe { &&VGC_Span(ns) }
		vgc_pborn_bufs = unsafe { &&u8(nb) }
		vgc_pborn_cap = ncap
	}
	unsafe {
		vgc_pborn_spans[vgc_pborn_n] = span
		vgc_pborn_bufs[vgc_pborn_n] = buf
	}
	C.vgc_atomic_store_u64(&vgc_pborn_n, vgc_pborn_n + 1)
	return true
}

// vgc_pborn_span (under vgc_pborn_lock): the class's current span with a free
// slot, or a fresh one made permanent
fn vgc_pborn_span(span_class int) &VGC_Span {
	cur := vgc_pborn_cur[span_class]
	if cur != unsafe { nil } && cur.alloc_count < cur.nelems {
		return cur
	}
	if cur != unsafe { nil } {
		// full: it leaves our hold, swept (and settled) as any permanent span
		vgc_span_release_acquisition(cur)
		vgc_pborn_cur[span_class] = unsafe { nil }
	}
	mut span := vgc_central_get_fresh(span_class)
	if span == unsafe { nil } {
		return unsafe { nil }
	}
	C.vgc_atomic_store_u32(&span.inflight, 1)
	buf := vgc_pborn_buf()
	if buf == unsafe { nil } || !vgc_pborn_note(span, buf) {
		// not permanent: an ordinary span, swept as one
		vgc_span_release_acquisition(span)
		return unsafe { nil }
	}
	unsafe {
		// the span's own buffer (a recycled span's earlier one is a
		// collector's, 272 bytes: it stays in that slab)
		span.perm_bits = buf
		span.pborn = true
		C.vgc_atomic_store_u32(&span.perm, 1)
		if vgc_pborn_pages != 0 {
			// slice V5 (b): no object is allocated in the span yet
			for k in 0 .. usize(span.npages) {
				pg := C.vgc_spage_ptr(span.base + k * vgc_page_size)
				if pg != nil {
					*pg = 1
				}
			}
		}
	}
	lo := span.base
	hi := span.base + usize(span.npages) * vgc_page_size
	if vgc_pborn_lo == 0 || lo < vgc_pborn_lo {
		vgc_pborn_lo = lo
	}
	if hi > vgc_pborn_hi {
		vgc_pborn_hi = hi
	}
	vgc_pborn_spans_new = true
	if vgc_perm_on == 0 {
		vgc_perm_on = 1
	}
	vgc_pborn_cur[span_class] = span
	return span
}

// vgc_pborn_alloc: n bytes born permanent, nil where the generation does not
// apply (the caller allocates as before)
fn vgc_pborn_alloc(n usize, noscan bool, zero_fill bool) voidptr {
	$if vgc_concurrent ? {
		if vgc_pborn_on < 0 {
			vgc_pborn_init()
		}
		if vgc_pborn_on == 0 || vgc_perm_mode == 0 || vgc_young_mode != 0 || n == 0
			|| n > usize(vgc_max_small_size) {
			return unsafe { nil }
		}
		class_idx := C.vgc_size_class(u32(n))
		if class_idx == 0 {
			return unsafe { nil }
		}
		vgc_ensure_registered()
		cache_idx := C.vgc_get_cache_idx()
		span_class := int(class_idx) * 2 + if noscan { 1 } else { 0 }
		// the pacer's check where the ordinary path makes it: at a span's refill
		cur := vgc_pborn_cur[span_class]
		if cur == unsafe { nil } || cur.alloc_count >= cur.nelems {
			vgc_maybe_gc()
		}
		C.vgc_mutex_lock(&vgc_pborn_lock)
		mut span := vgc_pborn_span(span_class)
		if span == unsafe { nil } {
			C.vgc_mutex_unlock(&vgc_pborn_lock)
			return unsafe { nil }
		}
		ptr := unsafe { vgc_span_alloc_obj(mut span) }
		if ptr == unsafe { nil } {
			C.vgc_mutex_unlock(&vgc_pborn_lock)
			return unsafe { nil }
		}
		idx := u32((usize(ptr) - span.base) / usize(span.elem_size))
		m := u8(1) << (idx & 7)
		b := usize(idx >> 3)
		unsafe {
			pb := span.perm_bits
			mut scan_held := !noscan
			$if vgc_pborn_teeth ? {
				scan_held = false // TEETH KNOB (testing only): vgc_perm_born_test d
			}
			if scan_held {
				// held and scanned at every stop until its words are final
				_ = C.vgc_atomic_fetch_or_u8(&u8(voidptr(usize(pb) + vgc_pborn_hold_off + b)), m)
				_ = C.vgc_atomic_fetch_or_u8(&u8(voidptr(usize(pb) + 136 + b)), m)
			}
			_ = C.vgc_atomic_fetch_or_u8(&u8(voidptr(usize(pb) + b)), m)
			// https://github.com/cx-home/v/issues/134 slice V5b: a permanent
			// object is never marked by a scan — a word that names one is
			// dropped (vgc_scan_perm_obj) — so it must hold its mark bit at
			// every sweep, and two things give it: a cycle's clear walk, which
			// starts a permanent span's mark bits from perm_bits under the
			// first stop, and this store. The clear walk misses the object of
			// a builder that the first stop froze before the store above
			// (allocation bit set; vgc_alloc_black_hook read the phase off,
			// or set a mark the clear walk then wrote over): it was freed at
			// that cycle's sweep once its span had filled, while its born
			// parent named it (vgc_perm_born_park_test). A cycle's start
			// stores its phase before its first stop, so after the permanent
			// bit: the phase off — the next clear walk copies the bit; the
			// phase on — the clear walk has run without the bit, or will run
			// with it, and the mark set here stands or is written again.
			// A mutator the collector's stop holds does not run, so this
			// never meets the clear walk's plain store. Not counted as a
			// birth inside the mark (vgc_cm_born_add): the hook counted it
			// when it set the bit, and a permanent object's bytes are
			// vgc_perm_bytes' below.
			$if !vgc_pborn_mark_off ? { // TEETH KNOB (testing only): vgc_perm_born_park_test b, c
				if C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off
					&& span.mark_bits != nil {
					mb := &u8(voidptr(usize(span.mark_bits) + b))
					if (*mb & m) == 0 {
						_ = C.vgc_atomic_fetch_or_u8(mb, m)
					}
				}
			}
		}
		slot := usize(span.elem_size)
		if zero_fill {
			unsafe { C.memset(ptr, 0, slot) }
		} else if slot > n {
			unsafe { C.memset(voidptr(usize(ptr) + n), 0, slot - n) }
		}
		C.vgc_atomic_add_u64(&vgc_perm_bytes, u64(slot))
		C.vgc_atomic_add_u64(&vgc_pborn_bytes, u64(slot))
		C.vgc_atomic_add_u64(&vgc_pborn_objs, 1)
		vgc_acct_alloc(cache_idx, u64(slot), u64(n))
		C.vgc_mutex_unlock(&vgc_pborn_lock)
		return ptr
	} $else {
		return unsafe { nil }
	}
}

// vgc_pborn_verify_marked (-d vgc_cm_verify; under the stop, the cycle's mark
// complete, before the verifier's re-mark adds to the mark bits and before
// the sweep): every allocated permanent object of a born span is marked
// (https://github.com/cx-home/v/issues/134 slice V5b). An object without its
// permanent bit — its builder frozen inside the allocator — is not read: its
// span is the class's current one, in flight, and the sweep passes it by.
// Abort 0x1349 (the span's base | 2).
fn vgc_pborn_verify_marked() {
	$if vgc_cm_verify ? {
		if vgc_minor_this_cycle {
			return // a minor cycle clears no mark and sweeps no old object
		}
		n := C.vgc_atomic_load_u64(&vgc_pborn_n)
		for i in 0 .. n {
			span := unsafe { vgc_pborn_spans[i] }
			if span == unsafe { nil } || !span.pborn || span.perm == 0 || !span.in_use
				|| span.perm_bits != unsafe { vgc_pborn_bufs[i] }
				|| span.alloc_bits == unsafe { nil } || span.mark_bits == unsafe { nil } {
				continue
			}
			nb := (span.nelems + 7) / 8
			for b in 0 .. nb {
				if unsafe { span.alloc_bits[b] & span.perm_bits[b] & ~span.mark_bits[b] } != 0 {
					C.vgc_say(0x1349, u64(span.base) | 2) // a permanent object of a born span that is not marked
					C.abort()
				}
			}
		}
	}
}

// TEETH KNOB -d vgc_pborn_park (testing only; vgc_perm_born_park_test,
// https://github.com/cx-home/v/issues/134 slice V5b): a born allocation armed
// by vgc_pborn_park_arm waits inside vgc_alloc_black_hook — its allocation bit
// set, the phase read off (no mark), the object's address not formed, the
// born lock held — until a concurrent cycle's first stop has passed (the
// barrier is on), then goes on to its permanent bit. That is the freeze
// the keeper's read named
// (https://github.com/cx-home/v/issues/134#issuecomment-7855779994).
// vgc_pborn_park_read: 0 not parked yet, 1 parked, 2 a first stop passed
// while parked, 3 no cycle came (gave up).
__global vgc_pborn_park_armed = u32(0)
__global vgc_pborn_park_state = u32(0)

fn vgc_pborn_park_here(span &VGC_Span) {
	$if vgc_pborn_park ? {
		if !span.pborn || C.vgc_atomic_load_u32(&vgc_pborn_park_armed) == 0 {
			return
		}
		C.vgc_atomic_store_u32(&vgc_pborn_park_armed, 0)
		C.vgc_atomic_store_u32(&vgc_pborn_park_state, 1)
		mut n := u64(0)
		// the cycle's start stores the phase before its first stop; the
		// barrier mode's bit 0 is stored under that stop, after the clear walk
		for (C.vgc_atomic_load_u32(&vgc_heap.wb_enabled) & 1) == 0 {
			C.vgc_yield()
			n++
			if n > 200_000_000 {
				C.vgc_atomic_store_u32(&vgc_pborn_park_state, 3)
				return
			}
		}
		C.vgc_atomic_store_u32(&vgc_pborn_park_state, 2)
	}
}

// vgc_pborn_park_arm: the next born allocation parks (-d vgc_pborn_park).
pub fn vgc_pborn_park_arm() {
	C.vgc_atomic_store_u32(&vgc_pborn_park_armed, 1)
}

pub fn vgc_pborn_park_read() u32 {
	return C.vgc_atomic_load_u32(&vgc_pborn_park_state)
}

// vgc_pborn_probe (tests): the collector's phase in bits 8.., and of the slot
// p lies in: 1 allocated, 2 marked, 4 permanent, 8 in a born span, 16 its
// span in flight; 0x80 no slot.
pub fn vgc_pborn_probe(p voidptr) u32 {
	ph := C.vgc_atomic_load_u32(&vgc_heap.gc_phase) << 8
	if p == unsafe { nil } || usize(p) < vgc_arena_lo || usize(p) >= vgc_arena_hi {
		return ph | 0x80
	}
	span := vgc_find_span(p)
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0
		|| span.alloc_bits == unsafe { nil } {
		return ph | 0x80
	}
	idx := u32((usize(p) - span.base) / usize(span.elem_size))
	if idx >= span.nelems {
		return ph | 0x80
	}
	mut r := ph
	if C.vgc_bitmap_get(span.alloc_bits, idx) != 0 {
		r |= 1
	}
	if span.mark_bits != unsafe { nil } && C.vgc_bitmap_get(span.mark_bits, idx) != 0 {
		r |= 2
	}
	if span.perm != 0 && span.perm_bits != unsafe { nil }
		&& C.vgc_bitmap_get(span.perm_bits, idx) != 0 {
		r |= 4
	}
	if span.pborn {
		r |= 8
	}
	if C.vgc_atomic_load_u32(&span.inflight) != 0 {
		r |= 16
	}
	return r
}

// vgc_pborn_named_word (a stop's stack walk, vgc_perm_stack_mode 2): a word
// that names a held object marks it named. Answers 0 (nothing the verifier's
// re-walk counts).
fn vgc_pborn_named_word(a usize) u64 {
	if a < vgc_arena_lo || a >= vgc_arena_hi {
		return 0
	}
	span := vgc_find_span(voidptr(a))
	if span == unsafe { nil } || !span.in_use || span.perm == 0 || span.perm_bits == unsafe { nil }
		|| span.elem_size == 0 || a < span.base || span.noscan {
		return 0
	}
	idx := u32((a - span.base) / usize(span.elem_size))
	if idx >= span.nelems {
		return 0
	}
	// only a born span's buffer has the hold bits: it is on the list
	if !vgc_pborn_is_born(span) {
		return 0
	}
	m := u8(1) << (idx & 7)
	b := usize(idx >> 3)
	pb := usize(span.perm_bits)
	unsafe {
		h := &u8(voidptr(pb + vgc_pborn_hold_off + b))
		if (*h & m) != 0 {
			nm := &u8(voidptr(pb + vgc_pborn_named_off + b))
			*nm = *nm | m
		}
	}
	return 0
}

@[inline]
fn vgc_pborn_is_born(span &VGC_Span) bool {
	return span.pborn
}

// vgc_pborn_read_bits (the re-scan walk, under the stop): the bits of span's
// objects that vgc_pborn_stop read in full at this stop, or nil. Such an
// object's words were all read after the last store into it (the world is
// stopped from that read to the walk's end) and its young_bits bit was
// written from that read: a second read by the walk — the span is dirty from
// the object's own initialising stores — finds nothing more
// (https://github.com/cx-home/v/issues/134 slice V5).
@[inline]
fn vgc_pborn_read_bits(span &VGC_Span) &u8 {
	if !vgc_pborn_read_now || !span.pborn || span.perm_bits == unsafe { nil } {
		return unsafe { nil }
	}
	return unsafe { &u8(voidptr(usize(span.perm_bits) + vgc_pborn_named_off)) }
}

// vgc_pborn_stop (STW, at the head of every re-scan, after the roots): the
// range takes the new born spans; the held objects no word names, while no
// thread is inside the allocator, drop their hold and are scanned once here,
// their young_bits bit written from the scan.
fn vgc_pborn_stop() {
	$if vgc_concurrent ? {
		n := C.vgc_atomic_load_u64(&vgc_pborn_n)
		if n == 0 {
			return
		}
		if vgc_pborn_hi > vgc_pborn_lo {
			mut lo := vgc_perm_lo
			mut hi := vgc_perm_hi
			if hi <= lo || vgc_pborn_lo < lo {
				lo = vgc_pborn_lo
			}
			if vgc_pborn_hi > hi {
				hi = vgc_pborn_hi
			}
			// the page bitmap takes the new spans as well (a new span in the
			// range: vgc_pborn_spans_new)
			if lo != vgc_perm_lo || hi != vgc_perm_hi || vgc_pborn_spans_new {
				vgc_pborn_spans_new = false
				vgc_perm_range_set(lo, hi)
			}
		}
		mut any_held := false
		for i in 0 .. n {
			span := unsafe { vgc_pborn_spans[i] }
			buf := unsafe { vgc_pborn_bufs[i] }
			if span == unsafe { nil } || span.perm_bits != buf || span.perm == 0 || span.noscan {
				continue
			}
			nb := (span.nelems + 7) / 8
			if C.vgc_bits_any(unsafe { &u8(voidptr(usize(buf) + vgc_pborn_hold_off)) }, nb) != 0 {
				any_held = true
				break
			}
		}
		vgc_pborn_dropped = 0
		vgc_pborn_held = 0
		vgc_pborn_read_now = false
		if !any_held {
			return
		}
		once := vgc_pborn_once != 0
		tr2 := vgc_gctrace >= 2
		locked := C.vgc_atomic_load_u32(&vgc_pborn_lock) != 0
		if !locked {
			mode0 := vgc_perm_stack_mode
			vgc_perm_stack_mode = 2
			vgc_stack_refs_walk(false)
			vgc_perm_stack_mode = mode0
		}
		for i in 0 .. n {
			span := unsafe { vgc_pborn_spans[i] }
			buf := unsafe { vgc_pborn_bufs[i] }
			if span == unsafe { nil } {
				continue
			}
			hp := unsafe { &u8(voidptr(usize(buf) + vgc_pborn_hold_off)) }
			np := unsafe { &u8(voidptr(usize(buf) + vgc_pborn_named_off)) }
			if !span.pborn || span.perm_bits != buf || span.perm == 0 || !span.in_use {
				// recycled: its holds went with its objects
				unsafe {
					C.memset(hp, 0, 272)
					vgc_pborn_spans[i] = nil
				}
				continue
			}
			if span.noscan {
				continue
			}
			nb := (span.nelems + 7) / 8
			yb := vgc_young_bits(span)
			for b in 0 .. nb {
				h := unsafe { hp[b] }
				if h == 0 {
					if once && !locked {
						unsafe {
							np[b] = 0
						}
					}
					continue
				}
				keep := if locked { h } else { h & unsafe { np[b] } }
				drop := h & ~keep
				unsafe {
					hp[b] = keep
					np[b] = 0
				}
				mut rn := u8(0) // read in full here (slice V5)
				vgc_pborn_held += u64(C.vgc_popcount8(keep))
				if drop == 0 {
					continue
				}
				mut ny := unsafe { yb[b] } & ~drop
				for bit in 0 .. 8 {
					m := u8(1) << u32(bit)
					if (drop & m) == 0 {
						continue
					}
					idx := u32(b) * 8 + u32(bit)
					if idx >= span.nelems {
						break
					}
					vgc_pborn_dropped++
					if unsafe { span.alloc_bits[b] & span.perm_bits[b] & m } == 0 {
						continue
					}
					o := span.base + usize(idx) * usize(span.elem_size)
					if vgc_scan_perm_obj(o, o + usize(span.elem_size), 0) {
						ny |= m
					}
					rn |= m
					if tr2 {
						// VGC_GCTRACE=2: counted with the young-bit holders' reads
						vgc_pborn_meter(u64(span.elem_size))
					}
				}
				unsafe {
					yb[b] = ny
				}
				if once && rn != 0 {
					// the named bits, all consumed above, carry the objects
					// read here to the walk (cleared by vgc_pborn_stop_end)
					unsafe {
						np[b] = rn
					}
					vgc_pborn_read_now = true
				}
			}
			if !locked && !once {
				unsafe { C.memset(np, 0, usize(nb)) }
			}
		}
	}
}

// vgc_pborn_stop_end (STW, at the end of every re-scan): a held object's
// young_bits bit is set again — the walk may have re-taken it from words its
// builder has not written yet — so the next stop scans it again.
fn vgc_pborn_stop_end() {
	$if vgc_concurrent ? {
		if vgc_pborn_read_now {
			// slice V5: the read-now bits go back to all clear (the named bits
			// of the next stop's stack walk)
			vgc_pborn_read_now = false
			nn := C.vgc_atomic_load_u64(&vgc_pborn_n)
			for i in 0 .. nn {
				span := unsafe { vgc_pborn_spans[i] }
				buf := unsafe { vgc_pborn_bufs[i] }
				if span == unsafe { nil } || buf == unsafe { nil } {
					continue
				}
				unsafe { C.memset(voidptr(usize(buf) + vgc_pborn_named_off), 0, 136) }
			}
		}
		if vgc_pborn_held == 0 {
			return
		}
		n := C.vgc_atomic_load_u64(&vgc_pborn_n)
		for i in 0 .. n {
			span := unsafe { vgc_pborn_spans[i] }
			if span == unsafe { nil } || span.noscan || span.perm == 0
				|| span.perm_bits != unsafe { vgc_pborn_bufs[i] } {
				continue
			}
			hp := unsafe { &u8(voidptr(usize(span.perm_bits) + vgc_pborn_hold_off)) }
			nb := (span.nelems + 7) / 8
			yb := vgc_young_bits(span)
			mut any := u8(0)
			for b in 0 .. nb {
				h := unsafe { hp[b] }
				if h != 0 {
					unsafe {
						yb[b] = yb[b] | h
					}
					any |= h
				}
			}
			if any != 0 {
				vgc_perm_quiet_drop(span)
			}
		}
	}
}

const vgc_cm_born_flush = u64(256) * 1024
const vgc_cm_born_min = u64(4) << 20
// the last cycle's root scan (suspended registers, data segments, stacks)
__global vgc_root_last_ns = u64(0)
__global vgc_mark_local = [vgc_max_markers]usize{}
// each marker's current &VGC_WorkBuf
__global vgc_mark_go = u32(0)
// generation the pool waits on
__global vgc_mark_idle = u32(0)
// markers out of work this cycle (termination)
__global vgc_mark_done = u32(0)
// pool threads finished with this cycle
__global vgc_mark_pool_n = int(0)
// pool threads alive (the collector excluded)
__global vgc_mark_pool_next = u32(0)
// slot handed to a starting pool thread
// cx-home/v#68: a test hook — VGC_TEST_POOL_ARRIVE=1 holds a starting pool thread
// before its arrival while a mutator holds vgc_test_lock (vgc_test_lock_hold /
// vgc_test_lock_release), the stand-in for a thread start that needs a lock a
// mutator holds (ASan's thread registry on the sanitizer build). Read once at
// vgc_init; off, it costs one load per pool thread's life.
__global vgc_test_pool_arrive = false
__global vgc_test_lock = u32(0)
// cx-home/v#69: a test hook — VGC_TEST_ARENA_HINT=<address> maps every arena
// carved after vgc_init at that address and upward (a hint, one arena after
// another), the stand-in for Linux's mmap, which hands out addresses near the
// top of the user address space (x86-64 ~127 TB, arm64 ~256 TB) where macOS
// hands out a few GB. Read once at vgc_init; off (0), a carve pays one load.
__global vgc_test_arena_hint = usize(0)
__global vgc_mark_spawn_gen = u32(0)
// the generation a starting pool thread has already seen: vgc_mark_go as it
// stood when the collector created it, before this cycle's advance. A thread
// that started from 0 instead took an earlier cycle's generation for a new one
// and drained a cycle that was not running (cx-home/v#16: the fork child's
// livelock — vgc_mark_idle never reached n — and, in the parent, a pool that
// grows after its first parallel cycle).
__global vgc_mark_forked = false
// set in a fork child: one marker until exec (POSIX: a multithreaded parent's
// fork child may call only async-signal-safe functions, pthread_create is not)
__global vgc_mark_last_ns = u64(0)
// the previous cycle's mark phase
__global vgc_mark_nworkers_cur = int(1)
// the previous mark's single-marker-equivalent work (ns): its wall time x its
// marker count — what the next cycle plans its marker count from
__global vgc_mark_last_work_ns = u64(0)
// cx-home/v#56 lever 11: a minor cycle's last mark, its single-marker work
// and its root scan, kept apart from the full cycle's three above — a cycle
// is planned from the last cycle of its kind. Before, a minor wrote the
// shared records: the full that closes a run of minors was judged for the
// concurrent cycle by the minor's mark (~0.3 ms on binary-trees 18, under
// VGC_CM_MIN_US) and ran stop-the-world — 88 fulls, 1,450 ms of stops
// against 559 over the old collector's 112 (84 of them concurrent) — and the
// minor after a full inherited the full's marker plan (eight markers on a
// 0.3 ms mark, 643 minors a run). vgc_young_full_cm_test.v.
__global vgc_minor_mark_last_ns = u64(0)
__global vgc_minor_mark_last_work_ns = u64(0)
__global vgc_minor_root_last_ns = u64(0)
__global vgc_mark_rate1 = u64(0)
// cx-private#1910 cut 1: the single-marker baseline of the concurrent middles (vgc_mark_adapt)
__global vgc_mark_rate1_cm = u64(0)
// ns per marked KB with one marker (a running mean)
__global vgc_mark_n_target = int(0)
// a reduced marker count while backing off (0 = the configured count)
__global vgc_mark_backoff = int(0)
// cx-home/v#52: the losing probe's rate and kind (0 = none): a back-off ends
// early once the one-marker baseline shows the probe won after all
__global vgc_mark_lost_rate = u64(0)
__global vgc_mark_lost_cm = false
// parallel cycles left at the reduced count

// cx-home/v#16 (fable-v16): the span WALKS — clearing the mark bits, counting
// the marked bytes, and the sweep's per-span bit work — run on the same pool
// as the mark, one phase at a time, each joined before the next. A walker
// claims vgc_walk_chunk words of inuse_bits (256 spans) at a time from a
// shared cursor (work-stealing over the span table: a preempted walker holds
// at most one chunk). The RULE for the sweep: a walker touches only the span
// it is sweeping — its own bitmaps, alloc_count, free_index — and writes the
// span's verdict (recycle / relink partial / nothing) into vgc_walk_tag; the
// collector alone, after the join, applies the verdicts in slot order, so the
// free-span pool, the central lists and the descriptor retire list are
// mutated by one thread, in the same order as the serial sweep. The idle-run
// coalesce (cx-home/v#14), the frag-gate merge and the pool trim stay in that
// serial tail. Every list mutation asserts the walk is not active (0x3a1c /
// 0x3a1d / 0x3a1e abort). The walks engage by table size — VGC_WALK_PAR_MIN_SPANS
// (default 8192 spans, ~0.5 ms of serial walk on 16 KB pages; one walker per
// quarter of it, up to VGC_WALK_WORKERS, default the marker configuration) —
// and back off like the mark does (vgc_walk_adapt): a parallel walk no cheaper
// per span than nine tenths of the one-walker rate halves the count for 32
// cycles, then 64, 128 ... 1024 while it keeps not paying. A preempted walker
// holds one chunk and the join waits for it — a scheduler quantum — so on an
// oversubscribed box (1-minute load at or past twice the online CPUs,
// vgc_box_busy) the walks stay serial; VGC_WALK_LOAD_GATE=0 lifts that for
// measurement.
const vgc_walk_chunk = u32(32)
const vgc_walk_sum_len = vgc_max_markers * 16
const vgc_walk_tag_none = u8(0)
const vgc_walk_tag_recycle = u8(1)
const vgc_walk_tag_relink = u8(2)
const vgc_pool_phase_mark = u32(0)
const vgc_pool_phase_clear = u32(1)
const vgc_pool_phase_count = u32(2)
const vgc_pool_phase_sweep = u32(3)
// cx-home/v#52: the concurrent cycle's termination re-scan of the dirty and
// born spans (vgc_rescan_dirty_spans) on the pool, one span stripe a claim
const vgc_pool_phase_rescan = u32(4)
// cx-home/v#56: a stop-the-world cycle's roots on the markers (vgc_roots_plan)
const vgc_pool_phase_roots_data = u32(5)
const vgc_pool_phase_roots_stacks = u32(6)
// this cycle's root-scan markers (1: the collector alone). VGC_ROOTS_PAR=0: the
// roots and the permanent re-scan on the collector alone, as before.
__global vgc_roots_par_n = int(1)
__global vgc_roots_par = true
const vgc_rescan_chunk = u32(4)

__global vgc_walk_workers_cfg = int(-1)
// -1 = the marker count's configuration (VGC_MARK_WORKERS)
__global vgc_walk_min_spans = u64(8192)
// cx-home/v#56: below the pool's lines, the work times the stopped mutators
// (vgc_stop_weighed_cpus). VGC_STOP_WEIGH=0: the lines alone, as before.
__global vgc_stop_weigh = true
// https://github.com/cx-home/cx-core-code/issues/297: a stop that holds several
// allocating mutators fields the held floor of markers (vgc_mark_held_floor) when
// its mark is over the line (vgc_mark_par_min_ns) at any marked size, not only from
// vgc_headroom_floor_lo up (vgc_mark_plan_count). VGC_MARK_HELD_OVER_LINE=0: as before.
__global vgc_mark_held_over_line = true
// https://github.com/cx-home/cx-core-code/issues/324: a stop that weighs its work
// (vgc_stop_weighed_cpus >= 2) and is paced as one thread keeps the under-the-line
// floor of markers (four, at most the free CPUs) when its mark is over the line too
// (vgc_mark_plan_count). VGC_MARK_ONE_OVER_LINE=0: one marker per line over it, as before.
__global vgc_mark_one_over_line = true
// https://github.com/cx-home/cx-core-code/issues/324: the pacer's band reads a stop paced as
// one allocating thread with its mark counted as one marker would have run it, not as the
// wall time its markers left (vgc_pace_one_cost). VGC_PACE_ONE_WORK=0: the pause, as before.
__global vgc_pace_one_work = true
// https://github.com/cx-home/v/issues/125: a HOT one-thread stop takes the pool. A stop paced as
// one allocating thread whose collections the one-thread lift's own state reads as expensive
// (vgc_one_lifted: over the band's tenth at vgc_one_lift_after readings in a row, ended by its
// cheap rule) takes the box's free CPUs for its mark whatever the mark's work reads against the
// pool's line (0 on a busy box), fields one marker for every vgc_hot_marker_slice_ns of the
// mark's one-marker work (four at most) and keeps that count through the mark's back-off
// (vgc_stop_hot_cpus, vgc_hot_markers, vgc_mark_plan_hot_count). vgc_stop_weighed_cpus weighs a one-thread stop only from half the
// line (2.5 ms of one-marker work), so the store's journal append row (4.5-5 MB live, a 592 us
// mark in a 676 us collection every 2.1 MB) marked on ONE marker on 275 of 275 collections at
// 96,000 records: 451.3 ms against 268.5 at a 512 MB goal on pbm1; four markers on every
// collection (215 us of mark) 355.8 ms at the same peak (23.7 against 23.5 MB). Pacing is not
// touched: the band and the lift read the mark as one marker would have run it
// (vgc_pace_one_cost), so the pool does not end the state that woke it, and no goal, headroom
// or trigger moves. A one-thread program whose collections are cheap is never lifted and wakes
// no marker. VGC_ONE_HOT_POOL=0: as before.
__global vgc_one_hot_pool = true
// the last full mark's markers were the hot rule's: a hot one-thread stop the weigh left shut
// fielded two or more (vgc_mark_plan; read by vgc_hot_rate1 at the next plan and by the pacer)
__global vgc_hot_pooled = false
// https://github.com/cx-home/v/issues/125 (DESIGN design-vgc-g 13:22 ET 12-12, G1a): the mark
// work one marker of a hot one-thread stop stands for — the stop fields (work + half a slice)
// / slice markers, the nearest whole number of slices: one under 225 us, two from 225, three
// from 375, four (the cap) from 525. Four markers on EVERY hot stop cost the small marks: the
// https://github.com/cx-home/v/issues/124 walk by name (a 139 us mark) +5.0 % marginal
// instructions a page (3,313,023 -> 3,477,375: the markers spin on an emptied grey set) and
// json-codec 1 KB +3.5 % wall, while the store's journal append row (a 592 us mark) gained
// 21 % and json-codec 1 MB 9 % wall (pbm1 dvgcg/pool.log; on the row three markers read
// 368.4 ms, four 356.3, six 348.5).
const vgc_hot_marker_slice_ns = u64(150000)
// spans in the table before a walk is split; one walker per quarter of it
__global vgc_walk_rate1 = u64(0)
// ns per span of the three walks with one walker (a running mean)
__global vgc_walk_n_target = int(0)
// a reduced walker count while backing off (0 = the planned count)
__global vgc_walk_backoff = int(0)
// parallel cycles left at the reduced count
__global vgc_walk_backoff_len = int(32)
// the next back-off's length: doubles per back-off up to 1024, resets to 32
// after a parallel cycle that paid
__global vgc_walk_ncpu = int(1)
// online CPUs at init, for the load gate (vgc_box_busy)
__global vgc_walk_load_gate = true
// VGC_WALK_LOAD_GATE=0 switches the load gate off (measurement)
__global vgc_walk_nworkers_cur = int(1)
// this cycle's walker count (the collector included)
__global vgc_pool_phase = u32(0)
// the phase the pool was woken for (vgc_pool_phase_*)
__global vgc_pool_phase_n = int(1)
// the thread count of that phase; a pool slot at or past it skips the phase
__global vgc_walk_cursor = u32(0)
// cx-home/v#52: this cycle's re-scan thread count (the collector included; 1 =
// serial, the stop-the-world collector's and every diagnostic build's), whether
// the re-scan running is the termination one, the last re-scan's work (its wall
// times its threads) that sizes the next plan, and the per-thread counters
// (spans, objects, permanent young objects at vgc_rescan_sum[w * 16 + 0/1/2])
__global vgc_rescan_nworkers_cur = int(1)
__global vgc_rescan_term = false
__global vgc_rescan_last_work_ns = u64(0)
__global vgc_rescan_sum = [vgc_walk_sum_len]u64{}
// cx-home/v#56 lever 13: the objects each marker scanned in this cycle's
// parallel drains (vgc_mark_objs[w * 16], one 128-byte stride a marker), for
// the VGC_GCTRACE=2 phase line's mshare= (the busiest marker's share of the
// objects, percent; 0 when the mark ran on one marker); cleared at each
// emit
__global vgc_mark_objs = [vgc_walk_sum_len]u64{}
// cx-home/v#56 lever 13: a marker shares half its grey buffer with the idle
// markers once it holds more than this many entries (vgc_work_balance)
const vgc_work_balance_min = 4
// the next inuse_bits word to claim (reset by the collector before each walk)
__global vgc_walk_sum = [vgc_walk_sum_len]u64{}
// per-walker marked-byte sums, one per 128-byte stride (vgc_walk_sum[w * 16])
__global vgc_walk_tag = usize(0)
// per-slot sweep verdicts (allspans_cap bytes, vgc_os_alloc'd with allspans)
__global vgc_walk_active = u32(0)
// 1 while the sweep walk runs (list mutations assert 0)
__global vgc_ph_swalk_ns = u64(0)
// this cycle's sweep walk (the parallel part, join included) in ns
__global vgc_ph_sapply_ns = u64(0)
// this cycle's verdict apply (the serial list work) in ns; the rest of the
// sweep phase is the coalesce and the trim

// The live-set bound's floor scales with the allocating threads (cx-home/v#16):
// the bound holds the headroom to max(floor, live) for memory's sake, which is
// right for one thread (json-codec: RSS tracks the live set), but T threads
// fill the same headroom T times faster while a cycle's pause is set by the
// live set, so the collector's share of the wall clock grows with T (eight
// threads: a quarter or more stopped). With the floor at floor x T (under the
// flat cap) the cycle rate per thread stays what one thread pays, and past four
// threads the flat cap grows too (x ceil(T/4), at most x4: 128 MB at eight);
// the reference for a parallel workload, Python's multiprocessing, spends T
// heaps. A thread counts when it allocated since the previous cycle.
// VGC_HEADROOM_PER_THREAD=0 switches the scaling off.
__global vgc_headroom_per_thread = true
// One arena tail per allocating thread (cx-examples#403): a thread carves new
// spans from an arena no other live thread carves, so its first touches of
// fresh pages do not interleave with another thread's in one mapping. On macOS
// 28 threads first-touching 1 MB pieces of shared 64 MB mappings spent 26 s of
// system time on 13 GB where 64 MB mappings of their own spent 4 s, and 28
// xlsx parses in one process read 24 s of system time against 1.5 s for 12.
// One thread carves exactly as first fit did. VGC_ARENA_OWNER=0 switches it off.
__global vgc_arena_owner_on = true
// A thread takes an arena tail of its own only once it allocated this many
// bytes (cx-private#2056): below it, it carves the shared tails first fit. The
// rule is for threads that each first-touch a working set (#403's xlsx parses,
// a megabyte a piece); thousands of parked workers that allocate a few KB each
// claimed a fresh tail apiece, every worker's first span alone in its own
// pages (~10 KB resident a worker: cx's 4,000-worker chain read 233.5 MB, first
// fit 192.5 MB). VGC_ARENA_OWNER_MIN_KB sets it (0: every allocating thread).
__global vgc_arena_owner_min = u64(1024 * 1024)
// An owner holds its arena's tail only while it carves: a thread that carved
// none of it in this completed cycle or the last (vgc_arena_owner_cycles) leaves
// the tail to the next thread that carves. A thread that carved a few spans at
// start-up and then only waits on the one working thread held a nearly empty
// 64 MB arena the working thread mapped around: cx --from=json --to=json on the
// 300,000-record bench document committed 3 arenas where first fit commits 2.
// The arena count of one working thread is first fit's
// (bench/parallel-alloc/vgc_arena_owner_idle_test.v).
__global vgc_arena_owner_cycles = u64(1)
// markers this cycle, the collector included
// Soft heap limit (bytes; VGC_MEMLIMIT_MB overrides): the pacer goal is clamped
// here so collection always engages well before the physical arena ceiling.
// Go's GOMEMLIMIT analog for the backstop collector. The default is a PINNED
// explicit constant (vgc_default_soft_limit = 2 GB), deliberately NOT derived
// from the arena capacity any more: raising the architectural ceiling to 64 GB
// (cx #282) must not silently move the pacing default from 2 GB to 32 GB. A
// live set past the soft limit still makes guaranteed progress — the cx #272
// progress guard paces at marked + marked/16 — just under tight collection;
// genuinely multi-GB deployments raise VGC_MEMLIMIT_MB deliberately.
__global vgc_heap_soft_limit = u64(2) * 1024 * 1024 * 1024

// The pinned soft-limit default (see vgc_heap_soft_limit). vgc_init re-applies
// it because _vinit zero-initializes __globals regardless of the source
// initializer (the vgc_heap note above).
const vgc_default_soft_limit = u64(2) * 1024 * 1024 * 1024

// The CPU limiter's state past the soft limit (vgc_update_trigger, cx-examples#403): the
// minimum budget over the live set is marked/16 << vgc_limit_shift, 0..4.
__global vgc_limit_shift = u32(0)
// VGC_CPU_LIMIT=0 switches the limiter off (the budget stays marked/16 past the limit).
__global vgc_cpu_limit = true
// The limiter's step-up threshold (cx-examples#403): a cycle whose collector time times
// this reached the mutators' wall time doubles the budget. 4 = a stop of a fifth of the
// wall time (every mutator waits through it); VGC_CPU_LIMIT_DIV=1 is 70cb3f5f5's
// pause >= interval. vgc_init re-applies the default (_vinit zeroes __globals).
__global vgc_cpu_limit_div = u64(4)
const vgc_default_cpu_limit_div = u64(4)
// ── cx #71 ADAPTIVE PACER HEADROOM ──────────────────────────────────────────
// vgc_headroom is how many bytes of net heap growth beyond the marked (live)
// set the pacer allows before the next backstop cycle. It REPLACES the fixed
// 256 MB absolute trigger floor + check-time per-thread additive, which were a
// pure space-for-throughput trade: a tight allocate/discard loop with an O(1)
// live set accumulated dead transients all the way to the floor (plus 128 MB x
// live_threads on servers) before the first collection, so RSS rode the trigger
// (boehm keeps the same loop bounded within a few MB) and every allocation-heavy
// call site needed a manual gc_collect() crutch (cx #52 fd-streaming writes,
// #57/#131 http reactors).
// The headroom is ADAPTIVE instead of fixed: after every cycle the pacer
// compares the cycle's STW cost against the mutator time since the previous
// cycle (vgc_update_trigger). While GC overhead stays under ~2% of wall time
// the headroom halves (collections are cheap — collect eagerly, RSS tracks the
// live set the way boehm's allocation-driven trigger does); above ~10% it
// doubles (collections are expensive — buy back throughput with space, up to
// the small flat vgc_headroom_cap, clamped at the soft limit; see the cap's doc
// for why growing further is pure space burn). The band is deliberately
// TIME-generous, like boehm: space stays near the live set unless GC time is
// severe.
// VGC_NEXT_GC_MB (which used to set the fixed floor) now PINS the headroom at
// the given size — adaptation off — preserving its test/ops semantics of "GC
// about every N MB of growth", deterministically.
__global vgc_headroom = u64(8) * 1024 * 1024
__global vgc_headroom_min = u64(8) * 1024 * 1024
__global vgc_headroom_pinned = false

// vgc_pin_headroom pins the pacer at a fixed trigger headroom of `bytes`, no adaptation — what
// VGC_NEXT_GC_MB does at the run time's start, and what gc_pin_headroom_mb does for a program
// (https://github.com/cx-home/cx-platform-store/issues/59: cx store-serve pins its daemon). The
// value is the ceiling base too, so the pinned headroom is never clamped below itself. A pin set
// after start takes effect at the next collection's trigger.
fn vgc_pin_headroom(bytes u64) {
	vgc_base_floor = bytes
	vgc_headroom = bytes
	vgc_headroom_min = bytes
	vgc_headroom_pinned = true
}

// vgc_set_gc_percent sets the GOGC term vgc_update_trigger reads (gc_set_percent,
// VGC_GC_PERCENT) and answers the previous one; 0 or a negative value leaves it and answers it.
// https://github.com/cx-home/cx-platform-fabric/issues/5: a hosted fabric-serve daemon marks
// 4-6 MB and paced to twice that with its headroom pinned at 2 MB.
fn vgc_set_gc_percent(percent int) int {
	prev := vgc_heap.gc_percent
	if percent > 0 {
		vgc_heap.gc_percent = percent
	}
	return prev
}

// vgc_goal_floor_bytes is a floor under the pacer's goal (the marked set plus its extra) and under
// a minor's trigger, while a program asks for one (gc_set_goal_floor_mb); 0: none, the pacing as
// it adapts. Unlike the pin (vgc_pin_headroom, for the life of the process) it is taken back: cx's
// columnar bulk session sets it at its first put-docs call and its close clears it
// (https://github.com/cx-home/cx-core-code/issues/324: the calls allocate the same bytes for a
// cx build --native program's rows and the walker's, but the native process marks 5-45 MB inside
// them and the walker's 45-80 MB, so at the same GOGC term it collected ~1.8x as often).
__global vgc_goal_floor_bytes = u64(0)

// vgc_set_goal_floor sets the floor (0 clears it) and answers the previous one.
fn vgc_set_goal_floor(bytes u64) u64 {
	prev := vgc_goal_floor_bytes
	vgc_goal_floor_bytes = bytes
	return prev
}

// vgc_goal_floor_extra answers the growth the next collection waits for over a marked set of
// `marked` bytes: `extra`, or what brings the goal up to `floor` when marked + extra is under it.
@[inline]
fn vgc_goal_floor_extra(extra u64, marked u64, floor u64) u64 {
	if floor > marked && extra < floor - marked {
		return floor - marked
	}
	return extra
}

// vgc_prog_headroom_floor is a floor under the growth the next collection waits for over its
// marked set, while a program asks for one (gc_set_headroom_floor_mb,
// https://github.com/cx-home/v/issues/125); 0: none, the pacing as it adapts. The goal floor above
// is under the GOAL (a process that marks more grows less before a collection); this one is under
// the HEADROOM: no more than one collection per `floor` bytes of growth whatever the marked set,
// and fewer where the pacer's own terms ask for more. The flat budget below replaces every term,
// so a process that marks 100 MB would collect every `budget` bytes under it; under this floor it
// keeps its GOGC term. cx's journal append (bar 1's row of the issue: one thread, ~5 MB live,
// 2 KB allocated a record, ~4 MB a millisecond) paced at the one-thread lift's 2 MB and collected
// 805 times over 768,000 records, 521.6 ms against Python's 409.7; at a fixed 6 MB of headroom 256
// times, 411.5 ms, its peak 18.14 MB against a bar of 18.62 (pbm1 cell p4j-t1; 4 MB misses the
// time, 8 MB the peak). No rule of the pacer finds that size (the lift at the whole marked set was
// read on 12-12 and held neither row); the store asks for it for the stretch of its append.
// An operator's pin (VGC_NEXT_GC_MB, gc_pin_headroom_mb) is left as set: no floor under it.
__global vgc_prog_headroom_floor = u64(0)

// vgc_prog_headroom_cap is the heap the floor above may ask for (gc_set_headroom_floor_cap_mb,
// https://github.com/cx-home/v/issues/125 slice S1c-V); 0: none, the floor as set whatever is
// marked. The flat floor fits a process that marks ~5 MB (two collections in three go) and costs
// one that marks more: cx's connector row marks 14 to 15 MB, its own term is 4 MB, and the 6 MB
// floor bought it 3 to 5 collections of 89 for 2.25 to 3 MB of peak
// (https://github.com/cx-home/cx-platform-store/issues/212, cells pbm1-ps212p3c-t and -s4). Under
// the cap the floor is the smaller of itself and (cap - marked): whole up to cap - floor marked,
// then less by what is marked over that, none from the cap on. No step: a process just over a
// bound paces as one just under it.
__global vgc_prog_headroom_cap = u64(0)

// vgc_set_headroom_cap sets the floor's cap (0 clears it) and answers the previous one.
fn vgc_set_headroom_cap(bytes u64) u64 {
	prev := vgc_prog_headroom_cap
	vgc_prog_headroom_cap = bytes
	return prev
}

// vgc_headroom_floor_under answers the floor a collection that marked `marked` gets under `cap`:
// `floor` with no cap, else the smaller of it and what the cap leaves over the marked set.
@[inline]
fn vgc_headroom_floor_under(floor u64, marked u64, cap u64) u64 {
	if cap == 0 || floor == 0 {
		return floor
	}
	if marked >= cap {
		return 0
	}
	left := cap - marked
	return if left < floor { left } else { floor }
}

// vgc_set_headroom_floor sets the floor (0 clears it) and answers the previous one.
fn vgc_set_headroom_floor(bytes u64) u64 {
	prev := vgc_prog_headroom_floor
	vgc_prog_headroom_floor = bytes
	return prev
}

// vgc_headroom_floor_extra answers the growth the next collection waits for: `extra`, or `floor`
// when extra is under it and the headroom is not pinned.
@[inline]
fn vgc_headroom_floor_extra(extra u64, floor u64, pinned bool) u64 {
	if !pinned && extra < floor {
		return floor
	}
	return extra
}

// vgc_headroom_floor_selftest checks vgc_headroom_floor_extra
// (bench/parallel-alloc/vgc_headroom_floor_test.v): 0 = ok, else the number of the first failed
// case.
pub fn vgc_headroom_floor_selftest() u32 {
	mb := u64(1) << 20
	// the journal row: a 2 MB lift under a 6 MB floor waits for 6 MB
	if vgc_headroom_floor_extra(2 * mb, 6 * mb, false) != 6 * mb {
		return 1
	}
	// a term over the floor stands (37 MB marked at GOGC 100)
	if vgc_headroom_floor_extra(37 * mb, 6 * mb, false) != 37 * mb {
		return 2
	}
	// no floor: the term
	if vgc_headroom_floor_extra(2 * mb, 0, false) != 2 * mb {
		return 3
	}
	// an operator's pin is left as set, under the floor or over it
	if vgc_headroom_floor_extra(2 * mb, 6 * mb, true) != 2 * mb || vgc_headroom_floor_extra(8 * mb, 6 * mb, true) != 8 * mb {
		return 4
	}
	// the cap: whole under cap - floor marked (the journal row, ~5 MB), what the cap leaves
	// over it (8 MB marked), none from the cap on (the connector row, 14 MB); no cap: the floor
	if vgc_headroom_floor_under(6 * mb, 5 * mb, 12 * mb) != 6 * mb
		|| vgc_headroom_floor_under(6 * mb, 6 * mb, 12 * mb) != 6 * mb {
		return 5
	}
	if vgc_headroom_floor_under(6 * mb, 8 * mb, 12 * mb) != 4 * mb {
		return 6
	}
	if vgc_headroom_floor_under(6 * mb, 12 * mb, 12 * mb) != 0
		|| vgc_headroom_floor_under(6 * mb, 14 * mb, 12 * mb) != 0 {
		return 7
	}
	if vgc_headroom_floor_under(6 * mb, 14 * mb, 0) != 6 * mb
		|| vgc_headroom_floor_under(0, 5 * mb, 12 * mb) != 0 {
		return 8
	}
	// the capped floor under a term: the connector row keeps its 4 MB, the journal row gets 6
	if vgc_headroom_floor_extra(4 * mb, vgc_headroom_floor_under(6 * mb, 14 * mb, 12 * mb), false) != 4 * mb {
		return 9
	}
	if vgc_headroom_floor_extra(2 * mb, vgc_headroom_floor_under(6 * mb, 5 * mb, 12 * mb), false) != 6 * mb {
		return 10
	}
	return 0
}

// vgc_flat_budget_bytes is a flat budget between collections while a program asks for one
// (gc_set_flat_budget_mb, https://github.com/cx-home/cx-platform-store/issues/99); 0: none, the
// pacing as it is. vgc_flat_prev_marked is the marked set of the collection before (the smaller
// of the two is the budget's base), vgc_flat_early that the last goal sat under its marked set.
__global vgc_flat_budget_bytes = u64(0)
__global vgc_flat_prev_marked = u64(0)
__global vgc_flat_early = false

// vgc_set_flat_budget sets the budget (0 clears it) and answers the previous one; the last
// collection's marked set is the first base.
fn vgc_set_flat_budget(bytes u64) u64 {
	prev := vgc_flat_budget_bytes
	if bytes > 0 && prev == 0 {
		vgc_flat_prev_marked = C.vgc_atomic_load_u64(&vgc_heap.heap_marked)
		vgc_flat_early = false
	}
	vgc_flat_budget_bytes = bytes
	return prev
}

// vgc_flat_goal answers the goal under a flat budget of `budget` bytes for a collection that
// marked `marked` after one that marked `prev`, and whether it is an EARLY goal (under marked +
// budget / 8): the smaller of the two marked sets + budget, so a set alive for one collection
// raises the goal by nothing and the next collection comes at once to confirm it. An early goal
// right after an early one (`prev_early`) is marked + budget / 8 instead: real growth then
// collects at most twice per budget, never back to back.
fn vgc_flat_goal(marked u64, prev u64, budget u64, prev_early bool) (u64, bool) {
	base := if prev < marked { prev } else { marked }
	goal := base + budget
	room := budget / 8
	if goal < marked + room {
		if prev_early {
			return marked + room, false
		}
		return goal, true
	}
	return goal, false
}

// vgc_pinned_headroom_mb answers the pinned headroom in MB, 0 while the pacer adapts.
fn vgc_pinned_headroom_mb() int {
	if vgc_headroom_pinned {
		return int(vgc_headroom / (1024 * 1024))
	}
	return 0
}
// ── VGCG-1 GROW GATE: collect before carving an arena near the goal ─────────
// An arena is never released, so the arena the heap carves for the LAST
// stretch of a cycle's growth stays resident for the life of the process —
// and the cycle's garbage, freed a moment later, sits pooled beside it. Which
// cycle lands on an arena boundary is a phase of the workload: cx's 300k-record
// JSON convert read 2.49x peak RSS / marked on 4660968c34 and 2.68x on
// 62bcd55cf (one arena more over the same live set), and a sweep of the first
// trigger moved both between 2.2x and 2.7x (cx-private batch I-1; the bar is
// 1226-a's 2.5x). The gate: when vgc_span_alloc finds no pooled span and no
// room in the carved arenas, and the heap has already grown
// vgc_grow_gate_pct % of the way from the last marked set to the goal, the
// carve is deferred to ONE collection (vgc_span_alloc returns nil; its callers'
// reclaim-and-retry path collects and retries), so the cycle's garbage serves
// the growth from the arenas the heap has. Bounded cost: it fires at most once
// per cycle, only when an arena would be carved, never while a
// reclaim-and-retry loop runs (vgc_grow_gate_hold: the retry after the gate's
// own collection carves if it must, so the loop's OOM verdict is unchanged),
// never while the goal is clamped near the marked set, and never before
// vgc_init or during a collection. Measured on
// cx's convert gauges at 30 % (peak RSS / marked, VGC_NEXT_GC_MB default and
// 36/40/48/56/64): JSON 1.84-2.07x and XML 2.01-2.33x, against 2.24-2.68x and
// 2.29-2.39x without it; vgc_grow_gate_test.v 2.03x -> 1.39x.
// While the live set still grows (below) the gate only probes at the cycle's
// last carve (cx-home/v#7), so it serves a set that has stopped growing.
// VGC_GROW_GATE_PCT overrides (0 disables).
__global vgc_grow_gate_pct = u64(30)
__global vgc_grow_gate_cycle = u64(0)
__global vgc_grow_gate_fired = false
__global vgc_grow_gate_hold = u32(0)
// atomic: reclaim-and-retry loops in flight
// The gate pays only where a collection finds garbage the growth can reuse —
// a live set that has stopped growing. While the live set still grows (the
// last collection marked more than vgc_grow_gate_growth_pct % over the one
// before it), a deferred carve buys a full collection of a set that is
// mostly still live, and the trigger recompute after it shortens the next
// cycle: `cx fmt` of an 8k-record document took 15 collections instead of 10
// (+15 % wall, perf-ratchet tooling.fmt_8k_ms, cx-private batch I-1). So the
// gate stands down until a collection shows the growth has flattened.
// VGC_GROW_GATE_GROWTH_PCT overrides (decimal 0..100).
__global vgc_grow_gate_growth_pct = u64(10)
__global vgc_grow_gate_prev_marked = u64(0)
// the marked set one collection back
// cx-home/v#7: the history cannot tell a set that has just stopped growing
// from one that still grows — a set built and then held over a stream of
// transients, with no collection or one collection after the build, reads as
// growing and the gate stood down (carved high-water 2.42x against the gate's
// 2.00x after two collections). While the set reads as growing, the gate
// fires for the cycle's LAST carve only (the arena would not fill before the
// goal) and only past vgc_grow_gate_growing_pct % of the way to the goal; its
// collection is a probe. A probe that finds the cycle's allocation mostly live
// (at least half of it survived) does not shorten the next cycle: the budget it
// cut (the goal minus the heap at the probe) is added to the next goal
// (vgc_update_trigger), so a growing heap takes the collections it took with
// the gate off. A probe that finds garbage is the gate's ordinary collection.
// The credit holds for every gate collection, so a set growing a few percent
// per cycle (under vgc_grow_gate_growth_pct, read as flat) is not shortened
// either.
// VGC_GROW_GATE_GROWING_PCT overrides (0: stand down while growing).
__global vgc_grow_gate_growing_pct = u64(50)
// cx-private#1916: the gates' RATE. A grow- or frag-gate collection ends its
// cycle `cost` per-mille of the cycle's budget early, so a heap gated every
// cycle pays in collections what it saves in arenas: a webhook door (70 MB
// marked, goal 140 MB, two full 64 MB arenas, ~40 MB pooled in the wrong
// shapes) was gated in 94 of 185 cycles at 74-121 MB live, +20 % collections
// and its pickup row +12 % for 7 MB less RSS. The gates spend a credit: two
// cycle budgets to start (a one-shot program's gated cycles are what the gates
// are for — cx-private#1793's convert gauges, cx-home/v#7's json 300k / fmt
// 8k rows), plus vgc_grow_gate_rate_pct % of a budget per collection, capped
// at two budgets. A collector whose last pause was at most 1/10 of the
// interval before it (the pacer's own cheap-enough line) gates for free (the extra collections cost little: the
// noscan stream of vgc_grow_gate_test.v pauses ~2 ms per cycle; the door paid
// ~32 ms). A gate without credit stands down and the heap carves — the arena
// that ends the gating — so a costly heap that would be gated every cycle adds
// at most rate_pct % collections. VGC_GROW_GATE_RATE_PCT overrides (0..100;
// 100 restores a gate on every cycle).
__global vgc_grow_gate_rate_pct = u64(10)
__global vgc_grow_gate_credit = u64(2000)
__global vgc_gate_last_pause = u64(0)
// ns, the last cycle's pause (vgc_update_trigger)
__global vgc_gate_last_interval = u64(0)
// ns, the mutator interval before it
__global vgc_grow_gate_probe_armed = false
__global vgc_grow_gate_probe_marked = u64(0)
__global vgc_grow_gate_probe_live = u64(0)
__global vgc_grow_gate_probe_goal = u64(0)
// ── FRAG GATE + POOL DEFRAG (cx-private #1892) ─────────────────────────────
// The pool coalesces a freed span only with pooled neighbours of at least
// vgc_pool_merge_min pages and of the same decommit state (vgc_put_free_span),
// which keeps the exact-fit size-class pools churn-free but lets the pool
// fragment: a parse/emit loop over a 1 MB document read 6,000-9,000 pooled
// pages (50-70 MB) whose largest span was 16-178 pages when a 33-257 page
// request (the emitter's growing buffer) found no run and carved a fresh
// 64 MB arena — so the process's peak stepped by an arena's touched pages
// depending on where in the run that request landed (json-codec peak-1mb
// 160-194 MB across N and across builds that change no runtime code). The
// gate: when vgc_span_alloc must carve a new arena while the pool already
// holds at least twice the request and an eighth of an arena, the carve is
// deferred to ONE collection (once per cycle, never inside a reclaim-and-retry
// loop — vgc_grow_gate_hold — the same contract as the grow gate above), and
// that collection's sweep runs vgc_pool_defrag: every run of adjacent pooled
// spans in an arena becomes one span, whatever its size or decommit state (a
// mixed run is recommitted — a no-op on POSIX, where trimmed pages fault back
// zero-filled). The retry then finds the run; when it cannot (the free pages
// are not adjacent), it carves as before, one collection later.
// The grow gate (above) is tried first and its retry runs under
// vgc_grow_gate_hold, where this gate stands down, so a grow-gate deferral
// whose request the pool could hold (vgc_frag_pool_covers) requests the same
// defragmenting sweep (cx-home/v#12).
// VGC_FRAG_GATE=0 turns the frag gate off (decimal 0..100; any other value in
// range keeps it on) — the A/B of bench/parallel-alloc/vgc_frag_gate_growing_test.v.
__global vgc_frag_gate_on = u64(1)
// The frag gate fires only once the cycle has run vgc_frag_gate_late_pct of
// the way from the marked set to the goal: its collection then advances the
// next one by at most that share of a cycle (cx-private #1914). 0: anywhere.
// VGC_FRAG_GATE_LATE_PCT overrides (decimal 0..100).
__global vgc_frag_gate_late_pct = u64(0)
__global vgc_frag_gate_cycle = u64(0)
__global vgc_frag_gate_fired = false
__global vgc_defrag_pending = u32(0)
// atomic: a gate deferred a carve; the next sweep defragments
// ── IDLE-RUN COALESCE (cx-home/v#14) ───────────────────────────────────────
// The frag gate above fires only before a NEW-ARENA carve. A program whose
// transients grow through the size classes (pi-digits' limbs: a freed span of
// one page count cannot serve the next class's request) carves fresh pages
// from the arena it already has while the pool holds tens of MB of exactly
// those freed spans: under vgc_pool_merge_min they never coalesce at free
// time, so no pooled run ever covers the next request and the bump pointer
// ratchets beside them (pi-digits 3000 at an 8 MB floor: a 9 MB goal and a
// 3.4 MB in-use set every cycle, the hot pool 5 -> 21 MB, 835 -> 2440 span
// descriptors; cx-home/v#14).
// The rule: an IN-ARENA carve of a pooled-size request while the pool (hot +
// cold) holds at least max(vgc_idle_defrag_min_pool, 4 x the request) asks
// the next sweep, once per cycle, to merge the pool's adjacent runs — but
// only runs of spans that have sat pooled through at least one full mutator
// epoch (vgc_idle_defrag_age cycles: pooled by an EARLIER sweep and not
// re-popped since). That age test is what keeps cx #360's thrash out: the
// thrash was the per-size working set (freed every sweep, re-popped every
// epoch) merged into big blocks the next epoch split straight back, which
// pushed hot_loop's t4 equilibrium from 44 MB to ~151 MB. A span re-popped
// every epoch is never older than the sweep that freed it, so it never
// qualifies; the spans that do qualify are the ones nothing has asked for
// in an epoch, and the best-fit split (vgc_get_free_span) hands the merged
// run to the next size instead of a fresh carve. No carve is deferred and no
// collection is forced: the merge rides the next cycle's sweep, where the
// STW page-map walk (vgc_pool_defrag) is already the frag gate's contract.
__global vgc_idle_defrag_cycle = u64(0)
__global vgc_idle_defrag_fired = false
__global vgc_idle_defrag_pending = u32(0)
// atomic: an in-arena carve beside an idle pool; the next sweep merges the
// pool's idle runs
__global vgc_idle_defrag_merged_kb = u64(0)
// KB merged into runs by the last sweep's defrag (either gate); the trace's
// `merged=` field
// The pool must hold this much before a carve asks for the merge: below it
// the walk is not worth a sweep's time and the carve is the cheaper answer.
const vgc_idle_defrag_min_pool = u64(4) * 1024 * 1024
// Cycles a span must have sat pooled before the idle defrag merges it: one
// means pooled by an earlier sweep and not re-popped through the epoch since.
const vgc_idle_defrag_age = u32(1)
// Cycle timestamps for the overhead measurement (collector-only writes: t0 is
// stamped by the thread that won the gc_phase CAS; last_end in the STW
// trigger recompute — never touched on the allocation path).
__global vgc_gc_t0 = u64(0)
__global vgc_gc_last_end = u64(0)
// cx-home/v#42: the collecting thread's CPU clock at t0 (0: no CPU clock, the
// pacer judges by wall time). VGC_PACER_WALL=1 restores the wall-time pacer.
// VGC_TEST_COLLECTOR_STALL_US: the collector sleeps that long inside each
// cycle — a test's stand-in for a busy box keeping it off its core (off-CPU
// time in the pause, none in the work).
__global vgc_gc_cpu_t0 = u64(0)
__global vgc_pacer_wall = u64(0)
__global vgc_test_stall_us = u64(0)
// cx-home/v#42 (FreeBSD CI): the collecting thread's CPU time inside its waits
// this cycle — the park and ack waits of the stop, the pool's join, slot 0's
// idle wait for the markers. They spin (cpu_pause, sched_yield), so on a busy
// box a collector waiting for descheduled threads bills CPU for the box's
// contention, not for the collection's work (FreeBSD's 4-vCPU runner at 4
// jobs: 179-790 ms of CPU in a cycle whose work is ~3 ms). The pacer's pause is
// the cycle's CPU less this.
__global vgc_gc_wait_cpu = u64(0)

// ── #58 SCANNED-WINDOW SHADOW (-d vgc_spcheck) ──────────────────────────────
// Per-thread snapshot of the [stack_lo, stack_hi] range the collector actually
// scanned at the most recent GC, plus whether the thread was a cooperative
// parker (stopped==1) or a signal-suspended straggler. On a bf1 UAF catch the
// reading mutator compares the SOURCE map struct's address and its current
// frame depth against its own last-scanned window — a holder frame below the
// scanned lo is the root-miss, localized. Written only under STW; read only on
// the rare catch path — cannot mask.
__global vgc_spchk_lo = [vgc_spchk_slots]usize{}
__global vgc_spchk_hi = [vgc_spchk_slots]usize{}
__global vgc_spchk_cyc = [vgc_spchk_slots]u64{}
__global vgc_spchk_parked = [vgc_spchk_slots]u64{}

// vgc_map_backing_status: #58 cx_envcheck probe support. Reports whether a live
// map's key/value backing arrays are still ALLOCATED in the vgc heap. An
// interpreter-held env whose bindings map has a freed (alloc-bit-clear) backing
// array is the sweep-while-live UAF caught at its source. Packed result:
// byte0 = keys status (bit0 alloc, bit1 span in_use, 0xff = not a heap ptr),
// byte1 = values status, bytes2-5 = map len (u32).
// The map-dereferencing body compiles only under -d cx_envcheck (its sole
// callers are envcheck probes): always-on, it forced `struct map`/DenseArray
// retention into MAP-FREE programs — where the emission gate (used_maps == 0)
// correctly elides them, producing orphaned over-incomplete-type C (cx #345).
// Without the define the probe answers "not a heap ptr" for both arrays.
@[markused]
pub fn vgc_map_backing_status(mp voidptr) u64 {
	$if cx_envcheck ? {
		mut ks := u64(0xff)
		mut vs := u64(0xff)
		mut mlen := u64(0)
		unsafe {
			m := &map(mp)
			mlen = u64(u32(m.len))
			if usize(voidptr(m.key_values.keys)) >= vgc_arena_lo
				&& usize(voidptr(m.key_values.keys)) < vgc_arena_hi {
				ks = vgc_is_allocated(voidptr(m.key_values.keys)) & 3
			}
			if usize(voidptr(m.key_values.values)) >= vgc_arena_lo
				&& usize(voidptr(m.key_values.values)) < vgc_arena_hi {
				vs = vgc_is_allocated(voidptr(m.key_values.values)) & 3
			}
		}
		return ks | (vs << 8) | (mlen << 16)
	} $else {
		_ := mp
		return 0xff | (0xff << 8)
	}
}

// vgc_spchk_self: #58 cx_envcheck support — this thread's scanned-window shadow
// from the most recent GC: (cache_idx, lo, hi, cycles_since, parked). Valid only
// when the collector snapshots the shadow (-d vgc_spcheck builds); otherwise
// returns zeros. Lets an eval-side probe test whether an address it holds live
// was inside the window the collector actually scanned.
@[markused]
pub fn vgc_spchk_self() (int, usize, usize, u64, u64) {
	cidx := C.vgc_get_cache_idx()
	if cidx < 0 || cidx >= 64 {
		return -1, usize(0), usize(0), u64(0), u64(0)
	}
	return cidx, vgc_spchk_lo[cidx], vgc_spchk_hi[cidx], u64(vgc_heap.gc_cycle) - vgc_spchk_cyc[cidx], vgc_spchk_parked[cidx]
}

// vgc_addr_status: #58 cx_envcheck support — packed vgc view of an arbitrary
// address: 0xff = not in the arena; else bit0 = alloc-bit set, bit1 = span
// in_use (vgc_is_allocated low bits).
@[markused]
pub fn vgc_addr_status(p voidptr) u64 {
	if usize(p) < vgc_arena_lo || usize(p) >= vgc_arena_hi {
		return 0xff
	}
	return vgc_is_allocated(p) & 3
}

// vgc_explicit_free_ra: #58 cx_envcheck support — was `p` (an object base)
// explicitly freed recently? Scans the -d vgc_freering ring newest→oldest and
// returns the freeing call's ra1 (the codegen free site) or 0 if not found
// (=> the alloc-bit clear came from the GC sweep). Zero unless the build also
// carries -d vgc_freering.
@[markused]
pub fn vgc_explicit_free_ra(p voidptr) u64 {
	$if vgc_freering ? {
		total := C.vgc_atomic_load_u32(&vgc_freering_idx)
		mut n := u32(vgc_freering_size)
		if total < n {
			n = total
		}
		for k in 0 .. int(n) {
			i := int((total - 1 - u32(k)) & u32(vgc_freering_size - 1))
			rp := vgc_freering_ptrs[i]
			if rp != 0 && usize(p) >= rp && usize(p) - rp < 64 {
				return u64(vgc_freering_ra1s[i])
			}
		}
	}
	return 0
}

// vgc_map_keys_ptr: #58 cx_envcheck support — the raw keys backing pointer of a
// map, for ring lookups / correlation from outside builtin.
// Body compiles only under -d cx_envcheck — see vgc_map_backing_status (cx #345).
@[markused]
pub fn vgc_map_keys_ptr(mp voidptr) voidptr {
	$if cx_envcheck ? {
		unsafe {
			m := &map(mp)
			return voidptr(m.key_values.keys)
		}
	} $else {
		_ := mp
		return unsafe { nil }
	}
}

// vgc_current_sp: #58 cx_envcheck support — the caller's REAL stack pointer via
// the C-level vgc_real_sp(). (A V-level `&local` probe gets heap-boxed by escape
// analysis the moment its address is taken, yielding an arena address — which
// silently invalidated an earlier above/below-frame discriminator.)
@[markused]
pub fn vgc_current_sp() usize {
	return usize(C.vgc_real_sp())
}

__global vgc_envchk_last = usize(0)

// vgc_envcheck_dedupe: true iff `p` differs from the previously reported env
// (racy across threads by design — a diagnostic dedupe, not a correctness gate).
@[markused]
pub fn vgc_envcheck_dedupe(p usize) bool {
	if p == vgc_envchk_last {
		return false
	}
	vgc_envchk_last = p
	return true
}

// ── #58 BIRTH REGISTRY (-d vgc_birthcheck) ──────────────────────────────────
// Direct-mapped: ptr -> gc_cycle at allocation, for victim-class objects.
// Collisions overwrite (younger birth wins — fine: we only ask about recent
// allocations). Lookup miss => born before the table wrapped (old object).
// The three tables (6 MB) are vgc_os_alloc'd on the first record — only a
// -d vgc_birthcheck build ever records — so a default build carries no 6 MB
// of BSS, and the conservative data-segment root scan does not walk 6 MB of
// diagnostic words every cycle (cx-home/v#15: that walk was ~0.8 ms per
// collection at a 1 MB live set, and it kept the pages resident).
const vgc_birth_cap = 262144

__global vgc_birth_ptr = &usize(unsafe { nil })
__global vgc_birth_cyc = &u64(unsafe { nil })
__global vgc_birth_span = &usize(unsafe { nil })
// descriptor identity at claim time

@[inline]
fn vgc_birth_record(addr usize, span_ptr usize) {
	if vgc_birth_ptr == unsafe { nil } {
		vgc_birth_ptr = &usize(C.vgc_os_alloc(usize(sizeof(usize)) * usize(vgc_birth_cap)))
		vgc_birth_cyc = &u64(C.vgc_os_alloc(usize(sizeof(u64)) * usize(vgc_birth_cap)))
		vgc_birth_span = &usize(C.vgc_os_alloc(usize(sizeof(usize)) * usize(vgc_birth_cap)))
	}
	i := int((u64(addr) * u64(0x9E3779B97F4A7C15)) >> 46)
	unsafe {
		vgc_birth_ptr[i] = addr
		vgc_birth_cyc[i] = u64(vgc_heap.gc_cycle)
		vgc_birth_span[i] = span_ptr
	}
}

// vgc_birth_span_of: the span DESCRIPTOR that carved `p` at its recorded birth,
// 0 if unknown. A mismatch with the CURRENT vgc_find_span(p) answer = two
// descriptors covering the same address range (span aliasing) — the same
// memory served twice; every "wild bit clear" symptom follows.
@[markused]
pub fn vgc_birth_span_of(p voidptr) usize {
	if vgc_birth_ptr == unsafe { nil } {
		return 0
	}
	i := int((u64(usize(p)) * u64(0x9E3779B97F4A7C15)) >> 46)
	if unsafe { vgc_birth_ptr[i] } != usize(p) {
		return 0
	}
	return unsafe { vgc_birth_span[i] }
}

// vgc_find_span_addr: the current descriptor address for `p` (0 = none).

// vgc_noscan_probe reports to a test whether the span holding p is a noscan
// span (cx-home/v#56: the verifier's missed words lay in a scanned buffer of
// a map's metas shape).
@[markused]
pub fn vgc_noscan_probe(p voidptr) bool {
	sp := vgc_find_span(p)
	return sp != unsafe { nil } && sp.noscan
}

// vgc_map_metas_noscan_probe reports to a test whether a map's metas lie in
// a noscan span; m is the address of the map value.
pub fn vgc_map_metas_noscan_probe(m voidptr) bool {
	mm := unsafe { &map(m) }
	return vgc_noscan_probe(mm.metas)
}

// vgc_map_metas_addr_probe reports to a test the address of a map's metas.
pub fn vgc_map_metas_addr_probe(m voidptr) usize {
	mm := unsafe { &map(m) }
	return usize(mm.metas)
}

pub fn vgc_find_span_addr(p voidptr) usize {
	sp := vgc_find_span(p)
	if sp == unsafe { nil } {
		return 0
	}
	return usize(voidptr(sp))
}

// vgc_birth_delta: cycles between `p`'s recorded birth and now; -1 = unknown.
@[markused]
pub fn vgc_birth_delta(p voidptr) i64 {
	if vgc_birth_ptr == unsafe { nil } {
		return -1
	}
	i := int((u64(usize(p)) * u64(0x9E3779B97F4A7C15)) >> 46)
	if unsafe { vgc_birth_ptr[i] } != usize(p) {
		return -1
	}
	return i64(u64(vgc_heap.gc_cycle) - unsafe { vgc_birth_cyc[i] })
}

// ── #58 BIT-WATCH (-d vgc_birthcheck) ───────────────────────────────────────
// Per-thread one-slot watch on the MOST RECENT victim-class allocation's alloc
// bit: (bitmap byte address, mask, object addr). Every site that can clear an
// alloc bit checks the watch first and names itself:
//   0xc1ea1 = vgc_free (explicit)      0xc1ea2 = sweep garbage-clear
//   0xc1ea3 = span reset/recycle       (value = the watched object address)
// Direct attribution — no inference. Racy one-slot-per-thread by design.
__global vgc_bw_byte = [64]usize{}
// address of the alloc_bits byte
__global vgc_bw_mask = [64]u8{}
__global vgc_bw_addr = [64]usize{}

@[inline]
fn vgc_bw_arm(byte_addr usize, mask u8, obj usize) {
	idx := C.vgc_get_cache_idx()
	if idx >= 0 && idx < 64 {
		vgc_bw_byte[idx] = byte_addr
		vgc_bw_mask[idx] = mask
		vgc_bw_addr[idx] = obj
	}
}

// vgc_bw_check: does clearing `mask` at `byte_addr` hit ANY thread's watched
// bit? Called only from the (rare relative to allocation) clear sites.
fn vgc_bw_check(byte_addr usize, mask u8, who u64) {
	for i in 0 .. 64 {
		if vgc_bw_byte[i] == byte_addr && (vgc_bw_mask[i] & mask) != 0 {
			C.vgc_say(who, u64(vgc_bw_addr[i]))
			if who == 0xc1ea2 {
				// The sweep is about to free a watched (recently-born) object:
				// answer, AT THIS EXACT INSTANT under the same STW, where its base
				// pointer lives — 0x10c1 word-address on a frozen stack (+0x10c9
				// thread), 0x10c2 in a parked thread's captured registers, 0x10c3
				// NOWHERE the collector looks (a true orphan at free time).
				vgc_bw_whereis(vgc_bw_addr[i])
			}
		}
	}
}

fn vgc_bw_whereis(obj usize) {
	mut found := false
	self_idx := C.vgc_get_cache_idx()
	for ti in 0 .. vgc_heap.ncaches {
		if ti == self_idx {
			continue // the collector's own frames legitimately reference sweep victims
		}
		tc := unsafe { vgc_cache(ti) }
		if !tc.registered || tc.stack_lo == 0 || tc.stack_hi <= tc.stack_lo {
			continue
		}
		mut w := (tc.stack_lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
		for w + sizeof(usize) <= tc.stack_hi {
			if C.vgc_load_word(w) == obj {
				C.vgc_say(0x10c1, u64(w))
				C.vgc_say(0x10c9, u64(u32(ti)))
				found = true
			}
			w += sizeof(usize)
		}
	}
	ri := C.vgc_captured_regs_contain(obj)
	if ri != 0 {
		C.vgc_say(0x10c2, u64(ri))
		found = true
	}
	if !found {
		C.vgc_say(0x10c3, u64(obj))
	}
}

__global vgc_envchk_tick = u64(0)

// vgc_envcheck_sample: cheap 1-in-256 sampler for probes on ultra-hot paths
// (eval_node runs millions/s; the full map-status check there made rounds ~20x
// slower). A dead env evaluates thousands of nodes, so sampling costs no
// detection coverage — only a bounded first-report latency. Racy on purpose.
@[markused]
pub fn vgc_envcheck_sample() bool {
	vgc_envchk_tick++
	return (vgc_envchk_tick & 0xff) == 0
}

// ── #58 SWEEP-TIME ROOT FORENSIC (-d vgc_keysweep) ──────────────────────────
// vgc_sweep_span records every scan-class, keys-array-sized object it frees;
// vgc_do_sweep then (still under STW) rescans every registered thread window
// for words pointing into those objects. See vgc_do_sweep for the verdict tags.
const vgc_ks_cap = 262144 // 2^18 direct-mapped slots (~2 MB BSS; ~120k candidates/GC observed)

__global vgc_ks_tab = [262144]usize{}
// freed-object BASE address (0 = empty slot)
__global vgc_ks_count = u32(0)
__global vgc_ks_overflow = u32(0)

// The earlier sorted-buffer design could not keep up: the [?let] clone churn
// frees ~100k keys-array-class objects PER CYCLE, overflowing any bounded
// append buffer (silently voiding the negative verdict) and the per-cycle sort
// made rounds minutes long. Direct-mapped open-addressing hash instead: O(1)
// insert per freed object, O(1) probe per stack word, no sort. EXACT base-
// pointer matching only — the holder word of interest (a map struct's
// key_values.keys field) IS a base pointer; interior cursors are out of scope.
@[inline]
fn vgc_ks_hash(a usize) int {
	return int((u64(a) * u64(0x9E3779B97F4A7C15)) >> 46)
}

@[inline]
fn vgc_ks_insert(base usize) {
	h := vgc_ks_hash(base)
	for probe in 0 .. 8 {
		i := (h + probe) & (vgc_ks_cap - 1)
		if vgc_ks_tab[i] == 0 {
			vgc_ks_tab[i] = base
			vgc_ks_count++
			return
		}
	}
	vgc_ks_overflow++
}

@[inline]
fn vgc_ks_lookup(val usize) bool {
	h := vgc_ks_hash(val)
	for probe in 0 .. 8 {
		i := (h + probe) & (vgc_ks_cap - 1)
		t := vgc_ks_tab[i]
		if t == 0 {
			return false
		}
		if t == val {
			return true
		}
	}
	return false
}

// vgc_spchk_report: catch-side emitter (called from map_clone_string on a bf1
// catch under -d vgc_spcheck). 0x51ee/ef = this thread's last-scanned [lo,hi];
// 0x51f0 = the catching frame; 0x51f1 = GC cycles since that scan; 0x51f2 =
// parked(1)/straggler(0) at that scan; 0x51fa = alloc status of the keys-array
// slot (bit0 alloc, bit1 span in_use); 0x51fd = bytes the catching frame sits
// BELOW the scanned lo (the root-miss signature), emitted only when it does.
@[markused]
fn vgc_spchk_report(pkey voidptr, myframe usize) {
	cidx := C.vgc_get_cache_idx()
	if cidx < 0 || cidx >= 64 {
		return
	}
	C.vgc_say(0x51ee, u64(vgc_spchk_lo[cidx]))
	C.vgc_say(0x51ef, u64(vgc_spchk_hi[cidx]))
	C.vgc_say(0x51f0, u64(myframe))
	C.vgc_say(0x51f1, u64(vgc_heap.gc_cycle) - vgc_spchk_cyc[cidx])
	C.vgc_say(0x51f2, vgc_spchk_parked[cidx])
	C.vgc_say(0x51fa, vgc_is_allocated(pkey))
	C.vgc_say(0x51fb, u64(usize(pkey)))
	if myframe < vgc_spchk_lo[cidx] {
		C.vgc_say(0x51fd, u64(vgc_spchk_lo[cidx] - myframe))
	}
}

fn C.atoll(&char) i64
fn C.getenv(&char) &char
fn C.vgc_now_ns() u64
fn C.vgc_thread_cpu_ns() u64
fn C.vgc_process_cpu_ns() u64

// vgc_init initializes the vgc heap: it fills the size-class tables, enables the
// collector and reads the `VGC_NEXT_GC_MB` environment override for the initial
// GC trigger. It is called once during runtime startup, before the first allocation.
fn C.pthread_atfork(prepare fn (), parent fn (), child fn ()) int

// ============================================================
// cx #973: fork vs STW exclusion.
//
// The cooperative collector mach-suspends stragglers at ARBITRARY PCs. A
// straggler frozen mid-fork inside libSystem's atfork machinery holds system
// locks (dyld loaders lock, corecrypto, malloc zones) that never release —
// the committed #973 samples show both consequences: (a) the collector itself
// deadlocking when a collector-path API needs such a lock, and (b) a child
// forked during the window inheriting a permanently-locked lock from a
// suspended thread that does not exist in the child, hanging before exec (its
// parent then blocks forever in read() on the child's pipe — the "blocking
// syscall" surface symptom).
//
// Exclusion: prepare takes cache_lock, which the collector holds across its
// ENTIRE cycle and registration takes for its critical section. So prepare
// returning means no cycle is in flight and none can start until parent/child
// release — no thread is ever mach-suspended during any fork window. User
// atfork prepare handlers run BEFORE libSystem's own subsystem locking, so
// the exclusion brackets the whole native atfork sequence.
//
// A thread blocked in prepare's vgc_mutex_lock spin holds nothing and may
// itself be mach-suspended and resumed like any straggler — no lock cycle.
// ============================================================
fn vgc_atfork_prepare() {
	C.vgc_mutex_lock(&vgc_heap.cache_lock)
}

fn vgc_atfork_parent() {
	C.vgc_mutex_unlock(&vgc_heap.cache_lock)
}

fn vgc_atfork_child() {
	// The child is single-threaded: any vgc lock word held by a thread that did
	// not survive the fork would stay locked forever. cache_lock is held by the
	// forking thread itself (prepare above); the allocator locks can be held by
	// a mutator that was mid-allocation at fork time. All are plain CAS words
	// (vgc_mutex_lock), so re-initialization is a store of 0. NOTE: this makes
	// the LOCKS usable, not the mid-mutation allocator METADATA consistent — a
	// fork-without-exec child that keeps allocating from vgc inherits the same
	// residual hazard every multithreaded fork does; the V/cx spawn path execs
	// immediately. Dead peers' cache slots are harmless: their mach ports are
	// invalid in the child, and the suspend loop already treats an un-ACKed
	// suspend as a gone thread.
	C.vgc_mutex_unlock(&vgc_heap.cache_lock)
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	C.vgc_mutex_unlock(&vgc_heap.lock)
	// The mark pool's threads did not survive the fork (cx-home/v#16), and the
	// child never recreates them: it marks on one thread until it execs (the V/cx
	// spawn path execs at once; a child that keeps running keeps one marker).
	// Every pool counter, the generation included, starts clean.
	vgc_mark_forked = true
	vgc_mark_go = 0
	vgc_mark_spawn_gen = 0
	vgc_mark_pool_n = 0
	vgc_mark_pool_next = 0
	vgc_mark_idle = 0
	vgc_mark_done = 0
	vgc_mark_nworkers_cur = 1
	vgc_mark_n_target = 0
	vgc_mark_last_work_ns = 0
	vgc_mark_backoff = 0
	vgc_mark_lost_rate = 0
	vgc_rescan_nworkers_cur = 1
	vgc_rescan_last_work_ns = 0
	vgc_walk_nworkers_cur = 1
	vgc_walk_n_target = 0
	vgc_walk_backoff = 0
	vgc_walk_backoff_len = 32
	vgc_pool_phase = 0
	vgc_pool_phase_n = 1
	vgc_walk_active = 0
	for i in 0 .. vgc_max_markers {
		vgc_mark_local[i] = 0
	}
	for i in 0 .. 136 {
		C.vgc_mutex_unlock(&vgc_heap.central[i].lock)
	}
	C.vgc_mutex_unlock(&vgc_spawn_root_lock)
	C.vgc_mutex_unlock(&vgc_pin_lock)
	C.vgc_mutex_unlock(&vgc_alloc_lock)
	C.vgc_atomic_store_u32(&vgc_heap.gc_stop_flag, 0)
	// cx-private#1910: a fork during a concurrent cycle's middle (the forking
	// thread is a running mutator there; under the stop-the-world cycle it is
	// stopped) leaves the child in phase mark with the barrier on and no
	// collector thread: every later cycle's CAS would fail and a carve would
	// wait forever. The child starts with no cycle in flight; the partial mark
	// bits are cleared by its first cycle, a span's dirty/born flags cost one
	// re-scan at most.
	C.vgc_atomic_store_u32(&vgc_heap.gc_phase, vgc_phase_off)
	// cx-home/v#15: the permanent generation survives the fork (the heap is
	// the parent's copy), so its barrier regime stays on
	vgc_wb_set(vgc_wb_regime())
	vgc_quiet_ok = false // https://github.com/cx-home/v/issues/124: the next re-scan visits every span
	C.vgc_atomic_store_u32(&vgc_heap.work_lock, 0)
	vgc_gc_owner = -1
	// The peers did not survive the fork: their slots are unregistered (their
	// stacks are not the child's roots) and every suspend record is cleared —
	// a record a straggler had not left (acked still 1) spun the child's first
	// cycle forever in vgc_suspend_request (0x0acf; vgc_fork_child_mark_test on
	// FreeBSD CI 38142770813). Their span stashes return to the pool at the
	// child's first stop (vgc_tpool_drain_stw drains unregistered slots).
	self := C.vgc_get_cache_idx()
	for i in 0 .. vgc_heap.ncaches {
		if i == self {
			continue
		}
		mut c := unsafe { vgc_cache(i) }
		if c.registered {
			c.registered = false
			c.mach_port = 0
			C.vgc_atomic_store_u32(&vgc_cache(i).stopped, 0)
			C.vgc_atomic_store_u32(&vgc_cache(i).safe, 0)
			c.stack_lo = 0
			c.stack_hi = 0
			c.spill_hi = 0
		}
	}
	C.vgc_susp_reset_all()
	C.vgc_atomic_store_u32(&vgc_heap.live_threads, if self >= 0 { u32(1) } else { u32(0) })
	C.vgc_atomic_store_u32(&vgc_heap.gc_stopped_count, 0)
}

@[markused]
pub fn vgc_init() {
	// cx-home/cx-core-code#407 G2: the store gate's text lives in the
	// compiler (cgen, vgc_wb_gate_card), its card table in this runtime; a
	// compiler binary older than its vlib emits a gate that reads another
	// layout's card byte and skips the barrier (cx-home/v#120: an 11-25
	// binary beside the K1 runtime lost live objects). The compiler states
	// its granule as VGC_WB_GRAN_SHIFT: a binary from before K1 states none
	// and the C compile fails on this line; one that states another refuses
	// to start.
	$if vgc_concurrent ? {
		if C.VGC_WB_GRAN_SHIFT != vgc_wb_gran_shift {
			msg := c'V panic: V compiler binary older than its vlib: run ./v self (VGC_WB_GRAN_SHIFT differs from builtin vgc_wb_gran_shift)\n'
			C.write(2, msg, unsafe { C.strlen(msg) })
			C.abort()
		}
	}
	// cx-home/v#74 piece 5: the escapes ask about a sum with this double; it must
	// not be a value the compiler can know (vgc_platform.h, vgc_ss_refn)
	C.vgc_ss_unknown_set(f64(C.vgc_real_sp()))
	// cx-home/v#56 lever 10: the gate's table of chunk card tables
	vgc_wb_cards = C.vgc_chunk_cards_table()
	C.vgc_init_size_tables()
	// cx #973: cache the data-segment root ranges while still single-threaded
	// (the collector must never take the loader lock under STW — see
	// vgc_cache_data_segments / vgc_mark_roots), and register the fork-vs-STW
	// exclusion handlers (doc above).
	vgc_cache_data_segments()
	$if !windows {
		// -d vgc_no_atfork: attribution/red-proof lever — drops the fork-vs-STW
		// exclusion while keeping the loader-lock fix, so the #973 child-side
		// inheritance mode can be demonstrated in isolation.
		$if !vgc_no_atfork ? {
			_ = C.pthread_atfork(vgc_atfork_prepare, vgc_atfork_parent, vgc_atfork_child)
		}
	}
	vgc_heap.gc_enabled = 1
	vgc_heap.gc_percent = 100
	// VGC_GC_PERCENT: the GOGC term (gc_set_percent; decimal, > 0)
	pct_env := C.getenv(c'VGC_GC_PERCENT')
	if pct_env != unsafe { nil } {
		vgc_set_gc_percent(int(C.atoll(pct_env)))
	}
	mb_env := C.getenv(c'VGC_NEXT_GC_MB')
	if mb_env != unsafe { nil } {
		mb := C.atoll(mb_env)
		if mb > 0 {
			// PIN the pacer: a fixed trigger headroom of exactly this size, no
			// adaptation. Deterministic "collect about every N MB of growth" for
			// tests (soundness gates run VGC_NEXT_GC_MB=4 to force frequent STW
			// cycles) and for ops overrides. Also keeps the value as the ceiling
			// base so the pinned headroom is never clamped below itself.
			vgc_pin_headroom(u64(mb) * 1024 * 1024)
		}
	}
	pr_env := C.getenv(c'VGC_PACE_RECHECK')
	if pr_env != unsafe { nil } && C.atoll(pr_env) == 0 {
		vgc_pace_recheck = false
	}
	trace_env := C.getenv(c'VGC_GCTRACE')
	if trace_env != unsafe { nil } && C.atoll(trace_env) > 0 {
		// 1: the pacing line per cycle; 2: the phase line too (cx-home/v#15)
		vgc_gctrace = u32(C.atoll(trace_env))
	}
	// decimal digits only, 0..100; anything else keeps the default (atoll read
	// `abc`, `0x1e` and an empty value as 0 — the gate silently off)
	vgc_grow_gate_pct = vgc_env_pct(c'VGC_GROW_GATE_PCT', vgc_grow_gate_pct)
	vgc_grow_gate_growth_pct = vgc_env_pct(c'VGC_GROW_GATE_GROWTH_PCT', vgc_grow_gate_growth_pct)
	vgc_grow_gate_growing_pct = vgc_env_pct(c'VGC_GROW_GATE_GROWING_PCT', vgc_grow_gate_growing_pct)
	vgc_grow_gate_rate_pct = vgc_env_pct(c'VGC_GROW_GATE_RATE_PCT', vgc_grow_gate_rate_pct)
	vgc_pacer_wall = vgc_env_pct(c'VGC_PACER_WALL', vgc_pacer_wall)
	stall_env := C.getenv(c'VGC_TEST_COLLECTOR_STALL_US')
	if stall_env != unsafe { nil } && C.atoll(stall_env) > 0 && C.atoll(stall_env) <= 1000000 {
		vgc_test_stall_us = u64(C.atoll(stall_env))
	}
	vgc_frag_gate_on = vgc_env_pct(c'VGC_FRAG_GATE', vgc_frag_gate_on)
	// cx-private#2040: VGC_OWNER_STASH=0 pools every recycled span (no hand-back)
	vgc_owner_stash_on = vgc_env_pct(c'VGC_OWNER_STASH', vgc_owner_stash_on)
	// cx-examples#249: VGC_ACCT_FLUSH_SLOW=0 keeps the 1 MB flush for threads no stop counted
	vgc_acct_flush_slow = vgc_env_pct(c'VGC_ACCT_FLUSH_SLOW', vgc_acct_flush_slow)
	// https://github.com/cx-home/v/issues/125 V9: VGC_ACCT_LARGE_PUB=0 leaves the step alone
	vgc_acct_large_pub = vgc_env_pct(c'VGC_ACCT_LARGE_PUB', vgc_acct_large_pub)
	// cx-examples#249: VGC_LARGE_FREE_POOL=0 leaves a freed large object's span to the sweep
	vgc_large_free_pool_on = vgc_env_pct(c'VGC_LARGE_FREE_POOL', vgc_large_free_pool_on)
	// cx-home/v#99: VGC_LARGE_FREE_POOL_BIG=0 leaves a freed span of 16 pages or more to the sweep
	vgc_large_free_pool_big_on = vgc_env_pct(c'VGC_LARGE_FREE_POOL_BIG', vgc_large_free_pool_big_on)
	// cx-home/v#96: VGC_LARGE_FREE_ACCT=0 takes an unpooled large free's bytes out of heap_live at the free
	vgc_large_free_acct_on = vgc_env_pct(c'VGC_LARGE_FREE_ACCT', vgc_large_free_acct_on)
	// cx-private#2040: VGC_POOL_BATCH_THREADS=0 keeps the one-thread stash batch at any thread count
	vgc_tpool_batch_threads = vgc_env_pct(c'VGC_POOL_BATCH_THREADS', vgc_tpool_batch_threads)
	// https://github.com/cx-home/cx-platform-fabric/issues/5: VGC_POOL_BATCH_BUDGET_DIV=0 lifts the
	// headroom bound on a thread-scaled stash batch (vgc_tpool_batch_cap)
	vgc_tpool_batch_budget_div = vgc_env_pct(c'VGC_POOL_BATCH_BUDGET_DIV', vgc_tpool_batch_budget_div)
	// https://github.com/cx-home/cx-examples/issues/249: VGC_COLD_SHARED_THREADS = the live mutators from which slow threads share every class span (0: off)
	vgc_cold_shared_threads = vgc_env_pct(c'VGC_COLD_SHARED_THREADS', vgc_cold_shared_threads)
	// https://github.com/cx-home/cx-examples/issues/249: VGC_BIG_LIVE_PCT = the big-live goal's percent (0: off), VGC_BIG_LIVE_MB its bound
	blp_env := C.getenv(c'VGC_BIG_LIVE_PCT')
	if blp_env != unsafe { nil } {
		blp := C.atoll(blp_env)
		if blp >= 0 {
			vgc_big_live_pct = u64(blp)
		}
	}
	blm_env := C.getenv(c'VGC_BIG_LIVE_MB')
	if blm_env != unsafe { nil } {
		blm := C.atoll(blm_env)
		if blm >= 0 {
			vgc_big_live_bytes = u64(blm) * 1024 * 1024
		}
	}
	// https://github.com/cx-home/cx-examples/issues/249: VGC_SMALL_LIVE_KB = the small-live bound (0: off)
	sl_env := C.getenv(c'VGC_SMALL_LIVE_KB')
	if sl_env != unsafe { nil } {
		slk := C.atoll(sl_env)
		if slk >= 0 {
			vgc_small_live_bound = u64(slk) * 1024
		}
	}
	// cx-private#2040: VGC_POOL_BATCH_MIN_KB = the bytes a thread allocates before its batch scales
	bmin_env := C.getenv(c'VGC_POOL_BATCH_MIN_KB')
	if bmin_env != unsafe { nil } {
		bkb := C.atoll(bmin_env)
		if bkb >= 0 {
			vgc_tpool_batch_min = u64(bkb) * 1024
		}
	}
	vgc_frag_gate_late_pct = vgc_env_pct(c'VGC_FRAG_GATE_LATE_PCT', vgc_frag_gate_late_pct)
	cap_env := C.getenv(c'VGC_HEADROOM_MB')
	if cap_env != unsafe { nil } {
		cmb := C.atoll(cap_env)
		if cmb > 0 {
			vgc_headroom_cap = u64(cmb) * 1024 * 1024
		}
	}
	live_env := C.getenv(c'VGC_HEADROOM_LIVE_PCT')
	if live_env != unsafe { nil } {
		lp := C.atoll(live_env)
		if lp >= 0 {
			vgc_headroom_live_pct = u64(lp)
		}
	}
	lnp_env := C.getenv(c'VGC_LARGE_NOSCAN_PCT')
	if lnp_env != unsafe { nil } {
		lnp := C.atoll(lnp_env)
		if lnp >= 0 {
			vgc_large_noscan_pct = u64(lnp)
		}
	}
	tlx_env := C.getenv(c'VGC_HEADROOM_THREAD_LIVE_X')
	if tlx_env != unsafe { nil } {
		tlx := C.atoll(tlx_env)
		if tlx >= 0 {
			vgc_headroom_thread_live_x = u64(tlx)
		}
	}
	floor_env := C.getenv(c'VGC_HEADROOM_LIVE_FLOOR_MB')
	if floor_env != unsafe { nil } {
		fmb := C.atoll(floor_env)
		if fmb > 0 {
			vgc_headroom_live_floor = u64(fmb) * 1024 * 1024
		}
	}
	if vgc_headroom_live_floor < vgc_headroom_min {
		vgc_headroom_live_floor = vgc_headroom_min
	}
	oversub_env := C.getenv(c'VGC_HEADROOM_OVERSUB')
	if oversub_env != unsafe { nil } && C.atoll(oversub_env) == 0 {
		vgc_headroom_oversub = false
	}
	mhf_env := C.getenv(c'VGC_MARK_HELD_FULL')
	if mhf_env != unsafe { nil } && C.atoll(mhf_env) == 0 {
		vgc_mark_held_full = false
	}
	climb_env := C.getenv(c'VGC_HEADROOM_CLIMB')
	if climb_env != unsafe { nil } && C.atoll(climb_env) == 0 {
		vgc_headroom_climb = false
	}
	climb_busy_env := C.getenv(c'VGC_CLIMB_BUSY')
	if climb_busy_env != unsafe { nil } && C.atoll(climb_busy_env) == 0 {
		vgc_climb_busy = false
	}
	pace_blocked_env := C.getenv(c'VGC_PACE_BLOCKED')
	if pace_blocked_env != unsafe { nil } && C.atoll(pace_blocked_env) == 0 {
		vgc_pace_blocked = false
	}
	many_fast_env := C.getenv(c'VGC_MANY_FAST_MIN')
	if many_fast_env != unsafe { nil } {
		vgc_many_fast_min = int(C.atoll(many_fast_env))
	}
	many_rate_env := C.getenv(c'VGC_MANY_FAST_RATE')
	if many_rate_env != unsafe { nil } {
		vgc_many_fast_rate_ms = u64(C.atoll(many_rate_env))
	}
	many_run_env := C.getenv(c'VGC_MANY_FAST_RUN')
	if many_run_env != unsafe { nil } {
		vgc_many_fast_run = int(C.atoll(many_run_env))
	}
	lift_many_env := C.getenv(c'VGC_ONE_LIFT_MANY')
	if lift_many_env != unsafe { nil } && C.atoll(lift_many_env) != 0 {
		vgc_one_lift_many = true
	}
	lift_env := C.getenv(c'VGC_ONE_THREAD_LIFT')
	if lift_env != unsafe { nil } && C.atoll(lift_env) == 0 {
		vgc_one_thread_lift = false
	}
	olp_env := C.getenv(c'VGC_ONE_LIFT_PCT')
	if olp_env != unsafe { nil } {
		olp := C.atoll(olp_env)
		if olp > 0 {
			vgc_one_lift_pct = u64(olp)
			vgc_one_lift_flat = true
		}
	}
	// cx-core-code#392 K3: VGC_SURVIVOR_EPOCH=0 takes no survivor epoch
	se_env := C.getenv(c'VGC_SURVIVOR_EPOCH')
	if se_env != unsafe { nil } && unsafe { se_env[0] } == `0` {
		vgc_survivor_on = 0
	}
	qe_env := C.getenv(c'VGC_QUIET_EPOCH')
	if qe_env != unsafe { nil } {
		qe := C.atoll(qe_env)
		vgc_quiet_epoch_max = if qe > 0 { u32(qe) } else { u32(0) }
	}
	qm_env := C.getenv(c'VGC_QUIET_EPOCH_MIN')
	if qm_env != unsafe { nil } && C.atoll(qm_env) > 0 {
		vgc_quiet_epoch_min = u64(C.atoll(qm_env))
	}
	qc_env := C.getenv(c'VGC_QUIET_EPOCH_CYCLES')
	if qc_env != unsafe { nil } && C.atoll(qc_env) > 0 {
		vgc_quiet_epoch_cycles = u32(C.atoll(qc_env))
	}
	ob_env := C.getenv(c'VGC_ONE_LIFT_BASE_PCT')
	if ob_env != unsafe { nil } && C.atoll(ob_env) > 0 {
		vgc_one_lift_base_pct = u64(C.atoll(ob_env))
	}
	oq_env := C.getenv(c'VGC_ONE_LIFT_QUIET_PCT')
	if oq_env != unsafe { nil } && C.atoll(oq_env) > 0 {
		vgc_one_lift_quiet_pct = u64(C.atoll(oq_env))
	}
	af_env := C.getenv(c'VGC_HEADROOM_ADAPTIVE_FLOOR')
	if af_env != unsafe { nil } && C.atoll(af_env) == 0 {
		vgc_headroom_adaptive_floor = false
	}
	lo_env := C.getenv(c'VGC_HEADROOM_FLOOR_LO_MB')
	if lo_env != unsafe { nil } {
		lmb := C.atoll(lo_env)
		if lmb > 0 {
			vgc_headroom_floor_lo = u64(lmb) * 1024 * 1024
		}
	}
	if vgc_headroom_floor_lo > vgc_headroom_live_floor {
		vgc_headroom_floor_lo = vgc_headroom_live_floor
	}
	lo1_env := C.getenv(c'VGC_HEADROOM_FLOOR_LO1_MB')
	if lo1_env != unsafe { nil } {
		l1 := C.atoll(lo1_env)
		if l1 > 0 {
			vgc_headroom_floor_lo1 = u64(l1) * 1024 * 1024
		}
	}
	lo1k_env := C.getenv(c'VGC_HEADROOM_FLOOR_LO1_KB')
	if lo1k_env != unsafe { nil } {
		l1k := C.atoll(lo1k_env)
		if l1k > 0 {
			vgc_headroom_floor_lo1 = u64(l1k) * 1024
		}
	}
	afd_env := C.getenv(c'VGC_ACCT_FLUSH_DIV')
	if afd_env != unsafe { nil } {
		afd := C.atoll(afd_env)
		if afd >= 0 {
			vgc_acct_flush_div = u64(afd)
		}
	}
	// cx-private#1923 §2: VGC_PERTURB=<per-mille> turns the perturbation mode on,
	// VGC_PERTURB_SEED=<n> seeds it (0 when absent)
	pseed_env := C.getenv(c'VGC_PERTURB_SEED')
	vgc_perturb_set(vgc_perturb_parse(C.getenv(c'VGC_PERTURB')), if pseed_env != unsafe { nil } {
		u64(C.atoll(pseed_env))
	} else {
		u64(0)
	})
	otp_env := C.getenv(c'VGC_ONE_THREAD_PCT')
	if otp_env != unsafe { nil } {
		otp := C.atoll(otp_env)
		if otp > 0 {
			vgc_one_thread_pct = u64(otp)
		}
	}
	if vgc_headroom_floor_lo1 > vgc_headroom_floor_lo {
		vgc_headroom_floor_lo1 = vgc_headroom_floor_lo
	}
	// Parallel mark (cx-home/v#16): the marker count and the engage threshold.
	mut mw := C.vgc_ncpu()
	if mw > 8 {
		mw = 8
	}
	mw_env := C.getenv(c'VGC_MARK_WORKERS')
	if mw_env != unsafe { nil } {
		mv := C.atoll(mw_env)
		if mv >= 0 {
			mw = int(mv)
			vgc_mark_workers_env = true
		}
	}
	mwide_env := C.getenv(c'VGC_MARK_WIDE')
	if mwide_env != unsafe { nil } {
		vgc_mark_wide = C.atoll(mwide_env) != 0
	}
	if mw > vgc_max_markers {
		mw = vgc_max_markers
	}
	vgc_mark_workers_cfg = mw
	// https://github.com/cx-home/v/issues/94: VGC_PACE_ENTER_WINDOW (stops; 0 or 1 = the head)
	pew_env := C.getenv(c'VGC_PACE_ENTER_WINDOW')
	if pew_env != unsafe { nil } {
		pew := C.atoll(pew_env)
		if pew >= 0 {
			vgc_pace_enter_window = u64(pew)
		}
	}
	pexit_env := C.getenv(c'VGC_PACE_EXIT_STOPS')
	if pexit_env != unsafe { nil } {
		vgc_pace_exit_stops = int(C.atoll(pexit_env))
	}
	// https://github.com/cx-home/cx-core-code/issues/414: the share a thread needs to count (0 = off)
	asd_env := C.getenv(c'VGC_ACCT_SHARE_DIV')
	if asd_env != unsafe { nil } {
		asd := C.atoll(asd_env)
		vgc_acct_share_div = if asd > 0 { u64(asd) } else { u64(0) }
	}
	tpc_env := C.getenv(c'VGC_TURNS_PCT')
	if tpc_env != unsafe { nil } {
		tpc := C.atoll(tpc_env)
		vgc_turns_pct = if tpc > 0 { u64(tpc) } else { u64(0) }
	}
	// https://github.com/cx-home/v/issues/143 S3: the several-thread floor's percent of marked
	sbp_env := C.getenv(c'VGC_SEVERAL_BASE_PCT')
	if sbp_env != unsafe { nil } {
		sbp := C.atoll(sbp_env)
		if sbp > 0 {
			vgc_several_base_pct = u64(sbp)
		}
	}
	pt_env := C.getenv(c'VGC_HEADROOM_PER_THREAD')
	if pt_env != unsafe { nil } {
		vgc_headroom_per_thread = C.atoll(pt_env) != 0
	}
	pcu_env := C.getenv(c'VGC_POOL_COMP_UNLOCKED')
	if pcu_env != unsafe { nil } {
		vgc_pool_comp_unlocked = if C.atoll(pcu_env) != 0 { u64(1) } else { u64(0) }
	}
	sfl_env := C.getenv(c'VGC_STOP_FLUSH')
	if sfl_env != unsafe { nil } {
		vgc_stop_flush = C.atoll(sfl_env) != 0
	}
	pgc_env := C.getenv(c'VGC_POOL_GOAL_COMP')
	if pgc_env != unsafe { nil } {
		vgc_pool_goal_comp = C.atoll(pgc_env) != 0
	}
	pcmr_env := C.getenv(c'VGC_POOL_COLD_MERGE_RECUR')
	if pcmr_env != unsafe { nil } {
		vgc_pool_cold_merge_recur = C.atoll(pcmr_env) != 0
	}
	vgc_test_pool_arrive = C.getenv(c'VGC_TEST_POOL_ARRIVE') != unsafe { nil }
	tah_env := C.getenv(c'VGC_TEST_ARENA_HINT')
	if tah_env != unsafe { nil } {
		vgc_test_arena_hint = unsafe { usize(C.strtoull(tah_env, nil, 0)) }
	}
	pm_env := C.getenv(c'VGC_MARK_PAR_MIN_US')
	if pm_env != unsafe { nil } {
		pv := C.atoll(pm_env)
		if pv >= 0 {
			vgc_mark_par_min_ns = u64(pv) * 1000
		}
	}
	// cx-home/v#130: VGC_STACK_REFS_LOG=0 — the steps that act on what the
	// stacks name walk every stack word, as before the root scan's log
	srl_env := C.getenv(c'VGC_STACK_REFS_LOG')
	vgc_srl_off = srl_env != unsafe { nil } && unsafe { srl_env[0] } == `0`
	vf_env := C.getenv(c'VGC_VERIFY_FATAL')
	vgc_verify_fatal = vf_env != unsafe { nil } && unsafe { vf_env[0] } == `1`
	// https://github.com/cx-home/v/issues/121 S1f: VGC_VERIFY_FREE_HOLD=0 — an
	// explicit free frees at once under -d vgc_cm_verify too (vgc_cmv_fh_take).
	// Read in the verifier's build alone: a build without it carries neither
	// the call nor the flag (its generated C is V main's, line for line).
	$if vgc_cm_verify ? {
		fh_env := C.getenv(c'VGC_VERIFY_FREE_HOLD')
		vgc_cmv_fh_off = fh_env != unsafe { nil } && unsafe { fh_env[0] } == `0`
	}
	$if vgc_concurrent ? {
		// cx-private#1910: the concurrent cycle's selection (see vgc_gc_start)
		cm_env := C.getenv(c'VGC_CM')
		if cm_env != unsafe { nil } {
			cv := C.atoll(cm_env)
			if cv >= 0 && cv <= 2 {
				vgc_cm_mode = int(cv)
			}
		}
		$if vgc_unaligned_audit ? {
			// cx-home/v#74 (c): every full cycle stop-the-world, so each is audited
			vgc_cm_mode = 0
		}
		cmbg_env := C.getenv(c'VGC_CM_BG')
		if cmbg_env != unsafe { nil } {
			// https://github.com/cx-home/v/issues/141 S2: 1 on, 0 off (the default)
			vgc_cm_bg_on = if unsafe { cmbg_env[0] } == `1` { 1 } else { 0 }
		}
		cmbgp_env := C.getenv(c'VGC_CM_BG_PARK_US')
		if cmbgp_env != unsafe { nil } {
			cmbgp := C.atoll(cmbgp_env)
			if cmbgp >= 0 {
				vgc_cm_bg_park_ns = u64(cmbgp) * 1000
			}
		}
		cmbgg_env := C.getenv(c'VGC_CM_BG_GATE_US')
		if cmbgg_env != unsafe { nil } {
			cmbgg := C.atoll(cmbgg_env)
			if cmbgg >= 0 {
				vgc_cm_bg_gate_ns = u64(cmbgg) * 1000
			}
		}
		cmm_env := C.getenv(c'VGC_CM_MIN_US')
		if cmm_env != unsafe { nil } {
			cmv := C.atoll(cmm_env)
			if cmv >= 0 {
				vgc_cm_min_ns = u64(cmv) * 1000
			}
		}
		cmb_env := C.getenv(c'VGC_CM_BORN_PCT')
		if cmb_env != unsafe { nil } {
			cmb := C.atoll(cmb_env)
			if cmb >= 0 && cmb <= 1000 {
				vgc_cm_born_pct = u64(cmb)
			}
		}
		// cx-home/v#15 lever 2: the permanent generation and its promotion cycle
		perm_env := C.getenv(c'VGC_PERM')
		if perm_env != unsafe { nil } {
			pv := C.atoll(perm_env)
			if pv >= 0 && pv <= 1 {
				vgc_perm_mode = int(pv)
			}
		}
		pc_env := C.getenv(c'VGC_PERM_CYCLE')
		if pc_env != unsafe { nil } {
			pc := C.atoll(pc_env)
			if pc >= 0 {
				vgc_perm_cycle = u64(pc)
			}
		}
		// cx-home/v#107 S4: the termination re-scan of a permanent span
		ptm_env := C.getenv(c'VGC_PERM_TERM_MARKED')
		if ptm_env != unsafe { nil } {
			vgc_perm_term_marked = C.atoll(ptm_env) != 0
		}
		// cx-home/v#56 step 1: the young regime (the old generation's card barrier)
		young_env := C.getenv(c'VGC_YOUNG')
		if young_env != unsafe { nil } {
			yv := C.atoll(young_env)
			if yv >= 0 && yv <= 1 {
				vgc_young_mode = int(yv)
				vgc_young_auto = false // https://github.com/cx-home/v/issues/155: the operator's choice stands
			}
		}
		yany_env := C.getenv(c'VGC_YOUNG_ANY')
		if yany_env != unsafe { nil } {
			vgc_young_any = C.atoll(yany_env) != 0
		}
		// cx-home/v#56 lever 7: the nursery's range, under the young regime
		if vgc_young_mode == 1 {
			vgc_nursery_reserve_range()
		}
		// cx-home/v#56 step 2: minor cycles between two full cycles (0 = none)
		minors_env := C.getenv(c'VGC_YOUNG_MINORS')
		if minors_env != unsafe { nil } {
			mv := C.atoll(minors_env)
			if mv >= 0 && mv <= 1000 {
				vgc_young_minors = int(mv)
			}
		}
		// https://github.com/cx-home/v/issues/118: 0 = a run's triggers are not held at the full goal
		yrc_env := C.getenv(c'VGC_YOUNG_RUN_CAP')
		if yrc_env != unsafe { nil } {
			vgc_young_run_cap = C.atoll(yrc_env) != 0
		}
		msel_env := C.getenv(c'VGC_MINOR_SEL')
		if msel_env != unsafe { nil } {
			vgc_minor_sel = C.atoll(msel_env) != 0
		}
		mskip_env := C.getenv(c'VGC_MINOR_SKIP')
		if mskip_env != unsafe { nil } {
			vgc_minor_skip = C.atoll(mskip_env) != 0
		}
		mpar_env := C.getenv(c'VGC_MINOR_PAR')
		if mpar_env != unsafe { nil } {
			vgc_minor_par = C.atoll(mpar_env) != 0
		}
		// cx-home/v#56 lever 12: the live set the minors serve (0 = no bound)
		ylive_env := C.getenv(c'VGC_YOUNG_LIVE_MB')
		if ylive_env != unsafe { nil } {
			lv := C.atoll(ylive_env)
			if lv >= 0 && lv <= 1048576 {
				vgc_young_live_max = u64(lv) * 1024 * 1024
			}
		}
	} $else {
		vgc_perm_mode = 0
		vgc_young_mode = 0
		vgc_young_auto = false
	}
	ww_env := C.getenv(c'VGC_WALK_WORKERS')
	if ww_env != unsafe { nil } {
		wv := C.atoll(ww_env)
		if wv >= 0 {
			vgc_walk_workers_cfg = int(wv)
		}
	}
	if vgc_walk_workers_cfg > vgc_max_markers {
		vgc_walk_workers_cfg = vgc_max_markers
	}
	ws_env := C.getenv(c'VGC_WALK_PAR_MIN_SPANS')
	if ws_env != unsafe { nil } {
		sv := C.atoll(ws_env)
		if sv >= 0 {
			vgc_walk_min_spans = u64(sv)
		}
	}
	vgc_walk_ncpu = C.vgc_ncpu()
	rp_env := C.getenv(c'VGC_ROOTS_PAR')
	if rp_env != unsafe { nil } {
		vgc_roots_par = C.atoll(rp_env) != 0
	}
	sw_env := C.getenv(c'VGC_STOP_WEIGH')
	if sw_env != unsafe { nil } {
		vgc_stop_weigh = C.atoll(sw_env) != 0
	}
	mho_env := C.getenv(c'VGC_MARK_HELD_OVER_LINE')
	if mho_env != unsafe { nil } {
		vgc_mark_held_over_line = C.atoll(mho_env) != 0
	}
	moo_env := C.getenv(c'VGC_MARK_ONE_OVER_LINE')
	if moo_env != unsafe { nil } {
		vgc_mark_one_over_line = C.atoll(moo_env) != 0
	}
	ohp_env := C.getenv(c'VGC_ONE_HOT_POOL')
	if ohp_env != unsafe { nil } {
		vgc_one_hot_pool = C.atoll(ohp_env) != 0
	}
	pow_env := C.getenv(c'VGC_PACE_ONE_WORK')
	if pow_env != unsafe { nil } {
		vgc_pace_one_work = C.atoll(pow_env) != 0
	}
	lg_env := C.getenv(c'VGC_WALK_LOAD_GATE')
	if lg_env != unsafe { nil } {
		vgc_walk_load_gate = C.atoll(lg_env) != 0
	}
	// Soft limit: the pinned 2 GB default (NOT derived from the arena capacity —
	// see vgc_heap_soft_limit / cx #282), env-overridable.
	vgc_heap_soft_limit = vgc_default_soft_limit
	cl_env := C.getenv(c'VGC_CPU_LIMIT')
	if cl_env != unsafe { nil } {
		vgc_cpu_limit = C.atoll(cl_env) != 0
	}
	vgc_cpu_limit_div = vgc_default_cpu_limit_div
	cld_env := C.getenv(c'VGC_CPU_LIMIT_DIV')
	if cld_env != unsafe { nil } {
		d := C.atoll(cld_env)
		if d >= 1 && d <= 8 {
			vgc_cpu_limit_div = u64(d)
		}
	}
	ao_env := C.getenv(c'VGC_ARENA_OWNER')
	if ao_env != unsafe { nil } {
		vgc_arena_owner_on = C.atoll(ao_env) != 0
	}
	aom_env := C.getenv(c'VGC_ARENA_OWNER_MIN_KB')
	if aom_env != unsafe { nil } {
		kb := C.atoll(aom_env)
		if kb >= 0 {
			vgc_arena_owner_min = u64(kb) * 1024
		}
	}
	lim_env := C.getenv(c'VGC_MEMLIMIT_MB')
	if lim_env != unsafe { nil } {
		lmb := C.atoll(lim_env)
		if lmb > 0 {
			vgc_heap_soft_limit = u64(lmb) * 1024 * 1024
		}
	}
	// Effective arena ceiling (cx #277 knob, cx #282 semantics — see the
	// vgc_max_arenas_eff doc). Default: physical RAM in whole arenas, clamped to
	// [vgc_default_min_arenas, vgc_max_arenas]; 0/unknown RAM falls back to the
	// compiled architectural max. VGC_MAX_ARENAS then overrides in either
	// direction within [1, vgc_max_arenas]: lower for test-reachable exhaustion,
	// raise past RAM for deliberate overcommit. This knob moves the hard wall,
	// not the pacing target (VGC_MEMLIMIT_MB owns that).
	mut eff := int(vgc_max_arenas)
	phys := u64(C.vgc_phys_mem())
	if phys > 0 {
		pa := phys / u64(vgc_arena_size)
		if pa < u64(vgc_default_min_arenas) {
			eff = int(vgc_default_min_arenas)
		} else if pa < u64(vgc_max_arenas) {
			eff = int(pa)
		}
	}
	maxa_env := C.getenv(c'VGC_MAX_ARENAS')
	if maxa_env != unsafe { nil } {
		ma := C.atoll(maxa_env)
		if ma > 0 && ma <= i64(vgc_max_arenas) {
			eff = int(ma)
		}
	}
	vgc_max_arenas_eff = eff
	// Initial trigger = the (small) adaptive headroom, NOT the 256 MB ceiling:
	// a short-lived or small-live-set program never builds hundreds of MB of
	// dead transients before its first collection (cx #71 — boehm-matching
	// eagerness). An allocation-heavy program doubles its way to the ceiling in
	// a handful of cheap early cycles (~log2(ceiling/min) collections).
	vgc_heap.next_gc = vgc_headroom
	// cx-home/v#14: with the adaptive floor the first cycle triggers at its low
	// clamp too, not at the 8 MB initial headroom (cx-core-code#123) — the ONE
	// allocating thread's clamp (vgc_headroom_floor_lo1), since start-up is one
	// thread (cx-home/v#56, cx-private#1977): at the several-thread clamp (4 MB)
	// a program's start-up carved its whole first trigger before anything was
	// collected, and the spans stayed (json-codec 1 KB: 618 spans for a 1 MB
	// marked set, peak RSS 16.39 MB; at 1 MB, 469 spans, 15.20 MB).
	if vgc_headroom_adaptive_floor && !vgc_headroom_pinned && vgc_headroom_live_pct > 0
		&& vgc_headroom_floor_lo1 < vgc_heap.next_gc {
		vgc_heap.next_gc = vgc_headroom_floor_lo1
	}
	vgc_gc_last_end = C.vgc_now_ns()
	vgc_heap.gc_phase = vgc_phase_off
	// NOTE: allspans is allocated LAZILY on the first vgc_span_alloc (under
	// vgc_heap.lock), not here — spans can be allocated during _vinit, BEFORE
	// vgc_init runs (the heap-init ordering quirk), so the registry must be brought
	// up by whoever adds the first span, not by vgc_init.
	// Register the main thread — unless its first allocation after _vinit's
	// zeroing already re-registered it (vgc_ensure_registered): an unconditional
	// registration here then took a SECOND slot and left the first one
	// registered with main's port, and the next cycle thread_suspend'ed the
	// collector itself.
	vgc_ensure_registered()
}

// ============================================================
// Thread registration (for root scanning)
// ============================================================

fn vgc_register_thread() {
	_ = vgc_register_thread_opt(true)
}

// vgc_register_thread_opt registers the calling thread in a cache slot. The
// slot table grows on demand (cx-home/v#27, cx-core-code#116: the fixed 1,024
// made the 1,025th live worker wait forever — a chain of 2,000 cx workers
// hung), so registration never waits for an exiting thread. `wait` is kept for
// the allocation entry points as the backstop against the one remaining bound,
// the chunk-pointer table (262,144 slots): a thread about to allocate must be a
// mutator, so it waits there, loud once a second (0x0ac7); the spawn wrapper's
// entry-time registration (v#26) returns false instead and the thread
// registers at its first allocation.
fn vgc_register_thread_opt(wait bool) bool {
	C.vgc_mutex_lock(&vgc_heap.cache_lock)
	// Reuse a reclaimed slot before growing the high-water mark, so churn (many
	// short-lived threads) keeps ncaches — every per-cycle walk's bound — low.
	mut idx := -1
	mut waited_us := u64(0)
	for {
		if vgc_heap.free_head_p1 > 0 {
			idx = vgc_heap.free_head_p1 - 1
			vgc_heap.free_head_p1 = vgc_cache(idx).next_free_p1
		} else if vgc_cache_chunk_ensure(vgc_heap.ncaches) {
			idx = vgc_heap.ncaches
			vgc_heap.ncaches = idx + 1
			if idx == 0 {
				// cx-core-code#295: the first thread (main) runs first and alone,
				// so it starts warm: the cold-class carve (cx-home/v#77) is for
				// threads started together, and a thread that warms a class pays
				// the shared span AND its own (one more page a class touched).
				mut mc := unsafe { vgc_cache(idx) }
				for c in 0 .. 136 {
					vgc_cold_set(mut mc, c, vgc_cold_warm)
				}
			}
		}
		if idx >= 0 {
			break
		}
		if !wait {
			C.vgc_mutex_unlock(&vgc_heap.cache_lock)
			return false
		}
		// The pointer table is exhausted. An UNREGISTERED mutator is unsound, not
		// merely slow — the collector never suspends it and never scans its stack
		// or registers, so every object only it holds is freed under it while it
		// runs through the mark (cx-core-code#113). This thread holds no heap
		// object yet (its spawn argument sits in the spawn-root registry), so it
		// WAITS for an exiting thread's slot; loud once a second (0x0ac7).
		C.vgc_mutex_unlock(&vgc_heap.cache_lock)
		C.vgc_usleep(100)
		waited_us += 100
		if waited_us % 1000000 == 0 {
			C.vgc_say(0x0ac7, waited_us / 1000000)
		}
		C.vgc_mutex_lock(&vgc_heap.cache_lock)
	}
	// Atomic bump (cache_lock serializes writers, but vgc_maybe_gc reads live_threads
	// LOCK-FREE for per-thread GC pacing — a plain RMW here races that atomic read).
	C.vgc_atomic_add_u32(&vgc_heap.live_threads, 1)

	// NOTE: cache_lock is held through the WHOLE slot setup below (clear, stack
	// bounds, mach_port, registered=true) and released only just before the
	// barrier. The collector holds cache_lock across its entire cycle, so this
	// guarantees it never observes a slot that is `registered=true` but was not
	// part of its suspend set — which would make vgc_scan_suspended_roots call
	// thread_regs on a RUNNING (un-suspended) thread and scan a wild stack range
	// (a rare collector-side segfault). With the lock held, a registering thread
	// is either fully registered before the collector takes the lock (so it is
	// suspended + scanned), or blocked here until the cycle ends (so it is skipped
	// while holding no heap objects but its in-flight spawn arg, which the
	// spawn-root registry keeps alive). No vgc allocation happens between lock and
	// unlock, so there is no re-entrant lock / deadlock.

	// A reused slot still holds the previous owner's span pointers; those
	// spans may have been swept/recycled. Clear the slot so the new thread
	// refills from central fresh.
	unsafe {
		for c in 0 .. 136 {
			vgc_cache(idx).alloc[c] = 0
		}
		vgc_cache(idx).tiny = 0
		vgc_cache(idx).tiny_offset = 0
		vgc_cache(idx).tiny_allocs = 0
		vgc_cache(idx).young_born_last = 0 // cx-home/v#114 Y6: a reused slot starts with no birth
		// cx-private#1910: a fresh registration starts with an empty stash. The
		// exit callback drained the previous owner's; after V's _vinit wipe
		// (cx-home/v#27) a stash that survived in the C-side chunk would name
		// descriptors of the wiped slab and pages of an arena the table no
		// longer knows — those spans are dropped, never reused.
		for n in 0 .. vgc_tpool_max_pages + 1 {
			vgc_cache(idx).tpool[n] = nil
		}
		vgc_cache(idx).tpool_n = 0
		vgc_cache(idx).stopped = 0
		vgc_cache(idx).live_delta = 0
		vgc_cache(idx).alloc_delta = 0
		vgc_cache(idx).alloc_flushed = 0
		vgc_cache(idx).gen_bytes = 0
		// cx-home/v#77: born after a one-thread stop, this thread flushes at the
		// scaled flush, so n late threads hold at most n of it unseen, not n MB
		vgc_cache(idx).flush_at = if vgc_acct_flush_late < vgc_acct_flush_cur {
			vgc_acct_flush_late
		} else {
			vgc_acct_flush_cur
		}
		vgc_cache(idx).next_free_p1 = 0
		vgc_cache(idx).cov_safe = false
		vgc_cache(idx).cov_req = false
		vgc_cache(idx).cov_susp = false
		vgc_cache(idx).finished = false
		// the time before the thread's birth is no running time (vgc_run_pct)
		vgc_cache(idx).parked_open = false
		vgc_cache(idx).parked_us = u32(C.vgc_now_ns() / 1000) - u32(vgc_gc_last_end / 1000)
		// cx #316: a reused slot must not inherit the previous owner's safe-region
		// state — a stale safe==1 would exempt the NEW thread from suspension with
		// a dead range; a stale snapshot would pin the old owner's objects.
		C.vgc_atomic_store_u32(&vgc_cache(idx).safe, 0)
		for w in 0 .. vgc_safe_spill_words {
			vgc_cache(idx).safe_regs[w] = 0
		}
	}
	C.vgc_set_cache_idx(idx)
	C.vgc_asan_note_thread(idx) // cx-home/v#92
	// Arrange for vgc_thread_exit_cb(idx) to fire when this thread exits.
	C.vgc_install_thread_exit(idx)
	sp := usize(C.vgc_get_sp())
	mut stack_lo := usize(0)
	mut stack_hi := usize(0)
	mut stack_base := if sp > usize(8) * 1024 * 1024 {
		sp - usize(8) * 1024 * 1024
	} else {
		usize(0)
	}
	if C.vgc_get_stack_bounds(&stack_lo, &stack_hi) != 0 && stack_lo < stack_hi {
		dist_lo := if sp >= stack_lo { sp - stack_lo } else { stack_lo - sp }
		dist_hi := if stack_hi >= sp { stack_hi - sp } else { sp - stack_hi }
		stack_base = if dist_hi <= dist_lo { stack_hi } else { stack_lo }
	}
	unsafe {
		vgc_cache(idx).registered = true
		vgc_cache(idx).stack_base = stack_base
		// cx #743: keep the TRUE bounds too (0/0 when unknown) — the scan-range
		// refresh validates externally-captured SPs against them, so a thread
		// suspended on a foreign (host-runtime) stack never poisons its range.
		vgc_cache(idx).stack_limit_lo = if stack_lo < stack_hi { stack_lo } else { usize(0) }
		vgc_cache(idx).stack_limit_hi = if stack_lo < stack_hi { stack_hi } else { usize(0) }
		vgc_cache(idx).mach_port = C.vgc_thread_self_port() // for OS-level STW
	}
	vgc_refresh_stack_range_for_sp(idx, sp)
	C.vgc_trace(1, idx, u64(stack_base), u64(vgc_cache(idx).mach_port)) // REG
	C.vgc_trace(2, idx, u64(C.vgc_atomic_load_u32(&vgc_heap.gc_phase)), 0) // BAR_IN

	// Slot is now fully registered and suspendable; release the registration gate
	// so the collector can proceed. The barrier (below) must NOT hold cache_lock.
	C.vgc_mutex_unlock(&vgc_heap.cache_lock)

	// Registration barrier (OS-suspend STW). A thread that registers DURING a
	// collection was not frozen by the suspend-all (it didn't exist yet); if it
	// allocated now it would create white objects the collector won't scan ->
	// swept while live. So wait until the current cycle finishes before doing
	// any allocation. It holds no heap objects yet, so waiting is safe. (Mark is
	// single-threaded, so no GC worker thread reaches here -> no deadlock.)
	for C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off {
		C.vgc_atomic_fence()
	}
	C.vgc_trace(3, idx, 0, 0) // BAR_OUT
	return true
}

// vgc_register_at_entry registers the calling thread if a cache slot is free
// and never waits for one. Every spawned thread's wrapper calls it before the
// first use of its arguments (cx-home/v#26, vlib/v/gen/c/spawn_and_go.v), and
// so does vgc_free: a thread that touches the heap only to read and free what
// another thread allocated is a mutator too, and an unregistered mutator is
// outside the stop-the-world — not parked, not suspended, its stack and
// registers never scanned. The slot table grows on demand (cx-home/v#27), so
// this succeeds for every thread the OS lets the process create; only past the
// chunk-pointer table (262,144 slots) does a thread keep the lazy shape (it
// registers, waiting, at its first allocation; its spawn argument is rooted by
// the spawn-root registry until its fn returns).
@[markused]
fn vgc_register_at_entry() {
	if C.vgc_get_cache_idx() < 0 {
		_ = vgc_register_thread_opt(false)
	}
}

// ── The native-linkage ABI (NATV-18; thirdparty/vgc/vgc_native.h) ──────────
// vgc_thread_attach registers a thread the V runtime did not start (a pthread
// created by native code, a C library's callback thread). Until it allocates,
// such a thread is invisible to the collector — never parked, never suspended,
// its stack and registers never scanned — so an object only it holds is freed
// under it. Idempotent: 1 = registered by this call, 0 = already registered.
@[export: 'vgc_thread_attach']
fn vgc_thread_attach() int {
	idx := C.vgc_get_cache_idx()
	if idx >= 0 && idx < vgc_heap.ncaches {
		return 0
	}
	vgc_register_thread()
	return 1
}

// vgc_thread_detach releases the calling thread's slot before it exits (thread
// exit does the same through the exit key). The exit key is cleared FIRST: the
// released slot can be reused by another thread at once, and a destructor
// still armed with this idx would release that thread's slot at this thread's
// exit. A no-op for an unregistered thread.
@[export: 'vgc_thread_detach']
fn vgc_thread_detach() {
	idx := C.vgc_get_cache_idx()
	if idx < 0 || idx >= vgc_heap.ncaches {
		return
	}
	C.vgc_install_thread_exit(-1)
	vgc_thread_exit_cb(idx)
}

// vgc_native_pin / vgc_native_unpin: gc_pin/gc_unpin under fixed C names, for a
// GC reference native code parks in memory the collector does not scan.
@[export: 'vgc_native_pin']
fn vgc_native_pin(p voidptr) {
	vgc_pin(p)
}

@[export: 'vgc_native_unpin']
fn vgc_native_unpin(p voidptr) {
	vgc_unpin(p)
}

// vgc_native_safe_enter / vgc_native_safe_exit: the GC-safe blocking region
// (cx #316) under fixed C names; the contract is vgc_safe_region_enter's.
@[export: 'vgc_native_safe_enter']
fn vgc_native_safe_enter() {
	vgc_safe_region_enter()
}

@[export: 'vgc_native_safe_exit']
fn vgc_native_safe_exit() {
	vgc_safe_region_exit()
}

// vgc_native_stop_flag_addr / vgc_native_poll_slow: the back-edge poll of
// vgc_native.h (vgc_native_poll). The header caches the flag's address per
// unit (vgc_heap's address is fixed; its fields are not, across _vinit) and
// reads it inline; only a raised flag calls out, to the alloc path's park.
@[export: 'vgc_native_stop_flag_addr']
fn vgc_native_stop_flag_addr() voidptr {
	return voidptr(&vgc_heap.gc_stop_flag)
}

@[export: 'vgc_native_poll_slow']
fn vgc_native_poll_slow() {
	if C.vgc_atomic_load_u32(&vgc_heap.gc_stop_flag) != 0 {
		vgc_safepoint()
	}
}

// vgc_native_abi_1 is the link-time check vgc_native.h references: a native
// unit built against this ABI does not link with a runtime that lacks it.
@[export: 'vgc_native_abi_1']
fn vgc_native_abi_1() int {
	return 1
}

// vgc_thread_exit_cb is invoked (via a pthread-key destructor, see
// vgc_platform.h) when a registered thread exits. It gives the thread's stash
// and cached spans back (cx-home/v#65), marks the cache slot unregistered so
// stop-the-world no longer waits on a dead thread, and reclaims the slot for
// reuse. If a collection is mid-stop, the exiting
// thread counts as already-stopped (it has no more roots).
@[export: 'vgc_thread_exit_cb']
fn vgc_thread_exit_cb(idx int) {
	if idx < 0 || idx >= vgc_heap.ncaches {
		return
	}
	C.vgc_trace(4, idx, 0, 0) // EXIT
	// cx-private#1910: the stash goes back to the pool first, BEFORE cache_lock
	// (free_spans_lock is taken after cache_lock by the cooperative collector
	// but before it by the legacy and concurrent-mark stops; taking it here
	// while holding cache_lock would order the two both ways). The slot is
	// still this thread's: nobody else pops it, and the collector drains it
	// only under a stop this thread is parked or safe in.
	if vgc_cache(idx).registered && vgc_cache(idx).tpool_n > 0 {
		C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
		mut xc := unsafe { vgc_cache(idx) }
		vgc_tpool_drain_slot(mut xc)
		C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	}
	// cx-home/v#65: the cached spans go to the other threads next, still
	// before cache_lock and while the slot is this thread's — each class's
	// central lock is taken for one push, as a thread entering a safe region
	// takes it (vgc_safe_cache_flush); the collector holds every central lock
	// across its cycle, so an exit that meets a cycle waits for it, suspended
	// like an allocating thread. No quarantine of the stack's stale words
	// (vgc_safe_cache_quarantine): the thread is gone a moment later, so a
	// stale word roots a slot's next occupant for one cycle at most.
	if vgc_cache(idx).registered {
		vgc_cache_spans_release(idx)
	}
	C.vgc_mutex_lock(&vgc_heap.cache_lock)
	if !vgc_cache(idx).registered {
		C.vgc_mutex_unlock(&vgc_heap.cache_lock)
		return
	}
	unsafe {
		// Flush this thread's un-flushed per-thread accounting into the global
		// counters before the slot is released, so churn (frequent thread exit)
		// doesn't drift heap_live between GC rebaselines. Under cache_lock, which
		// the collector also holds across its cycle, so this is serialized.
		ld := vgc_cache(idx).live_delta
		if ld >= 0 {
			C.vgc_atomic_add_u64(&vgc_heap.heap_live, u64(ld))
		} else {
			C.vgc_atomic_sub_u64(&vgc_heap.heap_live, u64(-ld))
		}
		C.vgc_atomic_add_u64(&vgc_heap.total_alloc, vgc_cache(idx).alloc_delta)
		vgc_cache(idx).live_delta = 0
		vgc_cache(idx).alloc_delta = 0
		vgc_cache(idx).gen_bytes = 0
		vgc_cache(idx).registered = false
		vgc_cache(idx).stack_lo = 0
		vgc_cache(idx).stack_hi = 0
		vgc_cache(idx).spill_hi = 0
		C.vgc_atomic_store_u32(&vgc_cache(idx).safe, 0) // cx #316 hygiene (also reset at register)
		// store#99: the word vgc_thread_finish kept (the spawn wrapper's freed
		// argument struct) must not root that memory's next object while the
		// slot waits for its next thread (the slot record is scanned every cycle)
		for w in 0 .. vgc_safe_spill_words {
			vgc_cache(idx).safe_regs[w] = 0
		}
	}
	// Atomic decrement — see the bump in vgc_register_thread (lock-free PACE reader).
	if C.vgc_atomic_load_u32(&vgc_heap.live_threads) > 0 {
		C.vgc_atomic_sub_u32(&vgc_heap.live_threads, 1)
	}
	// Push the slot on the free list (threaded through the slots, O(1)). Its
	// suspend record is quiescent: an exiting thread is not inside a suspend
	// handler, and the collector holds cache_lock across its cycle.
	unsafe {
		vgc_cache(idx).next_free_p1 = vgc_heap.free_head_p1
	}
	vgc_heap.free_head_p1 = idx + 1
	C.vgc_mutex_unlock(&vgc_heap.cache_lock)

	// NOTE: do NOT touch gc_stopped_count here. An exiting thread simply
	// stops being a live mutator (live_threads-- above); the collector's
	// wait loop recomputes its target from live_threads each iteration, so a
	// thread that exits during stop-the-world correctly drops out of the
	// target instead of being miscounted as "stopped" (which previously let
	// the collector proceed while a different live mutator was unscanned ->
	// use-after-free).
	C.vgc_set_cache_idx(-1)
}

// vgc_my_stack_base returns THIS thread's registered stack_base (the fixed stack
// top used to bound the conservative root scan), or 0 if unregistered. #145
// diagnostic: lets cx-private check whether a live stack object (e.g. the
// per-request env) actually falls within the scannable [sp, stack_base] range —
// if its address exceeds stack_base it is ABOVE the recorded top and never
// scanned (a stack-bounds root miss). markused so it is not DCE'd.
@[markused]
pub fn vgc_my_stack_base() usize {
	idx := C.vgc_get_cache_idx()
	if idx < 0 {
		return 0
	}
	return unsafe { vgc_cache(idx).stack_base }
}

// vgc_my_stack_info returns THIS thread's (cache_idx, stack_lo, stack_hi) — the FULL
// registered scan bounds, or (-1,0,0) if unregistered. #58/#63 diagnostic: lets a
// concurrent [?worker] thread check whether its own live stack frame falls within the
// bounds vgc's STW root scan actually covers. idx<0 => unregistered (STW misses the whole
// stack); addr outside [lo,hi] => registered with WRONG bounds (mis-registration).
@[markused]
pub fn vgc_my_stack_info() (int, usize, usize) {
	idx := C.vgc_get_cache_idx()
	if idx < 0 {
		return -1, usize(0), usize(0)
	}
	return idx, unsafe { vgc_cache(idx).stack_lo }, unsafe { vgc_cache(idx).stack_hi }
}

// vgc_ensure_registered registers the calling thread on its first call,
// waiting for a slot when the table is full (the allocation entry points; see
// vgc_register_at_entry for the non-waiting form). It also RE-registers a
// thread whose index names a slot vgc_heap does not know (idx >= ncaches, the
// signature of a wiped table): V's _vinit zero-assigns vgc_heap AFTER builtin's
// HEAP consts (error_sentinel, none__) registered the main thread at slot 0 —
// the heap-init ordering quirk — and since the slot table moved out of vgc_heap
// into C-side chunks (cx-home/v#27) main's slot survived that zeroing with
// alloc[] and tiny still naming spans of the WIPED arena table. Every object a
// module initialiser then carved from them — registries, mutexes, map headers
// of the 16- and 32-byte classes — sat outside the collector's world: vgc_shade
// ignores a pointer to it, it is never scanned, and what is reachable only
// through it (a registry's grown backing, a cache entry) was swept while live
// (cx-platform-reference webhook-saga on fix/fable-v116: every request refused
// with E_NO_CALLABLE after the first cycles, the re2 cache entry freed under a
// match; bench/parallel-alloc/vinit_window). Re-registering clears the slot, so
// main refills from the live arena — what the zeroing of the in-struct array
// made it do before.
fn vgc_ensure_registered() {
	idx := C.vgc_get_cache_idx()
	if idx < 0 || idx >= vgc_heap.ncaches {
		vgc_register_thread()
	}
}

// vgc_spawn_root_add registers a thread-argument struct as a root for the
// create->start handoff window (see vgc_spawn_roots). Called by spawn codegen
// (gated -gc vgc) after the arg is filled and BEFORE pthread_create, while the
// spawning thread still holds the pointer on its (scanned) stack. If the table
// is momentarily full it spins until the array drains (never silently drops a
// root, which would reintroduce the swept-arg bug).
@[markused]
fn vgc_spawn_root_add(p voidptr) {
	if p == unsafe { nil } {
		return
	}
	C.vgc_mutex_lock(&vgc_spawn_root_lock)
	if vgc_nspawn_roots >= vgc_spawn_roots_cap {
		ncap := if vgc_spawn_roots_cap == 0 {
			vgc_spawn_roots_initial
		} else {
			vgc_spawn_roots_cap * 2
		}
		mut grown := &voidptr(C.vgc_os_alloc(usize(sizeof(voidptr)) * usize(ncap)))
		if grown == unsafe { nil } {
			C.vgc_mutex_unlock(&vgc_spawn_root_lock)
			panic('vgc: cannot grow the spawn-root table to ${ncap} entries')
		}
		for i in 0 .. vgc_nspawn_roots {
			unsafe {
				grown[i] = vgc_spawn_roots[i]
			}
		}
		// the copy is complete before the table is published
		C.vgc_atomic_fence()
		vgc_spawn_roots = grown
		vgc_spawn_roots_cap = ncap
	}
	unsafe {
		vgc_spawn_roots[vgc_nspawn_roots] = p
	}
	// the slot is written before the count covers it (the collector reads
	// [0, nspawn_roots) under STW)
	C.vgc_atomic_fence()
	vgc_nspawn_roots++
	C.vgc_mutex_unlock(&vgc_spawn_root_lock)
}

// vgc_thread_finish marks the calling thread finished (VGC_Cache.finished): its
// function has returned, so from here to its exit it holds no root and the
// collector skips its stack and registers
// (bench/parallel-alloc/vgc_finished_thread_roots_test.v). One object stays
// rooted, `hold` — the spawn wrapper's argument struct, which it frees after
// this: the word is kept in the slot's safe-region snapshot (cleared otherwise),
// and the slot record is scanned as a range every cycle (vgc_mark_roots), so a
// collection between the root's removal and the free does not sweep the struct
// the free then releases. Called by vgc_spawn_root_remove.
fn vgc_thread_finish(hold voidptr) {
	idx := C.vgc_get_cache_idx()
	if idx < 0 || idx >= vgc_heap.ncaches {
		return
	}
	unsafe {
		for w in 1 .. vgc_safe_spill_words {
			vgc_cache(idx).safe_regs[w] = 0
		}
		vgc_cache(idx).safe_regs[0] = usize(hold)
		vgc_cache(idx).finished = true
	}
}

// vgc_spawn_root_remove drops a registered thread-argument root. Called by the
// spawn wrapper once the arg has been consumed (just before freeing it). The
// child has by then dereferenced the arg and, if it allocated, registered its
// own stack as a root, so the arg's referents stay reachable without this entry.
// Only the spawn wrapper's tail calls it, on the spawned thread, once the
// thread's function has returned and its result is stored in the pinned return
// box: the thread is finished from here (vgc_thread_finish, before the lock —
// the collector holds the lock across its cycle, so a dying worker waits here
// suspended, and its stale registers and the exit path's words over the dead
// frames of its work kept a merge worker's dropped graph for that collection,
// https://github.com/cx-home/cx-platform-store/issues/99).
@[markused]
fn vgc_spawn_root_remove(p voidptr) {
	vgc_thread_finish(p)
	if p == unsafe { nil } {
		return
	}
	C.vgc_mutex_lock(&vgc_spawn_root_lock)
	for i in 0 .. vgc_nspawn_roots {
		if unsafe { vgc_spawn_roots[i] } == p {
			// swap-remove with the last entry: the moved root is written to its
			// new slot BEFORE the count shrinks, so a collector reading under STW
			// never misses it (vgc_pins' discipline)
			last := vgc_nspawn_roots - 1
			unsafe {
				vgc_spawn_roots[i] = vgc_spawn_roots[last]
			}
			C.vgc_atomic_fence()
			vgc_nspawn_roots = last
			unsafe {
				vgc_spawn_roots[last] = nil
			}
			break
		}
	}
	C.vgc_mutex_unlock(&vgc_spawn_root_lock)
}

fn vgc_refresh_stack_range() {
	cache_idx := C.vgc_get_cache_idx()
	if cache_idx < 0 {
		return
	}
	vgc_refresh_stack_range_for_sp(cache_idx, usize(C.vgc_get_sp()))
}

fn vgc_refresh_stack_range_for_sp(cache_idx int, sp usize) {
	if cache_idx < 0 || cache_idx >= vgc_heap.ncaches {
		return
	}
	// cx #743: a registered thread suspended while executing on a FOREIGN stack
	// (a host runtime's green-thread stack — e.g. a Go M running goroutine code
	// between libcx calls) reports an SP outside its registered C stack.
	// Deriving [sp, stack_base] from it spans unrelated address space and the
	// root scan SIGBUSes on the first unmapped page. Keep the last VALID
	// recorded range instead: while the thread runs foreign code its C stack
	// holds only dead cx frames (over-retention at worst), the range stays
	// mapped for the thread's lifetime, and its captured registers are still
	// shaded by the caller. Bounds 0/0 (platform can't report) disable the
	// check — prior behavior.
	limit_lo := unsafe { vgc_cache(cache_idx).stack_limit_lo }
	limit_hi := unsafe { vgc_cache(cache_idx).stack_limit_hi }
	if limit_lo < limit_hi && (sp < limit_lo || sp > limit_hi) {
		return
	}
	stack_base := unsafe { vgc_cache(cache_idx).stack_base }
	if stack_base <= sp {
		unsafe {
			vgc_cache(cache_idx).stack_lo = stack_base
			vgc_cache(cache_idx).stack_hi = sp
			vgc_cache(cache_idx).spill_hi = 0
		}
	} else {
		unsafe {
			vgc_cache(cache_idx).stack_lo = sp
			vgc_cache(cache_idx).stack_hi = stack_base
			vgc_cache(cache_idx).spill_hi = 0
		}
	}
}

// ============================================================
// Span management (translated from Go's mspan operations)
// ============================================================

// vgc_arena_of_scans counts vgc_arena_of's linear scans over the arena table
// (a lookup the address maps did not answer); read by vgc_arena_of_selftest.
__global vgc_arena_of_scans = u64(0)

// vgc_arena_of resolves the arena index owning `addr`, or -1. Same two hints +
// linear-fallback discipline as vgc_find_span (the addr_map hint is 1 GB-coarse,
// so older arenas sharing a chunk need the fallback). Slow-path only (pool
// split/coalesce); arenas are never freed, so a resolved index stays valid.
fn vgc_arena_of(addr usize) int {
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	mut arena_idx := C.vgc_addr_to_arena(addr)
	if arena_idx < 0 && (addr >> 26) < 65536 {
		return -1 // a chunk no arena touches (see vgc_find_arena)
	}
	if arena_idx >= 0 && arena_idx < nar && addr >= vgc_heap.arenas[arena_idx].base
		&& addr < vgc_heap.arenas[arena_idx].base + vgc_heap.arenas[arena_idx].size {
		return arena_idx
	}
	// the chunk's second arena (cx-platform-store#55; vgc_find_arena's lever 3):
	// each arena shares both of its chunks with a neighbour, and for its part of
	// a chunk whose first entry names the neighbour every lookup scanned the
	// table — O(arenas) per split and coalesce, under free_spans_lock
	arena_idx = C.vgc_addr_to_arena2(addr)
	if arena_idx >= 0 && arena_idx < nar && addr >= vgc_heap.arenas[arena_idx].base
		&& addr < vgc_heap.arenas[arena_idx].base + vgc_heap.arenas[arena_idx].size {
		return arena_idx
	}
	C.vgc_atomic_add_u64(&vgc_arena_of_scans, 1)
	for i in 0 .. nar {
		a := unsafe { &vgc_heap.arenas[i] }
		if addr >= a.base && addr < a.base + a.size {
			return i
		}
	}
	return -1
}

// vgc_pool_push links a fully-empty span onto its free list (free_spans[npages],
// or the oversized list for spans larger than one arena). Caller holds
// free_spans_lock (mutator split-remainder path) or IS the collector with that
// lock held across the cycle (sweep/coalesce path).
// cx-private#1910: one bit per sized pool list (hot and cold), set while the
// list is non-empty — maintained by vgc_pool_push (the only head-linker) and
// vgc_pool_unlink (the only head-emptier; vgc_pool_push_aged re-links inside a
// list that stays non-empty). vgc_get_free_span's best-fit miss walked both
// 8193-entry head arrays under free_spans_lock on every refill the exact-fit
// list could not serve (every growth phase: ~16k loads inside the critical
// section, the hold the other threads' spin-yields in vgc_get_free_span paid
// for); it is a word scan now. Guarded by free_spans_lock like the lists.
__global vgc_pool_hot_bits = [129]u64{}
__global vgc_pool_cold_bits = [129]u64{}

// cx-platform-store#55: the pooled spans of each arena kind (cx-home/v#58: plain,
// frames, small) on each sized list, hot and cold, and one bit per list while it
// holds a span of the kind — so a refill asks only the lists holding its kind and
// never walks a list to learn it holds none (vgc_pool_at, vgc_pool_best_fit,
// vgc_pool_kept_tail). Kept by vgc_pool_push and vgc_pool_unlink (a pooled span's
// size, decommit flag and arena never change while it is linked), under
// free_spans_lock like the lists. Row (kind * 2 + cold): 8193 tallies, 129 words.
__global vgc_pool_kind_tally = [49158]u32{}
__global vgc_pool_kind_bits = [774]u64{}
__global vgc_pool_over_kind = [3]u32{}

// cx-home/v#108: the pooled spans of each kind on each sized list (row kind * 2 +
// cold, as the tallies) and on the oversized list, linked through knext / kprev:
// heads, and tails (a span vgc_pool_push_aged files tailward of younger spans
// goes to its kind's tail). The tallies say a list holds the kind; these find
// the span. Before them vgc_pool_at walked the sized list from its head and the
// oversized fit walked the whole oversized list, one arena lookup a span passed:
// with the pool thin in small spans (store#99's 1M put-docs window, 18.8-20.4k
// small spans) the main thread's refills spent 24-40 samples a run there.
__global vgc_pool_kind_head = [49158]voidptr{}
__global vgc_pool_kind_tail = [49158]voidptr{}
__global vgc_pool_over_head = [3]voidptr{}

// vgc_pool_kind_link files span at the head of its kind's list (slot ki of the
// sized heads, or the oversized head of the kind when over).
fn vgc_pool_kind_link(mut span VGC_Span, kind u8, over bool, ki int) {
	unsafe {
		me := &VGC_Span(voidptr(&span))
		mut h := &VGC_Span(vgc_pool_kind_head[ki])
		if over {
			h = &VGC_Span(vgc_pool_over_head[kind])
		}
		span.kprev = nil
		span.knext = h
		if h != nil {
			h.kprev = me
		} else if !over {
			vgc_pool_kind_tail[ki] = voidptr(me)
		}
		if over {
			vgc_pool_over_head[kind] = voidptr(me)
		} else {
			vgc_pool_kind_head[ki] = voidptr(me)
		}
	}
}

// vgc_pool_kind_unlink takes span off its kind's list (a span not on it is left).
fn vgc_pool_kind_unlink(mut span VGC_Span, kind u8, over bool, ki int) {
	unsafe {
		me := voidptr(&span)
		mut head := vgc_pool_kind_head[ki]
		if over {
			head = vgc_pool_over_head[kind]
		}
		if span.kprev == nil && head != me {
			return
		}
		if span.kprev != nil {
			span.kprev.knext = span.knext
		} else if over {
			vgc_pool_over_head[kind] = voidptr(span.knext)
		} else {
			vgc_pool_kind_head[ki] = voidptr(span.knext)
		}
		if span.knext != nil {
			span.knext.kprev = span.kprev
		} else if !over {
			vgc_pool_kind_tail[ki] = voidptr(span.kprev)
		}
		span.knext = nil
		span.kprev = nil
	}
}

// vgc_pool_kind_to_tail moves a hot sized span to its kind's tail (the span
// vgc_pool_push_aged filed tailward of younger ones: the kind's list keeps the
// young spans toward its head, as the sized list does).
fn vgc_pool_kind_to_tail(mut span VGC_Span) {
	kind := span.pkind
	if kind > vgc_kind_small || span.decommitted || span.npages > u32(vgc_max_pooled_pages) {
		return
	}
	ki := vgc_pool_kind_row(kind, false) * 8193 + int(span.npages)
	me := unsafe { voidptr(&span) }
	if vgc_pool_kind_tail[ki] == me {
		return
	}
	vgc_pool_kind_unlink(mut span, kind, false, ki)
	unsafe {
		t := &VGC_Span(vgc_pool_kind_tail[ki])
		span.knext = nil
		span.kprev = t
		if t != nil {
			t.knext = &VGC_Span(me)
		} else {
			vgc_pool_kind_head[ki] = me
		}
		vgc_pool_kind_tail[ki] = me
	}
}

@[inline]
fn vgc_pool_kind_row(kind u8, cold bool) int {
	return int(kind) * 2 + if cold { 1 } else { 0 }
}

// vgc_pool_kind_note adds d (+1 linked, -1 unlinked) to the tally of span's kind
// on its list, and keeps the list's bit for that kind.
fn vgc_pool_kind_note(mut span VGC_Span, d int) {
	kind := vgc_span_kind(span)
	if d > 0 {
		span.pkind = kind
	}
	if kind > vgc_kind_small {
		return
	}
	if span.npages > u32(vgc_max_pooled_pages) {
		if d > 0 {
			vgc_pool_over_kind[kind]++
			vgc_pool_kind_link(mut span, kind, true, 0)
		} else {
			if vgc_pool_over_kind[kind] > 0 {
				vgc_pool_over_kind[kind]--
			}
			vgc_pool_kind_unlink(mut span, kind, true, 0)
		}
		return
	}
	row := vgc_pool_kind_row(kind, span.decommitted)
	n := int(span.npages)
	ti := row * 8193 + n
	bi := row * 129 + (n >> 6)
	bit := u64(1) << u64(n & 63)
	if d > 0 {
		vgc_pool_kind_link(mut span, kind, false, ti)
	} else {
		vgc_pool_kind_unlink(mut span, kind, false, ti)
	}
	if d > 0 {
		vgc_pool_kind_tally[ti]++
		vgc_pool_kind_bits[bi] |= bit
	} else if vgc_pool_kind_tally[ti] > 0 {
		vgc_pool_kind_tally[ti]--
		if vgc_pool_kind_tally[ti] == 0 {
			vgc_pool_kind_bits[bi] &= ~bit
		}
	}
}

// vgc_pool_kind_has: list n (hot or cold) holds a span of the kind.
@[inline]
fn vgc_pool_kind_has(n u32, kind u8, cold bool) bool {
	return vgc_pool_kind_tally[vgc_pool_kind_row(kind, cold) * 8193 + int(n)] > 0
}

// The smallest sized list of at least n pages holding a span of the kind (hot
// or cold), within the pooled range; 0 = none. Under free_spans_lock.
fn vgc_pool_first_at_least_kind(n u32, kind u8) u32 {
	mut w := int(n >> 6)
	mut bit := int(n & 63)
	hr := vgc_pool_kind_row(kind, false) * 129
	cr := vgc_pool_kind_row(kind, true) * 129
	for w < 129 {
		mut m := vgc_pool_kind_bits[hr + w] | vgc_pool_kind_bits[cr + w]
		if bit > 0 {
			m &= ~u64(0) << u64(bit)
		}
		if m != 0 {
			return (u32(w) << 6) + u32(C.vgc_ctz64(m))
		}
		w++
		bit = 0
	}
	return 0
}

// The smallest non-empty sized list (hot or cold) holding spans of at least n
// pages, within the pooled range; 0 = none. Under free_spans_lock.
fn vgc_pool_first_at_least(n u32) u32 {
	mut w := int(n >> 6)
	mut bit := int(n & 63)
	for w < 129 {
		mut m := vgc_pool_hot_bits[w] | vgc_pool_cold_bits[w]
		if bit > 0 {
			m &= ~u64(0) << u64(bit)
		}
		if m != 0 {
			return (u32(w) << 6) + u32(C.vgc_ctz64(m))
		}
		w++
		bit = 0
	}
	return 0
}

fn vgc_pool_push(mut span VGC_Span) {
	span.pooled = true
	span.pool_gen = u32(vgc_heap.gc_cycle)
	sz := u64(span.npages) * u64(vgc_page_size)
	if span.decommitted {
		vgc_heap.pool_trimmed_bytes += sz
	} else {
		vgc_heap.pool_bytes += sz
	}
	unsafe {
		span.prev = nil
		if span.npages > u32(vgc_max_pooled_pages) {
			span.next = vgc_heap.free_oversized
			if span.next != nil {
				span.next.prev = span
			}
			vgc_heap.free_oversized = span
		} else if span.decommitted {
			// Cold pool: head-linked only (the trim never walks it, reuse pops
			// the head), so no tail maintenance.
			span.next = vgc_heap.free_spans_cold[span.npages]
			if span.next != nil {
				span.next.prev = span
			}
			vgc_heap.free_spans_cold[span.npages] = span
			vgc_pool_cold_bits[span.npages >> 6] |= u64(1) << u64(span.npages & 63)
		} else {
			span.next = vgc_heap.free_spans[span.npages]
			if span.next != nil {
				span.next.prev = span
			} else {
				vgc_heap.free_spans_tail[span.npages] = span
			}
			vgc_heap.free_spans[span.npages] = span
			vgc_pool_hot_bits[span.npages >> 6] |= u64(1) << u64(span.npages & 63)
		}
	}
	vgc_pool_kind_note(mut span, 1)
}

// vgc_pool_push_aged pools a span that INHERITS a trim clock older than now —
// a split remainder (its pages are the parent's cold memory) or a coalesced
// region (its oldest part's) — and files it in AGE ORDER on its hot sized
// list rather than at the head (cx-private #1295 / cx-home/v#6).
//
// vgc_pool_trim walks each hot list from its TAIL and stops at the first span
// younger than vgc_pool_trim_age, on the invariant that LIFO pushes put age
// toward the tail. A head-pushed span with an old gen breaks that invariant,
// and on a monotone build-up it breaks it every cycle: every cold region gains
// a neighbour, is re-pushed at the head, and the tail is left to the spans
// pooled THIS cycle — so the walk broke at once and `trimmed` stayed 0 KB for
// the whole run (measured: a 300k-record --from=json --to=json, pool 7 →
// 117 MB over ten cycles, trimmed 0 on every one, gen fix alone included).
// Filing the span tailward of every younger span restores the invariant.
// Oversized and decommitted spans are not age-walked, so they keep the plain
// push.
//
// The filing is O(1) on the paths that matter (cx-home/v#11: a tail walk per
// push, each step a struct compare, was 45 % of pi-digits' CPU):
//   - a span already old enough to trim (cyc - gen >= vgc_pool_trim_age) goes to
//     the TAIL: every span the next trim must reach lies tailward of the first
//     young one, and the order among old-enough spans does not matter (they only
//     grow older; the trim decommits each it reaches);
//   - a span no older than its head neighbour stays at the head;
//   - otherwise (a young gen: at most vgc_pool_trim_age of them) it goes
//     headward of the last span filed with the same gen on this chain
//     (free_spans_aged_mark) — the young part is age-ordered, so that is
//     the boundary — and only a miss walks, from both ends at once, stopping at
//     the boundary (one walk per chain and gen: the mark then holds).
// vgc_pool_aged_steps counts the steps of push_aged's two-ended walk: the
// quantity cx-home/v#54's test judges (a push that walks the chain costs steps
// in proportion to the chain; the timing of 0.25 ms arms did not tell that
// from a cold cache).
__global vgc_pool_aged_steps = u64(0)

fn vgc_pool_push_aged(mut span VGC_Span, gen u32) {
	vgc_pool_push(mut span)
	span.pool_gen = gen
	if span.decommitted || span.npages > u32(vgc_max_pooled_pages) {
		return
	}
	unsafe {
		me := &VGC_Span(voidptr(&span))
		n := span.npages
		young := u32(vgc_heap.gc_cycle) - gen < vgc_pool_trim_age
		slot := int(n) * int(vgc_pool_trim_age) + int(gen % vgc_pool_trim_age)
		if span.next == nil || span.next.pool_gen <= gen {
			// sole span, or no older than what follows: already in age order
			if young {
				vgc_heap.free_spans_aged_mark[slot] = me
			}
			return
		}
		// t: the span to file `me` tailward of — the last one younger than gen
		mut t := &VGC_Span(nil)
		if !young {
			t = vgc_heap.free_spans_tail[n]
		} else {
			m := vgc_heap.free_spans_aged_mark[slot]
			if m != nil && voidptr(m) != voidptr(me) && m.pooled && !m.decommitted && m.npages == n
				&& m.pool_gen == gen && m.prev != nil {
				t = m.prev
			} else {
				// from the head (past spans younger than gen) and from the tail (past
				// spans at least as old) in step; the first to reach the boundary wins
				mut h := span.next
				mut b := vgc_heap.free_spans_tail[n]
				for {
					vgc_pool_aged_steps++
					if h == nil {
						t = vgc_heap.free_spans_tail[n]
						break
					}
					if h.pool_gen <= gen {
						t = h.prev
						break
					}
					h = h.next
					if b == nil || voidptr(b) == voidptr(me) {
						break
					}
					if b.pool_gen > gen {
						t = b
						break
					}
					b = b.prev
				}
			}
		}
		if t == nil || voidptr(t) == voidptr(me) {
			return
		}
		if young {
			vgc_heap.free_spans_aged_mark[slot] = me
		}
		if !young {
			vgc_pool_kind_to_tail(mut span)
		}
		// unlink from the head …
		vgc_heap.free_spans[n] = span.next
		span.next.prev = nil
		// … and insert tailward of t
		span.prev = t
		span.next = t.next
		if t.next != nil {
			t.next.prev = me
		} else {
			vgc_heap.free_spans_tail[n] = me
		}
		t.next = me
	}
}

// vgc_pool_unlink removes a pooled span from whichever free list holds it.
// Same locking contract as vgc_pool_push.
fn vgc_pool_unlink(mut span VGC_Span) {
	vgc_pool_kind_note(mut span, -1)
	sz := u64(span.npages) * u64(vgc_page_size)
	if span.decommitted {
		vgc_heap.pool_trimmed_bytes -= sz
	} else {
		vgc_heap.pool_bytes -= sz
	}
	unsafe {
		if span.prev != nil {
			span.prev.next = span.next
		} else if span.npages > u32(vgc_max_pooled_pages) {
			vgc_heap.free_oversized = span.next
		} else if span.decommitted {
			vgc_heap.free_spans_cold[span.npages] = span.next
		} else {
			vgc_heap.free_spans[span.npages] = span.next
		}
		if span.next != nil {
			span.next.prev = span.prev
		} else if span.npages <= u32(vgc_max_pooled_pages) && !span.decommitted {
			vgc_heap.free_spans_tail[span.npages] = span.prev
		}
		// cx-private#1910: the summary bit follows the head
		if span.npages <= u32(vgc_max_pooled_pages) {
			if span.decommitted {
				if vgc_heap.free_spans_cold[span.npages] == nil {
					vgc_pool_cold_bits[span.npages >> 6] &= ~(u64(1) << u64(span.npages & 63))
				}
			} else if vgc_heap.free_spans[span.npages] == nil {
				vgc_pool_hot_bits[span.npages >> 6] &= ~(u64(1) << u64(span.npages & 63))
			}
		}
		span.next = nil
		span.prev = nil
	}
	span.pooled = false
}

// vgc_span_repoint_pages RELEASE-stores `owner` into the page_span slots for
// [base, base + npages pages) — split hands remainder pages to a fresh
// descriptor, coalesce hands an absorbed span's pages to the survivor. Paired
// with the ACQUIRE loads in vgc_find_span; a lock-free reader mid-rewrite sees
// either descriptor, and both are !in_use pooled spans it correctly rejects.
fn vgc_span_repoint_pages(arena_idx int, base usize, npages u32, owner &VGC_Span) {
	a := unsafe { &vgc_heap.arenas[arena_idx] }
	map_pages := a.size / vgc_page_size
	page_start := (base - a.base) / vgc_page_size
	for p in 0 .. npages {
		pidx := page_start + usize(p)
		if pidx < map_pages {
			unsafe {
				C.vgc_atomic_store_u64(&u64(voidptr(&a.page_span[pidx])), u64(voidptr(owner)))
			}
		}
	}
}

// vgc_span_split shrinks `span` (pooled, already unlinked) to `want` pages and
// pools the remainder under a fresh descriptor. Caller holds free_spans_lock;
// the descriptor allocation takes vgc_heap.lock nested inside it — the same
// free_spans -> heap order vgc_gc_start uses, so no lock cycle exists. The
// remainder is pushed WITHOUT a coalesce attempt: put-side coalescing keeps the
// pool free of adjacent pooled spans, so a just-split remainder cannot have a
// pooled neighbor. Returns false (split refused, span unchanged) only when a
// descriptor cannot be obtained.
fn vgc_span_split(mut span VGC_Span, want u32) bool {
	rem := span.npages - want
	if rem == 0 {
		return true
	}
	rem_base := span.base + usize(want) * vgc_page_size
	arena_idx := vgc_arena_of(rem_base)
	if arena_idx < 0 {
		return true // untracked memory (cannot happen for pooled spans); hand out whole
	}
	C.vgc_mutex_lock(&vgc_heap.lock)
	mut rspan := vgc_new_span_desc()
	C.vgc_mutex_unlock(&vgc_heap.lock)
	if rspan == unsafe { nil } {
		return true // descriptor exhaustion: hand out the whole span rather than fail
	}
	unsafe {
		rslot := rspan.slot // the allspans slot survives the reset (cx-home/v#15)
		C.memset(rspan, 0, sizeof(VGC_Span))
		rspan.slot = rslot
		rspan.base = rem_base
		rspan.npages = rem
		rspan.decommitted = span.decommitted
		rspan.large_born = span.large_born
	}
	vgc_span_repoint_pages(arena_idx, rem_base, rem, rspan)
	span.npages = want
	// The remainder INHERITS the source span's pool age: its pages are the same
	// cold memory — a small request nibbling the head off a cold block must not
	// reset the block's trim clock, or steady small-alloc traffic starves the
	// trim forever (measured: a 140 MB cold burst pool never trimmed under light
	// tail churn). Filed in age order so the trim's tail walk can see it
	// (vgc_pool_push_aged, #1295).
	vgc_pool_push_aged(mut rspan, span.pool_gen)
	return true
}

// vgc_span_split_tail takes `want` pages off the END of `span` (pooled,
// already unlinked) under a fresh descriptor and pools the shrunk span
// again under its own trim clock — the run's base and its cold state stay
// as they were, so a kept run nibbled by small requests (cx-home/v#58,
// vgc_pool_kept_tail) is the run its next period finds. The tail inherits
// the decommit state (the caller recommits it, vgc_span_pop_finish). Same
// locks as vgc_span_split. Returns nil, the span pooled whole again, when
// no descriptor can be obtained: the caller carves then.
fn vgc_span_split_tail(mut span VGC_Span, want u32) &VGC_Span {
	gen := span.pool_gen
	rem := span.npages - want
	tail_base := span.base + usize(rem) * vgc_page_size
	arena_idx := vgc_arena_of(tail_base)
	if rem == 0 || arena_idx < 0 {
		vgc_pool_push_aged(mut span, gen)
		return unsafe { nil }
	}
	C.vgc_mutex_lock(&vgc_heap.lock)
	mut tspan := vgc_new_span_desc()
	C.vgc_mutex_unlock(&vgc_heap.lock)
	if tspan == unsafe { nil } {
		vgc_pool_push_aged(mut span, gen)
		return unsafe { nil }
	}
	unsafe {
		tslot := tspan.slot // the allspans slot survives the reset (cx-home/v#15)
		C.memset(tspan, 0, sizeof(VGC_Span))
		tspan.slot = tslot
		tspan.base = tail_base
		tspan.npages = want
		tspan.decommitted = span.decommitted
	}
	vgc_span_repoint_pages(arena_idx, tail_base, want, tspan)
	span.npages = rem
	vgc_pool_push_aged(mut span, gen)
	return tspan
}

// Try to get a recycled span from the free list: exact fit first, then best-fit
// (smallest sufficient) with a split, then the oversized list (cx #360). A miss
// here is the ONLY path that carves fresh arena space, so serving varied page
// counts from the pool is what stops the arena bump pointer — which never
// rewinds — from ratcheting on every previously-unseen npages.
// The second result says the span came off a COLD list (its pages were
// decommitted and are committed again by the pop): to the process that is
// the same event as a carve, and vgc_span_alloc compensates it the same way
// (cx-home/v#14; see vgc_pool_compensate).
fn vgc_get_free_span(npages u32, kind u8) (&VGC_Span, bool) {
	if npages == 0 {
		return unsafe { nil }, false
	}
	tw := C.vgc_now_ns()
	vgc_pool_lock_counted(&vgc_heap.free_spans_lock, 0)
	th := C.vgc_now_ns()
	span, cold := vgc_get_free_span_locked(npages, vgc_pool_split_cap(npages), kind)
	te := C.vgc_now_ns()
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	C.vgc_atomic_add_u64(&vgc_large_lock_n[6], th - tw)
	C.vgc_atomic_add_u64(&vgc_large_lock_n[7], te - th)
	if te - th > 20000 {
		C.vgc_atomic_add_u64(&vgc_large_lock_n[8], 1)
	}
	return span, cold
}

// vgc_pool_keeps_size says whether a pooled run keeps its size through the
// pool's merges (cx-home/v#58): a frame's span (a frame arena's large object,
// vgc_span_frames) whose size recurs (vgc_large_size_recurs: asked for more
// than once, exactly or as its granule block's top) joins no freed neighbour
// and no idle-run coalesce (vgc_put_free_span, vgc_pool_defrag), so the next
// period's request of that size finds it whole by its exact size and takes
// it in place. Merged, a frame's run became a run of a size nothing asks for
// (7,246 and 6,724 pages from the writer's 4,864- and 2,382-page frames
// beside each other) that the period's frames, arriving smallest first,
// split in a different order every period — 2,432 off the 5,953 run, 4,864
// off the 6,724 one, 3,072 off the 7,246 one kept for the 6,144 frame —
// until a size found no run and carved (measure/collector-epic-74, G-1's
// cycles 172 and 228: the arena count climbed 8 -> 12 over the run). A run
// of a size asked for once merges as before: a request larger than any one
// dead run is served by their join (vgc_cold_neighbour_merge_test.v). The
// frag gate's collection (vgc_pool_defrag with no age: a request that would
// carve an arena while the pool covers it) merges the kept runs too — the
// arena is dearer than the size's next request finding its run split; the
// idle-run coalesce (aged) leaves them. A run of a recurring size keeps its
// size wherever it lies: a frame's first period is plain (the kinds begin at
// a size's second request, vgc_span_alloc_once), and the second period takes
// that run in place (vgc_frame_takes_the_plain_pool_test.v). A plain arena's
// smaller runs merge as before: its recurring buffers are many and small,
// and a growing request between them needs their join
// (vgc_frame_arena_reuse_test.v's buffers). Keeping every recurring size
// from the rounding's floor up (57a28b0e6) starved the plain requests it
// meant to serve: the kept runs of 1,156–1,856 pages served nothing larger,
// and the writer's 1,920-page request carved an arena with the pool at
// 74 MB and no plain run of its length (measure/collector-epic-79, G-1's
// carve at cycle 174) — 3 arenas more than the frames-only rule on two runs
// of three.
@[inline]
fn vgc_pool_keeps_size(s &VGC_Span) bool {
	return s.large_born && s.npages <= u32(vgc_max_pooled_pages) && vgc_frame_request(s.npages)
		&& vgc_large_size_recurs(s.npages)
}

// vgc_pool_split_cap is the largest pooled LARGE-OBJECT span (VGC_Span.large_born:
// a large object of a size asked for more than once, vgc_large_demand) a
// request of npages may split while an arena tail can serve it: twice the
// request, and never under the merge floor (cx-home/v#58). A batch writer's
// part frames (10 to 38 MB, grown through the same sizes every period) were
// pooled whole and nibbled down by the smaller requests between the periods —
// the best fit takes the smallest span that covers a request, and with the
// smaller spans of the pool spent that was a frame — so the next period's
// frames found no span of their sizes and carved new arenas: 1 -> 11 arenas
// over 1.5M rows while the pool held hundreds of MB. Within twice the request
// a split leaves a remainder no bigger than the request (a frame grown in
// steps is cut into its own earlier steps); past it the request goes to an
// arena tail, and a span past the cap is split only once no tail is left
// (vgc_get_free_span_any), before a new arena. A span whose own size recurs
// is kept from every request but a near-exact fit (vgc_pool_keeps_whole: the
// cap alone let a request over half the frame cut it). A stash-sized request
// a tail serves carves its batch there too (vgc_span_alloc_once), so the
// stash keeps its one lock take per batch (cx-home/v#40).
// vgc_large_demand counts the requests of each large-object size, by span
// pages (the sizes past vgc_max_pooled_pages share the last entry; saturates
// at 2). A pooled large object's span is kept whole for the next request of
// its size (VGC_Span.large_born, the cap below) only when its size has been
// asked for more than once: a batch writer's frames grow through the same
// steps every period, so the second period's requests find the first's spans;
// an array doubled through each size once — a JSON document's parse, every
// size asked for once — never asks for a size again, and a span kept whole
// for it only sent the smaller requests to the arena tails while the pool
// idled (convert.json_300k: 2 -> 4 arenas, 24 MB pooled at the carves).
__global vgc_large_demand = [8193]u32{}
// vgc_max_pooled_pages + 1 entries

fn vgc_large_demand_idx(npages u32) int {
	if npages > u32(vgc_max_pooled_pages) {
		return vgc_max_pooled_pages
	}
	return int(npages)
}

fn vgc_large_demand_note(npages u32) {
	i := vgc_large_demand_idx(npages)
	unsafe {
		if C.vgc_atomic_load_u32(&vgc_large_demand[i]) < 2 {
			C.vgc_atomic_add_u32(&vgc_large_demand[i], 1)
			if C.vgc_atomic_load_u32(&vgc_large_demand[i]) >= 2 {
				_ = C.vgc_atomic_fetch_or_u8(&vgc_large_recur_bits[i >> 3], u8(1) << u8(i & 7))
				if vgc_frame_request(npages) {
					C.vgc_atomic_store_u32(&vgc_frames_begun, 1) // the first recurring frame size: the frame arenas begin
				}
			}
		}
	}
	vgc_large_block_note(npages)
}

// the recurring large sizes as a bitmap, a bit per page count up to
// vgc_max_pooled_pages, set at a size's second request (above) and read by
// vgc_pool_keeps_whole for a pooled run that could still serve a recurring
// size the request in hand would break (cx-home/v#58: a frame merged with
// its free neighbour is a run whose own size never recurs, and the second
// cut's rule — the span's size recurs — let a request over half of it
// split the run: the writer's 47 MB frames, pooled, were split by its
// 38 MB frames and every 47 MB request carved an arena while 100-190 MB
// sat pooled; measure/collector-epic-48, B run 2).
__global vgc_large_recur_bits = [1025]u8{}
// (vgc_max_pooled_pages + 1) bits

// the granule blocks (vgc_large_round_up's: the sizes that round to one r
// are (r - g, r]) asked for more than once, a bit at the block's top r, set
// at the block's second request (vgc_large_block_demand by r, saturates at
// 2; vgc_large_block_note from vgc_large_demand_note): a batch writer's part
// frame drifts by a few pages a period (4814, 4841, 4864, 4872 pages at 1.5M
// rows), so no exact size is asked for twice while its block is asked for
// every period, and the smaller requests between the periods (2407-3652
// pages) split the last period's span; the next frame then carves an arena
// with 100-190 MB pooled (cx-home/v#58, measure/collector-epic-60's carve
// lines). vgc_large_recurs_between reads the blocks beside the exact sizes,
// so a pooled run that could still serve the block is kept whole from a
// request that would break it (vgc_pool_keeps_whole). A size asked for alone
// in its block counts once, as before: the JSON convert's doubled buffers
// (385, 769, 1025, 2049, 4097 pages) each sit in a block of their own.
__global vgc_large_block_demand = [8193]u32{}
// by the block's top r
__global vgc_large_block_bits = [1025]u8{}

// vgc_large_block_lo is the lower bound (exclusive) of the granule block whose
// top is r: the sizes s with vgc_large_round_up(s) == r are (r - g, r] for g
// the sixteenth of the power of two at or below r - 1 (a power of two's own
// block is a sixteenth of the power below it wide).
fn vgc_large_block_lo(r u32) u32 {
	if r <= u32(vgc_large_round_min) {
		return r - 1
	}
	mut p := u32(1)
	for p << 1 <= r - 1 {
		p <<= 1
	}
	return r - (p >> 4)
}

fn vgc_large_block_note(npages u32) {
	if npages < u32(vgc_large_round_min) || npages > u32(vgc_max_pooled_pages) {
		return
	}
	i := int(vgc_large_round_up(npages))
	unsafe {
		if C.vgc_atomic_load_u32(&vgc_large_block_demand[i]) < 2 {
			C.vgc_atomic_add_u32(&vgc_large_block_demand[i], 1)
			if C.vgc_atomic_load_u32(&vgc_large_block_demand[i]) >= 2 {
				_ = C.vgc_atomic_fetch_or_u8(&vgc_large_block_bits[i >> 3], u8(1) << u8(i & 7))
			}
		}
	}
}

// vgc_large_block_recurs_between answers whether a size s with lo < s <= hi
// was asked for (vgc_large_seen_bits) in a granule block asked for more than
// once: a block top r past lo whose block reaches below hi, and a size seen
// inside both the block and (lo, hi] — the frame's own size, asked for twice
// and alone in its block, recurs for the runs that hold it and for no range
// past it (vgc_frame_drift_reuse_test.v's 6401-page frame against 7100).
fn vgc_large_block_recurs_between(lo u32, hi u32) bool {
	mut h := hi
	if h > u32(vgc_max_pooled_pages) {
		h = u32(vgc_max_pooled_pages)
	}
	if h <= lo {
		return false
	}
	mut top := h + u32(vgc_max_pooled_pages >> 4) // a block is at most that wide
	if top > u32(vgc_max_pooled_pages) {
		top = u32(vgc_max_pooled_pages)
	}
	mut r := lo + 1
	for r <= top {
		m := unsafe { vgc_large_block_bits[r >> 3] }
		if m == 0 {
			r = (r | 7) + 1
			continue
		}
		if (m >> u8(r & 7)) & 1 != 0 {
			blo := vgc_large_block_lo(r)
			if blo < h {
				slo := if blo > lo { blo } else { lo }
				shi := if r < h { r } else { h }
				if vgc_large_bits_between(&vgc_large_seen_bits[0], slo, shi) {
					return true
				}
			}
		}
		r++
	}
	return false
}

// vgc_large_recurs_between answers whether a large size s with lo < s <= hi
// was asked for more than once, exactly or as a size of its granule block
// (cx-home/v#58: the drifting frame).
fn vgc_large_recurs_between(lo u32, hi u32) bool {
	return vgc_large_bits_between(&vgc_large_recur_bits[0], lo, hi)
		|| vgc_large_block_recurs_between(lo, hi)
}

// vgc_large_bits_between answers whether a bit of the page-count bitmap at
// bits is set for a size s with lo < s <= hi (the bitmaps run to
// vgc_max_pooled_pages).
fn vgc_large_bits_between(bits &u8, lo u32, hi u32) bool {
	mut h := hi
	if h > u32(vgc_max_pooled_pages) {
		h = u32(vgc_max_pooled_pages)
	}
	if h <= lo {
		return false
	}
	l := lo + 1
	mut i := int(h >> 3)
	li := int(l >> 3)
	for i >= li {
		mut m := unsafe { bits[i] }
		if i == int(h >> 3) {
			b := h & 7
			if b < 7 {
				m &= (u8(1) << u8(b + 1)) - 1
			}
		}
		if i == li {
			m &= ~((u8(1) << u8(l & 7)) - 1)
		}
		if m != 0 {
			return true
		}
		i--
	}
	return false
}

// the large sizes asked for at least once, exact pages, a bit per page count
// up to vgc_max_pooled_pages (set under vgc_large_round's request): the drift
// signal — a request is rounded only when ANOTHER size of its granule block
// was asked for before (cx-home/v#58).
__global vgc_large_seen_bits = [1025]u8{}

// vgc_large_recurs_probe reports vgc_large_recurs_between to a test.
pub fn vgc_large_recurs_probe(lo u32, hi u32) bool {
	return vgc_large_recurs_between(lo, hi)
}

// vgc_span_probe reports the span holding p to a test: its pages, whether it
// was born as a large object's span (VGC_Span.large_born) and whether it is
// pooled now; 0 and false outside the spans.
pub fn vgc_span_probe(p voidptr) (u32, bool, bool) {
	span := vgc_find_span(p)
	if span == unsafe { nil } {
		return 0, false, false
	}
	return span.npages, span.large_born, span.pooled
}

// vgc_large_round rounds a large request of npages, from vgc_large_round_min
// pages up to the pooled sizes, up to a sixteenth of the power of two at or
// below it — 5953, 6007, 6027 and 6071 pages all to 6144 — so a frame that
// drifts by a few pages a period asks for one size and finds the last
// period's span (cx-home/v#58: the batch writer's 47 MB part frame grew
// through those four sizes over 1.5M rows and each size carved an arena
// while 100-190 MB sat pooled, seven of the run's sixteen arenas;
// measure/collector-epic-48, B run 2). The granule is the sixteenth of the
// power of two AT OR BELOW the request, so the rounding is under a sixteenth
// of the object: a page over a power of two (an array doubled, plus its
// header: 4097 pages) rounds by a sixteenth of that power (to 4352), not of
// the next (4608). The pages added are pages the object never touches (a
// carved span's pages are untouched until written; a recycled span's were
// the pool's already). A request is rounded only once the drift shows:
// when ANOTHER size of its granule block (the sizes that round to the same
// r) was asked for before (vgc_large_seen_bits) — a size the program asks
// for alone, or again and again, stays exact (its pooled span serves its
// next request as it is), so a program whose large requests never drift
// allocates as it did without the rounding: the 300,000-record JSON
// convert's doubled buffers (385, 769, 1025, 2049, 4097 pages: an array
// doubled, plus its header) rounded to 400, 800, 1152, 2304 and 4608 took
// enough of the arena tails that the 4097-page buffer and the 3498-page one
// beside it no longer shared an arena, and the fifth arena's carve ran a
// collection the convert on the exact sizes never reached
// (measure/collector-epic-52: 4 arenas against 2, 8 cycles against 7). The
// drift case pays one carve: its first period is exact, the second rounds
// and carves, the third on finds the second's span. And the rounding never
// costs an arena: a rounded size that no pooled span and no arena tail
// serves falls back to the exact size before an arena is carved
// (vgc_span_alloc_floor).
const vgc_large_round_min = 256

// vgc_large_round_up is the rounding itself, with no regard to what was asked
// for before.
// cx-home/v#58: frame arenas. A request of a quarter arena or more
// (vgc_frame_pages: 2,048 pages of 8 KB, 16 MB) is a frame request, placed in
// an arena that holds frame requests only — its tail and its pooled runs serve
// nothing smaller — and a smaller request never takes a frame arena's tail or
// run (vgc_arena_pick, vgc_pool_at, the oversized list). Before, a frame's
// arena handed its tail to the small spans after the frame and its pooled
// run was split by the medium requests between the periods, so the free pages
// sat in every arena in runs under a frame's length — the batch writer at
// 1.5M rows carved 7–10 arenas for its 2,957–6,144-page frames with 170–215
// MB pooled in runs of at most 2,082–5,104 pages (measure/collector-epic-73,
// run G-1's cycle 220: three carves in one cycle), and committed bytes
// climbed to 2–3x the marked max. In an arena of frames only a frame's run
// merges back whole as its neighbours die, and the next period's frame takes
// it in place. The rule holds at the arena ceiling too, where an arena of
// the other kind with room is the last resort before a failed carve, as an
// owned arena is (vgc_arena_pick).
// (vgc_arena_size / vgc_page_size / 4, written from vgc_arena_mb so the
// compiler computes it: a usize quotient was a _vinit statement, 0 while
// builtin's consts allocated.)
const vgc_frame_pages = u32(vgc_arena_mb * 1024 * 1024 / vgc_page_size / 4)

@[inline]
fn vgc_frame_request(npages u32) bool {
	return npages >= vgc_frame_pages
}

// The arena kinds (VGC_Arena.kind; cx-home/v#58). A request's kind is its
// size's: under the rounding's floor (vgc_large_round_min, 256 pages) a
// SMALL request — the size classes' spans, the stash-sized refills, the
// buffers under 2 MB — served by small arenas alone; a quarter arena or more
// whose size recurs a FRAME request (vgc_frame_request, vgc_large_size_recurs);
// the rest PLAIN. Before the small kind (decision 98 (a)) the small spans
// were placed in the plain tails after the large buffers and, the tails
// spent, split off the pooled large runs as the best fit, so the batch
// writer's free pages were cut into pieces no buffer fits: at cycle 319 of
// measure/collector-epic-81's run 1, 640 MB committed for 162 MB live with
// 424 MB free in pieces (5,864 small splits off large runs, 5,402 off kept
// tails), and two defragmenting collections merged 48 KB and 8 KB of 297 MB.
// Kept to their own arenas, the small spans lie between no large runs, and a
// large arena's free pages merge back whole as its buffers die.
const vgc_kind_plain = u8(0)
const vgc_kind_frames = u8(1)
const vgc_kind_small = u8(2)

@[inline]
fn vgc_request_kind(npages u32) u8 {
	if npages < u32(vgc_large_round_min) {
		return vgc_kind_small
	}
	if vgc_frame_request(npages) && vgc_large_size_recurs(npages) {
		return vgc_kind_frames
	}
	return vgc_kind_plain
}

// vgc_frames_begun: the frame arenas begin at the first recurring frame size
// (cx-home/v#58). A frame asked for once — a JSON document's buffer (the
// 300,000-record convert's 2,326-page document read 4 arenas against 2 with
// the kinds from the first frame on: the buffer carved its own arena, and
// the buffers after it a plain one; measure/collector-epic-76), a batch
// writer's first request of each size — is placed plain, and the kinds
// begin once a size of a quarter arena or more is asked for again
// (vgc_large_demand_note): a frame arena exists for the frames that come
// back. Until then the heap is one world, and a frame's tail serves the
// buffers after it as before the kinds.
__global vgc_frames_begun = u32(0)

@[inline]
fn vgc_frames_on() bool {
	return unsafe { C.vgc_atomic_load_u32(&vgc_frames_begun) != 0 }
}

// vgc_frames_probe reports to a test whether the frame arenas have begun.
pub fn vgc_frames_probe() bool {
	return vgc_frames_on()
}

// vgc_span_kind answers the kind of the arena the span lies in (plain
// outside the arenas: never the case for a pooled span).
fn vgc_span_kind(s &VGC_Span) u8 {
	i := vgc_arena_of(s.base)
	if i < 0 {
		return vgc_kind_plain
	}
	return unsafe { vgc_heap.arenas[i].kind }
}

// vgc_pool_kind_steps counts the spans vgc_pool_first_of_kind has looked at
// (under free_spans_lock, as every caller holds it); read by vgc_pool_kind_selftest.
__global vgc_pool_kind_steps = u64(0)

// vgc_pool_first_of_kind answers the first span of the pool list at head
// whose arena is of the kind (vgc_kind_plain, vgc_kind_frames, vgc_kind_small).
fn vgc_pool_first_of_kind(head &VGC_Span, kind u8) &VGC_Span {
	mut s := unsafe { head }
	for s != unsafe { nil } {
		vgc_pool_kind_steps++
		if vgc_span_kind(s) == kind {
			return s
		}
		s = s.next
	}
	return unsafe { nil }
}

// vgc_pool_at answers a pooled span of n pages of the arena kind, hot first
// (no recommit), then cold; nil when the lists hold none of that kind.
fn vgc_pool_at(n u32, kind u8) &VGC_Span {
	mut s := &VGC_Span(unsafe { nil })
	if kind > vgc_kind_small || n > u32(vgc_max_pooled_pages) {
		return s
	}
	// cx-home/v#108: the head of the kind's own list — no span of another kind
	// is looked at (cx-platform-store#55 skipped only lists holding none)
	s = unsafe { &VGC_Span(vgc_pool_kind_head[vgc_pool_kind_row(kind, false) * 8193 + int(n)]) }
	if s == unsafe { nil } {
		s = unsafe { &VGC_Span(vgc_pool_kind_head[vgc_pool_kind_row(kind, true) * 8193 + int(n)]) }
	}
	if s != unsafe { nil } {
		vgc_pool_kind_steps++
	}
	return s
}

// vgc_arena_probe reports the arena holding p to a test: its index and
// whether it is a frame arena; -1 and false outside the arenas.
pub fn vgc_arena_probe(p voidptr) (int, bool) {
	i := vgc_arena_of(usize(p))
	if i < 0 {
		return -1, false
	}
	return i, unsafe { vgc_heap.arenas[i].kind == vgc_kind_frames }
}

// vgc_arena_kind_probe reports the arena holding p to a test: its index and
// its kind (0 plain, 1 frames, 2 small); -1 and 0 outside the arenas.
pub fn vgc_arena_kind_probe(p voidptr) (int, int) {
	i := vgc_arena_of(usize(p))
	if i < 0 {
		return -1, 0
	}
	return i, int(unsafe { vgc_heap.arenas[i].kind })
}

// vgc_arena_tail_probe reports arena i's tail to a test, in pages (0 for an
// index past the arenas).
pub fn vgc_arena_tail_probe(i int) u32 {
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	if i < 0 || i >= nar {
		return 0
	}
	a := unsafe { &vgc_heap.arenas[i] }
	if a.used >= a.size {
		return 0
	}
	return u32((a.size - a.used) / vgc_page_size)
}

// vgc_arena_base_probe reports arena i's base address to a test (0 for an
// index past the arenas): cx-home/cx-core-code#282's cards index absolute
// addresses >> vgc_page_shift, so every base must be a multiple of vgc_page_size.
pub fn vgc_arena_base_probe(i int) usize {
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	if i < 0 || i >= nar {
		return 0
	}
	return unsafe { vgc_heap.arenas[i].base }
}

fn vgc_large_round_up(npages u32) u32 {
	if npages < u32(vgc_large_round_min) || npages > u32(vgc_max_pooled_pages) {
		return npages
	}
	mut p := u32(1)
	for p << 1 <= npages {
		p <<= 1
	}
	g := p >> 4
	r := (npages + g - 1) / g * g
	if r > u32(vgc_max_pooled_pages) {
		return npages
	}
	return r
}

// vgc_large_round notes the exact request and answers its rounded size when
// another size of its granule block was asked for before, else the request.
// A frame request (vgc_frame_pages) rounds from its first request: a frame's
// size drifts every period, so its first period's span, carved exact, served
// the second period's rounded request by 50–191 pages short and every frame
// carved twice — 4,814 then 4,864 pages, 5,953 then 6,144 (cx-home/v#58,
// measure/collector-epic-76, the carve lines); rounded from the first, the
// first period's span is the size the later periods ask for. The slack is
// under a sixteenth of the frame, untouched, and the exact size stays the
// floor a tail serves before an arena is carved (vgc_span_alloc_floor).
fn vgc_large_round(npages u32) u32 {
	r := vgc_large_round_up(npages)
	if r == npages {
		return npages
	}
	mut p := u32(1)
	for p << 1 <= npages {
		p <<= 1
	}
	g := p >> 4
	lo := r - g // the block is (r - g, r]
	seen := vgc_large_bits_between(&vgc_large_seen_bits[0], lo, npages - 1)
		|| vgc_large_bits_between(&vgc_large_seen_bits[0], npages, r)
	unsafe {
		_ = C.vgc_atomic_fetch_or_u8(&vgc_large_seen_bits[npages >> 3], u8(1) << u8(npages & 7))
	}
	if seen || vgc_frame_request(npages) {
		return r
	}
	return npages
}

// vgc_oversized_round rounds a request larger than one arena up to a sixteenth
// of its power of two (vgc_large_round_up's granule; 4 MB between 64 and 128
// MB), from its first request: an oversized request takes an arena of its own,
// and the pool serves the freed span again only to a request no larger than it,
// so unrounded, a buffer rebuilt a few pages larger each time carved a new
// arena at every size and filled the arena table far below the heap's limit
// (cx-private#2036 kind5e: 'arenas 249/249, heap_live 1029 MB, soft limit 2048
// MB' on a 74,100,150-byte request). The slack is under a sixteenth, past the
// object and never touched; the exact size stays the floor the pool and the
// tails serve before an arena is carved (vgc_span_alloc_floor).
// vgc_oversized_growth_arena_test.v.
fn vgc_oversized_round(npages u32) u32 {
	mut p := u32(1)
	for p << 1 <= npages {
		p <<= 1
	}
	g := p >> 4
	r := (npages + g - 1) / g * g
	if r < npages {
		return npages
	}
	return r
}

// vgc_large_round_probe reports vgc_large_round_up (the rounding itself) to a
// test.
pub fn vgc_large_round_probe(npages u32) u32 {
	return vgc_large_round_up(npages)
}

// vgc_large_size_recurs answers whether a large object of npages was asked
// for more than once: by its exact size (vgc_large_demand), or by its size
// as the top of a granule block asked for more than once (cx-home/v#58: a
// drifting frame rounded to its block's top, 4760 -> 4864 pages, is asked for
// once by that size — the exact sizes are the ones seen — while its block is
// asked for every period; read by the exact count alone its pooled run was
// not large_born, and the first request under the split cap broke it:
// vgc_frame_block_kept_whole_test.v). A size inside the block that is not its
// top cannot serve the block's rounded requests, so it recurs by its exact
// count alone.
fn vgc_large_size_recurs(npages u32) bool {
	if unsafe { C.vgc_atomic_load_u32(&vgc_large_demand[vgc_large_demand_idx(npages)]) >= 2 } {
		return true
	}
	if npages > u32(vgc_max_pooled_pages) || vgc_large_round_up(npages) != npages {
		return false
	}
	return unsafe { (vgc_large_block_bits[npages >> 3] >> u8(npages & 7)) & 1 != 0 }
}

fn vgc_pool_split_cap(npages u32) u32 {
	c := npages * 2
	if c < u32(vgc_pool_merge_min) {
		return u32(vgc_pool_merge_min)
	}
	return c
}

// vgc_pool_keeps_whole answers whether the pooled span cand of n pages is
// kept whole from a request of npages: passed over for the next pooled size
// up (vgc_pool_best_fit), then the arena tail while one serves the request
// (cap != 0), and with no tail (cap 0) split only once nothing else fits,
// before a new arena is carved. A large object's span is kept past the cap
// while a tail serves, and one whose own size recurs (vgc_large_size_recurs:
// a whole frame, or a remainder of a frame's size — a merged run's size does
// not recur) is kept from every request but a near-exact fit, within the
// merge floor of its size: the cap alone let a request over half the span
// split it — the writer's 21 MB request took its 38 MB frame's span while a
// tail served it, the next period's 38 MB request carved an arena, and the
// writer at 1.5M rows read 8 -> 10 arenas on the second cut
// (measure/bin/collector-epic/bench58.out, the G row;
// vgc_writer_shape_reuse_test.v); and with the tails spent, the smaller
// requests split the frames first — the best fit is the smallest span —
// while larger runs sat pooled, 196 MB at the third cut's sixth carve (the H
// row, 9 arenas; vgc_kept_frame_passed_over_test.v).
fn vgc_pool_keeps_whole(cand &VGC_Span, n u32, npages u32, cap u32) bool {
	if !cand.large_born {
		return false
	}
	if cap != 0 && n > cap {
		return true
	}
	// the span's own size recurs (s = n), or a recurring size the request
	// would break still fits the run (a merged run: cx-home/v#58) — a size
	// recurs exactly or through its granule block (the drifting frame)
	return n > npages + u32(vgc_pool_merge_min)
		&& vgc_large_recurs_between(npages + u32(vgc_pool_merge_min), n)
}

// vgc_get_free_span_any is the lookup with no split cap: the arena tails are
// spent, so a pooled span of any size is split rather than a new arena
// carved (cx-home/v#58).
fn vgc_get_free_span_any(npages u32, kind u8) (&VGC_Span, bool) {
	if npages == 0 {
		return unsafe { nil }, false
	}
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	span, cold := vgc_get_free_span_locked(npages, 0, kind)
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	return span, cold
}

// vgc_get_plain_kept_tail serves a SMALL request with nothing of its kind
// from a plain kept run's tail (cx-home/v#58): the smallest plain run kept
// whole for a recurring size whose remainder still holds every size it is
// kept for (vgc_pool_kept_tail, the small world's own rule), its tail split
// off under a fresh descriptor (vgc_span_split_tail: the run's base and its
// cold state stay, so the next period finds it). Nothing else of the plain
// pool is split for a small request — the best fit off a large run cut the
// writer's free pages into pieces no buffer fits (da91821df6). nil when no
// kept run has a tail to give: the caller takes a plain arena's tail, then
// carves.
fn vgc_get_plain_kept_tail(npages u32) (&VGC_Span, bool) {
	if npages == 0 {
		return unsafe { nil }, false
	}
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	mut host := vgc_pool_kept_tail(npages, vgc_kind_plain)
	if host == unsafe { nil } {
		C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
		return unsafe { nil }, false
	}
	cold := host.decommitted
	if vgc_gctrace >= 3 {
		C.vgc_gctrace_split(u64(vgc_heap.gc_cycle), u64(npages), u64(host.npages), 0, 4)
	}
	vgc_pool_unlink(mut host)
	mut tail := vgc_span_split_tail(mut host, npages)
	if tail == unsafe { nil } {
		C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
		return unsafe { nil }, false // no descriptor: the run is back whole; carve
	}
	vgc_span_pop_finish(mut tail)
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	return tail, cold
}

// The pool lookup proper, under free_spans_lock (cx-private#1910: shared by the
// locked path above and the stash refill below). Only spans of the request's
// arena kind are answered (frames; cx-home/v#58).
fn vgc_get_free_span_locked(npages u32, cap u32, kind u8) (&VGC_Span, bool) {
	mut kept := &VGC_Span(unsafe { nil })
	if npages <= u32(vgc_max_pooled_pages) {
		// Exact fit, hot first (no recommit), then cold.
		mut span := vgc_pool_at(npages, kind)
		if span != unsafe { nil } {
			// in_use stays FALSE: it is set true only once the span is fully
			// (re)initialized (vgc_span_init / vgc_alloc_large). While in_use is
			// false the collector's clear-mark / count-marked / sweep loops skip
			// the span, so a mutator suspended mid-init can't have its half-built
			// span touched. See the in_use invariant in vgc_span_init.
			cold := span.decommitted
			vgc_pool_unlink(mut span)
			vgc_span_pop_finish(mut span)
			return span, cold
		}
		// Best fit: the smallest pooled span that covers the request, split down.
		// Hot preferred at equal size; cold is still far cheaper than carving.
		// cx-private#1910: the summary bits name the list; the walk over 8192
		// heads is gone.
		// A span kept whole for its own size (vgc_pool_keeps_whole) is passed
		// over for the next size up; with no tail left it is split only once
		// neither the pool nor the oversized list holds another span that fits.
		mut cand := &VGC_Span(unsafe { nil })
		cand, kept = vgc_pool_best_fit(npages, cap, kind)
		if cand != unsafe { nil } {
			cold := cand.decommitted
			if vgc_gctrace >= 3 {
				C.vgc_gctrace_split(u64(vgc_heap.gc_cycle), u64(npages), u64(cand.npages),
					u64(cap), 0)
			}
			vgc_pool_unlink(mut cand)
			vgc_span_split(mut cand, npages)
			vgc_span_pop_finish(mut cand)
			return cand, cold
		}
	}
	// Oversized list: first fit, split the tail back into circulation.
	mut o := vgc_pool_over_fit(npages, cap, kind)
	if o != unsafe { nil } {
		cold := o.decommitted
		if vgc_gctrace >= 3 {
			C.vgc_gctrace_split(u64(vgc_heap.gc_cycle), u64(npages), u64(o.npages), u64(cap), 1)
		}
		vgc_pool_unlink(mut o)
		vgc_span_split(mut o, npages)
		vgc_span_pop_finish(mut o)
		return o, cold
	}
	// No tail and nothing else fits: the kept span is split before a new
	// arena is carved (cx-home/v#58) — unless the request is small beside it
	// (vgc_pool_small_leaves_whole): then the carve serves it, and the new
	// arena's tail the small requests after it, while the run stays whole for
	// its next period. Split, the run served one small request and the next
	// period's frame carved an arena anyway (measure/collector-epic-71, the
	// carve lines: 6144-page frames carved beside 5,968–5,984-page cold runs,
	// a 6144-page run less a 160–176-page piece, three times in one run).
	// A small request takes a kept run's TAIL instead of a new arena when the
	// run's remainder still holds every recurring size it is kept for
	// (vgc_pool_kept_tail): a page off a 5,956-page run leaves 5,955 for the
	// 5,953-page frame. Left whole, the carve served it and 1- and 20-page
	// requests carved five of a writer run's twelve arenas beside 5,956–8,192-
	// page cold runs (measure/collector-epic-72, run G-3's carve lines).
	if kept != unsafe { nil } && vgc_pool_small_leaves_whole(kept, npages) {
		mut host := vgc_pool_kept_tail(npages, kind)
		if host == unsafe { nil } {
			return unsafe { nil }, false
		}
		cold := host.decommitted
		if vgc_gctrace >= 3 {
			C.vgc_gctrace_split(u64(vgc_heap.gc_cycle), u64(npages), u64(host.npages), u64(cap), 3)
		}
		vgc_pool_unlink(mut host)
		mut tail := vgc_span_split_tail(mut host, npages)
		if tail == unsafe { nil } {
			return unsafe { nil }, false // no descriptor: the run is back whole; carve
		}
		vgc_span_pop_finish(mut tail)
		return tail, cold
	}
	if kept != unsafe { nil } {
		cold := kept.decommitted
		if vgc_gctrace >= 3 {
			C.vgc_gctrace_split(u64(vgc_heap.gc_cycle), u64(npages), u64(kept.npages), u64(cap), 0)
		}
		vgc_pool_unlink(mut kept)
		vgc_span_split(mut kept, npages)
		vgc_span_pop_finish(mut kept)
		return kept, cold
	}
	return unsafe { nil }, false
}

// vgc_pool_over_fit answers the first span of the oversized list of the kind
// that serves a request of npages under cap, or nil (walked only while the list
// holds a span of the kind, cx-platform-store#55; each span looked at counts in
// vgc_pool_kind_steps). Under free_spans_lock.
fn vgc_pool_over_fit(npages u32, cap u32, kind u8) &VGC_Span {
	if kind <= vgc_kind_small {
		// cx-home/v#108: the kind's own spans only
		mut k := unsafe { &VGC_Span(vgc_pool_over_head[kind]) }
		for k != unsafe { nil } {
			vgc_pool_kind_steps++
			if k.npages >= npages && (cap == 0 || k.npages <= cap || !k.large_born) {
				return k
			}
			k = k.knext
		}
		return unsafe { nil }
	}
	mut o := vgc_heap.free_oversized
	for o != unsafe { nil } {
		vgc_pool_kind_steps++
		if o.npages >= npages && (cap == 0 || o.npages <= cap || !o.large_born)
			&& vgc_span_kind(o) == kind {
			return o
		}
		o = o.next
	}
	return unsafe { nil }
}

// vgc_pool_small_leaves_whole says whether a request leaves a kept run (a
// pooled run holding a recurring size, vgc_pool_keeps_whole) whole when no
// tail and nothing else serves it: a request of an eighth of the run or
// less does — it takes the tail of a kept run with room past its recurring
// sizes (vgc_pool_kept_tail), else the arena carved for it serves the small
// requests after it from its tail, so the run is there for its next period;
// a larger request splits the run as before (a carve for it would hold
// little tail).
@[inline]
fn vgc_pool_small_leaves_whole(kept &VGC_Span, npages u32) bool {
	return npages * 8 <= kept.npages
}

// vgc_pool_kept_tail answers the smallest kept run (vgc_pool_keeps_whole,
// no tail: cap 0) whose tail serves a small request of npages
// (vgc_pool_small_leaves_whole) and whose remainder still holds every
// recurring size the run is kept for — no size between the remainder and
// the run's length recurs (vgc_large_recurs_between) — or nil when every
// kept run would be broken by the request: then the caller carves. A kept
// run exactly its recurring size is passed over for the next one up with
// room (a merged run, or a frame beside a freed buffer), so one run's
// slack is spent before a new arena is.
fn vgc_pool_kept_tail(npages u32, kind u8) &VGC_Span {
	mut n := vgc_pool_first_at_least_kind(npages + 1, kind)
	for n != 0 && n <= u32(vgc_max_pooled_pages) {
		cand := vgc_pool_at(n, kind)
		if cand != unsafe { nil } && vgc_pool_keeps_whole(cand, n, npages, 0)
			&& vgc_pool_small_leaves_whole(cand, npages) && !vgc_large_recurs_between(n - npages, n) {
			return cand
		}
		n = vgc_pool_first_at_least_kind(n + 1, kind)
	}
	return unsafe { nil }
}

// vgc_pool_best_fit answers the smallest pooled span past npages that a
// request of npages may split, walking the sizes up past the spans kept
// whole (vgc_pool_keeps_whole), and the first kept span met when no tail
// serves the request (cap 0): the caller splits it only once the oversized
// list holds nothing either. While a tail serves the request a kept span is
// never answered: the tail first.
fn vgc_pool_best_fit(npages u32, cap u32, kind u8) (&VGC_Span, &VGC_Span) {
	mut kept := &VGC_Span(unsafe { nil })
	mut n := vgc_pool_first_at_least_kind(npages + 1, kind)
	for n != 0 && n <= u32(vgc_max_pooled_pages) {
		mut cand := vgc_pool_at(n, kind)
		if cand != unsafe { nil } {
			if !vgc_pool_keeps_whole(cand, n, npages, cap) {
				return cand, kept
			}
			if cap == 0 && kept == unsafe { nil } {
				kept = cand
			}
		}
		n = vgc_pool_first_at_least_kind(n + 1, kind)
	}
	return unsafe { nil }, kept
}

// vgc_get_free_span_cached is the mutator's pool lookup (cx-private#1910): a
// registered thread's small request is served from its own stash without a
// lock; an empty stash refills from the exact-fit HOT list with ONE lock take
// for up to vgc_tpool_batch spans (cold spans and splits stay on the locked
// path: a recommit or a split is work the stash should not hide). Anything
// else — an unregistered thread, a request past the stash's range — is the
// locked path as before. The spans' state is documented at VGC_Cache.tpool.
fn vgc_get_free_span_cached(cache_idx int, npages u32, kind u8) (&VGC_Span, bool) {
	if cache_idx < 0 || cache_idx >= vgc_heap.ncaches || npages == 0
		|| npages > u32(vgc_tpool_max_pages) {
		return vgc_get_free_span(npages, kind)
	}
	mut c := unsafe { vgc_cache(cache_idx) }
	c.pool_refills++
	mut s := unsafe { c.tpool[npages] }
	if s != unsafe { nil } {
		unsafe {
			c.tpool[npages] = s.next
			s.next = nil
		}
		c.tpool_n--
		// a cold span's recommit (a syscall) happens here, outside the lock
		cold := s.decommitted
		vgc_pool_unlink_finish(mut s)
		return s, cold
	}
	c.pool_lock_takes++
	C.vgc_atomic_add_u64(&vgc_large_lock_n[9], 1)
	mut idle9 := u32(0)
	if !C.vgc_atomic_cas_u32(&vgc_heap.free_spans_lock, &idle9, 1) {
		C.vgc_atomic_add_u64(&vgc_large_lock_n[10], 1)
		C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	}
	// Exact fit, hot first then cold, up to the batch; the recommits of cold
	// spans are left to the pops above (the trim files a pooled span cold after
	// two cycles — at a server's 40 cycles/s that is most of the pool, and each
	// recommit sat inside this critical section before).
	// A stash-sized request is a small one: small arenas' spans only
	// (cx-home/v#58, decision 98 (a)).
	mut first := vgc_pool_at(npages, vgc_kind_small)
	if first != unsafe { nil } {
		cold := first.decommitted
		vgc_pool_unlink(mut first)
		want := vgc_tpool_batch(npages, c.alloc_flushed + c.alloc_delta) - 1
		mut got := 0
		for got < want {
			mut more := vgc_pool_at(npages, vgc_kind_small)
			if more == unsafe { nil } {
				break
			}
			vgc_pool_unlink(mut more)
			unsafe {
				more.next = c.tpool[npages]
				c.tpool[npages] = more
			}
			c.tpool_n++
			got++
		}
		C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
		vgc_pool_unlink_finish(mut first)
		return first, cold
	}
	cap := vgc_pool_split_cap(npages)
	span, cold := vgc_get_free_span_locked(npages, cap, vgc_kind_small)
	// cx-home/v#40: no exact-fit span pooled — the pool holds larger runs (the
	// sweep's defrag merges adjacent free spans), so the take above split one.
	// Split the batch's other pieces off pooled runs too, under this one lock
	// take, into the stash: without them every refill of this size split again
	// and took the lock (FreeBSD CI at 4 jobs: 3,226 of 5,571 takes found no
	// exact fit, 12 a short batch, 12 a stash the stop had drained). Only
	// pooled runs are split; nothing is carved for the stash.
	if span != unsafe { nil } {
		want := vgc_tpool_batch(npages, c.alloc_flushed + c.alloc_delta) - 1
		mut got := 0
		for got < want {
			mut cand, _ := vgc_pool_best_fit(npages, cap, vgc_kind_small)
			if cand == unsafe { nil } {
				break
			}
			if vgc_gctrace >= 3 {
				C.vgc_gctrace_split(u64(vgc_heap.gc_cycle), u64(npages), u64(cand.npages),
					u64(cap), 2)
			}
			vgc_pool_unlink(mut cand)
			vgc_span_split(mut cand, npages)
			unsafe {
				cand.next = c.tpool[npages]
				c.tpool[npages] = cand
			}
			c.tpool_n++
			got++
		}
	}
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	return span, cold
}

// vgc_pool_unlink_finish recommits a cold span popped for use (the same work as
// vgc_span_pop_finish), off the lock: the span is this thread's alone.
@[inline]
fn vgc_pool_unlink_finish(mut span VGC_Span) {
	if span.decommitted {
		C.vgc_os_recommit(voidptr(span.base), usize(span.npages) * vgc_page_size)
		span.decommitted = false
	}
}

// vgc_tpool_drain_slot returns one slot's stash to the pool. Under
// free_spans_lock, and only when the owner cannot be inside its own pop: the
// owner itself (exit), or the collector with the owner parked or safe.
fn vgc_tpool_drain_slot(mut c VGC_Cache) {
	for n in 1 .. vgc_tpool_max_pages + 1 {
		for {
			mut s := unsafe { c.tpool[n] }
			if s == unsafe { nil } {
				break
			}
			unsafe {
				c.tpool[n] = s.next
				s.next = nil
			}
			vgc_pool_push(mut s)
		}
	}
	c.tpool_n = 0
}

// vgc_tpool_drain_stw runs under the stop with free_spans_lock held: every
// stash whose owner is this thread, self-parked at the poll (stopped==1 with
// this cycle's park_seq), inside a safe region (cov_safe) or gone (the slot
// unregistered) goes back to the pool, so the pool the trim, the defrag and
// the trace line see is the whole free set. A mach-suspended straggler
// (cov_susp) is skipped: it may be frozen between loading its stash head and
// popping it.
fn vgc_tpool_drain_stw(self_idx int) {
	seq := C.vgc_atomic_load_u32(&vgc_heap.gc_stop_seq)
	for i in 0 .. vgc_heap.ncaches {
		mut c := unsafe { vgc_cache(i) }
		if c.tpool_n == 0 {
			continue
		}
		parked := C.vgc_atomic_load_u32(&vgc_cache(i).stopped) != 0 && c.park_seq == seq
		if i == self_idx || !c.registered || parked || c.cov_safe {
			vgc_tpool_drain_slot(mut c)
		}
	}
}

// vgc_span_census answers the in-use spans by object size, ascending, as
// "size:full/partial/empty" (objects allocated == nelems / some / none) — the
// cx-home/v#51 evidence: which span a parallel-walk run holds that the serial
// run does not. A diagnostic read of the span table, for a quiet heap (no
// collection running); it allocates its answer.
pub fn vgc_span_census() string {
	mut sizes := []u32{}
	mut full := []int{}
	mut part := []int{}
	mut empty := []int{}
	for i in 0 .. vgc_heap.nspans {
		span := unsafe { vgc_heap.allspans[i] }
		if span == unsafe { nil } || !span.in_use {
			continue
		}
		mut k := sizes.index(span.elem_size)
		if k < 0 {
			sizes << span.elem_size
			full << 0
			part << 0
			empty << 0
			k = sizes.len - 1
		}
		if span.alloc_count == 0 {
			empty[k]++
		} else if span.alloc_count >= span.nelems {
			full[k]++
		} else {
			part[k]++
		}
	}
	mut order := []int{len: sizes.len, init: index}
	for i in 1 .. order.len {
		mut j := i
		for j > 0 && sizes[order[j - 1]] > sizes[order[j]] {
			order[j - 1], order[j] = order[j], order[j - 1]
			j--
		}
	}
	mut out := []string{}
	for k in order {
		out << '${sizes[k]}:${full[k]}/${part[k]}/${empty[k]}'
	}
	return out.join(' ')
}

// vgc_pool_lock_takes answers (refills, lock takes) summed over every slot
// ever used — the cx-private#1910 evidence: the share of span refills that
// took free_spans_lock. Racy reads of slow-path counters; exact enough.
@[markused]
pub fn vgc_pool_refill_stats() (u64, u64) {
	mut refills := u64(0)
	mut takes := u64(0)
	for i in 0 .. vgc_heap.ncaches {
		c := unsafe { vgc_cache(i) }
		refills += c.pool_refills
		takes += c.pool_lock_takes
	}
	return refills, takes
}

// vgc_span_pop_finish restores a just-popped span's data pages if a pool trim
// decommitted them while it sat cold (cx #360). MADV_DONTNEED'd (or, on
// Windows, MEM_DECOMMIT'd) pages must be recommitted before the span is handed
// out; committed spans pay one branch.
fn vgc_span_pop_finish(mut span VGC_Span) {
	if span.decommitted {
		C.vgc_os_recommit(voidptr(span.base), usize(span.npages) * vgc_page_size)
		span.decommitted = false
	}
}

// ── cx #360 POOL TRIM: aged, budgeted decommit of cold pooled spans ─────────
// Runs once per cycle at the end of vgc_do_sweep (STW; free_spans_lock is held
// across the cycle by the collector, so the lists and counters are exclusive).
// A span must have sat pooled for >= vgc_pool_trim_age FULL cycles before its
// data pages are returned to the OS — the working set a workload re-pops every
// cycle never qualifies, which is what keeps the historical per-pool madvise
// churn (~190 s sys on g_churn; see vgc_put_free_span) from coming back. Each
// span decommits AT MOST ONCE per pool residence (the decommitted flag), the
// per-cycle syscall count is capped, and the examine budget bounds the STW walk
// cost with a resume cursor for fairness across sizes. Pool lists are LIFO
// (push/pop at head, reuse stays cache-warm), so a chain's tail is its oldest
// end; a long HOT chain can hide its aged tail from the examine budget for a
// while — the trim converges on it as demand dips, and the budget guarantees
// the cost stays flat meanwhile. RSS therefore tracks the recent working set
// instead of the all-time high-water.
const vgc_pool_trim_age = u32(2)
const vgc_pool_trim_max_decommits = 128
const vgc_pool_trim_max_examined = 2048

fn vgc_pool_trim() {
	if vgc_heap.pool_bytes == 0 {
		return
	}
	cyc := u32(vgc_heap.gc_cycle)
	mut decommits := 0
	mut examined := 0
	// Oversized spans first: multi-MB each, the highest RSS return per syscall.
	// (Short list by construction — one span per oversized arena — so an age-
	// unordered head walk is fine here.)
	// cx-private#2052 (k-nucleotide): past the goal (committed span pages over
	// next_gc, vgc_committed_above_goal) an idle oversized span goes at once,
	// with no age gate — the carve-side compensation (bf2adb3926) only runs
	// when a later carve comes, and after a program's last collection none
	// may: k-nucleotide's 119 MB dropped buffer stayed resident to exit.
	over_goal := vgc_committed_above_goal()
	mut o := vgc_heap.free_oversized
	for o != unsafe { nil } && decommits < vgc_pool_trim_max_decommits
		&& examined < vgc_pool_trim_max_examined {
		examined++
		nxt := o.next // capture: a decommit re-pushes o at the list head
		if !o.decommitted && (over_goal || cyc - o.pool_gen >= vgc_pool_trim_age) {
			vgc_pool_trim_decommit(mut o)
			decommits++
		}
		o = unsafe { nxt }
	}
	// Sized lists, high npages -> low (larger spans return more per syscall).
	// Walk each HOT chain from its TAIL: LIFO push/pop means age grows toward
	// the tail, so the first insufficiently-aged span ends the chain's walk
	// (decommitted spans live on the segregated cold lists and are never
	// re-visited). The examine budget only pays for actual decommits plus one
	// young-blocker probe per chain, never for a hot chain's young majority.
	for idx := vgc_max_pooled_pages; idx >= 1; idx-- {
		if decommits >= vgc_pool_trim_max_decommits || examined >= vgc_pool_trim_max_examined {
			break
		}
		mut s := vgc_heap.free_spans_tail[idx]
		for s != unsafe { nil } && decommits < vgc_pool_trim_max_decommits
			&& examined < vgc_pool_trim_max_examined {
			examined++
			if cyc - s.pool_gen >= vgc_pool_trim_age {
				prv := s.prev
				vgc_pool_trim_decommit(mut s)
				decommits++
				s = unsafe { prv }
				continue
			}
			// Committed and young: stop here. Push order makes everything toward
			// the head younger still — except split remainders, which re-enter at
			// the head with their INHERITED (older) gen; those are found once this
			// blocker itself ages past vgc_pool_trim_age (<= 2 cycles), so the
			// walk converges without paying for the young majority.
			break
		}
	}
}

// vgc_pool_trim_all is the explicit-collect variant of vgc_pool_trim: no age
// gate, no decommit or examine budget — every committed pooled span (sized and
// oversized) is returned to the OS in one pass. Only the sweep of a cycle
// forced by an explicit gc_collect() runs it (vgc_eager_trim_pending), so the
// per-pool decommit churn that vgc_put_free_span retired (~190 s sys on
// g_churn) cannot come back through this path: the caller asked for memory
// back NOW, and pays the recommit faults if allocation resumes. Same locking
// contract as vgc_pool_trim (STW sweep, central locks held).
fn vgc_pool_trim_all() {
	if vgc_heap.pool_bytes == 0 {
		return
	}
	mut o := vgc_heap.free_oversized
	for o != unsafe { nil } {
		nxt := o.next // capture: a decommit re-pushes o at the list head
		if !o.decommitted {
			vgc_pool_trim_decommit(mut o)
		}
		o = unsafe { nxt }
	}
	for idx := vgc_max_pooled_pages; idx >= 1; idx-- {
		// Hot chains hold only committed spans (decommitted ones live on the
		// segregated cold lists), so every node gets decommitted; each one is
		// unlinked and re-pushed cold, leaving the captured next intact.
		mut s := vgc_heap.free_spans[idx]
		for s != unsafe { nil } {
			nxt := s.next
			vgc_pool_trim_decommit(mut s)
			s = unsafe { nxt }
		}
	}
}

// vgc_pool_trim_decommit returns one pooled span's data pages to the OS and
// moves it hot -> cold: unlink while still flagged committed (hot list,
// pool_bytes), flip the flag, re-push (cold list, pool_trimmed_bytes). The
// pool_gen restamp on the cold push is irrelevant — cold spans never age.
fn vgc_pool_trim_decommit(mut span VGC_Span) {
	vgc_pool_unlink(mut span)
	vgc_pool_decommit_pages(span.base, usize(span.npages) * vgc_page_size)
	span.decommitted = true
	vgc_pool_push(mut span)
}

// vgc_pool_decommit_pages returns the pooled range [base, base + size) to the
// OS, widened to whole hardware pages where the vgc pages it would share a
// hardware page with are themselves pooled (cx-private#1886). vgc_os_decommit
// returns only the hardware-aligned INNER range — a neighbour sharing the page
// may be live (cx #360's collateral corruption) — so on a 16 KB-page host a lone
// 8 KB span, or a 16 KB run at an odd page, returned nothing while the trim
// flagged it cold and counted it in trimmed=: pi-digits 3000 read trimmed=7.7 MB
// with 10.5 MB of its arena resident for a 2.5 MB in-use + 2.3 MB hot pool, the
// committed-above-goal compensation (vgc_committed_above_goal) subtracting the
// unreturned pages as cold. A cold pooled neighbour holds no object, no
// mutator can reach it (popping it takes free_spans_lock, which every caller
// holds) and its pop already runs vgc_os_recommit, so its share of the hardware
// page goes too and reads back zero-filled, as a fresh carve does; a pair of
// lone spans is returned when the second of them is trimmed. A HOT neighbour is
// never widened into: it pops without a recommit, which VGC_TRIM_PROTECT (and
// Windows' MEM_DECOMMIT) would fault. Only where the hardware page is larger
// than a vgc page.
fn vgc_pool_decommit_pages(base usize, size usize) {
	mut lo := base
	mut hi := base + size
	$if !windows {
		pg := usize(C.vgc_os_page())
		if pg > vgc_page_size {
			alo := lo & ~(pg - 1)
			ahi := (hi + pg - 1) & ~(pg - 1)
			if alo < lo && vgc_pages_pooled(alo, lo) {
				lo = alo
			}
			if ahi > hi && vgc_pages_pooled(hi, ahi) {
				hi = ahi
			}
		}
	}
	C.vgc_os_decommit(voidptr(lo), hi - lo)
}

// vgc_pages_pooled: every vgc page of [lo, hi) lies in one carved arena and
// belongs to a pooled, not-in-use, decommitted (cold) span. Caller holds
// free_spans_lock.
fn vgc_pages_pooled(lo usize, hi usize) bool {
	arena_idx := vgc_arena_of(lo)
	if arena_idx < 0 {
		return false
	}
	a := unsafe { &vgc_heap.arenas[arena_idx] }
	if hi > a.base + usize(a.used) {
		return false
	}
	mut addr := lo
	for addr < hi {
		p := (addr - a.base) / vgc_page_size
		s := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[p]))))) }
		if s == unsafe { nil } || !s.pooled || s.in_use || !s.decommitted {
			return false
		}
		addr += vgc_page_size
	}
	return true
}

// ── RTMEM-1: retention on a monotone build-up (cx-home/v#6) ─────────────────
// The bar (cx-private 1226-a): peak RSS ÷ the live set ≤ 2.5 on a monotone
// build-up through interleaved transients — a parse, then an emit. The pacer
// lets the heap reach marked × (1 + GOGC/100) = 2× the live set before it
// collects, so 2× is the floor and 0.5 is what retention, fragmentation and
// the collector's own footprint may cost together. Measured on cx-private's
// 300k-record corpora (`--from=json --to=json`, `--from=xml --to=xml`) the
// pinned collector read 4.08× and 3.69× against that 2× floor, from three
// sources, each now closed without touching the pacer, the size classes or
// any program-visible semantics:
//
// 1. The acquisition stamp outlived the acquisition (vgc_span_release_
//    acquisition). Every span handed out during an epoch kept sweep_gen ==
//    gc_cycle and skipped the sweep that ended the epoch, so a whole epoch of
//    transients (≈1.0× the live set: 176 MB in 24k spans at the JSON
//    convert's last cycle) survived one extra cycle and the next epoch carved
//    beside it. INVARIANT kept: a span a mutator may be mid-claim in, or hold
//    between acquiring it and publishing a reference the collector scans, is
//    never swept — the stamp covers the acquisition window, the mcache slot
//    (vgc_protect_cached_spans) every moment after it, and the stamp is
//    released only after the slot store (a RELEASE store). A large-object
//    span has no slot and keeps the stamp: it is skipped by exactly the one
//    sweep after its acquisition, as before (a per-thread slot holding the
//    thread's last large span kept a dropped 60 MB buffer unswept until that
//    thread's next large allocation — the refutation read's case, now
//    test_a_dropped_large_buffer_is_reclaimed_by_the_next_collections).
//    COST: one atomic store per size-class span acquisition.
//
// 2. A large carve beside an idle pool (vgc_pool_compensate). A request of
//    >= vgc_pool_merge_min pages that no pooled span covers carves fresh
//    arena pages; after a transient-heavy epoch the pool is long address runs
//    of the 1–15-page size-class spans the transients emptied, committed and
//    idle while the emitter's growing output buffer carved 85 MB (JSON)
//    beside 113 MB of them. Such a carve now decommits as much committed
//    pool — no more than the carve, whole spans of address-adjacent runs, one
//    decommit per run, so the 8 KB spans a 16 KB hardware page cannot return
//    alone are returned with their neighbours. INVARIANT: a carve does not
//    grow the committed footprint while the hot pool holds an equal amount in
//    runs of at least one hardware page; every decommitted span stays pooled
//    (cold) and reusable exactly as a trimmed one. COST: the page maps are
//    walked ONCE per cycle in total, from a cursor every carve of the cycle
//    resumes (a walk restarting at page 0 on every carve cost 14.6 heaps per
//    cycle on a build-up of retained 136 KB buffers — 1.3–2.3× the wall time —
//    test_large_carves_walk_the_page_maps_once_per_cycle); one decommit per
//    run; a zero-fill fault per hardware page when the pool is reused.
//
// 3. Mark work buffers one hardware page each (vgc_workbuf_carve): 1175
//    buffers, 18.4 MB resident for 2.4 MB of queue. Now carved 64 to a chunk.
//
// After: 2.40× (JSON) and 2.37× (XML) on the same reads at fefd75a56; 2.49×
// and 2.49992× at 80051ebad, once the refutation read's fixes took back the
// per-thread large slot; 2.32× and 2.26× at 6a44b7173, with the grow gate
// (VGCG-1). The trace's `trimmed=` counts what (2) returned. (1) is the STW
// collector's alone: -d vgc_concurrent keeps the acquisition stamp beside the
// cache-resident stamp its mark-termination window now takes as well.

// The compensation walk's cursor: the arena and page the next carve of cycle
// vgc_compensate_cursor_cycle resumes from. Pooled runs are formed by the
// sweep (coalescing, frees); between two sweeps the pool only loses spans to
// pops and gains split remainders, which sit beside the span handed out — so
// a page the walk has passed holds no run it should still take this cycle,
// and the cursor restarts at arena 0 when a new cycle begins. Guarded by
// free_spans_lock.
__global vgc_compensate_cursor_cycle = u64(0xffffffffffffffff)
__global vgc_compensate_cursor_arena = int(0)
__global vgc_compensate_cursor_page = usize(0)
// Page-map slots the compensation walks have visited, cumulative — the cost the
// walk must keep proportional to the heap per cycle, not per carve (read by
// vgc_rtmem_compensation_stats). Guarded by free_spans_lock.
__global vgc_compensate_scanned = u64(0)

// The shortest run a compensation decommits: one 16 KB hardware page, the
// largest the supported hosts use; a shorter run returns nothing there.
const vgc_compensate_min_run = u64(2)

// cx-home/v#14 follow-up (the pool above the goal). A carve or a cold-run pop
// of FEWER than vgc_pool_merge_min pages was never compensated, so a program
// whose requests outgrow the pooled span sizes (pi-digits' growing big
// integers: each cycle asks for spans a little larger than the ones it freed)
// carved and recommitted beside a hot pool it could not use, up to twice its
// goal: carved 65 MB, hot pool 35-51 MB, goal 35 MB, peak RSS 76 MB at a 2 MB
// live set. Once the committed span pages (carved arena bytes less the cold,
// decommitted pool) exceed the pacer goal, the mutator cannot reach the
// surplus before the next collection, so every carve and cold pop of any
// size is compensated from the hot pool as a large one is. Below the goal
// (a heap growing toward it, the parallel rows' per-thread headroom) nothing
// changes and no syscall is paid. Racy reads: a pacing hint, not an invariant.
// VGC_POOL_GOAL_COMP=0 switches it off.
__global vgc_pool_goal_comp = true

fn vgc_committed_above_goal() bool {
	if !vgc_pool_goal_comp {
		return false
	}
	n := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	mut carved := u64(0)
	for i in 0 .. n {
		carved += u64(vgc_heap.arenas[i].used)
	}
	cold := vgc_heap.pool_trimmed_bytes
	if carved <= cold {
		return false
	}
	return carved - cold > C.vgc_atomic_load_u64(&vgc_heap.next_gc)
}

// vgc_pool_compensate decommits up to `nbytes` of committed pooled memory,
// whole spans of address-adjacent hot pooled runs (see the RTMEM-1 block
// above), walking the page maps from the cycle's cursor. Mutator context,
// called by vgc_span_alloc right after a carve of >= vgc_pool_merge_min
// pages, holding no allocator lock; it takes free_spans_lock, which every
// pool mutation holds and the collector holds across its cycle, so the pool
// is exclusive while it runs.
fn vgc_pool_compensate(nbytes u64) {
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	if vgc_heap.pool_bytes < vgc_compensate_min_run * u64(vgc_page_size) {
		C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
		return
	}
	pc0 := C.vgc_now_ns()
	mut runs := VGC_CompRuns{}
	if vgc_compensate_cursor_cycle != vgc_heap.gc_cycle {
		vgc_compensate_cursor_cycle = vgc_heap.gc_cycle
		vgc_compensate_cursor_arena = 0
		vgc_compensate_cursor_page = 0
	}
	mut done := u64(0)
	// cx-private#2052 (k-nucleotide): idle oversized spans first. A buffer over
	// the arena size that regrows a little larger each time (a hash table's
	// arrays) never fits the one it freed, and vgc_pool_compensate_arena skips
	// oversized arenas (one span, no runs), so each dropped one stayed resident
	// in free_oversized until vgc_pool_trim's age gate (2 full cycles) passed
	// while the next mapped a fresh arena beside it: 3.57x the last buffer on
	// vgc_oversized_regrow_test (the copy's floor ~2x). One decommit per span,
	// whole; it stays pooled (cold) and reusable as a trimmed one.
	mut o := vgc_heap.free_oversized
	for o != unsafe { nil } && done < nbytes {
		nxt := o.next // capture: a decommit re-pushes o at the list head
		if !o.decommitted {
			done += u64(o.npages) * u64(vgc_page_size)
			vgc_pool_trim_decommit(mut o)
		}
		o = unsafe { nxt }
	}
	for done < nbytes && vgc_compensate_cursor_arena < vgc_heap.narenas
		&& runs.n < vgc_comp_runs_max {
		took, next, finished := vgc_pool_compensate_arena(vgc_compensate_cursor_arena,
			vgc_compensate_cursor_page, nbytes - done, mut runs)
		done += took
		if finished {
			vgc_compensate_cursor_arena++
			vgc_compensate_cursor_page = 0
		} else {
			vgc_compensate_cursor_page = next
		}
	}
	C.vgc_atomic_add_u64(&vgc_large_lock_n[11], 1)
	C.vgc_atomic_add_u64(&vgc_large_lock_n[12], C.vgc_now_ns() - pc0)
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	if runs.n > 0 {
		vgc_pool_comp_finish(runs)
	}
}

// cx-home/v#100: the runs one vgc_pool_compensate detached from the pool under free_spans_lock,
// decommitted after it (vgc_pool_comp_finish). Each run decommit is an mmap(MAP_FIXED) of the
// run: made under the lock, ~950 of them a run held it 22-26 ms on 16 threads x 400 buffers of
// 100 KB-1 MB, and the threads behind them waited 870-1,600 ms in all — 40-55 % of their time,
// 93-96 % of the waits with no collection in flight (vgc_pool_compensate_unlocked_test).
struct VGC_CompRun {
mut:
	arena  int
	start  usize
	npages u64
}

struct VGC_CompRuns {
mut:
	r [8]VGC_CompRun
	n int
}

// at most this many runs a compensation: the walk stops with its cursor saved when the buffer is
// full, and the next carve's compensation resumes it
const vgc_comp_runs_max = 8

// VGC_POOL_COMP_UNLOCKED=0: the head (vgc_pool_compensate decommits each run holding the pool lock)
__global vgc_pool_comp_unlocked = u64(1)

// vgc_pool_detach_run takes the run [start, start + npages) of one arena — address-adjacent hot
// pooled spans — off the pool under free_spans_lock (cx-home/v#100). Each span is then in flight:
// not pooled, not in use, on no list and in neither pool_bytes nor pool_trimmed_bytes — the state
// a stashed span or one between vgc_get_free_span and vgc_span_init is in. The sweep, the trims,
// the coalescer and vgc_pages_pooled pass it over, and no mutator can pop it, so its pages can be
// returned without the lock; a collection between the detach and vgc_pool_comp_finish leaves it
// alone. Its page-map slots and descriptor are unchanged (only the pool changes a span's base and
// npages, and only for pooled spans).
fn vgc_pool_detach_run(arena_idx int, start usize, npages u64) {
	a := unsafe { &vgc_heap.arenas[arena_idx] }
	end := start + usize(npages)
	mut p := start
	for p < end {
		mut s := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[p]))))) }
		n := usize(s.npages)
		vgc_pool_unlink(mut s)
		p += n
	}
}

// vgc_pool_comp_finish returns the detached runs' pages to the OS holding no lock — the inner
// hardware-aligned range of each run, as vgc_os_decommit rounds it — then takes free_spans_lock
// once and files every span of them cold (flag, re-push), as vgc_pool_decommit_run does. A run
// end that shares a hardware page with a cold pooled neighbour is decommitted there, under the
// lock, as vgc_pool_decommit_pages widens it (cx-private#1886): the neighbour's state is read
// under the lock and its pop recommits.
fn vgc_pool_comp_finish(runs VGC_CompRuns) {
	for i in 0 .. runs.n {
		r := runs.r[i]
		a := unsafe { &vgc_heap.arenas[r.arena] }
		C.vgc_os_decommit(voidptr(a.base + r.start * vgc_page_size),
			usize(r.npages) * vgc_page_size)
		C.vgc_atomic_add_u64(&vgc_large_lock_n[14], 1)
	}
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	for i in 0 .. runs.n {
		r := runs.r[i]
		a := unsafe { &vgc_heap.arenas[r.arena] }
		lo := a.base + r.start * vgc_page_size
		hi := lo + usize(r.npages) * vgc_page_size
		$if !windows {
			pg := usize(C.vgc_os_page())
			if pg > vgc_page_size {
				alo := lo & ~(pg - 1)
				ahi := (hi + pg - 1) & ~(pg - 1)
				if alo < lo && alo + pg <= hi && vgc_pages_pooled(alo, lo) {
					C.vgc_os_decommit(voidptr(alo), pg)
					C.vgc_atomic_add_u64(&vgc_large_lock_n[15], 1)
				}
				if ahi > hi && ahi - pg >= lo && vgc_pages_pooled(hi, ahi) {
					C.vgc_os_decommit(voidptr(ahi - pg), pg)
					C.vgc_atomic_add_u64(&vgc_large_lock_n[15], 1)
				}
			}
		}
		end := r.start + usize(r.npages)
		mut p := r.start
		for p < end {
			mut s := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[p]))))) }
			n := usize(s.npages)
			s.decommitted = true
			vgc_pool_push(mut s)
			p += n
		}
	}
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
}

// vgc_pool_compensate_arena walks one arena's page map span by span from page
// `start` and decommits its hot pooled runs of >= vgc_compensate_min_run pages
// until `want` bytes are returned — a run is cut at the span that reaches
// `want`, the rest left for a later carve. It reports the bytes it took, the
// page to resume from and whether the arena is exhausted. Oversized
// single-object arenas are skipped (one span, no runs). Caller holds
// free_spans_lock: `pooled`, the hot/cold state and every pooled span's base
// and npages change only under it; an in-use span's base and npages never
// change, and pages past the arena's carved end have nil slots.
fn vgc_pool_compensate_arena(arena_idx int, start usize, want u64, mut runs VGC_CompRuns) (u64, usize, bool) {
	a := unsafe { &vgc_heap.arenas[arena_idx] }
	if a.size > vgc_arena_size || a.page_span == unsafe { nil } {
		return 0, 0, true
	}
	used_pages := a.used / vgc_page_size
	mut took := u64(0)
	mut p := start
	mut run_start := usize(0)
	mut run := u64(0)
	for p <= used_pages {
		vgc_compensate_scanned++
		mut s := unsafe { &VGC_Span(nil) }
		if p < used_pages {
			s = unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[p]))))) }
		}
		head := s != unsafe { nil } && s.npages > 0 && s.base >= a.base
			&& (s.base - a.base) / vgc_page_size == p
		if head && s.pooled && !s.in_use && !s.decommitted && s.npages <= u32(vgc_max_pooled_pages) {
			if run == 0 {
				run_start = p
			}
			run += u64(s.npages)
			p += usize(s.npages)
			if run >= vgc_compensate_min_run && took + run * u64(vgc_page_size) >= want {
				// the run reaches the request: take it to here, resume after it
				vgc_pool_comp_take_run(arena_idx, run_start, run, mut runs)
				took += run * u64(vgc_page_size)
				return took, p, false
			}
			continue
		}
		if run >= vgc_compensate_min_run {
			vgc_pool_comp_take_run(arena_idx, run_start, run, mut runs)
			took += run * u64(vgc_page_size)
			if runs.n >= vgc_comp_runs_max {
				// the buffer is full: resume at this span next time
				return took, p, false
			}
		}
		run = 0
		if head {
			p += usize(s.npages)
		} else {
			p++ // a nil slot (past the carved end) or, defensively, a non-head page
		}
	}
	return took, 0, true
}

// vgc_pool_comp_take_run takes one run a compensation chose: detached for vgc_pool_comp_finish
// (cx-home/v#100), or decommitted here under the lock (VGC_POOL_COMP_UNLOCKED=0, the head).
fn vgc_pool_comp_take_run(arena_idx int, start usize, npages u64, mut runs VGC_CompRuns) {
	if vgc_pool_comp_unlocked != 0 && runs.n < vgc_comp_runs_max {
		vgc_pool_detach_run(arena_idx, start, npages)
		runs.r[runs.n] = VGC_CompRun{
			arena:  arena_idx
			start:  start
			npages: npages
		}
		runs.n++
		return
	}
	vgc_pool_decommit_run(arena_idx, start, npages)
}

// vgc_pool_decommit_run returns the pages [start, start + npages) of one arena
// — a run of address-adjacent hot pooled spans — to the OS with ONE decommit
// (vgc_os_decommit returns the hardware-page-aligned inner range), then moves
// every span of the run hot -> cold exactly as vgc_pool_trim_decommit does for
// one: unlink while flagged committed, flag, re-push. A span at either end of
// the run whose pages share a hardware page with an in-use neighbour keeps
// that page resident; its flag only makes its next pop call vgc_os_recommit,
// which is a no-op on unix and harmless on committed pages under Windows.
fn vgc_pool_decommit_run(arena_idx int, start usize, npages u64) {
	a := unsafe { &vgc_heap.arenas[arena_idx] }
	C.vgc_atomic_add_u64(&vgc_large_lock_n[13], 1)
	vgc_pool_decommit_pages(a.base + start * vgc_page_size, usize(npages) * vgc_page_size)
	end := start + usize(npages)
	mut p := start
	for p < end {
		mut s := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[p]))))) }
		n := usize(s.npages)
		vgc_pool_unlink(mut s)
		s.decommitted = true
		vgc_pool_push(mut s)
		p += n
	}
}

// Return a fully-empty span to the free list for reuse, coalescing it with any
// same-arena pooled neighbors first (cx #360) so the pool re-forms large
// contiguous spans instead of fragmenting monotonically — the large-object
// flavor of the arena ratchet ("no pooled span big enough, bump never rewinds")
// is what killed the marine helm mid-persist in the cx #277 field traces.
fn vgc_put_free_span(mut span VGC_Span) {
	vgc_put_free_span_opt(mut span, true)
}

// vgc_put_free_span_opt is vgc_put_free_span with the neighbour merge optional: merge=false
// pools a span of the merge floor or more as it is (cx-home/v#99, vgc_large_free_pool — the
// merge's descriptor retire and page repoint stay the sweep's work under the stop). A later
// sweep's put of a neighbour still joins it.
fn vgc_put_free_span_opt(mut span VGC_Span, merge bool) {
	// cx-home/v#16: the pool is mutated only after the sweep walk's join (the
	// RULE at vgc_walk_chunk); one atomic load per pooled span, always on.
	if C.vgc_atomic_load_u32(&vgc_walk_active) != 0 {
		C.vgc_say(0x3a1c, u64(span.slot)) // list mutation inside the walk
		C.abort()
	}
	npages := span.npages
	if npages == 0 {
		return
	}
	// DIAGNOSTIC: did we just free the span holding the watched address?
	if vgc_watch_addr != 0 {
		span_end := span.base + usize(npages) * vgc_page_size
		if vgc_watch_addr >= span.base && vgc_watch_addr < span_end {
			vgc_watch_decommit = 1
		}
	}
	// KEEP the span's data pages committed (no per-pool decommit) for near-immediate
	// reuse off the free list. The previous design madvise-decommitted the data pages
	// on every pool, then page-faulted them back on every reuse; under the heavy span
	// recycling that correct reuse produces (~tens of thousands of spans/cycle) that
	// per-span syscall churn dominated wall-clock (≈190 s sys on g_churn 100 1 30).
	// Bitmaps are inline in the span (alloc_buf/mark_buf), so there is nothing to
	// free here either. Cold pooled spans are decommitted LATER, aged and budgeted,
	// by the STW pool trim (vgc_pool_trim, cx #360) — once per pool residence, so
	// the syscall churn cannot return.
	span.large_born = span.class_idx == 0 && span.nelems == 1 && span.elem_size > 0
		&& vgc_large_size_recurs(span.npages)
	span.in_use = false
	C.vgc_atomic_store_u32(&span.inflight, 0) // cx-home/v#37: pooled, in nobody's flight
	vgc_perm_unsettle(span) // https://github.com/cx-home/v/issues/124
	C.vgc_atomic_fetch_and_u8(unsafe { &vgc_heap.inuse_bits[span.slot >> 3] },
		~u8(1 << (span.slot & 7)))
	span.class_idx = 0
	span.elem_size = 0
	span.nelems = 0
	span.alloc_count = 0
	span.free_index = 0
	span.is_tiny = false
	// NO free_spans_lock here: vgc_put_free_span is collector-only (reached only via
	// vgc_sweep_span during a collection), and vgc_gc_start holds free_spans_lock
	// across the ENTIRE cycle (acquired before the world is stopped, so no mutator
	// is ever frozen mid-vgc_get_free_span holding it). Taking the lock here would
	// self-deadlock against that held lock. (The lock is NOT stolen/zeroed during
	// STW any more — stealing it let a frozen vgc_get_free_span resume into a
	// corrupted free list, handing out a span with a garbage base -> the object
	// zero-fill memset wrote to an unmapped page = the residual segv.) The same
	// held-across-the-cycle lock is what makes the coalescing below exclusive.
	if npages > u32(vgc_max_pooled_pages) {
		// Oversized single-object arena: exactly one span per arena, no in-arena
		// neighbors to coalesce with.
		vgc_pool_push(mut span)
		return
	}
	mut cur := unsafe { &VGC_Span(voidptr(&span)) }
	if npages < u32(vgc_pool_merge_min) || !merge {
		// Size-class span: exact-fit pools serve these with zero churn — merging
		// them is measured thrash (see vgc_pool_merge_min).
		vgc_pool_push(mut cur)
		return
	}
	// The merged region's trim clock is that of its OLDEST part (cx-private
	// #1295 / cx-home/v#6): vgc_pool_push below stamps pool_gen = now, which
	// reset the age of a cold pooled region every time a neighbour joined it —
	// on a monotone build-up a region gaining a neighbour at least every
	// vgc_pool_trim_age cycles never aged, and `trimmed` stayed 0 KB on every
	// ordinary cycle. The freshly freed span counts as `now`; each absorbed
	// neighbour lowers the stamp to its own. The mirror of the split-remainder
	// rule (cx #360): a cold block nibbled by small requests keeps its age, and
	// so does a cold region grown by frees. The sized-list tail walk already
	// tolerates an old-gen span re-entering at the head (see vgc_pool_trim).
	mut gen := u32(vgc_heap.gc_cycle)
	// a frame's run of a recurring size keeps its size (cx-home/v#58): it
	// joins no neighbour, and none joins it (vgc_pool_keeps_size)
	keep := vgc_pool_keeps_size(cur)
	arena_idx := vgc_arena_of(span.base)
	if arena_idx >= 0 {
		a := unsafe { &vgc_heap.arenas[arena_idx] }
		map_pages := a.size / vgc_page_size
		// Merge with the pooled span ending exactly at our base (if any). Keep the
		// LOWER-base descriptor; the absorbed one is retired to the pending list
		// (reusable from the NEXT cycle — see span_meta_pending). Only equal
		// decommit states merge, so the merged flag stays truthful.
		if cur.base > a.base {
			pidx := (cur.base - a.base) / vgc_page_size - 1
			mut p := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[pidx]))))) }
			if p != unsafe { nil } && p.pooled && !p.in_use && vgc_pool_states_meet(p, cur)
				&& p.npages >= u32(vgc_pool_merge_min) && p.npages <= u32(vgc_max_pooled_pages)
				&& !keep && !vgc_pool_keeps_size(p)
				&& p.base + usize(p.npages) * vgc_page_size == cur.base {
				if p.pool_gen < gen {
					gen = p.pool_gen
				}
				vgc_pool_go_cold_for(mut cur, p)
				vgc_pool_unlink(mut p)
				vgc_span_repoint_pages(arena_idx, cur.base, cur.npages, p)
				p.npages += cur.npages
				p.large_born = p.large_born || cur.large_born
				vgc_retire_span_desc(mut cur)
				cur = p
			}
		}
		// Merge with the pooled span starting exactly at our end (if any). Only
		// look inside the carved region — pages past a.used have nil slots.
		end := cur.base + usize(cur.npages) * vgc_page_size
		if end < a.base + a.used {
			sidx := (end - a.base) / vgc_page_size
			if sidx < map_pages {
				mut s := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[sidx]))))) }
				if s != unsafe { nil } && s.pooled && !s.in_use && vgc_pool_states_meet(s, cur)
					&& s.npages >= u32(vgc_pool_merge_min) && s.npages <= u32(vgc_max_pooled_pages)
					&& s.base == end && !keep && !vgc_pool_keeps_size(s) {
					if s.pool_gen < gen {
						gen = s.pool_gen
					}
					vgc_pool_go_cold_for(mut cur, s)
					vgc_pool_unlink(mut s)
					vgc_span_repoint_pages(arena_idx, s.base, s.npages, cur)
					cur.npages += s.npages
					cur.large_born = cur.large_born || s.large_born
					vgc_retire_span_desc(mut s)
				}
			}
		}
	}
	vgc_pool_push_aged(mut cur, gen)
}

// vgc_pool_states_meet says whether the pooled neighbour nb can join the run
// cur being freed: equal decommit states as before, or a cold neighbour
// beside a hot run of vgc_pool_cold_merge_min pages or more, which
// vgc_pool_go_cold_for returns to the OS before the merge (cx-home/v#58) —
// unless the hot run's own size recurs (cx-home/v#98, vgc_large_recurs_between
// at its size, exactly or through its granule block): the next request of
// that size takes it in place, hot. Sent cold to join the neighbour, it was
// faulted in again by that request, and the request's cold pop compensated
// as much of the hot pool (vgc_span_recycled_ready), which made more cold
// neighbours for the next sweep: reverse-complement's streaming port (1 MiB
// chunks held, five ~1 MiB transients a chunk, spans of 126 / 128 / 129
// pages) faulted ~1,000 MB in again of the 1,500 MB it allocates on
// 726b0fcd74 — the sweep's merge decommitted 388 MB of freshly freed spans
// and 81,130 of the 102,067 cold pages popped were splits of the merged cold
// runs (dev2 arm64); kept hot, ~540 MB with the peak unchanged
// (vgc_large_recur_hot_test.v). VGC_POOL_COLD_MERGE_RECUR=1 is the head.
@[inline]
fn vgc_pool_states_meet(nb &VGC_Span, cur &VGC_Span) bool {
	return nb.decommitted == cur.decommitted
		|| (nb.decommitted && !cur.decommitted && cur.npages >= u32(vgc_pool_cold_merge_min)
		&& (vgc_pool_cold_merge_recur || !vgc_large_recurs_between(cur.npages - 1, cur.npages)))
}

// VGC_POOL_COLD_MERGE_RECUR=1: a freed hot run of a recurring size joins a
// cold neighbour as before cx-home/v#98 (the head).
__global vgc_pool_cold_merge_recur = false

// vgc_pool_go_cold_for returns the hot run cur to the OS when the neighbour
// it is about to absorb is cold, so the merged region is one cold run (its
// pop recommits it, as every cold span's does). cur is on no pool list here
// (freshly freed, or the lower neighbour already unlinked), so no pool
// counter moves; vgc_pool_push_aged files the merged run by its flag.
fn vgc_pool_go_cold_for(mut cur VGC_Span, nb &VGC_Span) {
	if nb.decommitted && !cur.decommitted {
		vgc_pool_decommit_pages(cur.base, usize(cur.npages) * vgc_page_size)
		cur.decommitted = true
	}
}

// vgc_retire_span_desc zeroes an absorbed span descriptor and parks it on the
// pending recycle list. Collector-only (pool coalescing under STW); the caller
// chain holds vgc_heap.lock across the cycle, which guards the pending list.
// The descriptor KEEPS its allspans slot — the slot stores the descriptor's
// address, the walks skip it via in_use==false (memset leaves it false), and
// vgc_new_span_desc hands it back out already-registered.
fn vgc_retire_span_desc(mut span VGC_Span) {
	unsafe {
		slot := span.slot // the allspans slot survives the reset (cx-home/v#15)
		C.memset(&span, 0, sizeof(VGC_Span))
		span.slot = slot
		span.next = vgc_heap.span_meta_pending
		vgc_heap.span_meta_pending = &span
	}
}

// vgc_span_meta_promote_pending moves last cycle's retired descriptors onto the
// reusable free list. Called ONCE per cycle, at cycle start under STW (from
// vgc_clear_mark_bits), with vgc_heap.lock held — giving every descriptor
// retired during cycle N a full mutator epoch before cycle N+1 can re-issue it
// (see the span_meta_pending doc for the frozen-reader rationale).
fn vgc_span_meta_promote_pending() {
	for vgc_heap.span_meta_pending != unsafe { nil } {
		mut p := vgc_heap.span_meta_pending
		vgc_heap.span_meta_pending = p.next
		unsafe {
			p.next = vgc_heap.span_meta_free
		}
		vgc_heap.span_meta_free = p
	}
}

// vgc_new_span_desc returns an allspans-REGISTERED span descriptor: a recycled
// one off span_meta_free (already registered, zeroed at retire) or a fresh
// bump-slab descriptor that it registers before returning. Caller MUST hold
// vgc_heap.lock. Returns nil only on OS-alloc failure; aborts loudly (0xDEAD)
// if the allspans registry itself is full, exactly like the old inline path.
fn vgc_new_span_desc() &VGC_Span {
	mut recycled := vgc_heap.span_meta_free
	if recycled != unsafe { nil } {
		unsafe {
			vgc_heap.span_meta_free = recycled.next
			recycled.next = nil
		}
		return recycled
	}
	span := vgc_alloc_span_meta()
	if span == unsafe { nil } {
		return unsafe { nil }
	}
	// Bring up the span registry on first use (we hold vgc_heap.lock). mmap-backed
	// and lazily committed by the OS, so the reservation costs ~nothing until
	// filled; the pointer never moves, so the collector's lock-free allspans walks
	// (incl. lazy sweep outside STW) never see a relocated/freed buffer.
	if vgc_heap.allspans == unsafe { nil } {
		mut cap := 16 * 1024 * 1024 // 128 MB of address space; covers a multi-GB paced heap
		cap_env := C.getenv(c'VGC_ALLSPANS_CAP')
		if cap_env != unsafe { nil } {
			c := C.atoll(cap_env)
			if c > 0 {
				cap = int(c)
			}
		}
		vgc_heap.allspans = &&VGC_Span(C.vgc_os_alloc(usize(sizeof(voidptr)) * usize(cap)))
		vgc_heap.inuse_bits = &u8(C.vgc_os_alloc(usize(cap / 8 + 8)))
		vgc_settled_bits = &u8(C.vgc_os_alloc(usize(cap / 8 + 8))) // https://github.com/cx-home/v/issues/124
		vgc_quiet_bits = &u8(C.vgc_os_alloc(usize(cap / 8 + 8))) // the re-scan's quiet spans (vgc_quiet_bits)
		vgc_oq_bits = &u8(C.vgc_os_alloc(usize(cap / 8 + 8))) // https://github.com/cx-home/v/issues/155
		vgc_walk_tag = usize(C.vgc_os_alloc(usize(cap) + 8)) // cx-home/v#16: sweep verdicts
		$if vgc_cm_verify ? {
			vgc_cmv_shadows = unsafe { &usize(C.vgc_os_alloc(usize(sizeof(usize)) * usize(cap))) }
			// https://github.com/cx-home/v/issues/121 S1f: the explicit frees on hold
			vgc_cmv_fh_bits = unsafe { &u8(C.vgc_os_alloc(usize(vgc_cmv_fh_spans) * 136)) }
		}
		vgc_heap.allspans_cap = cap
	}
	// Track in allspans. Exceeding the (mmap-reserved) capacity is NOT silently
	// ignored: an untracked span would never be marked/swept (leak) and never
	// recycled, so we fail loudly rather than corrupt the heap accounting.
	if vgc_heap.nspans >= vgc_heap.allspans_cap {
		C.vgc_say(0xDEAD, u64(vgc_heap.nspans)) // span registry full — raise VGC_ALLSPANS_CAP
		C.vgc_mutex_unlock(&vgc_heap.lock)
		C.abort()
	}
	unsafe {
		vgc_heap.allspans[vgc_heap.nspans] = span
		span.slot = u32(vgc_heap.nspans)
	}
	vgc_heap.nspans++
	return span
}

// Allocate a VGC_Span descriptor from the bump slab. Caller MUST hold vgc_heap.lock.
// Slab memory is never returned to the OS; descriptors absorbed by pool coalescing
// are RECYCLED via span_meta_free instead (vgc_new_span_desc / vgc_retire_span_desc,
// cx #360), so the slab grows with the PEAK simultaneous span count only. This
// replaces a per-carve mmap() of ~one struct (a syscall under the heap lock) with a
// pointer bump + a rare bulk mmap.
@[inline]
fn vgc_alloc_span_meta() &VGC_Span {
	asz := (usize(sizeof(VGC_Span)) + 15) & ~usize(15)
	if vgc_heap.span_meta_cur == 0 || vgc_heap.span_meta_cur + asz > vgc_heap.span_meta_end {
		chunk := usize(1) * 1024 * 1024 // 1 MB slab ≈ thousands of descriptors per mmap
		csz := if asz > chunk { asz } else { chunk }
		mem := C.vgc_os_alloc(csz)
		if mem == unsafe { nil } {
			return unsafe { nil }
		}
		vgc_heap.span_meta_cur = usize(mem)
		vgc_heap.span_meta_end = usize(mem) + csz
	}
	p := vgc_heap.span_meta_cur
	vgc_heap.span_meta_cur += asz
	return unsafe { &VGC_Span(voidptr(p)) }
}

// Mark work buffers come from a bump slab too (RTMEM-1). Each used to be its own
// vgc_os_alloc — a ~2 KB VGC_WorkBuf rounded up to a whole hardware page, 16 KB
// on Apple Silicon, so 87 % of every buffer was resident padding: measured, a
// 300k-record convert's mark queue peaked at 1175 buffers = 18.4 MB of RSS for
// 2.4 MB of queue, never returned (buffers recycle through work_empty and are
// never freed). Carving them 64 to a chunk makes the resident cost the queue's
// own size. Collector-only: the caller holds work_lock, or is the only mark
// worker (vgc_can_use_work_fastpath), which is what makes the bump exclusive.
const vgc_workbuf_chunk_bufs = 64

__global vgc_workbuf_cur = usize(0)
__global vgc_workbuf_end = usize(0)

fn vgc_workbuf_carve() &VGC_WorkBuf {
	bsz := (usize(sizeof(VGC_WorkBuf)) + 15) & ~usize(15)
	if vgc_workbuf_cur == 0 || vgc_workbuf_cur + bsz > vgc_workbuf_end {
		csz := bsz * usize(vgc_workbuf_chunk_bufs)
		mem := C.vgc_os_alloc(csz)
		if mem == unsafe { nil } {
			return unsafe { nil }
		}
		vgc_workbuf_cur = usize(mem)
		vgc_workbuf_end = usize(mem) + csz
	}
	p := vgc_workbuf_cur
	vgc_workbuf_cur += bsz
	return unsafe { &VGC_WorkBuf(voidptr(p)) }
}

// Allocate a new span with the given number of pages
// vgc_env_pct reads a percentage setting: decimal digits only, 0..100; an
// unset, empty or malformed value keeps `cur`.
fn vgc_env_pct(name &char, cur u64) u64 {
	env := C.getenv(name)
	if env == unsafe { nil } {
		return cur
	}
	mut v := u64(0)
	mut ok := unsafe { env[0] } != 0
	for k := 0; ok && unsafe { env[k] } != 0; k++ {
		ch := unsafe { env[k] }
		if ch < `0` || ch > `9` || k >= 3 {
			ok = false
		} else {
			v = v * 10 + u64(ch - `0`)
		}
	}
	return if ok && v <= 100 { v } else { cur }
}

// vgc_grow_gate_defers answers whether vgc_span_alloc defers an arena carve
// to a collection (the VGCG-1 grow gate above). Called with vgc_heap.lock held.
fn vgc_grow_gate_defers(nbytes usize) bool {
	if vgc_grow_gate_pct == 0 || vgc_heap.narenas == 0
		|| C.vgc_atomic_load_u32(&vgc_heap.gc_enabled) == 0
		|| C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off {
		return false
	}
	if C.vgc_atomic_load_u32(&vgc_grow_gate_hold) != 0 {
		return false // a reclaim-and-retry loop is running: it carves if it must
	}
	cycle := vgc_heap.gc_cycle
	if vgc_grow_gate_fired && cycle == vgc_grow_gate_cycle {
		return false
	}
	marked := C.vgc_atomic_load_u64(&vgc_heap.heap_marked)
	goal := C.vgc_atomic_load_u64(&vgc_heap.next_gc)
	live := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
	// a goal clamped toward the marked set (the soft limit, the arena
	// ceiling) leaves a growth budget under half the live set: no gate there
	if goal <= marked || live <= marked || (goal - marked) * 2 < marked {
		return false
	}
	if vgc_gate_early_while_growing(marked, live, goal) {
		return false
	}
	if (live - marked) * 100 < (goal - marked) * vgc_grow_gate_pct {
		return false
	}
	if !vgc_gate_affordable(marked, live, goal) {
		return false // cx-private#1916: the rate bound (vgc_grow_gate_credit)
	}
	vgc_grow_gate_fired = true
	vgc_grow_gate_cycle = cycle
	if vgc_gctrace > 0 {
		prev := vgc_grow_gate_prev_marked
		growing := prev == 0 || marked * 100 > prev * (100 + vgc_grow_gate_growth_pct)
		C.vgc_gctrace_gate(u64(cycle), u64(growing), marked, live, goal)
	}
	vgc_grow_gate_probe_armed = true
	vgc_grow_gate_probe_marked = marked
	vgc_grow_gate_probe_live = live
	vgc_grow_gate_probe_goal = goal
	if vgc_cm_gate_bg() {
		// https://github.com/cx-home/v/issues/141 S2b: a long mark goes to the driver. The
		// gate's forced collection ran inline (a forced cycle's caller reads its sweep), so
		// the carving thread held the whole middle — 10-15 ms at 60-120 MB marked on pbm1
		// (cx-platform-store#222 r3 on20: gc 61, middle 14.8 ms, after its [gate 61] line).
		// Instead the trigger is pulled to now and this carve goes ahead: the thread's next
		// poll starts an ordinary cycle, which runs concurrent on the driver thread.
		C.vgc_atomic_store_u64(&vgc_heap.next_gc, live)
		_ = C.vgc_atomic_add_u64(&vgc_cm_gate_bg_n, 1)
		return false
	}
	return true
}

// vgc_gate_early_while_growing answers whether a gate collection now would
// come early in a cycle whose live set still grows (or that no collection has
// measured yet): it would mark a set that is mostly live, so a gate probes
// only at the cycle's last carve (cx-home/v#7 above). Both gates ask it — the
// frag gate too (cx-private #1914: `cx fmt` on a 1.4 MB document fired it
// right after the collection that marked its growing 264 MB tree, marked
// 257 MB again for nothing, and the cycle phase it shifted landed the next
// collection on the formatter's 349 MB live peak, so the pacer's goal went to
// 698 MB: peak RSS 616 -> 768 MB, wall 1.22 -> 1.45 s). Expects goal > marked
// and live > marked (the grow gate's first test); otherwise it answers true.
fn vgc_gate_early_while_growing(marked u64, live u64, goal u64) bool {
	prev := vgc_grow_gate_prev_marked
	growing := prev == 0 || marked * 100 > prev * (100 + vgc_grow_gate_growth_pct)
	if !growing {
		return false
	}
	if goal <= marked || live <= marked || vgc_grow_gate_growing_pct == 0 {
		return true
	}
	return live + u64(vgc_arena_size) <= goal
		|| (live - marked) * 100 < (goal - marked) * vgc_grow_gate_growing_pct
}

// vgc_frag_pool_covers answers whether the pool (hot + trimmed) holds at least
// twice `nbytes` and an eighth of an arena: enough free pages that a
// defragmenting collection may serve the request from the arenas carved.
fn vgc_frag_pool_covers(nbytes usize) bool {
	pooled := C.vgc_atomic_load_u64(&vgc_heap.pool_bytes) +
		C.vgc_atomic_load_u64(&vgc_heap.pool_trimmed_bytes)
	return pooled >= u64(nbytes) * 2 && pooled >= u64(vgc_arena_size / 8)
}

// vgc_gate_affordable answers whether a grow- or frag-gate collection may end
// this cycle early (cx-private#1916, vgc_grow_gate_credit). A cheap collector
// — one the pacer itself would not buy headroom for (the last pause at most
// 1/vgc_overhead_grow_div of the mutator interval before it) — may gate every
// cycle: the collections it adds cost little. Otherwise the gate
// spends `cost`, the per-mille of the cycle's budget it cuts, from the credit,
// and stands down without it.
fn vgc_gate_affordable(marked u64, live u64, goal u64) bool {
	if vgc_grow_gate_rate_pct >= 100 {
		return true
	}
	if vgc_gate_last_pause * vgc_overhead_grow_div <= vgc_gate_last_interval {
		return true
	}
	if goal <= live || goal <= marked || live < marked {
		return true
	}
	cost := (goal - live) * 1000 / (goal - marked)
	if cost > vgc_grow_gate_credit {
		return false
	}
	vgc_grow_gate_credit -= cost
	return true
}

// vgc_frag_gate_defers answers whether vgc_span_alloc defers a new-arena
// carve of `nbytes` to a defragmenting collection (the #1892 frag gate above).
// Called with vgc_heap.lock held.
fn vgc_frag_gate_defers(nbytes usize) bool {
	if vgc_frag_gate_on == 0 || vgc_heap.narenas == 0
		|| C.vgc_atomic_load_u32(&vgc_heap.gc_enabled) == 0
		|| C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off {
		return false
	}
	if C.vgc_atomic_load_u32(&vgc_grow_gate_hold) != 0 {
		return false // a reclaim-and-retry loop is running: it carves if it must
	}
	cycle := vgc_heap.gc_cycle
	if vgc_frag_gate_fired && cycle == vgc_frag_gate_cycle {
		return false
	}
	if !vgc_frag_pool_covers(nbytes) {
		return false
	}
	// a growing live set early in its cycle: the collection would mark a set
	// that is mostly live and shift the cycle onto the program's live peak —
	// carve now; the cycle's last carve may still defragment (cx-private #1914)
	marked := C.vgc_atomic_load_u64(&vgc_heap.heap_marked)
	live := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
	goal := C.vgc_atomic_load_u64(&vgc_heap.next_gc)
	if vgc_gate_early_while_growing(marked, live, goal) {
		return false
	}
	if vgc_frag_gate_late_pct > 0 && (goal <= marked || live <= marked
		|| (live - marked) * 100 < (goal - marked) * vgc_frag_gate_late_pct) {
		return false
	}
	if !vgc_gate_affordable(marked, live, goal) {
		return false // cx-private#1916: the rate bound (vgc_grow_gate_credit)
	}
	vgc_frag_gate_fired = true
	vgc_frag_gate_cycle = cycle
	if vgc_gctrace > 0 {
		C.vgc_gctrace_gate(u64(cycle), 9, marked, live, goal)
	}
	C.vgc_atomic_store_u32(&vgc_defrag_pending, 1)
	if vgc_cm_gate_bg() {
		// https://github.com/cx-home/v/issues/141 S2c: as the grow gate's (S2b) — the defrag
		// runs in the next cycle's sweep (vgc_do_sweep, under its stop 2 on the driver) and
		// this carve goes ahead. Inline, the frag gate's forced collection held the carving
		// thread for its whole middle: pbm1 ds222d/re1 on22 (8.67 ms, the read's only commit
		// over 8.6 ms) ran [gate 57] probe=9 right after S2b's pulled goal (goal = live).
		C.vgc_atomic_store_u64(&vgc_heap.next_gc, live)
		_ = C.vgc_atomic_add_u64(&vgc_cm_gate_bg_n, 1)
		return false
	}
	return true
}

// vgc_pool_defrag merges every run of adjacent pooled spans in each regular
// arena into one span (the #1892 defrag; see the frag gate). Collector-only,
// under STW with free_spans_lock and vgc_heap.lock held across the cycle — the
// context vgc_put_free_span's coalescing runs in. A span joins a run only
// while the merged span stays a pooled size (<= vgc_max_pooled_pages). A mixed
// run is recommitted and pooled hot; an all-cold run stays cold. The run's
// trim clock is its oldest part's (the coalescing rule of #1295).
// `min_age` restricts the runs to spans pooled at least that many cycles ago
// (the idle-run coalesce of cx-home/v#14: 0 for the frag gate's merge of
// everything; vgc_idle_defrag_age for an in-arena carve's request, where a
// span this sweep or the last epoch's demand touched must stay out of the
// run — see the IDLE-RUN COALESCE block). The idle merge also keeps a run to
// ONE decommit state: a mixed run is pushed hot, which labels its cold pages
// committed, and the next large carve's vgc_pool_compensate then spends its
// budget "returning" pages the OS already has while the resident idle pool
// stays (json-codec 1 MB x100 at the 32 MB floor: 86.7 -> 99.0 MB peak with
// mixed idle runs, 86.7 with this rule). The frag gate's merge keeps mixing:
// its run is popped by the deferred request's retry at once. Returns the
// bytes absorbed into runs (the merged spans' sizes, the run heads excluded).
fn vgc_pool_defrag(min_age u32) u64 {
	if C.vgc_atomic_load_u32(&vgc_walk_active) != 0 {
		C.vgc_say(0x3a1d, u64(min_age)) // coalesce inside the walk (cx-home/v#16)
		C.abort()
	}
	cyc := u32(vgc_heap.gc_cycle)
	mut absorbed := u64(0)
	for i in 0 .. vgc_heap.narenas {
		a := unsafe { &vgc_heap.arenas[i] }
		if a.size > vgc_arena_size || a.page_span == unsafe { nil } {
			continue
		}
		npg := a.used / vgc_page_size
		mut p := usize(0)
		for p < npg {
			mut s := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[p]))))) }
			if s == unsafe { nil } || s.npages == 0 || s.base != a.base + p * vgc_page_size {
				p++
				continue
			}
			if !s.pooled || s.in_use || cyc - s.pool_gen < min_age
				|| (min_age > 0 && vgc_pool_keeps_size(s)) {
				p += usize(s.npages)
				continue
			}
			mut merged := false
			mut gen := s.pool_gen
			mut q_idx := p + usize(s.npages)
			for q_idx < npg {
				mut q := unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[q_idx]))))) }
				if q == unsafe { nil } || !q.pooled || q.in_use || q.npages == 0
					|| q.base != a.base + q_idx * vgc_page_size
					|| s.npages + q.npages > u32(vgc_max_pooled_pages)
					|| cyc - q.pool_gen < min_age
					|| (min_age > 0 && s.decommitted != q.decommitted)
					|| (min_age > 0 && vgc_pool_keeps_size(q)) {
					break
				}
				if !merged {
					vgc_pool_unlink(mut s)
					merged = true
				}
				absorbed += u64(q.npages) * u64(vgc_page_size)
				vgc_pool_unlink(mut q)
				if s.decommitted != q.decommitted {
					if s.decommitted {
						C.vgc_os_recommit(voidptr(s.base), usize(s.npages) * vgc_page_size)
						s.decommitted = false
					} else {
						C.vgc_os_recommit(voidptr(q.base), usize(q.npages) * vgc_page_size)
					}
				}
				if q.pool_gen < gen {
					gen = q.pool_gen
				}
				q_np := q.npages
				vgc_span_repoint_pages(i, q.base, q_np, s)
				s.npages += q_np
				s.large_born = s.large_born || q.large_born
				vgc_retire_span_desc(mut q)
				q_idx += usize(q_np)
			}
			if merged {
				vgc_pool_push_aged(mut s, gen)
			}
			p += usize(s.npages)
		}
	}
	return absorbed
}

// vgc_idle_defrag_request is the idle-run coalesce's trigger (cx-home/v#14,
// see the IDLE-RUN COALESCE block): called by vgc_span_alloc, vgc_heap.lock
// held, right after a pooled-size request of `nbytes` was carved from an
// EXISTING arena because no pooled span covered it. When the pool holds at
// least max(vgc_idle_defrag_min_pool, 4 x nbytes) it asks the next sweep,
// once per cycle, to merge the pool's idle runs. Nothing is deferred.
fn vgc_idle_defrag_request(nbytes usize) {
	if C.vgc_atomic_load_u32(&vgc_heap.gc_enabled) == 0 {
		return
	}
	cycle := vgc_heap.gc_cycle
	if vgc_idle_defrag_fired && cycle == vgc_idle_defrag_cycle {
		return
	}
	pooled := C.vgc_atomic_load_u64(&vgc_heap.pool_bytes) +
		C.vgc_atomic_load_u64(&vgc_heap.pool_trimmed_bytes)
	mut want := u64(nbytes) * 4
	if want < vgc_idle_defrag_min_pool {
		want = vgc_idle_defrag_min_pool
	}
	if pooled < want {
		return
	}
	vgc_idle_defrag_fired = true
	vgc_idle_defrag_cycle = cycle
	C.vgc_atomic_store_u32(&vgc_idle_defrag_pending, 1)
}

// vgc_gc_owner is the cache index of the thread running the stop-the-world
// collection, -1 when none (cx-home/v#17: a carve waits for another thread's
// collection, never for its own).
__global vgc_gc_owner = int(-1)

// vgc_carve_waits reports whether this thread, about to carve a new arena,
// should first let the collection in flight finish (cx-home/v#17). That
// collection's sweep is about to return its garbage to the pool; an arena
// carved while it stops the world, or while it resumes it, is memory the heap
// keeps. Only a registered mutator that is not the collector waits. The
// reclaim-and-retry loop is not excluded: vgc_grow_gate_hold is a count over
// all threads, so excluding it let every thread carve while any one retried
// (the first cut of this fix measured 27 of 34 FreeBSD carves still inside a
// collection). Under -d vgc_concurrent the wait covers the concurrent mark
// too, once the carved heap is twice the goal: the mark has no assist, so on a
// 2-vCPU box it fell behind sixteen allocating threads and the heap grew past
// 3 GB. Below that ceiling, and for any allocation the pool or an arena tail
// serves, mutators keep running beside the mark.
fn vgc_carve_waits() bool {
	if C.vgc_atomic_load_u32(&vgc_heap.gc_phase) == vgc_phase_off {
		return false
	}
	$if vgc_concurrent ? {
		// only once the carved heap reaches twice the goal: below that the
		// concurrent cycle's own overshoot is the design's (no assist)
		carved := u64(vgc_heap.narenas) * u64(vgc_arena_size)
		if carved < 2 * C.vgc_atomic_load_u64(&vgc_heap.next_gc) {
			return false
		}
	}
	ci := C.vgc_get_cache_idx()
	return ci >= 0 && ci != vgc_gc_owner
}

// vgc_wait_gc_done parks at the safepoint while the world is being stopped and
// yields until the collection's phase is off. The caller holds no allocator
// lock: a straggler the collector signal-suspends here is frozen holding
// nothing, as at any other poll.
fn vgc_wait_gc_done() {
	for C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off {
		if C.vgc_atomic_load_u32(&vgc_heap.gc_stop_flag) != 0 {
			vgc_safepoint()
		} else {
			C.vgc_yield()
		}
	}
}

// vgc_span_recycled_ready sets up a span the pool handed out: the cycle stamp
// and the in-flight claim, and the cold-run compensation.
fn vgc_span_recycled_ready(mut span VGC_Span, cold bool, npages u32) {
	// Stamp the current GC cycle: a concurrent sweep must not reclaim this span as
	// "empty" (alloc_count 0) while it is in-flight to the mutator / mid-span_init.
	// See vgc_sweep_span's sweep_gen guard.
	unsafe {
		vgc_perm_unsettle(span) // https://github.com/cx-home/v/issues/124: acquired
		span.sweep_gen = u32(vgc_heap.gc_cycle)
		C.vgc_atomic_store_u32(&span.inflight, 1) // cx-home/v#37: in flight until the owner holds it
	}
	if cold && (npages >= u32(vgc_pool_merge_min) || vgc_committed_above_goal()) {
		// A large request served from a COLD run commits as many pages as a
		// carve of it would, beside the same idle hot pool: compensate it
		// the same way (cx-home/v#14 — once the idle merge forms cold runs
		// that cover the emitter's buffers, json-codec 1 MB x100 read 86.7
		// -> 99.0 MB without this: the hot idle pool stayed resident while
		// the recommitted run was touched, where a carve would have
		// decommitted an equal amount).
		vgc_pool_compensate(u64(usize(npages) * vgc_page_size))
	}
}

// vgc_arena_tail_take bumps the arena vgc_arena_pick names and answers the
// carve's base and arena, or 0 and -1: the caller maps a new arena rather than
// carve another thread's tail. vgc_heap.lock held.
// vgc_frame_tail_past_room carves nbytes for a PLAIN request off a frame
// arena's tail that keeps the frames' room after it — the largest recurring
// frame size (vgc_large_size_recurs from vgc_frame_pages up) still fits the
// tail left — and answers 0 when no frame tail has that much (cx-home/v#58,
// the mirror rule in vgc_span_alloc_once). Under the heap lock. The owner
// rule (vgc_arena_pick) is not applied: this is the last resort before an
// arena is carved, taken once in a period.
fn vgc_frame_tail_past_room(nbytes usize) (usize, int) {
	mut room := u32(0)
	for n := u32(vgc_max_pooled_pages); n >= vgc_frame_pages; n-- {
		if vgc_large_size_recurs(n) {
			room = n
			break
		}
	}
	need := nbytes + usize(room) * vgc_page_size
	for i in 0 .. vgc_heap.narenas {
		a := unsafe { &vgc_heap.arenas[i] }
		if a.kind != vgc_kind_frames || a.size > vgc_arena_size || a.used + need > a.size {
			continue
		}
		base := a.base + a.used
		unsafe {
			vgc_heap.arenas[i].used += nbytes
		}
		return base, i
	}
	return 0, -1
}

// vgc_arena_owner_me is the arena owner the calling thread carves as: its cache
// index + 1 once it allocated vgc_arena_owner_min bytes (its monotone count,
// alloc_flushed + alloc_delta), else 0 — first fit, the shared tails
// (cx-private#2056). 0 too with the rule off or no cache.
fn vgc_arena_owner_me() int {
	if !vgc_arena_owner_on {
		return 0
	}
	ci := C.vgc_get_cache_idx()
	if ci < 0 {
		return 0
	}
	if vgc_arena_owner_min > 0 {
		c := vgc_cache(ci)
		if c.alloc_flushed + c.alloc_delta < vgc_arena_owner_min {
			return 0
		}
	}
	return ci + 1
}

fn vgc_arena_tail_take(nbytes usize, kind u8) (usize, int) {
	me := vgc_arena_owner_me()
	i := vgc_arena_pick(nbytes, me, vgc_heap.narenas, unsafe { &vgc_heap.arenas[0] },
		vgc_arena_ceiling(), vgc_arena_owner_live, vgc_heap.gc_cycle, kind)
	if i < 0 {
		return 0, -1
	}
	base := vgc_heap.arenas[i].base + vgc_heap.arenas[i].used
	unsafe {
		vgc_heap.arenas[i].used += nbytes
	}
	return base, i
}

// vgc_arena_pick answers the first of the `n` arenas at `arenas` with nbytes of
// tail left, of the request's kind (`kind`: a frame arena for a frame
// request, a small one for a request under the rounding's floor, a plain one
// for the rest; cx-home/v#58), that no other live thread
// carves (`live` answers whether an owner is a registered thread's cache; an
// owner whose last carve is older than vgc_arena_owner_cycles completed cycles
// before `cycle` carves it no more), and makes `me` (the carving thread's cache
// index + 1) its owner, releasing the arena it carved before; -1 when none, so
// a new arena is mapped, unless `n` reached `ceiling`: then the first with room
// whatever its owner or kind. me 0 (the rule off, or no cache) is first fit of
// the kind.
fn vgc_arena_pick(nbytes usize, me int, n int, arenas &VGC_Arena, ceiling int, live fn (int) bool, cycle u64, kind u8) int {
	mut other := -1
	for i in 0 .. n {
		mut a := unsafe { &arenas[i] }
		if a.used + nbytes > a.size || a.nursery {
			continue
		}
		if a.kind != kind {
			if other < 0 {
				other = i
			}
			continue
		}
		if me <= 0 {
			return i
		}
		if a.owner == me {
			a.carve_cycle = cycle
			return i
		}
		if a.owner != 0 && live(a.owner) && a.carve_cycle + vgc_arena_owner_cycles >= cycle {
			if other < 0 {
				other = i
			}
			continue
		}
		vgc_arena_claim(arenas, n, i, me, cycle)
		return i
	}
	if other >= 0 && n + 1 >= ceiling {
		return other
	}
	return -1
}

// vgc_arena_owner_live answers whether arena owner `o` (cache index + 1) is a
// registered thread's cache: an exited thread's arena is free to claim.
fn vgc_arena_owner_live(o int) bool {
	if o <= 0 || o > vgc_heap.ncaches {
		return false
	}
	return unsafe { vgc_cache(o - 1).registered }
}

// vgc_arena_claim makes `me` (cache index + 1) the owner of arena `idx` of the
// `n` at `arenas`, carving at `cycle`, and releases the one it carved before, so
// its tail serves other threads.
fn vgc_arena_claim(arenas &VGC_Arena, n int, idx int, me int, cycle u64) {
	for j in 0 .. n {
		if j != idx && unsafe { arenas[j].owner } == me {
			unsafe {
				arenas[j].owner = 0
			}
		}
	}
	unsafe {
		arenas[idx].owner = me
		arenas[idx].carve_cycle = cycle
	}
}

// vgc_arena_ceiling is the arena count vgc_span_alloc may map (VGC_MAX_ARENAS,
// or the compiled capacity before vgc_init parsed it).
fn vgc_arena_ceiling() int {
	return if vgc_max_arenas_eff > 0 { vgc_max_arenas_eff } else { int(vgc_max_arenas) }
}

fn vgc_span_alloc(npages u32) &VGC_Span {
	return vgc_span_alloc_floor(npages, 0)
}

// vgc_span_alloc_floor is vgc_span_alloc for a request rounded up from floor
// pages (cx-home/v#58, vgc_large_round; floor 0 = not rounded): the rounded
// size is looked for first, in the pool and then the arena tails, and when
// neither serves it the exact size is looked for the same way before an
// arena is carved — the rounding never costs an arena.
fn vgc_span_alloc_floor(npages u32, floor u32) &VGC_Span {
	// Each wait lets one collection's sweep refill the pool; collections can run
	// back to back (an explicit gc_collect loop on a 2-vCPU box), so a few waits
	// are allowed before the carve goes ahead regardless.
	for _ in 0 .. 4 {
		span, waited := vgc_span_alloc_once(npages, floor, true)
		if !waited {
			return span
		}
	}
	last, _ := vgc_span_alloc_once(npages, floor, false)
	return last
}

// vgc_gctrace_carve_emit writes the VGC_GCTRACE=3 carve line (cx-home/v#58's
// diagnostic): a request the pool did not serve, with the pool's bytes and
// its largest hot, cold and oversized spans in pages. vgc_heap.lock held.
// VGC_PoolKinds is the pool read by arena kind for the VGC_GCTRACE=3 carve
// line (cx-home/v#58): the largest hot and cold run of the plain and of the
// frame kind, in pages (vgc_gctrace_kinds_snapshot, under the pool lock), and
// the largest plain and frame arena tail (read at the emit, under the heap
// lock). A reading that says which world carved and what it passed over.
struct VGC_PoolKinds {
mut:
	phot  u32
	pcold u32
	fhot  u32
	fcold u32
}

// vgc_gctrace_kinds_snapshot walks the pool's populated sizes from the top
// under the pool lock and names the largest run of each kind, hot and cold;
// called with no heap lock held (the pool lock comes before it).
fn vgc_gctrace_kinds_snapshot() VGC_PoolKinds {
	mut k := VGC_PoolKinds{}
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	for w := 128; w >= 0; w-- {
		for b := 63; b >= 0; b-- {
			bit := u64(1) << u64(b)
			n := (u32(w) << 6) + u32(b)
			if n == 0 || n > u32(vgc_max_pooled_pages) {
				continue
			}
			if vgc_pool_hot_bits[w] & bit != 0 {
				if k.phot == 0
					&& vgc_pool_first_of_kind(vgc_heap.free_spans[n], vgc_kind_plain) != unsafe { nil } {
					k.phot = n
				}
				if k.fhot == 0
					&& vgc_pool_first_of_kind(vgc_heap.free_spans[n], vgc_kind_frames) != unsafe { nil } {
					k.fhot = n
				}
			}
			if vgc_pool_cold_bits[w] & bit != 0 {
				if k.pcold == 0
					&& vgc_pool_first_of_kind(vgc_heap.free_spans_cold[n], vgc_kind_plain) != unsafe { nil } {
					k.pcold = n
				}
				if k.fcold == 0
					&& vgc_pool_first_of_kind(vgc_heap.free_spans_cold[n], vgc_kind_frames) != unsafe { nil } {
					k.fcold = n
				}
			}
			if k.phot != 0 && k.pcold != 0 && k.fhot != 0 && k.fcold != 0 {
				C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
				return k
			}
		}
	}
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	return k
}

fn vgc_gctrace_carve_emit(npages u32, new_arena int, arena_idx int, kinds VGC_PoolKinds) {
	mut ptail := u32(0)
	mut ftail := u32(0)
	for i in 0 .. vgc_heap.narenas {
		a := unsafe { &vgc_heap.arenas[i] }
		if a.size > vgc_arena_size || a.used > a.size {
			continue
		}
		t := u32((a.size - a.used) / vgc_page_size)
		if a.kind == vgc_kind_frames {
			if t > ftail {
				ftail = t
			}
		} else if a.kind == vgc_kind_plain && t > ptail {
			ptail = t
		}
	}
	mut hot := u32(0)
	mut cold := u32(0)
	for w := 128; w >= 0; w-- {
		for b := 63; b >= 0; b-- {
			bit := u64(1) << u64(b)
			if hot == 0 && vgc_pool_hot_bits[w] & bit != 0 {
				hot = (u32(w) << 6) + u32(b)
			}
			if cold == 0 && vgc_pool_cold_bits[w] & bit != 0 {
				cold = (u32(w) << 6) + u32(b)
			}
		}
	}
	mut over := u32(0)
	mut o := vgc_heap.free_oversized
	for o != unsafe { nil } {
		if o.npages > over {
			over = o.npages
		}
		o = o.next
	}
	C.vgc_gctrace_carve(u64(vgc_heap.gc_cycle), u64(npages), u64(new_arena), u64(arena_idx),
		C.vgc_atomic_load_u64(&vgc_heap.pool_bytes) / 1024,
		C.vgc_atomic_load_u64(&vgc_heap.pool_trimmed_bytes) / 1024, u64(hot), u64(cold), u64(over),
		u64(kinds.phot), u64(kinds.pcold), u64(ptail), u64(kinds.fhot), u64(kinds.fcold),
		u64(ftail))
}

// vgc_span_alloc_once answers the span, and whether it returned nil because it
// waited for a collection in flight instead of carving (may_wait only).
fn vgc_span_alloc_once(npages_in u32, floor u32, may_wait bool) (&VGC_Span, bool) {
	mut npages := npages_in
	mut kinds := VGC_PoolKinds{} // VGC_GCTRACE=3: the pool by kind at the carve (zeros: the first tail served it)
	// cx-home/v#58: the request's arena kind, by the size asked for (the
	// rounded one when rounded; vgc_request_kind): a request under the
	// rounding's floor is small, served by small arenas only (decision 98
	// (a)); a frame request is served by frame arenas only once its size
	// recurs — a frame size asked for once is plain whenever it is asked for:
	// the 300,000-record JSON convert's 3,498-page output buffer, asked for
	// once after its 2,326-page document recurred (the input and the output),
	// carved a frame arena beside a plain tail of 3,840 pages
	// (measure/collector-epic-77, the convert's carve lines) — so the kind is
	// the size's own recurrence; the rest plain.
	kind := vgc_request_kind(npages_in)
	// First try to reuse a free span (cx-private#1910: this thread's stash first)
	mut recycled, mut cold := vgc_get_free_span_cached(C.vgc_get_cache_idx(), npages, kind)
	if recycled == unsafe { nil } && floor != 0 && floor < npages {
		// cx-home/v#58: a pooled span of the exact size, under the rounded one
		recycled, cold = vgc_get_free_span_cached(C.vgc_get_cache_idx(), floor, kind)
		if recycled != unsafe { nil } {
			npages = floor
		}
	}
	mut nbytes := usize(npages) * vgc_page_size
	if recycled != unsafe { nil } {
		vgc_span_recycled_ready(mut recycled, cold, npages)
		return recycled, false
	}

	vgc_pool_lock_counted(&vgc_heap.lock, 1)
	// Try to find space in existing arenas
	mut base, mut arena_idx := vgc_arena_tail_take(nbytes, kind)
	mut new_arena := false
	if base == 0 {
		// No arena tail serves it: a pooled span past the split cap is split
		// now, before a new arena is carved (cx-home/v#58). The pool lock is
		// taken before the heap lock (vgc_span_split's order), so the heap
		// lock is dropped for the lookup and the tails are read again after.
		C.vgc_mutex_unlock(&vgc_heap.lock)
		mut any, mut cold_any := vgc_get_free_span_any(npages, kind)
		if any == unsafe { nil } && floor != 0 && floor < npages {
			any, cold_any = vgc_get_free_span_any(floor, kind)
			if any != unsafe { nil } {
				npages = floor
			}
		}
		if any != unsafe { nil } {
			vgc_span_recycled_ready(mut any, cold_any, npages)
			return any, false
		}
		if vgc_gctrace >= 3 {
			kinds =
				vgc_gctrace_kinds_snapshot() // the pool lock alone: before the heap lock (its order)
		}
		C.vgc_mutex_lock(&vgc_heap.lock)
		base, arena_idx = vgc_arena_tail_take(nbytes, kind)
		if base == 0 && floor != 0 && floor < npages {
			// cx-home/v#58: the rounding never costs an arena — the exact size
			// takes a tail the rounded size missed; when no tail holds either,
			// the fresh arena's carve is the rounded size (the span the next
			// period's drifted request finds)
			nbytes = usize(floor) * vgc_page_size
			base, arena_idx = vgc_arena_tail_take(nbytes, kind)
			if base != 0 {
				npages = floor
			} else {
				nbytes = usize(npages) * vgc_page_size
			}
		}
	}
	if base == 0 && kind == vgc_kind_frames {
		// cx-home/v#58: a frame with nothing of its kind takes a plain pooled
		// run before an arena is carved — its own first period's run (the size
		// was plain until it recurred), or a merged cold run of the plain
		// world. Served by its kind alone, the writer's 2,304-page frame
		// carved a frame arena beside a hot plain run of 5,872 pages, and its
		// 4,864-, 6,144- and 5,120-page frames beside plain cold runs of
		// 6,168–6,293 pages (measure/collector-epic-77, G-1's carve lines at
		// cycles 117, 154, 321 and 399). And with no plain run of its length
		// either, it takes a plain TAIL before an arena is carved — the rounded
		// size, then the exact one, after its own kind's tail at the exact size
		// (vgc_round_fits_the_tail_test.v): the 300,000-record JSON convert's
		// two recurring frames (the 2,326-page document's second request, its
		// first live; the 3,584-page output buffer) carved a frame arena each
		// beside plain tails of 3,840–4,991 pages, 4 arenas against 2
		// (measure/collector-epic-78, the convert's carve lines). The frame
		// arenas open once the plain tails are spent, and a frame placed in a
		// plain tail keeps its run for its size there (vgc_pool_keeps_size),
		// where the next period's request finds it (the plain pool above);
		// vgc_frame_takes_the_plain_tail_test.v.
		C.vgc_mutex_unlock(&vgc_heap.lock)
		mut plain, mut cold_plain := vgc_get_free_span_any(npages, vgc_kind_plain)
		if plain == unsafe { nil } && floor != 0 && floor < npages {
			plain, cold_plain = vgc_get_free_span_any(floor, vgc_kind_plain)
			if plain != unsafe { nil } {
				npages = floor
			}
		}
		if plain != unsafe { nil } {
			vgc_span_recycled_ready(mut plain, cold_plain, npages)
			return plain, false
		}
		C.vgc_mutex_lock(&vgc_heap.lock)
		base, arena_idx = vgc_arena_tail_take(nbytes, kind)
		if base == 0 {
			base, arena_idx = vgc_arena_tail_take(nbytes, vgc_kind_plain)
			if base == 0 && floor != 0 && floor < npages {
				nbytes = usize(floor) * vgc_page_size
				base, arena_idx = vgc_arena_tail_take(nbytes, vgc_kind_plain)
				if base != 0 {
					npages = floor
				} else {
					nbytes = usize(npages) * vgc_page_size
				}
			}
		}
	}
	if base == 0 && kind == vgc_kind_plain {
		// cx-home/v#58: the mirror of the frames' rule above — a plain request
		// (from the rounding's floor up: a request under it is small, and
		// takes nothing of the other kinds) with no plain run of its length
		// and no plain tail takes a FRAME tail before an arena is carved (the
		// rounded size, then the exact one). The 300,000-record JSON convert's
		// 3,584-page output buffer (asked for once: plain) carved a fourth
		// arena beside a frame arena's 12,032-page tail, and the batch
		// writer's 1,920-page buffer its eighth beside frame tails
		// (measure/collector-epic-79, the convert's and G-1's carve lines).
		// Under the floor a request carves a small arena: its kind is many
		// and small, and a frame arena's tail is the frames' growth
		// (vgc_frame_arena_placement_test.v) — so the plain request
		// takes only the room past the frames': the tail left after it still
		// holds the largest recurring frame size (vgc_frame_tail_past_room;
		// vgc_round_fits_the_tail_test.v's once-asked 3900-page buffer leaves
		// the 3968-page tail to the frame's exact size);
		// vgc_plain_takes_the_frame_tail_test.v.
		base, arena_idx = vgc_frame_tail_past_room(nbytes)
		if base == 0 && floor != 0 && floor < npages {
			nbytes = usize(floor) * vgc_page_size
			base, arena_idx = vgc_frame_tail_past_room(nbytes)
			if base != 0 {
				npages = floor
			} else {
				nbytes = usize(npages) * vgc_page_size
			}
		}
	}
	if base == 0 && kind == vgc_kind_small {
		// cx-home/v#58: a small request with nothing of its kind — no small
		// tail, no small pooled span, no small kept run with a tail to give —
		// takes a PLAIN kept run's tail before an arena is carved, when the
		// run's remainder still holds every recurring size it is kept for
		// (vgc_get_plain_kept_tail: the small world's own kept-tail rule read
		// across the kinds), then a plain arena's tail. Served by its kind
		// alone, the batch writer's 1-, 30-, 65- and 87-page requests carved
		// three small arenas a run beside plain cold runs of 6,464–8,181
		// pages and plain tails of 219–1,648 pages (measure/collector-epic-82,
		// the G runs' carve lines at cycles 96, 126, 200, 208, 265, 414 and
		// 436): a small arena is 64 MB resident as touched; the piece off a
		// kept run's tail is the run's slack past its recurring sizes, and
		// the run is the one its next period finds. The plain pool's other
		// spans are never split for a small request (the best fit off a
		// large run cut the writer's free pages into pieces no buffer fits;
		// da91821df6). vgc_small_request_takes_plain_tail_test.v.
		C.vgc_mutex_unlock(&vgc_heap.lock)
		mut ptail, mut cold_ptail := vgc_get_plain_kept_tail(npages)
		if ptail != unsafe { nil } {
			vgc_span_recycled_ready(mut ptail, cold_ptail, npages)
			return ptail, false
		}
		C.vgc_mutex_lock(&vgc_heap.lock)
		base, arena_idx = vgc_arena_tail_take(nbytes, vgc_kind_plain)
	}
	if vgc_gctrace >= 3 && base != 0 {
		vgc_gctrace_carve_emit(npages, 0, arena_idx, kinds)
	}
	if base != 0 && npages <= u32(vgc_max_pooled_pages) {
		// An in-arena carve of a pooled size: the pool held no span covering
		// it. Beside an idle pool that is the v#14 ratchet — ask the next sweep
		// to merge the pool's idle runs (cx-home/v#14).
		vgc_idle_defrag_request(nbytes)
	}
	// Allocate new arena if needed
	if base == 0 {
		if may_wait && vgc_carve_waits() {
			C.vgc_mutex_unlock(&vgc_heap.lock)
			vgc_wait_gc_done()
			return unsafe { nil }, true
		}
		if vgc_grow_gate_defers(nbytes) {
			// The grow gate's collection is the retry's one chance to find a run:
			// the reclaim-and-retry loop that follows holds vgc_grow_gate_hold, so
			// the frag gate stands down there and the retry carves. When the pool
			// could hold the request, that collection defragments too (cx-home/v#12).
			if vgc_frag_pool_covers(nbytes) {
				C.vgc_atomic_store_u32(&vgc_defrag_pending, 1)
			}
			C.vgc_mutex_unlock(&vgc_heap.lock)
			return unsafe { nil }, false
		}
		if vgc_frag_gate_defers(nbytes) {
			C.vgc_mutex_unlock(&vgc_heap.lock)
			return unsafe { nil }, false
		}
		// cx-home/v#90: before the heap's first mapping, no arena may be mapped
		// over a page the thread's registers or stack already name (vgc_platform.h)
		C.vgc_preheap_guard_once()
		asize := if nbytes > vgc_arena_size { nbytes } else { vgc_arena_size }
		mut mem := unsafe { nil }
		if vgc_test_arena_hint != 0 {
			mem = vgc_test_arena_map(asize)
		} else {
			// page-aligned: the cards index absolute addresses (cx-home/cx-core-code#282)
			mem = C.vgc_os_alloc_aligned(asize, vgc_page_size)
		}
		if mem == unsafe { nil } {
			C.vgc_mutex_unlock(&vgc_heap.lock)
			return unsafe { nil }, false
		}
		arena_idx = vgc_heap.narenas
		// <=0 means vgc_init has not run yet (the _vinit allocation window) —
		// fall back to the compiled capacity; VGC_MAX_ARENAS cannot apply before
		// the env is parsed and a boot-time arena carve must never fail early.
		mut max_arenas := vgc_max_arenas_eff
		if max_arenas <= 0 {
			max_arenas = int(vgc_max_arenas)
		}
		if arena_idx >= max_arenas {
			C.vgc_os_free(mem, asize)
			C.vgc_mutex_unlock(&vgc_heap.lock)
			return unsafe { nil }, false
		}
		// Out-of-line page->span map (cx #282, see VGC_Arena.page_span): one slot
		// per page of the ACTUAL arena size (an oversized single-object arena gets
		// a proportionally larger map). mmap-zeroed; never freed.
		nmap := asize / vgc_page_size
		psmem := C.vgc_os_alloc(usize(sizeof(voidptr)) * nmap)
		if psmem == unsafe { nil } {
			C.vgc_os_free(mem, asize)
			C.vgc_mutex_unlock(&vgc_heap.lock)
			return unsafe { nil }, false
		}
		// cx-home/v#56 lever 10: the cards by chunk (vgc_chunk_cards) — a
		// table for every chunk the arena touches that has none yet
		$if vgc_concurrent ? {
			if C.vgc_chunk_cards_register(usize(mem), asize) == 0 {
				C.vgc_os_free(psmem, usize(sizeof(voidptr)) * nmap)
				C.vgc_os_free(mem, asize)
				C.vgc_mutex_unlock(&vgc_heap.lock)
				return unsafe { nil }, false
			}
		}
		unsafe {
			vgc_heap.arenas[arena_idx].base = usize(mem)
			vgc_heap.arenas[arena_idx].size = asize
			vgc_heap.arenas[arena_idx].used = nbytes
			vgc_heap.arenas[arena_idx].page_span = &&VGC_Span(psmem)
			vgc_heap.arenas[arena_idx].owner = 0
			vgc_heap.arenas[arena_idx].kind = kind
		}
		if vgc_arena_owner_on && asize == vgc_arena_size {
			me := vgc_arena_owner_me()
			if me > 0 {
				vgc_arena_claim(unsafe { &vgc_heap.arenas[0] }, arena_idx + 1, arena_idx, me,
					vgc_heap.gc_cycle)
			}
		}
		// narenas is NOT bumped here: it is the publication point for this whole
		// arena (base/size/used + the page_span map filled below) and must be
		// stored with RELEASE only after all of that is written — see the atomic
		// store just before the unlock. Bumping it here (a plain write, before the
		// page map existed) is the data race vgc_find_span hit.
		new_arena = true
		base = usize(mem)
		if vgc_gctrace >= 3 {
			vgc_gctrace_carve_emit(npages, 1, arena_idx, kinds)
		}
		// Register in address map for O(1) lookup
		C.vgc_addr_map_register(usize(mem), asize, arena_idx)
		// Update global arena bounds for fast pointer rejection
		if vgc_arena_lo == 0 || base < vgc_arena_lo {
			vgc_arena_lo = base
		}
		arena_end := base + asize
		if arena_end > vgc_arena_hi {
			vgc_arena_hi = arena_end
		}
	}

	// Create span metadata (we hold vgc_heap.lock): a recycled descriptor off the
	// meta free list, else the bump slab — vgc_new_span_desc registers fresh ones
	// in allspans, recycled ones kept their slot (cx #360). Previously this was a
	// per-carve mmap() — a syscall under the heap lock that lengthened the hold
	// and drove new-span-carve contention under alloc-heavy [par] (B18).
	span := vgc_new_span_desc()
	if span == unsafe { nil } {
		C.vgc_mutex_unlock(&vgc_heap.lock)
		return unsafe { nil }, false
	}
	unsafe {
		slot := span.slot // the allspans slot survives the reset (cx-home/v#15)
		C.memset(span, 0, sizeof(VGC_Span))
		span.slot = slot
		span.base = base
		span.npages = npages
		// in_use stays FALSE until the span is fully initialized (vgc_span_init /
		// vgc_alloc_large set it true at the end). The collector skips !in_use spans,
		// so a span published in allspans below but still being initialized by a
		// (possibly suspended) mutator is never swept/cleared mid-build.
		// Stamp the current GC cycle so that even after in_use flips true, a sweep in
		// the same cycle won't reclaim it as empty before its first object is
		// allocated (alloc_count 0). See vgc_sweep_span's sweep_gen guard.
		vgc_perm_unsettle(span) // https://github.com/cx-home/v/issues/124: acquired
		span.sweep_gen = u32(vgc_heap.gc_cycle)
		C.vgc_atomic_store_u32(&span.inflight, 1) // cx-home/v#37: in flight until the owner holds it
	}
	// Register span in arena's page map (out-of-line — see VGC_Arena.page_span;
	// sized size/vgc_page_size, so the bound is the arena's own page count, not
	// the fixed vgc_pages_per_arena — oversized arenas are fully mapped).
	if arena_idx >= 0 {
		map_pages := vgc_heap.arenas[arena_idx].size / vgc_page_size
		page_start := (base - vgc_heap.arenas[arena_idx].base) / vgc_page_size
		for p in 0 .. npages {
			pidx := page_start + p
			if pidx < map_pages {
				// RELEASE-store the page_span slot (paired with the ACQUIRE load in
				// vgc_find_span). A span carved from an EXISTING arena does NOT bump
				// narenas, so the narenas release/acquire publication does not cover
				// these slot writes; without this, vgc_find_span (called lock-free by
				// vgc_free/vgc_realloc in the mutator hot path, concurrently with this
				// locked writer) races the plain store -> stale/garbage span -> heap
				// corruption (round-1 crash under concurrent HTTP teardown churn).
				unsafe {
					C.vgc_atomic_store_u64(&u64(voidptr(&vgc_heap.arenas[arena_idx].page_span[pidx])),
						u64(voidptr(span)))
				}
			}
		}
	}

	// (allspans registration happened inside vgc_new_span_desc — fresh descriptors
	// are appended there under the same vgc_heap.lock hold; recycled descriptors
	// never left the registry.)

	// cx-home/v#58: a stash-sized request the tail served while the pool held
	// a span its cap kept whole — the batch comes off the tail too, into the
	// thread's stash, so the refill keeps its one lock take per batch
	// (cx-home/v#40; vgc_span_stash_split_test). A stashed span's state:
	// in_use false, pooled false, on no list, not in flight (VGC_Cache.tpool).
	if arena_idx >= 0 && npages <= u32(vgc_tpool_max_pages)
		&& vgc_pool_first_at_least(npages + 1) != 0 {
		ci := C.vgc_get_cache_idx()
		if ci >= 0 && ci < vgc_heap.ncaches {
			mut c := unsafe { vgc_cache(ci) }
			for _ in 1 .. vgc_tpool_batch(npages, c.alloc_flushed + c.alloc_delta) {
				base2, idx2 := vgc_arena_tail_take(nbytes, kind)
				if base2 == 0 {
					break
				}
				mut extra := vgc_new_span_desc()
				if extra == unsafe { nil } {
					unsafe {
						vgc_heap.arenas[idx2].used -= nbytes
					}
					break
				}
				unsafe {
					eslot := extra.slot
					C.memset(extra, 0, sizeof(VGC_Span))
					extra.slot = eslot
					extra.base = base2
					extra.npages = npages
					vgc_perm_unsettle(extra) // https://github.com/cx-home/v/issues/124: acquired
					extra.sweep_gen = u32(vgc_heap.gc_cycle)
				}
				vgc_span_repoint_pages(idx2, base2, npages, extra)
				unsafe {
					extra.next = c.tpool[npages]
					c.tpool[npages] = extra
				}
				c.tpool_n++
			}
		}
	}

	// Publish a newly-added arena to the LOCK-FREE readers (vgc_find_span /
	// vgc_get_obj_size) with a RELEASE store, as the LAST write — after arenas[idx]
	// (base/size/used) AND its page_span map are fully written. Those readers load
	// narenas with ACQUIRE, so observing the bumped count guarantees they also
	// observe the fully-initialized arena + page map. Previously narenas was a plain
	// write bumped before the page map existed, so a concurrent lock-free reader
	// could see narenas grow and then read a stale base/size or a nil page_span ->
	// wrong/missing span -> heap corruption (TSan: data race on global vgc_heap,
	// vgc_find_span read vs vgc_span_alloc write; reproduced via concurrent HTTP
	// teardown churn, crashed in the request path). Doing it last also makes every
	// early-return above leave narenas consistent (the half-built arena is simply
	// never published).
	if new_arena {
		unsafe {
			C.vgc_atomic_store_u32(&u32(voidptr(&vgc_heap.narenas)), u32(arena_idx + 1))
		}
	}

	C.vgc_mutex_unlock(&vgc_heap.lock)
	if npages >= u32(vgc_pool_merge_min) || vgc_committed_above_goal() {
		// A large carve: vgc_get_free_span found no pooled span covering the
		// request, so these fresh pages would sit beside whatever the pool holds
		// idle — offset them (RTMEM-1 (2), vgc_pool_compensate). No lock is held
		// here; the in_use=false span is invisible to the sweep meanwhile.
		vgc_pool_compensate(u64(nbytes))
	}
	return span, false
}

// vgc_test_arena_map maps an arena at the test hook's address (cx-home/v#69,
// VGC_TEST_ARENA_HINT) and moves the hook past it, a 64 MB gap between arenas;
// under the heap lock, as every carve is.
fn vgc_test_arena_map(asize usize) voidptr {
	mem := C.vgc_os_alloc_at_aligned(asize, vgc_test_arena_hint, vgc_page_size)
	vgc_test_arena_hint += (asize + vgc_arena_size - 1) / vgc_arena_size * vgc_arena_size + vgc_arena_size
	return mem
}

// vgc_nursery_reserve_range reserves the nursery's address range at vgc_init
// (cx-home/v#56 lever 7; the doc at vgc_nursery_base): nothing is committed
// until the bump reaches it. A failed reservation leaves the nursery off.
fn vgc_nursery_reserve_range() {
	C.vgc_preheap_guard_once() // cx-home/v#90, as the carve's mapping
	mem := C.vgc_os_reserve_aligned(vgc_nursery_reserve, vgc_page_size)
	if mem == unsafe { nil } {
		return
	}
	vgc_nursery_base = usize(mem)
	vgc_nursery_end = vgc_nursery_base + vgc_nursery_reserve
	vgc_nursery_next = vgc_nursery_base
}

// vgc_nursery_alloc carves a span of npages from the nursery's bump
// (cx-home/v#56 lever 7): the current nursery arena's tail, or the next chunk
// of the range committed and published as an arena (the page map, the cards
// and the address map as vgc_span_alloc_once's carve does; narenas stored
// RELEASE last). The span is published as a carve is: in_use false, in
// flight, its pages pointed at it. Nil when the range is spent or no arena,
// map or descriptor can be had: the caller carves from the general arenas.
fn vgc_nursery_alloc(npages u32) &VGC_Span {
	nbytes := usize(npages) * vgc_page_size
	C.vgc_mutex_lock(&vgc_heap.lock)
	mut idx := vgc_nursery_cur
	mut new_arena := false
	if idx < 0 || vgc_heap.arenas[idx].used + nbytes > vgc_heap.arenas[idx].size {
		if vgc_nursery_next + vgc_arena_size > vgc_nursery_end
			|| vgc_heap.narenas >= vgc_arena_ceiling() {
			C.vgc_mutex_unlock(&vgc_heap.lock)
			return unsafe { nil }
		}
		mem := voidptr(vgc_nursery_next)
		if C.vgc_os_commit(mem, vgc_arena_size) == 0 {
			C.vgc_mutex_unlock(&vgc_heap.lock)
			return unsafe { nil }
		}
		nmap := vgc_arena_size / vgc_page_size
		psmem := C.vgc_os_alloc(usize(sizeof(voidptr)) * nmap)
		if psmem == unsafe { nil } {
			C.vgc_mutex_unlock(&vgc_heap.lock)
			return unsafe { nil }
		}
		$if vgc_concurrent ? {
			if C.vgc_chunk_cards_register(usize(mem), vgc_arena_size) == 0 {
				C.vgc_os_free(psmem, usize(sizeof(voidptr)) * nmap)
				C.vgc_mutex_unlock(&vgc_heap.lock)
				return unsafe { nil }
			}
		}
		idx = vgc_heap.narenas
		unsafe {
			vgc_heap.arenas[idx].base = usize(mem)
			vgc_heap.arenas[idx].size = vgc_arena_size
			vgc_heap.arenas[idx].used = 0
			vgc_heap.arenas[idx].page_span = &&VGC_Span(psmem)
			vgc_heap.arenas[idx].owner = 0
			vgc_heap.arenas[idx].nursery = true
			// cx-home/v#58's kinds: a nursery arena holds class spans only — requests under
			// the rounding's floor — so it is a small arena, and its pooled spans answer the
			// small requests the class refills make (vgc_request_kind)
			vgc_heap.arenas[idx].kind = vgc_kind_small
		}
		vgc_nursery_next += vgc_arena_size
		vgc_nursery_cur = idx
		new_arena = true
		C.vgc_addr_map_register(usize(mem), vgc_arena_size, idx)
		if vgc_arena_lo == 0 || usize(mem) < vgc_arena_lo {
			vgc_arena_lo = usize(mem)
		}
		if usize(mem) + vgc_arena_size > vgc_arena_hi {
			vgc_arena_hi = usize(mem) + vgc_arena_size
		}
		if vgc_gctrace >= 3 {
			vgc_gctrace_carve_emit(npages, 1, idx, VGC_PoolKinds{})
		}
	}
	base := vgc_heap.arenas[idx].base + vgc_heap.arenas[idx].used
	unsafe {
		vgc_heap.arenas[idx].used += nbytes
	}
	span := vgc_new_span_desc()
	if span == unsafe { nil } {
		unsafe {
			vgc_heap.arenas[idx].used -= nbytes
		}
		if new_arena {
			unsafe {
				C.vgc_atomic_store_u32(&u32(voidptr(&vgc_heap.narenas)), u32(idx + 1))
			}
		}
		C.vgc_mutex_unlock(&vgc_heap.lock)
		return unsafe { nil }
	}
	unsafe {
		slot := span.slot
		C.memset(span, 0, sizeof(VGC_Span))
		span.slot = slot
		span.base = base
		span.npages = npages
		vgc_perm_unsettle(span) // https://github.com/cx-home/v/issues/124: acquired
		span.sweep_gen = u32(vgc_heap.gc_cycle)
		C.vgc_atomic_store_u32(&span.inflight, 1)
	}
	vgc_span_repoint_pages(idx, base, npages, span)
	if new_arena {
		unsafe {
			C.vgc_atomic_store_u32(&u32(voidptr(&vgc_heap.narenas)), u32(idx + 1))
		}
	}
	C.vgc_mutex_unlock(&vgc_heap.lock)
	return span
}

// Initialize a span for a specific size class
fn vgc_span_init(mut span VGC_Span, class_idx u8, noscan bool) {
	span.pborn = false
	size := C.vgc_get_class_size(int(class_idx))
	npages := C.vgc_get_class_npages(int(class_idx))
	nobjs := C.vgc_get_class_nobjs(int(class_idx))
	$if vgc_closonly ? || vgc_verify ? {
		// cx-home/v#105 S8: the closure verifiers read every allocated, marked slot,
		// noscan ones too. A slot is claimed (alloc bit, and the mark bit while a
		// cycle runs) before its allocator's memset, and a thread stopped between
		// the two leaves the previous size class's words in it: the S8 soak's two
		// NOSCAN 'c105' lines (free_index = slot + 1). A span handed out again starts
		// zeroed under these debug flags; the collector never reads a noscan slot, so
		// the default build is unchanged.
		unsafe { C.memset(voidptr(span.base), 0, usize(npages) * usize(vgc_page_size)) }
	}

	span.class_idx = class_idx
	span.noscan = noscan
	span.elem_size = size
	span.npages = npages
	span.nelems = nobjs
	span.free_index = 0
	span.alloc_count = 0
	span.is_tiny = false // reset on (re)use; set true only when the tiny allocator carves a packed block
	span.dirty = 0 // concurrent mark: a recycled span starts clean
	span.born = 0
	// cx-home/v#15: a recycled span holds no permanent object (its buffer stays)
	vgc_perm_unsettle(span) // https://github.com/cx-home/v/issues/124
	span.perm = 0
	$if vgc_cm_verify ? {
		vgc_cmv_shadow_reset(span) // https://github.com/cx-home/v/issues/132
		vgc_cmv_fh_reset(span) // https://github.com/cx-home/v/issues/121 S1f
	}
	if span.perm_bits != unsafe { nil } {
		unsafe { C.memset(span.perm_bits, 0, 272) }
	}
	span.perm_cand = unsafe { nil } // born after the epoch: no candidate

	// Bitmaps are inline in the span (alloc_buf/mark_buf); point the working pointers
	// at them and zero the bytes in use. nobjs <= 1024 -> bitmap_size <= 128 <= 136,
	// so the inline buffers always suffice. No allocation, no syscalls on reuse.
	bitmap_size := (nobjs + 7) / 8
	$if vgc_birthcheck ? {
		// span (re)init wipes the whole bitmap — if any thread's watched bit lives
		// in these bytes, this recycle is the clearer (0xc1ea3).
		for wb in 0 .. int(bitmap_size) {
			vgc_bw_check(usize(voidptr(unsafe { &span.alloc_buf[0] })) + usize(wb), 0xff, 0xc1ea3)
		}
	}
	unsafe {
		span.alloc_bits = &span.alloc_buf[0]
		span.mark_bits = &span.mark_buf[0]
		C.memset(span.alloc_bits, 0, bitmap_size)
		C.memset(span.mark_bits, 0, bitmap_size)
	}
	// PUBLISH the span as live ONLY now that it is fully built (class/size/nelems +
	// zeroed bitmaps). in_use is the "fully initialized" flag: the collector's
	// clear-mark / count-marked / sweep all skip !in_use, so until this store a span
	// already in allspans (and a mutator possibly suspended right here) is invisible
	// to collection -> no half-built span is ever swept or cleared.
	// the in-use bit goes up BEFORE in_use: a collector that stops the world
	// between the two sees the bit, and the walk's own in_use test skips the span
	C.vgc_atomic_fetch_or_u8(unsafe { &vgc_heap.inuse_bits[span.slot >> 3] },
		u8(1 << (span.slot & 7)))
	span.in_use = true
}

// Find a free slot in a span and allocate it
// Alloc-black hook (concurrent mark only): a newly allocated object during the
// concurrent mark phase must have its mark bit set so the cycle's sweep does not
// reclaim it. It is marked BLACK (not enqueued): its bytes are zero-filled (no
// pointers to scan) or are filled by subsequent stores, each of which hits the
// write barrier. Atomic test_and_set because the collector may concurrently shade
// a different object sharing the same mark_bits byte. Compiled out (and the
// gc_phase load skipped) under the default build.
// cx-private#1910 cut 1: a birth during the concurrent middle (see vgc_cm_born).
// Thread-private until 256 KB, then one atomic add; past the bound the
// allocators are told to wait (vgc_cm_cut, read at the pacer poll).
@[inline]
fn vgc_cm_born_add(n u64) {
	$if vgc_concurrent ? {
		idx := C.vgc_get_cache_idx()
		if idx < 0 {
			C.vgc_atomic_add_u64(&vgc_cm_born, n)
		} else {
			unsafe {
				vgc_cache(idx).born_delta += n
				if vgc_cache(idx).born_delta < vgc_cm_born_flush {
					return
				}
				C.vgc_atomic_add_u64(&vgc_cm_born, vgc_cache(idx).born_delta)
				vgc_cache(idx).born_delta = 0
			}
		}
		// (the add's return differs between the platform macros: a load)
		if vgc_cm_born_bound != 0 && C.vgc_atomic_load_u64(&vgc_cm_born) >= vgc_cm_born_bound {
			C.vgc_atomic_store_u32(&vgc_cm_cut, 1)
		}
	}
}

// cx-private#1910 cut 1: the throttle. Once the middle's births reach their
// bound (vgc_cm_born_add raised vgc_cm_cut) an allocating mutator waits at its
// pacer poll until the middle ends — the markers keep the cores and finish the
// mark beside the mutators that do not allocate, so the termination stop
// stays the roots and the re-scan, not the mark (stopping the markers instead
// moved the rest of the mark under the stop: the door at load 40 lost every
// probe to the backoff and ran stop-the-world at pause p50 22 ms against 9.6).
// The collector (the owner) never waits; the wait parks at the stop like any
// poll (gc_stop_flag), and the collector lowers vgc_cm_cut under stop 2.
fn vgc_cm_throttle() {
	$if vgc_concurrent ? {
		ci := C.vgc_get_cache_idx()
		if ci < 0 || ci == vgc_gc_owner {
			return
		}
		for C.vgc_atomic_load_u32(&vgc_cm_cut) != 0
			&& C.vgc_atomic_load_u32(&vgc_heap.gc_phase) == vgc_phase_mark {
			if C.vgc_atomic_load_u32(&vgc_heap.gc_stop_flag) != 0 {
				vgc_safepoint()
			} else {
				C.vgc_yield()
			}
		}
	}
}

@[inline]
fn vgc_alloc_black_hook(span &VGC_Span, obj_idx u32) {
	// ALLOC-BLACK IS UNCONDITIONAL (was gated behind vgc_concurrent). Rationale
	// (#57/#58/#63/#145): the STW backstop assumes every mutator is frozen through
	// mark+sweep, so an allocation during a cycle "cannot happen" and needs no
	// mark. But the OS suspend is not perfectly airtight — pthread_kill can
	// transiently fail / a mach port can be momentarily unresolvable, and the
	// collector then proceeds treating that peer as gone (tags 0xdead2/5). A peer
	// that is actually alive keeps allocating; its new object gets an alloc bit
	// but, mark having already run, no mark bit -> it lands in `garbage` and sweep
	// frees it WHILE LIVE (born_dcyc==0, bit-watch 0xc1ea2 = swept-at-birth; the
	// root cause of the concurrent-worker UAF). Marking every object born while a
	// GC is in progress makes such a slipped allocation survive the sweep. Under a
	// genuinely stopped world this branch never runs (gc_phase==off on the alloc
	// fast path), so it is zero-cost in the common case and a pure soundness floor
	// otherwise. Independent of, and complementary to, the atomic sweep write-back
	// and the suspend-retry fix.
	$if vgc_allocblack_off ? {
		return
	}
	if C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off {
		if span.mark_bits != unsafe { nil } {
			// ATOMIC OR, not vgc_bitmap_test_and_set (a plain read-modify-write):
			// this hook runs in MUTATOR context — concurrently with other mutators
			// allocating neighbors in the same mark byte (the post-release window
			// where gc_stop_flag is already 0 but gc_phase is not yet off) and,
			// in the slipped-mutator case, with the collector's own marking. A
			// torn mark byte here ERASES freshly-set neighbor marks => sweep
			// frees live objects — worse than no hook at all.
			mask := u8(1) << (obj_idx & 7)
			// https://github.com/cx-home/v/issues/114 Y6: under the young regime
			// the birth's address goes into this thread's slot BEFORE the mark
			// bit is set. The allocation has not computed the address yet
			// (vgc_span_alloc_obj returns it after this hook), so a thread a
			// stop finds between here and that return holds only the span and
			// the index: no stack, register or spill word names the object, the
			// cycle's end empties the birth list, and the object — old, its
			// initialising stores without a card — was on no list the next
			// minor scans. The cycle's end reads this word (vgc_young_age_note).
			// The guard is the mode, not vgc_young_on: a full cycle can arm the
			// regime at the very stop the birth is in flight across. The regime
			// off (VGC_YOUNG=0, the default): one compare.
			if vgc_young_mode != 0 && !span.noscan {
				yci := C.vgc_get_cache_idx()
				if yci >= 0 {
					unsafe {
						vgc_cache(yci).young_born_last = ~(span.base +
							usize(obj_idx) * usize(span.elem_size))
					}
				}
			}
			old := unsafe {
				C.vgc_atomic_fetch_or_u8(&u8(voidptr(usize(span.mark_bits) + usize(obj_idx >> 3))), mask)
			}
			$if vgc_concurrent ? {
				// alloc-GRAY (cx-private#1910): the newborn's span is re-scanned at
				// termination, so whatever fills the object after this point —
				// stores of a decl_assign, a memdup, a realloc copy — is seen
				// without a barrier. One flag per span, set once per cycle.
				if !span.noscan && C.vgc_atomic_load_u32(&span.born) == 0 {
					unsafe {
						C.vgc_atomic_store_u32(&(&VGC_Span(span)).born, 1)
					}
				}
				// cut 1: a bit this hook set (not one the markers reached first)
				// is a birth the count will read as marked
				if (old & mask) == 0 {
					vgc_cm_born_add(u64(span.elem_size))
				}
			}
			$if vgc_young_born_gap ? {
				// TEETH KNOB (testing only; https://github.com/cx-home/v/issues/155):
				// the birth stays between its mark bit and its entry in the birth
				// list long enough for a stop to land there: an old object on no
				// list, its words the last tenant's (vgc_young_age_scan reads it;
				// vgc_young_old_neighbours_test.v)
				if vgc_young_on != 0 && !span.noscan {
					mut spin := u64(0)
					for _ in 0 .. 20000 {
						spin += C.vgc_atomic_load_u64(&vgc_young_born_n)
					}
					if spin == 0xffffffffffffffff {
						C.vgc_say(0x192f, spin)
					}
				}
			}
			// https://github.com/cx-home/v/issues/114 Y5: under the young regime
			// this birth is old (marked) with no stop naming it and its
			// initialising stores carry no card: it goes on the list the next
			// minor scans whole (vgc_young_born_note). The regime off: one compare.
			if vgc_young_on != 0 && (old & mask) == 0 {
				vgc_young_born_note(span, obj_idx)
			}
			$if vgc_young_born_spin ? {
				// TEETH KNOB (testing only; https://github.com/cx-home/v/issues/114
				// Y6): the birth stays in flight — marked and listed, its address
				// not yet computed by the allocation — long enough for a stop to
				// land here, which is the case vgc_young_born_test's spin arm reads
				// (vgc_young_auto: the arming rule's stops as well, before the regime runs;
				// vgc_young_arm_test.v)
				if (vgc_young_on != 0 || vgc_young_auto) && !span.noscan {
					mut spin := u64(0)
					for _ in 0 .. 20000 {
						spin += C.vgc_atomic_load_u64(&vgc_young_born_n)
					}
					if spin == 0xffffffffffffffff {
						C.vgc_say(0x1924, spin)
					}
				}
			}
		}
	} else {
		$if vgc_pborn_park ? {
			// TEETH KNOB (testing only; https://github.com/cx-home/v/issues/134
			// slice V5b): the phase read off above, the address not formed yet
			vgc_pborn_park_here(span)
		}
	}
}

fn vgc_span_alloc_obj(mut span VGC_Span) voidptr {
	if span.alloc_bits == unsafe { nil } {
		return unsafe { nil }
	}
	start_idx := span.free_index
	// The fast path (cx-home/v#15 lever 3): a span the cache hands out is
	// carved fresh or swept, and its slots above the hint are free in nearly
	// every allocation — the hint's own slot is claimed with one load and one
	// atomic OR, no byte scan, no pass bookkeeping. A taken slot (a stale
	// hint, a racing claim) falls through to the scan below, which is the
	// same claim over every slot. The slow path's forensics (vgc_birthcheck)
	// stay on the scan: a -d vgc_birthcheck build takes the scan for every
	// slot, so its checks see every birth.
	$if !vgc_birthcheck ? {
		if start_idx < span.nelems {
			fast_byte := start_idx >> 3
			fast_mask := u8(1) << (start_idx & 7)
			if (unsafe { span.alloc_bits[fast_byte] } & fast_mask) == 0 {
				old := unsafe {
					C.vgc_atomic_fetch_or_u8(&u8(voidptr(usize(span.alloc_bits) + usize(fast_byte))),
						fast_mask)
				}
				if (old & fast_mask) == 0 {
					unsafe { C.vgc_atomic_add_u32(&u32(voidptr(&span.alloc_count)), 1) }
					span.free_index = start_idx + 1
					vgc_alloc_black_hook(span, start_idx)
					return unsafe { voidptr(span.base + usize(start_idx) * usize(span.elem_size)) }
				}
			}
		}
	}
	nbytes := (span.nelems + 7) >> 3
	start_byte := start_idx >> 3
	end_byte := (start_idx + 7) >> 3
	for pass in 0 .. 2 {
		mut byte_idx := if pass == 0 { start_byte } else { u32(0) }
		limit := if pass == 0 { nbytes } else { end_byte }
		for byte_idx < limit {
			bit_base := byte_idx << 3
			mut b := unsafe { span.alloc_bits[byte_idx] }
			if b == 0xFF {
				byte_idx++
				continue
			}
			// start_idx is only a search HINT: pass 0 begins at the start byte's
			// start_bit to skip already-allocated low slots. Pass 1 is the wrap-around
			// that re-covers [0, start_byte]; it MUST scan the start byte from bit 0,
			// else bits [0, start_bit) of the start byte are scanned in NEITHER pass.
			// A span whose free_index points past a still-free low slot (e.g. a stale
			// free_index vs a concurrent cross-thread free) would then report "full"
			// with room left -> vgc_span_alloc_obj nil -> vgc_malloc nil -> &T{} NULL
			// -> caller null-deref. Single-byte spans (small nelems) hit this whenever
			// free_index == nelems. The `pass == 0 &&` guard closes it.
			start_bit := if pass == 0 && byte_idx == start_byte { start_idx & 7 } else { u32(0) }
			for bit := start_bit; bit < u32(8); bit++ {
				i := bit_base + bit
				if i >= span.nelems {
					break
				}
				mask := u8(1) << bit
				if (b & mask) == 0 {
					// Atomically claim this slot. The set must be an atomic OR (not a
					// plain RMW of the byte): a concurrent cross-thread vgc_free clears
					// another bit in the SAME byte under central[class].lock, which this
					// lock-free mcache fast path does not hold. With both sides atomic
					// (OR here, AND in vgc_free) neither loses the other's update.
					old := unsafe {
						C.vgc_atomic_fetch_or_u8(&u8(voidptr(usize(span.alloc_bits) +
							usize(byte_idx))), mask)
					}
					if (old & mask) != 0 {
						// Lost the slot to a racer (defensive; normally only the owning
						// thread sets bits in its mcache span). Keep scanning.
						continue
					}
					unsafe { C.vgc_atomic_add_u32(&u32(voidptr(&span.alloc_count)), 1) }
					span.free_index = i + 1 // hint only; a stale value is still correct
					vgc_alloc_black_hook(span, i) // concurrent mark: alloc-black
					addr := span.base + usize(i) * usize(span.elem_size)
					$if vgc_birthcheck ? {
						// #58 forensic: the atomic OR above just claimed this bit; a
						// clear read-back means something is clobbering this span's
						// alloc bitmap out from under us (0xa110 = born-dead). Also
						// register victim-class births (ptr + gc cycle) so DEAD-KEYS
						// can report the birth→dead-read cycle delta: delta==0 with
						// no explicit free = a wild bitmap clear.
						if C.vgc_bitmap_get(span.alloc_bits, i) == 0 {
							C.vgc_say(0xa110, u64(addr))
						}
						if !span.noscan && span.elem_size >= u32(128) && span.elem_size <= u32(192) {
							vgc_birth_record(addr, usize(voidptr(span)))
							vgc_bw_arm(usize(span.alloc_bits) + usize(byte_idx), mask, addr)
							// Descriptor-identity check at birth: the span we just
							// carved from must be the one the address map resolves.
							if vgc_find_span_addr(voidptr(addr)) != usize(voidptr(span)) {
								C.vgc_say(0xa1a5, u64(addr)) // ALIASED AT BIRTH
							}
							// BIRTH-DURING-GC: under an airtight STW no mutator can be
							// here while a cycle runs. Any hit is the leaked mutator,
							// caught red-handed WITH its allocation site (ra chain) —
							// correlate 0xb1f7 addresses with later DEAD-KEYS victims.
							gph := C.vgc_atomic_load_u32(&vgc_heap.gc_phase)
							if gph != vgc_phase_off {
								C.vgc_say(0xb1f7, u64(addr))
								C.vgc_say(0xb1f8, u64(usize(C.vgc_ra2())))
								C.vgc_say(0xb1f9, u64(gph))
							}
						}
					}
					return unsafe { voidptr(addr) }
				}
			}
			byte_idx++
		}
	}
	return unsafe { nil } // span is full
}

// ============================================================
// Central free list operations (translated from Go's mcentral)
// ============================================================

// Get a span with free objects for the given span class
fn vgc_central_get_span(span_class int) &VGC_Span {
	central := unsafe { &vgc_heap.central[span_class] }
	// cx-home/v#16 (fable-v16): an empty partial list is the common refill — a
	// fresh carve follows — and the lock bought nothing for it: a list that
	// reads empty here is refilled by the sweep (under the stop) and by a thread
	// entering a safe region (vgc_safe_cache_flush, cx-home/v#36), so a racing
	// peek at worst carves one span the flush would have supplied. At T16 on stw_scaling the yield tier of this lock was 9 %
	// of every worker's time (sample: vgc_central_get_span -> swtch_pri).
	if unsafe { voidptr(central.partial) } == unsafe { nil } {
		return vgc_central_get_fresh(span_class)
	}
	C.vgc_mutex_lock(&central.lock)

	// Try partial list first (spans with free objects)
	mut span := central.partial
	if span != unsafe { nil } {
		// Remove from partial list
		unsafe {
			vgc_heap.central[span_class].partial = span.next
		}
		if span.next != unsafe { nil } {
			unsafe {
				span.next.prev = nil
			}
		}
		unsafe {
			span.next = nil
			span.prev = nil
			span.on_central = 0 // popped off the central list; now owned by a mcache
			// Mark as acquired THIS cycle so a concurrent sweep won't reclaim it as
			// empty while it is in-flight to the mutator (see vgc_sweep_span guard),
			// and claim it in flight until the owner's slot holds it (cx-home/v#37).
			vgc_perm_unsettle(span) // https://github.com/cx-home/v/issues/124: acquired
			span.sweep_gen = u32(vgc_heap.gc_cycle)
			C.vgc_atomic_store_u32(&span.inflight, 1)
		}
		C.vgc_mutex_unlock(&central.lock)
		if vgc_gctrace >= 2 {
			// https://github.com/cx-home/v/issues/125 V5a: a swept span's free slots
			C.vgc_atomic_add_u64(&vgc_tm_pp, 1)
			if span.nelems > span.alloc_count {
				C.vgc_atomic_add_u64(&vgc_tm_ppb, u64(span.nelems - span.alloc_count) * u64(span.elem_size))
			}
		}
		return span
	}

	C.vgc_mutex_unlock(&central.lock)
	return vgc_central_get_fresh(span_class)
}

// A fresh span for the class: from the pool or a new carve (vgc_span_alloc),
// initialised; no central list is involved.
fn vgc_central_get_fresh(span_class int) &VGC_Span {
	// No spans available - allocate a new one
	class_idx := u8(span_class / 2)
	noscan := (span_class % 2) == 1
	npages := C.vgc_get_class_npages(int(class_idx))
	// cx-home/v#56 lever 7: a pooled span of the class's pages first — it
	// lies below the bump, where the barrier applies as before — and the
	// nursery's fresh carve serves a pool miss while the range lasts. The
	// nursery first, a churning program's freed spans came back round only
	// once the 16 GB range was spent: binary-trees 18 read 10.4–10.6 GB of
	// peak RSS against 0.5 on the stack's collector (measure/collector-epic-75,
	// the F rows). Pooled first, the committed bytes level off at the working
	// set and the young range covers the spans a growing heap carves
	// (young/pool_first.v, vgc_nursery_pool_first_test.v).
	// cx-home/v#58: a class span is a request of its own kind (vgc_request_kind) — the
	// small arenas when its pages lie under the rounding's floor, as the general path
	mut new_span, cold := vgc_get_free_span_cached(C.vgc_get_cache_idx(), npages,
		vgc_request_kind(npages))
	if new_span != unsafe { nil } {
		vgc_span_recycled_ready(mut new_span, cold, npages)
	} else {
		if vgc_nursery_base != 0 && vgc_young_mode != 0 {
			new_span = vgc_nursery_alloc(npages)
		}
		if new_span == unsafe { nil } {
			new_span = vgc_span_alloc(npages)
		}
	}
	if new_span == unsafe { nil } {
		return unsafe { nil }
	}
	unsafe {
		vgc_span_init(mut new_span, class_idx, noscan)
	}
	if vgc_gctrace >= 2 {
		// https://github.com/cx-home/v/issues/125 V5a: a fresh span's slots
		C.vgc_atomic_add_u64(&vgc_tm_pf, 1)
		C.vgc_atomic_add_u64(&vgc_tm_pfb, u64(new_span.nelems) * u64(new_span.elem_size))
	}
	if C.vgc_start_ladder_on() != 0 {
		vgc_start_ladder_check()
	}
	// (vgc_span_alloc already stamped new_span.sweep_gen = gc_cycle before publishing
	// it in allspans; span_init does not touch sweep_gen, so it is still protected.)

	return new_span
}

// The start-up ladder's bound (vgc_platform.h): a start-up that has carved this
// much leaves the ladder for the exact tables, so a module initialiser that
// builds a large heap of small objects pays the ladder's rounding (at most each
// object's own size again) on no more than this. The ladder's saving is the
// page a span class it no longer touches would have carved, so past a heap of
// this size the rounding costs more than the pages save. Read on a fresh
// span's carve only, while the ladder is on.
const vgc_start_ladder_limit = u64(512) * 1024

fn vgc_start_ladder_check() {
	if vgc_carved_probe() >= vgc_start_ladder_limit {
		C.vgc_init_size_tables()
	}
}

// (vgc_central_return_span is gone — it had NO callers, which meant nothing
// ever repopulated central.partial and any span evicted from a thread cache
// with >=1 survivor was stranded until fully empty. The sweep now relinks
// partially-free orphan spans onto central.partial under STW — see the #360
// block at the end of vgc_sweep_span. Mutators still never push onto a
// central list; the collector is the only writer, with every central lock
// held across the cycle.)

// ============================================================
// Cache operations (translated from Go's mcache)
// ============================================================

// vgc_span_release_acquisition ends a span's in-flight window (RTMEM-1,
// cx-home/v#6). vgc_span_alloc and vgc_central_get_span stamp a span they hand
// out with sweep_gen = gc_cycle so the next sweep cannot reclaim it while it is
// in flight to its owner (vgc_sweep_span's guard). Left in place, that stamp
// also exempted every span acquired during the epoch from the sweep that ends
// it — on a monotone build-up a whole epoch of transients (measured: 176 MB of
// garbage in 24k spans, 1.0× the live set, at the last cycle of a 300k-record
// JSON convert) survived one extra cycle and the next epoch carved arena space
// beside it. Once the owner's protecting reference is published — the mcache
// slot (vgc_cache_get_span), stamped at every cycle by vgc_protect_cached_spans
// — the stamp is released: a RELEASE store, so the slot store before it is
// visible first and a thread frozen between the two is still covered by the
// stamp. A large-object span (vgc_alloc_large) has no slot: its stamp is released
// with its in-flight claim, once the object's address is in the allocating frame (cx-home/v#50). `gc_cycle - 1` can never equal the cycle the next sweep runs at
// (gc_cycle only grows), so the span is swept normally from then on. Not used
// under -d vgc_concurrent: that collector keeps the acquisition stamp beside the
// stamp vgc_protect_cached_spans gives cache-resident spans in its
// mark-termination window.
@[inline]
fn vgc_span_release_acquisition(span &VGC_Span) {
	unsafe {
		C.vgc_atomic_store_u32(&span.sweep_gen, u32(vgc_heap.gc_cycle) - 1)
		// cx-home/v#37: the slot store before this call is visible before the
		// claim drops (release), so the collector reads the span in the slot
		// (vgc_protect_cached_spans) or the claim, never neither.
		C.vgc_atomic_store_u32(&span.inflight, 0)
	}
}

// cx-home/v#77 (piece a): cold-class packing. Threads started together each took
// a private 8 KB span per class for their first object of it, and a non-moving
// collector cannot pack the one live object each such span keeps afterwards
// (vgc_cold_class_pack_test: 64 threads x 20 classes, 20.4x carved over live).
// A thread's first vgc_cold_warm objects of a class are carved instead from the
// class's shared span under the class's central lock; only a warm class gets a
// private span. Soundness: the shared span is referenced by central.shared,
// which vgc_protect_cached_spans stamps at every stop as it does a cache slot,
// so the sweep never recycles it while it is installed; every carve and every
// replacement happens under central.lock, so it has one carver at a time; a
// full shared span is dropped as a full cache span is (B18) and swept normally.
// Returns nil (the caller takes its private path) for a warm class, a thread
// with a private span of the class already, an unregistered thread, or no span.
const vgc_cold_warm = u8(2) // at most 3: VGC_Cache.cold keeps two bits a class

// vgc_cold_count answers class sc's cold count in c (VGC_Cache.cold).
@[inline]
fn vgc_cold_count(c &VGC_Cache, sc int) u8 {
	return (unsafe { c.cold[sc >> 2] } >> u8((sc & 3) * 2)) & 3
}

// vgc_cold_set stores class sc's cold count n (0..3) in c. Only the owner
// writes its slot's counts (registration under cache_lock before the thread
// runs, then the thread itself).
@[inline]
fn vgc_cold_set(mut c VGC_Cache, sc int, n u8) {
	shift := u8((sc & 3) * 2)
	unsafe {
		c.cold[sc >> 2] = (c.cold[sc >> 2] & ~(u8(3) << shift)) | ((n & 3) << shift)
	}
}

// cx-core-code#295: with a few live threads a thread that warms a class pays
// the class's shared span on top of its own private one (one more page a class
// touched: cx --version +96 KB resident with a main thread and a helper;
// vgc_cold_class_few_threads_test: three workers, four live threads). The
// shared span is one span a class between all the threads that warm it, so
// from four workers up it is at most a quarter of a span a class a thread —
// the few-threads bound — while every thread that keeps one object a class
// (thr.v's server threads) saves a span a class. cx-home/v#77: at 8 the first
// six threads of thr.v's burst stayed private, ~1 KB a thread of its 200 on
// dev2 (vgc_cold_class_pack_five_test). Below this many live threads every
// class is warm.
const vgc_cold_min_threads = u32(5)

// https://github.com/cx-home/cx-examples/issues/249: with this many live mutators or more
// and no thread past the accounting flush at this stop or the one before (vgc_acct_threads,
// vgc_acct_threads_prev: the threads that allocated vgc_acct_flush_min or more between two
// stops), every class stays on the class's one shared span (vgc_cold_alloc) — a private
// span a class a thread is a lock saved per span's objects, and threads this slow take the
// shared span's lock a few thousand times a stop. cx mandelbrot 16000 under bare [par]: 28
// workers over 0-2 MB marked, the pacer reading acct=0 at every stop, each worker warmed a
// private 8 KB span in every class it touched (~13): 3.0 MB of spans cached in the slots
// holding 0.64 MB of objects at a collection's end, 19.84 MB peak RSS against Python 3.12's
// 13.39 MB (bar 14.06); shared, 16.7-17.8 MB at the same output, 5-15 % more wall at a
// time ratio of 0.172 (dev2 arm64 interpreted). Allocating threads keep their private spans:
// cx-private#2040's json-codec k=20 counts its workers at every stop, and one fast thread
// among idle ones keeps its own (the shared span would be its lock). Fewer threads keep
// cx-core-code#295's warm rule (vgc_cold_min_threads). VGC_COLD_SHARED_THREADS=0 = the head.
__global vgc_cold_shared_threads = u64(8)

// vgc_cold_shared answers whether every class stays on its shared span for `live` live
// mutators with `acct` / `prev` threads past the accounting flush at the last two stops (racy
// hints, read on the allocation slow path).
// One counted thread does not turn the rule off (acct and prev at most 1), and a thread leaves
// the shared spans for the interval once it has itself allocated vgc_acct_flush_min (64 KB)
// since the last stop (`mine`: its gen_bytes + alloc_delta) — an allocating thread is on the
// shared spans' locks for 64 KB an interval at most, whatever the last two stops counted. cx's
// mandelbrot counts its main thread at a stop between two maps (the block's bytes, 64-139 KB),
// and when that stop or the next one fell after the next map's 28 workers had started, the rule
// read acct=1 / prev=1 for two intervals: every worker warmed a private span a class (spans in
// use 324 -> 513 in one interval) and the run's peak read 14.6-14.8 MB against 13.3-13.7
// (bar 14.08; two runs in ten, dev2 arm64 interpreted). Without the thread's own bound,
// sixteen fast threads that start after a one-thread phase (acct=1, prev=1) ran their whole
// first interval on the shared spans (vgc_alloc_scale_test: 9.4x a thread alone, bar 2.1).
@[inline]
fn vgc_cold_shared(live u32, acct int, prev int, mine u64) bool {
	return vgc_cold_shared_threads != 0 && u64(live) >= vgc_cold_shared_threads && acct <= 1
		&& prev <= 1 && mine < vgc_acct_flush_min
}

fn vgc_cold_alloc(cache_idx int, span_class int) (voidptr, &VGC_Span) {
	if cache_idx < 0 {
		return unsafe { nil }, unsafe { nil }
	}
	mut c := unsafe { vgc_cache(cache_idx) }
	live := C.vgc_atomic_load_u32(&vgc_heap.live_threads)
	// https://github.com/cx-home/v/issues/136: not for many fast threads (vgc_many_fast_min doc)
	if !vgc_many_fast && vgc_cold_shared(live, vgc_acct_threads, vgc_acct_threads_prev, c.gen_bytes + c.alloc_delta) {
		// https://github.com/cx-home/cx-examples/issues/249: every class on its shared span. A
		// slot span with room serves first (vgc_cache_span_ready); a full one is dropped
		// as vgc_cache_get_span drops it (B18: the sweep puts it back in circulation) and
		// not refilled, so a warmed class drains back to the shared span.
		cached := vgc_cache_span(c, span_class)
		if cached != unsafe { nil } {
			if cached.alloc_count < cached.nelems {
				return unsafe { nil }, unsafe { nil }
			}
			unsafe {
				c.alloc[span_class] = 0
			}
		}
	} else {
		if unsafe { c.alloc[span_class] } != 0 || vgc_cold_count(c, span_class) >= vgc_cold_warm {
			return unsafe { nil }, unsafe { nil }
		}
		if live < vgc_cold_min_threads {
			return unsafe { nil }, unsafe { nil }
		}
		vgc_cold_set(mut c, span_class, vgc_cold_count(c, span_class) + 1)
	}
	central := unsafe { &vgc_heap.central[span_class] }
	mut span := unsafe { &VGC_Span(nil) }
	for {
		C.vgc_mutex_lock(&central.lock)
		span = central.shared
		if span != unsafe { nil } && span.in_use && span.alloc_count < span.nelems {
			break
		}
		if central.cold_refill == 0 {
			// One refiller per class; the refill takes the heap's own locks (and
			// central.lock again for the partial list), so it runs outside
			// central.lock and the others wait for it. cx-home/v#77 (K=20): a
			// span on central.partial first — the private spans of the threads
			// that ran while fewer than vgc_cold_min_threads were live, handed
			// back by their safe-region flush one object full (thr.v's first
			// threads, then blocked on a channel) — so the class's later cold
			// objects fill those spans' free slots before a fresh carve
			// (vgc_cold_class_partial_test). A popped span is claimed in flight
			// and stamped as a fresh one is; the release below ends both.
			unsafe {
				vgc_heap.central[span_class].cold_refill = 1
			}
			C.vgc_mutex_unlock(&central.lock)
			mut fresh := vgc_central_get_span(span_class)
			C.vgc_mutex_lock(&central.lock)
			unsafe {
				vgc_heap.central[span_class].cold_refill = 0
			}
			if fresh == unsafe { nil } {
				C.vgc_mutex_unlock(&central.lock)
				return unsafe { nil }, unsafe { nil }
			}
			unsafe {
				vgc_heap.central[span_class].shared = fresh
			}
			vgc_span_release_acquisition(fresh)
			span = fresh
			break
		}
		C.vgc_mutex_unlock(&central.lock)
		C.vgc_yield()
	}
	ptr := unsafe { vgc_span_alloc_obj(mut span) }
	unsafe {
		vgc_heap.central[span_class].cold_n++
	}
	C.vgc_mutex_unlock(&central.lock)
	if ptr == unsafe { nil } {
		return unsafe { nil }, unsafe { nil }
	}
	return ptr, span
}

fn vgc_cache_get_span(cache_idx int, span_class int) &VGC_Span {
	if cache_idx < 0 {
		// Unregistered thread: only a thread that allocates before it has
		// registered (vgc_register_thread now WAITS for a slot rather than leave a
		// mutator unregistered, cx-core-code#113). It has no per-thread mcache slot, so
		// allocate straight from central (vgc_central_get_span is internally locked).
		// No caching: each call gets its own span; partial spans are reclaimed by the
		// collector. Slower for these overflow threads, but SAFE — previously this
		// indexed caches[-1] -> "fixed array index out of range (index: -1, len: 64)"
		// -> panic, and the panic's own message formatting re-entered malloc -> the
		// same crash (infinite recursion). No slot will ever hold the span, so
		// the in-flight claim is dropped at once: the one-cycle stamp is its cover,
		// as before cx-home/v#37.
		orphan := vgc_central_get_span(span_class)
		if orphan != unsafe { nil } {
			C.vgc_atomic_store_u32(&orphan.inflight, 0)
		}
		return orphan
	}
	span := vgc_cache_span(vgc_cache(cache_idx), span_class)
	if span != unsafe { nil } {
		// Check if span has free objects
		if span.alloc_count < span.nelems {
			return span
		}
		// Span is full — DROP it instead of pushing it onto a central list (B18):
		// the per-fill central return was pure central[].lock contention — a top
		// serializer of alloc-heavy [par]. The dropped span stays in allspans, is
		// marked/swept normally, and the SWEEP puts it back into circulation:
		// fully-empty -> the free-span pool, partially-free -> relinked onto
		// central.partial under STW (cx #360, see vgc_sweep_span) where the
		// central_get_span below finds it. SOUND: it is no longer referenced
		// by this mcache (alloc[span_class] is overwritten below) nor by any mutator
		// local, so same-cycle reclaim is correct (this is NOT the residual-#4 case,
		// which was a span STILL mcache-resident); while still referenced here it is
		// protected by vgc_protect_cached_spans' sweep_gen stamp.
	}
	// Get fresh span from central (reuses central.partial if a sweep populated it, else
	// carves a new span under vgc_heap.lock).
	mut new_span := vgc_central_get_span(span_class)
	for tries := 0; new_span != unsafe { nil } && new_span.alloc_count >= new_span.nelems
		&& tries < 8; tries++ {
		// cx-home/v#37: a span popped full was filled while it was listed — two
		// owners. Loud, and not handed out: dropped like a filled span (B18),
		// and the next pop tried. The in-flight claim makes this unreachable.
		C.vgc_say(0x37f0, u64(new_span.slot))
		C.vgc_atomic_store_u32(&new_span.inflight, 0)
		new_span = vgc_central_get_span(span_class)
	}
	unsafe {
		vgc_cache(cache_idx).alloc[span_class] = vgc_cache_span_id(new_span)
	}
	if new_span != unsafe { nil } {
		// The cache slot now protects the span (vgc_protect_cached_spans):
		// drop the acquisition stamp so the span is swept like any other
		// once it leaves the cache (see vgc_span_release_acquisition).
		// cx-private#1910: under the concurrent collector too — its stops are
		// the same cooperative stop, vgc_protect_cached_spans runs at its
		// termination, and every object born in the middle is marked at birth,
		// so a span dropped from the cache before termination holds nothing
		// the sweep may not reclaim. Keeping the stamp exempted every span
		// acquired in an epoch from the sweep that ends it: the pacer tests'
		// carve ratios read 3-5x the live set.
		vgc_span_release_acquisition(new_span)
		if cache_idx >= 0 && cache_idx < 65535 {
			unsafe {
				new_span.own_p1 = u16(cache_idx + 1)
			}
		}
	}
	return new_span
}

// ============================================================
// Main allocation entry points
// (translated from Go's runtime.mallocgc)
// ============================================================

fn vgc_malloc(n usize) voidptr {
	return vgc_malloc_typed_opts(n, 0, 0, true)
}

// vgc_malloc_typed allocates with a precise pointer map.
// ptrmap: bitmap where bit N means word offset N is a pointer.
// ptr_words: number of pointer words in the object.
// If ptrmap==0 && ptr_words==0, falls back to conservative scanning.
fn vgc_malloc_typed(n usize, ptrmap u64, ptr_words u8) voidptr {
	return vgc_malloc_typed_opts(n, ptrmap, ptr_words, true)
}

fn vgc_malloc_typed_opts(n usize, ptrmap u64, ptr_words u8, zero_fill bool) voidptr {
	$if vgc_coarse_alloc ? {
		relock := C.vgc_alloc_try_enter() != 0
		if relock {
			C.vgc_mutex_lock(&vgc_alloc_lock)
		}
		defer {
			if relock {
				C.vgc_mutex_unlock(&vgc_alloc_lock)
				C.vgc_alloc_exit()
			}
		}
	}
	if n == 0 {
		return unsafe { nil }
	}

	vgc_ensure_registered()
	cache_idx := C.vgc_get_cache_idx()
	// https://github.com/cx-home/v/issues/134 V3: a thread routed to the
	// born-permanent spans (vgc_perm_route); one load while none is
	if vgc_pborn_routes != 0 && vgc_pborn_routed(cache_idx) {
		bp := vgc_pborn_alloc(n, false, zero_fill)
		if bp != unsafe { nil } {
			return bp
		}
	}

	// Large allocation (> 32KB) - get dedicated span
	if n > usize(vgc_max_small_size) {
		vgc_acct_large(cache_idx)
		vgc_maybe_gc()
		return vgc_alloc_large(n, false, zero_fill)
	}

	// Small allocation - use size class and cache
	class_idx := C.vgc_size_class(u32(n))
	if class_idx == 0 {
		vgc_acct_large(cache_idx)
		vgc_maybe_gc()
		return vgc_alloc_large(n, false, zero_fill)
	}

	span_class := int(class_idx) * 2 // scan variant
	// cx-home/v#77: the cached span when it has room (vgc_cache_span_ready, the
	// one slot read), else a cold class carves from the class's shared span
	// first, else the slow path refills the slot.
	mut cold_ptr := unsafe { voidptr(nil) }
	mut span := vgc_cache_span_ready(cache_idx, span_class)
	if span == unsafe { nil } {
		cp, mut cs := vgc_cold_alloc(cache_idx, span_class)
		cold_ptr = cp
		span = if cp != unsafe { nil } { cs } else { vgc_cache_get_span(cache_idx, span_class) }
	}
	if span == unsafe { nil } {
		// Out of span space: the pacer is heap_live-driven, so under thread-churn
		// (wave threads exit leaving dead spans the pacer hasn't collected yet)
		// the arenas can physically exhaust before next_gc is hit. Returning nil
		// here would make `&T{}` NULL -> the caller's null deref (the residual
		// thread-churn segv). Instead force a full collection (sweeps dead objects
		// + recycles emptied spans to free_spans) and retry before giving up.
		// Mirrors Go's mallocgc growth-on-exhaustion. (vgc_cache_get_span released
		// vgc_heap.lock before returning, so no lock is held here.)
		span = vgc_collect_and_retry_span(cache_idx, span_class)
		if span == unsafe { nil } {
			// Genuine OOM after reclaim. Die LOUDLY here — the single chokepoint
			// covering every V entry point (malloc_uninit and friends do not all
			// nil-check) — instead of returning nil into a caller deref (cx #277).
			// No allocator lock is held (see above), so the panic path is safe.
			vgc_oom_report(n)
			_memory_panic(@FN, isize(n))
		}
	}

	// Precise per-span ptrmap scanning was REMOVED as unsound: a span serves one
	// size CLASS but holds many different TYPES (and conservative ptrmap==0
	// allocations), so a single per-span ptrmap mis-describes most objects and the
	// mark phase skips their live pointers (see vgc_drain_mark_work). The mark phase
	// now scans scannable spans conservatively, so this hint is unused; leave it
	// unset (has_ptrmap stays false) to avoid resurrecting the unsound path.
	_ = ptrmap
	_ = ptr_words

	mut ptr := cold_ptr
	if ptr == unsafe { nil } {
		ptr = unsafe { vgc_span_alloc_obj(mut span) }
	}
	if ptr == unsafe { nil } {
		vgc_span_handout_report(span, n) // cx-home/v#37: a handed-out span answered nil — say which
	} else {
		// Track actual object bytes, not page bytes (per-thread; see vgc_acct_alloc)
		vgc_acct_alloc(cache_idx, u64(span.elem_size), u64(n))
		// A SCAN slot is handed out holding no word its new occupant did not
		// write (cx-private #1605). The marker scans the whole `elem_size` of a
		// scannable slot conservatively — there is no per-object size or type
		// map at runtime — so bytes past `n` that still hold the PREVIOUS
		// occupant's pointers are read as live pointers: a live object born in
		// a recycled slot keeps whatever the dead one pointed at, and that
		// graph keeps the one before it (in cx: every finished env's parsed
		// module graph, ~13 MB per `cx-platform/connector` load, linear). So
		// the tail `[n, elem_size)` is zeroed on EVERY scan allocation; a
		// zero-filling one clears the whole slot, and a non-zero-filling one
		// (memdup, realloc — callers that write `[0, n)` themselves) clears
		// only the tail. Boehm's GC_MALLOC clears the whole object for the
		// same reason. Noscan slots are never scanned and keep their cheaper
		// `n`-byte fill.
		slot := usize(span.elem_size)
		if zero_fill {
			unsafe { C.memset(ptr, 0, slot) }
		} else if slot > n {
			unsafe { C.memset(voidptr(usize(ptr) + n), 0, slot - n) }
		}
		// Periodic GC check - only when span fills up (amortize cost)
		if span.alloc_count >= span.nelems {
			vgc_maybe_gc()
		}
	}
	return ptr
}

// Force a full STW collection NOW (regardless of the pacer), routed through the
// register-spilling trampoline so this thread's roots (held only in callee-saved
// regs, e.g. the `last` local) are scanned. If a collection is already running,
// vgc_gc_start's phase CAS makes this a no-op; the caller's retry loop then either
// benefits from that concurrent cycle or forces another.
//
// cx-home/v#102: this frame has no locals — it is the frame record alone. The
// dead stack under it is zeroed first (vgc_clear_caller_dead_stack), and the
// collection's entry proper (vgc_force_collect_body, whose frame holds the
// cache index and the trampoline's arguments) is laid on that zeroed stack: a
// slot the body reserves and writes only after the collection reads zero, not
// a dropped block a returned call left at this depth (it kept
// vgc_const_word_test's 4 MB carve without -d vgc_concurrent:
// vgc_force_collect_frame_test).
fn vgc_force_collect() {
	C.vgc_clear_caller_dead_stack()
	vgc_force_collect_body()
}

@[noinline]
fn vgc_force_collect_body() {
	// an explicit collection is a full cycle (cx-home/v#56 step 2); beside a
	// cycle in flight the flag holds for the next one
	C.vgc_atomic_store_u32(&vgc_force_full, 1)
	$if vgc_concurrent ? {
		// cx-private#1910: a forced collection beside a cycle in flight waits
		// for that cycle (its sweep is the reclaim the caller is after) instead
		// of returning at the phase CAS with nothing swept — the retry loop
		// (vgc_collect_and_retry_span) would otherwise spend its eight tries
		// inside one long middle and report an OOM that is not one.
		if C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off {
			// https://github.com/cx-home/v/issues/141 S2e: a cycle the driver runs was handed
			// over by an allocation, maybe before what this caller dropped was dropped (its
			// stop 1 snapshot); after it, this call runs a forced cycle of its own (the
			// handed cycle took the flag at its stop 2). Before S2 the thread that allocated
			// ran its cycle to the end before it could get here; pbm1 ds222d/s3:
			// vgc_finished_thread_roots kept the dropped 76 MB graph.
			was_bg := C.vgc_atomic_load_u32(&vgc_cm_bg_busy) != 0
			vgc_wait_gc_done()
			if !was_bg {
				return
			}
			C.vgc_atomic_store_u32(&vgc_force_full, 1)
		}
	}
	ci := C.vgc_get_cache_idx()
	if ci >= 0 {
		unsafe {
			// cx-home/v#51: the trampoline's frame lands on zeroed stack
			C.vgc_clear_dead_stack(vgc_cache(ci).stack_limit_lo, vgc_cache(ci).stack_limit_hi)
			C.vgc_run_gc_spilled(&vgc_cache(ci).stack_lo, &vgc_cache(ci).stack_hi,
				&vgc_cache(ci).spill_hi, vgc_cache(ci).stack_base)
			// cx-home/v#56: and the collection's own frames leave no heap address
			// for the next calls at that depth (vgc_collection_residue_test)
			C.vgc_clear_dead_stack(vgc_cache(ci).stack_limit_lo, vgc_cache(ci).stack_limit_hi)
		}
	} else {
		vgc_gc_start()
	}
}

// The public gc_collect() routes here: force a collection AND return the whole
// free-span pool to the OS (vgc_pool_trim_all at the sweep's trim point), so
// after an explicit collect RSS reflects the live set, not the pacer's reuse
// pool (cx #52 — Go's debug.FreeOSMemory split). Internal retry-and-reclaim
// forced cycles (heap exhaustion) deliberately stay on vgc_force_collect: they
// are about to re-pop those very spans, and decommit+recommit on the OOM path
// is pure fault churn. If another cycle is already in flight, the flag simply
// rides to whichever sweep consumes it first — either way the pages go back.
fn vgc_force_collect_release_os() {
	C.vgc_atomic_store_u32(&vgc_eager_trim_pending, 1)
	vgc_force_collect()
}

// Terminal heap exhaustion (cx #277): every retry-and-reclaim path below funnels
// here before the V-level memory panic. Print allocator forensics with C.fprintf
// ONLY — the panic machinery may allocate, so this line must land on stderr first
// no matter what happens after. Before this existed, exhaustion returned nil
// silently and not every V allocation entry point nil-checks (malloc_uninit et
// al.), so the process died with a misleading SIGSEGV inside the next array
// growth (the xap-marine helm's crash signature: alloc_array_data_uninit+28,
// the first write to the "allocated" block) instead of naming the real
// condition. The forensics matter: "arenas N/N" (used == cap) distinguishes
// the arena-count ceiling (RAM-derived default or VGC_MAX_ARENAS — cx #282)
// from RAM exhaustion (vgc_os_alloc failure prints the same shape with arenas
// below the cap).
// cx-home/v#37: vgc_cache_get_span handed out a span and vgc_span_alloc_obj
// found no free slot in it. Before this the caller returned nil into builtin's
// 'memory allocation failure' panic with no line of its own — the runner's
// walks-forced red was read from a bisect's dumps. One line, no allocation.
fn vgc_span_handout_report(span &VGC_Span, n usize) {
	C.fprintf(C.stderr,
		c'vgc: span handed out full: %llu bytes requested; slot %u class %u elem %u alloc_count %u of %u, on_central %u, inflight %u, sweep_gen %u at cycle %llu\n',
		C.vgc_ull(u64(n)), span.slot, u32(span.class_idx), span.elem_size, span.alloc_count,
		span.nelems, u32(span.on_central), C.vgc_atomic_load_u32(&span.inflight), span.sweep_gen,
		C.vgc_ull(vgc_heap.gc_cycle))
}

fn vgc_oom_report(n usize) {
	mut max_arenas := vgc_max_arenas_eff
	if max_arenas <= 0 {
		max_arenas = int(vgc_max_arenas) // pre-vgc_init window (see vgc_span_alloc)
	}
	C.fprintf(C.stderr,
		c'vgc: out of memory: %llu bytes requested; arenas %d/%d, spans %d, heap_live %llu MB, marked %llu MB, next_gc %llu MB, soft limit %llu MB\n',
		C.vgc_ull(u64(n)), vgc_heap.narenas, max_arenas, vgc_heap.nspans,
		C.vgc_ull(C.vgc_atomic_load_u64(&vgc_heap.heap_live) / (1024 * 1024)),
		C.vgc_ull(C.vgc_atomic_load_u64(&vgc_heap.heap_marked) / (1024 * 1024)),
		C.vgc_ull(C.vgc_atomic_load_u64(&vgc_heap.next_gc) / (1024 * 1024)),
		C.vgc_ull(vgc_heap_soft_limit / (1024 * 1024)))
}

// Span-allocation failed (arenas physically exhausted while the heap_live-driven
// pacer had not yet triggered). Reclaim and retry before reporting OOM: a full
// collection sweeps dead objects and recycles emptied spans back to free_spans,
// which the retried vgc_cache_get_span -> vgc_span_alloc -> vgc_get_free_span then
// reuses. Bounded retries so a genuine OOM still terminates.
@[markused]
fn vgc_collect_and_retry_span(cache_idx int, span_class int) &VGC_Span {
	C.vgc_atomic_add_u32(&vgc_grow_gate_hold, 1)
	defer {
		C.vgc_atomic_sub_u32(&vgc_grow_gate_hold, 1)
	}
	for _ in 0 .. 8 {
		vgc_force_collect()
		// If another thread won the collector CAS, our force was a no-op; wait for
		// that in-progress cycle to finish (it frees the space we need) before
		// retrying, so concurrent exhausting allocators don't burn all retries
		// spinning while a collection is mid-flight. (If WE collected, phase is
		// already off here. A mach-suspend by the active collector freezes us
		// safely mid-wait — same pattern as the registration barrier.)
		for C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off {
			C.vgc_atomic_fence()
		}
		span := vgc_cache_get_span(cache_idx, span_class)
		if span != unsafe { nil } {
			return span
		}
	}
	return unsafe { nil } // genuine OOM after reclaim
}

// Per-thread heap-accounting flush threshold: a thread folds its private
// live_delta/alloc_delta into the global counters once its net work crosses this
// many bytes. Bounds global-counter staleness to ~vgc_acct_flush * nthreads while
// keeping the alloc/free fast path off the shared cacheline. 1 MB is well under
// the 256 MB GC goal, so the pacer trigger lags negligibly.
const vgc_acct_flush = u64(1) << 20

// cx-home/v#56: the flush threshold the pacer sets at each cycle — a sixteenth of
// the cycle's budget (goal - marked), between 64 KB and vgc_acct_flush. With the
// fixed 1 MB, n threads could hold n MB the pacer had not seen: four csv workers
// against a 1 MB budget carved ~400 spans past the goal before a collection
// (17.5 MB peak against one worker's 14.0). VGC_ACCT_FLUSH_DIV=0 keeps 1 MB.
__global vgc_acct_flush_cur = u64(1048576)
// vgc_acct_flush (a plain cast: a const or a shift leaves the global untyped in files checked before this one)
__global vgc_acct_flush_div = u64(16)
// cx-home/v#77: the flush a thread registered since the last stop uses — the
// cycle's budget / vgc_acct_flush_div, at least vgc_acct_flush_min — whatever
// the stop set vgc_acct_flush_cur to. A stop that one thread allocated in keeps
// the 1 MB flush for the threads it saw; the workers that arrive after it are
// not that one stream (a daemon's 110 connection threads each held up to 1 MB
// the pacer never saw: 0 collections against a 256 KB headroom).
__global vgc_acct_flush_late = u64(1048576)
// cx-examples#249: many slow threads flush at budget / (2 x live) (vgc_acct_flush_slow_for);
// VGC_ACCT_FLUSH_SLOW=0 = the head
__global vgc_acct_flush_slow = u64(1)
__global vgc_acct_flush_slow_threads = u64(8)
__global vgc_acct_flush_slow_min = u64(4096)
// https://github.com/cx-home/v/issues/125 V9: publish before a large allocation (vgc_acct_large)
__global vgc_acct_large_pub = u64(1)
// cx-examples#249: the slot of the one thread the last stop counted (vgc_acct_threads == 1), else
// -1 — that thread keeps its flush while the others are many slow threads
// (vgc_acct_flush_slow_for)
__global vgc_acct_fast_idx = int(-1)
// https://github.com/cx-home/cx-core-code/issues/414: a thread counts as an allocating thread (the
// 64 KB count at the stop, vgc_acct_threads, and the ~1 MB stamp, vgc_alloc_threads) only when its
// bytes since the last stop are at least 1/div of the largest thread's (vgc_acct_share); 0 = every
// thread over the floor counts, as before (VGC_ACCT_SHARE_DIV). vgc_acct_stop_top: that largest
// thread's bytes at the last stop.
__global vgc_acct_share_div = u64(10)
__global vgc_acct_stop_top = u64(0)
// https://github.com/cx-home/cx-platform-agent/issues/117: allocating threads whose time out of
// GC-safe waits adds up to this percent of the interval or more ran together (vgc_apart_stop doc);
// 0 = the threads pace by their number alone, as before (VGC_TURNS_PCT)
__global vgc_turns_pct = u64(150)
// the score of the stops that found the allocating threads at work of their own
__global vgc_apart = int(vgc_apart_start)
// vgc_acct_threads as the headroom is paced by it, at the last stop and the one before
__global vgc_pace_threads = int(0)
__global vgc_pace_threads_prev = int(0)
// cx-examples#249: the bytes the stop's fold found allocated and not flushed (all threads, and
// the most one thread held) — the allocation the trigger did not see in the interval the stop
// ended (VGC_GCTRACE=2's unseen line; vgc_acct_unseen_probe)
__global vgc_acct_unseen = u64(0)
__global vgc_acct_unseen_max = u64(0)

// vgc_acct_unseen_probe answers the bytes the last stop's fold found allocated and not flushed,
// and the most one thread held (vgc_acct_flush_slow_threads_test).
pub fn vgc_acct_unseen_probe() (u64, u64) {
	return vgc_acct_unseen, vgc_acct_unseen_max
}
// the threads that allocated vgc_acct_flush_min or more between the last two
// stops (counted at the stop's fold of their deltas)
__global vgc_acct_threads = int(0)
// cx-home/v#62: vgc_acct_threads of the stop before, and the previous cycle's pacing answer
// (vgc_pace_one_thread; a program starts as one thread)
__global vgc_acct_threads_prev = int(0)
// cx-private#2040: vgc_scale_threads' answer at the last cycle (vgc_update_trigger)
__global vgc_scale_last = int(0)
// the same by every allocating thread, turns or not (the blocked rule's count)
__global vgc_scale_last_all = int(0)
__global vgc_paced_one = true
// https://github.com/cx-home/cx-platform-store/issues/29: the stops in a row that read one thread
// (vgc_pace_quiet_next), and how many of them a cycle that paced as several waits for before the
// quarter comes back (vgc_pace_exit; VGC_PACE_EXIT_STOPS, default 8; 2 or less is the counts' rule)
__global vgc_pace_quiet = int(0)
__global vgc_pace_exit_stops = int(8)
// https://github.com/cx-home/v/issues/94: the last stop past start-up that counted two or more threads over
// 64 KB, and how many stops back such a reading still stands as 'the stop before' for entering several
// (vgc_pace_prev_window; VGC_PACE_ENTER_WINDOW, default 16; 0 or 1 = the stop before only, as the head).
__global vgc_pace_several_at = u64(0)
__global vgc_pace_enter_window = u64(16)

// vgc_pace_prev_window answers the `prev` count vgc_pace_one_thread reads at stop `cycle`: the stop
// before's count, or 2 when a stop within the last `window` stops (not this one, not start-up) counted
// two or more over 64 KB. https://github.com/cx-home/v/issues/94: cx's put-docs runs its interpreter
// thread alone between stops and its 2-4 parquet workers in bursts that one stop reads (VGC_GCTRACE=2:
// acct=4 live=5 once every ~7 stops, acct=1 live=2 between). Entering several took two such stops
// running, which the quarter's short intervals never give, and leaving it takes 8 quiet stops
// (vgc_pace_exit), which GOGC=100's long intervals never give: a run stayed in whichever pacing it
// fell into — one=1 in 7-45 of 110-133 cycles in some runs, 130-209 of 143-219 in others, one binary
// — and the kit that allocates less (cx-core-data 0ab46d60) read more collections than its parent
// whenever it fell into the quarter. A burst that recurs within the window now enters several as
// one that spans two stops did; a one-off burst (json-codec k=1's hand-over) still reads one.
fn vgc_pace_prev_window(prev int, cycle u64, several_at u64, window u64) int {
	if prev > 1 || window <= 1 || several_at == 0 || several_at >= cycle {
		return prev
	}
	if cycle - several_at <= window {
		return 2
	}
	return prev
}

// vgc_pace_window_selftest checks vgc_pace_prev_window and its reading through vgc_pace_one_thread
// (bench/parallel-alloc/vgc_pace_window_test.v): 0 = ok, else the number of the first failed case.
pub fn vgc_pace_window_selftest() u32 {
	// put-docs: a burst 7 stops back and one now, the interpreter alone between: several
	if vgc_pace_one_thread(1, 4, vgc_pace_prev_window(1, 107, 100, 16), 5, true, 107) {
		return 1
	}
	// a one-off burst (json-codec k=1's hand-over): one; and one burst now with none in the window: one
	if !vgc_pace_one_thread(1, 2, vgc_pace_prev_window(1, 500, 0, 16), 3, true, 500)
		|| !vgc_pace_one_thread(1, 2, vgc_pace_prev_window(1, 500, 480, 16), 3, true, 500) {
		return 2
	}
	// the stop before's own reading stands as before
	if vgc_pace_prev_window(7, 500, 0, 16) != 7 || vgc_pace_prev_window(0, 500, 0, 16) != 0 {
		return 3
	}
	// window 0 or 1: the head (the stop before only)
	if vgc_pace_prev_window(1, 107, 100, 1) != 1 || vgc_pace_prev_window(1, 101, 100, 0) != 1 {
		return 4
	}
	// the reading of this very stop is not its own stop before; the window's edge is inclusive
	if vgc_pace_prev_window(1, 100, 100, 16) != 1 || vgc_pace_prev_window(1, 116, 100, 16) != 2
		|| vgc_pace_prev_window(1, 117, 100, 16) != 1 {
		return 5
	}
	return 0
}
// cx-home/v#62: the last cycle's pacing answer and stamp count, for VGC_GCTRACE's pace line
__global vgc_trace_pace_nt = int(0)
__global vgc_trace_cores = u64(0)
__global vgc_trace_run = u64(0)
// cx-examples#249: the large objects freed explicitly since the last collection — their count,
// their spans' bytes, and the spans the free pooled itself (VGC_GCTRACE=2's lfree line;
// vgc_large_free_probe)
// cx-examples#249: a large object freed explicitly pools its span at the free (vgc_large_free_pool);
// 0 = the head, the span waits for the next sweep (VGC_LARGE_FREE_POOL)
__global vgc_large_free_pool_on = u64(1)
// cx-home/v#96: a large object freed explicitly whose span is not pooled at the free keeps its
// bytes in heap_live until the sweep (vgc_free); 0 = the head, the free takes them out at once
// (VGC_LARGE_FREE_ACCT)
__global vgc_large_free_acct_on = u64(1)
// cx-home/v#99: a large object of vgc_pool_merge_min pages or more freed explicitly pools its span
// at the free too, as it is (vgc_large_free_pool); 0 = the head, it waits for the sweep
// (VGC_LARGE_FREE_POOL_BIG)
__global vgc_large_free_pool_big_on = u64(1)
__global vgc_lfree_n = u64(0)
__global vgc_lfree_bytes = u64(0)
__global vgc_lfree_pooled = u64(0)
__global vgc_lfree_total_n = u64(0)
__global vgc_lfree_total_pooled = u64(0)

// cx-home/v#100: the pool lock (free_spans_lock) and the heap lock taken by a request with no
// stash (over vgc_tpool_max_pages pages): takes, and the takes that found the lock held — split
// by a collection in flight (gc_phase not off: the collector holds both locks across its cycle)
// or not (another mutator). [0] pool takes, [1] pool waits beside no collection, [2] pool waits
// during a collection, [3..5] the same for the heap lock (vgc_large_lock_probe).
// [6] ns waited for the pool lock (large path), [7] ns held, [8] holds over 20 us, [9] stash
// refills' pool takes (10 pages or less), [10] of which found it held.
// [11] vgc_pool_compensate runs past its floor check, [12] ns they held the pool lock, [13] run
// decommits (vgc_os_decommit calls) they made holding it, [14] run decommits made after it
// (vgc_pool_comp_finish), [15] hardware-page edges decommitted under it at the finish.
__global vgc_large_lock_n = [16]u64{}

// vgc_pool_lock_counted takes lk (free_spans_lock: which=0; vgc_heap.lock: which=1) as
// vgc_mutex_lock does, counting the take and whether it had to wait (cx-home/v#100).
@[inline]
fn vgc_pool_lock_counted(lk &u32, which int) {
	C.vgc_atomic_add_u64(&vgc_large_lock_n[which * 3], 1)
	mut idle := u32(0)
	if C.vgc_atomic_cas_u32(lk, &idle, 1) {
		return
	}
	if C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off {
		C.vgc_atomic_add_u64(&vgc_large_lock_n[which * 3 + 2], 1)
	} else {
		C.vgc_atomic_add_u64(&vgc_large_lock_n[which * 3 + 1], 1)
	}
	C.vgc_mutex_lock(lk)
}

// vgc_large_lock_probe answers vgc_large_lock_n (cx-home/v#100): the takes and waits of
// vgc_pool_lock_counted, the large path's wait and hold ns, the stash refills' takes, and
// vgc_pool_compensate's runs, hold ns and where its decommits ran.
pub fn vgc_large_lock_probe() []u64 {
	mut r := []u64{cap: 16}
	for i in 0 .. 16 {
		r << C.vgc_atomic_load_u64(&vgc_large_lock_n[i])
	}
	return r
}

// vgc_large_free_probe answers the large objects freed explicitly so far and how many of their
// spans the free pooled itself (vgc_large_free_pool); the rest waited for a sweep
// (vgc_large_free_reuse_test).
pub fn vgc_large_free_probe() (u64, u64) {
	return C.vgc_atomic_load_u64(&vgc_lfree_total_n), C.vgc_atomic_load_u64(&vgc_lfree_total_pooled)
}
__global vgc_trace_pace_one = true
const vgc_acct_flush_min = u64(64) * 1024

// Hot-path allocation accounting. Bumps THIS thread's private deltas; flushes to
// the global heap_live/total_alloc only every ~vgc_acct_flush of total alloc (so
// it flushes periodically even when live_delta oscillates near zero under balanced
// alloc/free). cache_idx is the caller's own slot, so the writes are race-free.
@[inline]
fn vgc_acct_alloc(cache_idx int, live_sz u64, total_n u64) {
	if cache_idx < 0 {
		// Unregistered (overflow) thread: no per-thread accounting slot — fold the
		// bytes straight into the global atomics (mirrors vgc_acct_free's idx<0 path).
		// Without this, caches[-1] is an out-of-range fixed-array index -> panic.
		C.vgc_atomic_add_u64(&vgc_heap.heap_live, live_sz)
		C.vgc_atomic_add_u64(&vgc_heap.total_alloc, total_n)
		return
	}
	unsafe {
		vgc_cache(cache_idx).live_delta += i64(live_sz)
		vgc_cache(cache_idx).alloc_delta += total_n
		if vgc_cache(cache_idx).alloc_delta >= vgc_cache(cache_idx).flush_at {
			vgc_acct_publish(cache_idx)
		}
	}
}

// vgc_acct_publish folds the calling thread's private deltas into the shared account: at the
// thread's step (vgc_acct_alloc) and before a large allocation asks the trigger
// (vgc_acct_large). cache_idx is the caller's own slot.
@[inline]
fn vgc_acct_publish(cache_idx int) {
	unsafe {
		// cx-home/v#16 / cx-private#1916: the pacer counts a thread as
		// allocating this cycle once it has allocated ~1 MB: a server's
		// many request threads that each allocate a little no longer scale
		// the headroom cap and floor as if each were an allocation stream
		vgc_cache(cache_idx).gen_bytes += vgc_cache(cache_idx).alloc_delta
		if vgc_cache(cache_idx).gen_bytes >= vgc_acct_flush {
			vgc_cache(cache_idx).alloc_gen = u32(vgc_heap.gc_cycle)
		}
		ld := vgc_cache(cache_idx).live_delta
		if ld >= 0 {
			C.vgc_atomic_add_u64(&vgc_heap.heap_live, u64(ld))
		} else {
			C.vgc_atomic_sub_u64(&vgc_heap.heap_live, u64(-ld))
		}
		C.vgc_atomic_add_u64(&vgc_heap.total_alloc, vgc_cache(cache_idx).alloc_delta)
		vgc_cache(cache_idx).alloc_flushed += vgc_cache(cache_idx).alloc_delta
		vgc_cache(cache_idx).live_delta = 0
		vgc_cache(cache_idx).alloc_delta = 0
	}
}

// https://github.com/cx-home/v/issues/125 V9: a large object's bytes reach the account at once
// (vgc_alloc_large), the thread's small ones a step at a time (1 MB while one allocating thread is
// counted). A run of large blocks then carried the account over the goal while the thread still
// held most of a step: the collection started up to 1 MB past a 2 MB headroom. So the thread
// publishes what it holds before the trigger is asked for a large object; a program that makes
// none is unchanged. VGC_ACCT_LARGE_PUB=0 = the step alone.
fn vgc_acct_large(cache_idx int) {
	if vgc_acct_large_pub == 0 || cache_idx < 0 {
		return
	}
	if unsafe { vgc_cache(cache_idx).alloc_delta } > 0 {
		vgc_acct_publish(cache_idx)
	}
}

// Hot-path free accounting. Decrements the CALLING thread's private live_delta
// (a cross-thread free legitimately drives this negative; the global stays correct
// after aggregation). Falls back to the global atomic for an unregistered thread.
@[inline]
fn vgc_acct_free(sz u64) {
	idx := C.vgc_get_cache_idx()
	if idx < 0 {
		C.vgc_atomic_sub_u64(&vgc_heap.heap_live, sz)
		return
	}
	unsafe {
		vgc_cache(idx).live_delta -= i64(sz)
		if vgc_cache(idx).live_delta <= -i64(vgc_acct_flush_cur) {
			C.vgc_atomic_sub_u64(&vgc_heap.heap_live, u64(-vgc_cache(idx).live_delta))
			vgc_cache(idx).live_delta = 0
		}
	}
}

// Amortized GC trigger check - avoids atomic loads on every allocation
fn vgc_maybe_gc() {
	vgc_perturb() // the allocator's poll is a perturbation point (cx-private#1923 §2)
	C.vgc_trace(21, C.vgc_get_cache_idx(), C.vgc_atomic_load_u64(&vgc_heap.heap_live),
		u64(C.vgc_atomic_load_u32(&vgc_heap.gc_enabled))) // MAYBE_GC entry (diagnostic, pre-gate)
	if C.vgc_atomic_load_u32(&vgc_heap.gc_enabled) != 0 {
		heap_live := C.vgc_atomic_load_u64(&vgc_heap.heap_live)
		// next_gc is fully precomputed under STW by vgc_update_trigger (cx #71
		// adaptive headroom; the former check-time per-thread additive moved into
		// the ceiling there, already soft-limit clamped). The check is two atomic
		// loads and a compare. Thread-count changes between cycles are absorbed by
		// the adaptation, not by re-deriving the goal on the trigger path.
		next_gc := C.vgc_atomic_load_u64(&vgc_heap.next_gc)
		C.vgc_trace(20, C.vgc_get_cache_idx(), heap_live, next_gc) // PACE (diagnostic)
		// https://github.com/cx-home/v/issues/141 S2: while the driver runs a cycle the phase
		// CAS can only fail; the trampoline and its two stack clears are skipped
		if heap_live >= next_gc && C.vgc_atomic_load_u32(&vgc_cm_bg_busy) == 0 {
			// Run the collection through a trampoline that spills THIS
			// (collector) thread's callee-saved registers into the scanned
			// range, so a mutator root held only in a register (e.g. `last`
			// in the loop that triggered the GC) is not missed.
			ci := C.vgc_get_cache_idx()
			if ci >= 0 {
				unsafe {
					// cx-home/v#51: the trampoline's frame lands on zeroed stack
					C.vgc_clear_dead_stack(vgc_cache(ci).stack_limit_lo,
						vgc_cache(ci).stack_limit_hi)
					C.vgc_run_gc_spilled(&vgc_cache(ci).stack_lo, &vgc_cache(ci).stack_hi,
						&vgc_cache(ci).spill_hi, vgc_cache(ci).stack_base)
					// cx-home/v#56: the collection's own frames leave no heap address
					// for the next calls at that depth (vgc_collection_residue_test)
					C.vgc_clear_dead_stack(vgc_cache(ci).stack_limit_lo,
						vgc_cache(ci).stack_limit_hi)
				}
			} else {
				vgc_gc_start()
			}
		}
		if C.vgc_atomic_load_u32(&vgc_heap.gc_stop_flag) != 0 {
			vgc_safepoint()
		}
		$if vgc_concurrent ? {
			// cx-private#1910 cut 1: the concurrent middle's births reached
			// their bound — this allocator pauses until the middle ends
			if C.vgc_atomic_load_u32(&vgc_cm_cut) != 0 {
				vgc_cm_throttle()
			}
		}
	}
	// NOTE: GC-assist (a mutator draining a proportional slice of the grey set when it
	// allocates during the concurrent mark) is DELIBERATELY NOT wired here. It is
	// UNSOUND under this collector's preemptive mach-suspend: an assisting mutator that
	// pops a grey object and is then mach-suspended MID-SCAN orphans that object (it is
	// already off the queue, so the collector never scans its referents -> they are
	// swept while live). Verified: enabling it corrupted g_churn (thousands of events)
	// and cm_stress, and segfaulted. A sound assist needs cooperative safepoints for the
	// assist scan (so a mutator is never frozen mid-scan) or popped-object tracking —
	// substantial, deferred. Without assist the concurrent mark is correct; the heap can
	// overshoot the goal during a long mark, bounded by the existing span-exhaustion ->
	// vgc_collect_and_retry_span (force-collect) safety net. See CONCURRENT-MARK-FINDINGS.md.
}

fn vgc_malloc_noscan(n usize) voidptr {
	return vgc_malloc_noscan_opts(n, true)
}

fn vgc_malloc_noscan_opts(n usize, zero_fill bool) voidptr {
	$if vgc_coarse_alloc ? {
		relock := C.vgc_alloc_try_enter() != 0
		if relock {
			C.vgc_mutex_lock(&vgc_alloc_lock)
		}
		defer {
			if relock {
				C.vgc_mutex_unlock(&vgc_alloc_lock)
				C.vgc_alloc_exit()
			}
		}
	}
	if n == 0 {
		return unsafe { nil }
	}

	vgc_ensure_registered()
	cache_idx := C.vgc_get_cache_idx()
	// https://github.com/cx-home/v/issues/134 V3 (vgc_perm_route)
	if vgc_pborn_routes != 0 && vgc_pborn_routed(cache_idx) {
		bp := vgc_pborn_alloc(n, true, zero_fill)
		if bp != unsafe { nil } {
			return bp
		}
	}

	if n > usize(vgc_max_small_size) {
		vgc_acct_large(cache_idx)
		vgc_maybe_gc()
		return vgc_alloc_large(n, true, zero_fill)
	}

	class_idx := C.vgc_size_class(u32(n))
	if class_idx == 0 {
		vgc_acct_large(cache_idx)
		vgc_maybe_gc()
		return vgc_alloc_large(n, true, zero_fill)
	}

	// Tiny allocator for very small objects (translated from Go's mcache tiny allocator)
	if n < vgc_tiny_size && cache_idx >= 0 {
		cache := unsafe { vgc_cache(cache_idx) }
		if cache.tiny != 0 {
			// Align up for the allocation
			mut off := cache.tiny_offset
			if n >= 8 {
				off = (off + 7) & ~usize(7)
			} else if n >= 4 {
				off = (off + 3) & ~usize(3)
			} else if n >= 2 {
				off = (off + 1) & ~usize(1)
			}
			if off + n <= vgc_tiny_size {
				ptr := unsafe { voidptr(cache.tiny + off) }
				// The block may have been opened by an UNINIT allocation, so its
				// bytes are whatever the slot held: a zero-filling caller gets its
				// n bytes cleared here (cx-private #1629's refutation read:
				// vcalloc_noscan(3) returned stale bytes, and a cap-1 channel's
				// status words made its writer spin forever).
				if zero_fill {
					unsafe { C.memset(ptr, 0, n) }
				}
				unsafe {
					vgc_cache(cache_idx).tiny_offset = off + n
					vgc_cache(cache_idx).tiny_allocs += 1
				}
				// tiny-block reuse: bytes already counted live at span alloc, so
				// only the total-alloc stat is bumped (per-thread).
				vgc_acct_alloc(cache_idx, 0, u64(n))
				return ptr
			}
		}
		// Allocate a new tiny block: ALWAYS a vgc_tiny_size slot, whatever size
		// opened it — the packing above carves up to vgc_tiny_size bytes from it.
		// (cx-private #1628: with exact size classes, a block opened by a 1..8-byte
		// object would be an 8-byte slot and the next packed object would write
		// into the slot after it.)
		span_class := int(C.vgc_size_class(u32(vgc_tiny_size))) * 2 + 1 // noscan
		mut span := vgc_cache_get_span(cache_idx, span_class)
		if span == unsafe { nil } {
			// No span: the reclaim-and-retry path, as the size-class paths take it
			// — the grow gate's deferral is a collection here too (batch I-1's
			// reader: falling through spent the cycle's deferral and the
			// size-class request below carved; a tiny stream reached 2.01x). Nil
			// after the retries still falls through to that path's own verdict.
			span = vgc_collect_and_retry_span(cache_idx, span_class)
		}
		if span != unsafe { nil } {
			ptr := unsafe { vgc_span_alloc_obj(mut span) }
			if ptr != unsafe { nil } {
				if zero_fill {
					unsafe { C.memset(ptr, 0, usize(span.elem_size)) }
				} else {
					$if vgc_verify ? {
						unsafe { C.memset(ptr, 0, usize(span.elem_size)) } // DEBUG: clean verifier signal (see non-tiny path)
					}
					$if vgc_closonly ? {
						unsafe { C.memset(ptr, 0, usize(span.elem_size)) } // #145: clean closure-check signal (stale-tail FP)
					}
				}
				unsafe {
					// Mark the span as tiny-packed: this slot will hold several
					// independently-allocated sub-objects, so vgc_free must never
					// reclaim it on an individual free (it would clobber live
					// siblings). Only the tracing collector reclaims tiny blocks.
					span.is_tiny = true
					vgc_cache(cache_idx).tiny = usize(ptr)
					vgc_cache(cache_idx).tiny_offset = n
					vgc_cache(cache_idx).tiny_allocs += 1
				}
				vgc_acct_alloc(cache_idx, u64(span.elem_size), u64(n))
				if span.alloc_count >= span.nelems {
					vgc_maybe_gc() // the pacer's check per filled span (see below)
				}
				return ptr
			}
		}
	}

	span_class := int(class_idx) * 2 + 1 // noscan variant
	// cx-home/v#77: the cached span when it has room (vgc_cache_span_ready, the
	// one slot read), else a cold class carves from the class's shared span
	// first, else the slow path refills the slot.
	mut cold_ptr := unsafe { voidptr(nil) }
	mut span := vgc_cache_span_ready(cache_idx, span_class)
	if span == unsafe { nil } {
		cp, mut cs := vgc_cold_alloc(cache_idx, span_class)
		cold_ptr = cp
		span = if cp != unsafe { nil } { cs } else { vgc_cache_get_span(cache_idx, span_class) }
	}
	if span == unsafe { nil } {
		// Out of span space — reclaim + retry before OOM (see the scan-path note
		// in vgc_malloc_typed_opts). Without this, a churn-time exhaustion makes
		// the array/buffer alloc NULL -> caller null deref (the residual segv).
		span = vgc_collect_and_retry_span(cache_idx, span_class)
		if span == unsafe { nil } {
			// Terminal exhaustion: loud panic, not a nil into a caller deref
			// (cx #277; see the scan-path chokepoint note).
			vgc_oom_report(n)
			_memory_panic(@FN, isize(n))
		}
	}

	mut ptr := cold_ptr
	if ptr == unsafe { nil } {
		ptr = unsafe { vgc_span_alloc_obj(mut span) }
	}
	if ptr == unsafe { nil } {
		vgc_span_handout_report(span, n) // cx-home/v#37: a handed-out span answered nil — say which
	} else {
		vgc_acct_alloc(cache_idx, u64(span.elem_size), u64(n))
		if zero_fill {
			unsafe { C.memset(ptr, 0, n) }
		}
		// The pacer's check, as on the scan path: once per filled span. Without
		// it a stream of pointer-free allocations never reached vgc_maybe_gc and
		// the heap grew past its goal until span exhaustion forced a collection
		// (batch I-1, VGCG-1: every pointer-free array buffer is no-scan since
		// cx-private #1629, so a []u8 / []int / strings.Builder stream starved
		// the pacer — vgc_noscan_pacer_test.v carved 5.02x its live set).
		if span.alloc_count >= span.nelems {
			vgc_maybe_gc()
		}
		$if vgc_verify ? {
			// DEBUG-ONLY: zero the FULL slot (not just n) so the mark-closure
			// verifier never mistakes a noscan slot's stale tail bytes for a live
			// pointer. The real collector never scans noscan spans, so this has no
			// production effect — it only cleans the verifier's signal.
			unsafe { C.memset(ptr, 0, usize(span.elem_size)) }
		}
		$if vgc_closonly ? {
			// #145 deep-fix A: same full-slot clean as vgc_verify, so cx_closonly_det's
			// closure check is not fooled by stale-tail bytes in a recycled noscan slot
			// (the suspected false-positive source). DEBUG-only; default build unaffected.
			unsafe { C.memset(ptr, 0, usize(span.elem_size)) }
		}
	}
	return ptr
}

// Allocate a large object (> 32KB) with its own span
fn vgc_alloc_large(n usize, noscan bool, zero_fill bool) voidptr {
	// cx-home/v#58: a drifting frame asks for one size (vgc_large_round); the
	// exact size is the floor the rounded request falls back to before it
	// would carve an arena (vgc_span_alloc_floor)
	exact := u32((n + vgc_page_size - 1) / vgc_page_size)
	npages := if exact > u32(vgc_max_pooled_pages) {
		vgc_oversized_round(exact)
	} else {
		vgc_large_round(exact)
	}
	vgc_large_demand_note(npages)
	mut span := vgc_span_alloc_floor(npages, exact)
	if span == unsafe { nil } {
		// Reclaim + retry before OOM (see vgc_collect_and_retry_span).
		// MUST mirror vgc_collect_and_retry_span: after force_collect, WAIT for any
		// in-flight collection to finish before retrying. vgc_force_collect no-ops when
		// another thread already holds the collector (vgc_gc_start CAS-fails and returns
		// immediately if gc_phase != off). Without the wait, N concurrent large
		// allocators that hit arena exhaustion at once burn all 8 retries spinning on a
		// still-full heap WHILE the one winning collector is mid-sweep, then spuriously
		// return nil — the caller NULL-derefs or memory_panics even though the collection
		// is about to free the spans they need. (cx-private #57: multi-mutator
		// HTTP-reactor OOM-panic. The small-object path already waits; the large path did
		// not — this closes that asymmetry. Single-threaded is unaffected: no contender,
		// so gc_phase is already off after our own force_collect.)
		C.vgc_atomic_add_u32(&vgc_grow_gate_hold, 1)
		for _ in 0 .. 8 {
			vgc_force_collect()
			for C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off {
				C.vgc_atomic_fence()
			}
			span = vgc_span_alloc_floor(npages, exact)
			if span != unsafe { nil } {
				break
			}
		}
		C.vgc_atomic_sub_u32(&vgc_grow_gate_hold, 1)
		if span == unsafe { nil } {
			// Terminal exhaustion on the large path — the field signature of
			// cx #277: the process's LARGEST allocations (multi-MB builder
			// growth) need contiguous arena space, so they fail first at the
			// ceiling. Loud panic, not a nil into the caller's first write.
			vgc_oom_report(n)
			_memory_panic(@FN, isize(n))
		}
	}

	unsafe {
		span.class_idx = 0
		span.noscan = noscan
		span.is_tiny = false // large spans are never tiny-packed (reset in case of a recycled span)
		span.dirty = 0 // concurrent mark: recycled large span starts clean
		vgc_perm_unsettle(span) // https://github.com/cx-home/v/issues/124
		span.perm = 0 // cx-home/v#15
		$if vgc_cm_verify ? {
			vgc_cmv_shadow_reset(span) // https://github.com/cx-home/v/issues/132
			vgc_cmv_fh_reset(span) // https://github.com/cx-home/v/issues/121 S1f
		}
		if span.perm_bits != nil {
			C.memset(span.perm_bits, 0, 272)
		}
		span.perm_cand = nil // born after the epoch: no candidate
		span.elem_size = u32(n)
		span.nelems = 1
		span.alloc_count = 1

		// Single-element bitmap, inline in the span (see VGC_Span.alloc_buf/mark_buf).
		span.alloc_bits = &span.alloc_buf[0]
		span.mark_bits = &span.mark_buf[0]
		span.alloc_bits[0] = 1
		span.mark_bits[0] = 0
		vgc_alloc_black_hook(span, 0) // concurrent mark: alloc-black this large object
		// Fully initialized -> publish as live (see the in_use invariant in
		// vgc_span_init; span_alloc/get_free_span leave in_use false until here).
		C.vgc_atomic_fetch_or_u8(&vgc_heap.inuse_bits[span.slot >> 3], u8(1 << (span.slot & 7)))
		span.in_use = true
	}
	// (No large-allocation list: the old vgc_heap.large_alloc chain was write-only
	// — prepended here, traversed nowhere — and its span.next links were silently
	// hijacked whenever a swept-empty large span was pooled (vgc_put_free_span
	// reuses .next). Large spans are tracked like every span: via allspans; the
	// sweep reclaims them through the same empty-span path. Removed in cx #360.)

	C.vgc_atomic_add_u64(&vgc_heap.heap_live, u64(n))
	C.vgc_atomic_add_u64(&vgc_heap.total_alloc, u64(n))
	// cx-private#1923 §1: a large object is the calling thread's allocation too
	// (gc_thread_allocated, cx-home/v#62) — already in total_alloc, so it counts as
	// flushed. The owner writes its own slot; the collector writes it only at a
	// stop, when this thread is parked.
	lidx := C.vgc_get_cache_idx()
	if lidx >= 0 {
		unsafe {
			vgc_cache(lidx).alloc_flushed += u64(n)
		}
	}

	ptr := unsafe { voidptr(span.base) }
	if zero_fill {
		unsafe { C.memset(ptr, 0, n) }
	}
	// cx-home/v#37: the object is set up and its address is in this frame
	// (scanned at a park, captured by a suspend): the in-flight claim drops
	// here, and with it the acquisition stamp (cx-home/v#50) — as a cache
	// span's does once its slot protects it (RTMEM-1). Kept, the stamp made
	// the one sweep after the allocation skip the span, so every large
	// transient of an epoch survived the collection that ended it and the
	// next epoch carved beside it (a 9 MB live set with a ~0.65 MB transient
	// a loop: 34.0 -> 23.7 MB RSS). A thread frozen before this store is
	// covered by the stamp and the claim; after it, by its frame.
	vgc_span_release_acquisition(span)
	return ptr
}

// Realloc for VGC-managed memory
fn vgc_realloc(old_ptr voidptr, new_size usize) voidptr {
	$if vgc_coarse_alloc ? {
		relock := C.vgc_alloc_try_enter() != 0
		if relock {
			C.vgc_mutex_lock(&vgc_alloc_lock)
		}
		defer {
			if relock {
				C.vgc_mutex_unlock(&vgc_alloc_lock)
				C.vgc_alloc_exit()
			}
		}
	}
	if old_ptr == unsafe { nil } {
		return vgc_malloc(new_size)
	}
	if new_size == 0 {
		return unsafe { nil }
	}
	// Find the span owning this pointer to get old size
	old_span := vgc_find_span(old_ptr)
	if old_span == unsafe { nil } {
		// Unknown object - just malloc new
		return vgc_malloc(new_size)
	}
	// The bytes old_ptr may use run from old_ptr to the END of its slot, not
	// elem_size from old_ptr; and a slot the tiny allocator packed is shared
	// with siblings, so a packed object never grows in place (cx-private #1628:
	// a 4-byte object grown to 12 overwrote the objects packed after it).
	mut old_size := usize(old_span.elem_size)
	if old_span.elem_size > 0 && usize(old_ptr) >= old_span.base {
		slot_off := (usize(old_ptr) - old_span.base) % usize(old_span.elem_size)
		old_size -= slot_off
	}
	if new_size <= old_size && !old_span.is_tiny {
		return old_ptr // fits in current allocation
	}
	// Preserve the original scan policy so raw buffers do not become scan objects.
	mut new_ptr := unsafe { nil }
	if old_span.noscan {
		new_ptr = vgc_malloc_noscan_opts(new_size, false)
	} else if old_span.has_ptrmap {
		new_ptr = vgc_malloc_typed_opts(new_size, old_span.ptrmap, old_span.ptr_words, false)
	} else {
		new_ptr = vgc_malloc_typed_opts(new_size, 0, 0, false)
	}
	if new_ptr != unsafe { nil } {
		copy_size := if old_size < new_size { old_size } else { new_size }
		// Concurrent-mark barrier: this memcpy moves the old buffer's bytes (which may
		// hold pointers) into the fresh (alloc-black) buffer with no codegen-visible
		// store, so dirty the destination span before the copy. Catch-all for every
		// realloc-based grow (array ensure_cap via realloc, map DenseArray.expand,
		// string builders, ...). new_ptr is scannable here (noscan path skips dirty).
		$if vgc_concurrent ? {
			vgc_wb_store(new_ptr)
		}
		unsafe { C.memcpy(new_ptr, old_ptr, copy_size) }
		// #1605: a grown SCAN object must not expose the recycled slot's stale
		// words between what was copied and what was asked for (the tail past
		// `new_size` is already cleared by the allocation above).
		if !old_span.noscan && new_size > copy_size {
			unsafe { C.memset(voidptr(usize(new_ptr) + copy_size), 0, new_size - copy_size) }
		}
	}
	return new_ptr
}

// Free is mostly a no-op for GC, but can hint at deallocation
// vgc_large_free_claims says whether vgc_free pools this span itself once its object is freed
// (cx-examples#249): a large object's span (one object, class 0) of the ordinary generation, on no
// central list, freed by a registered thread. Under the pool's merge floor first; a span of
// vgc_pool_merge_min pages or more too since cx-home/v#99 (vgc_large_free_pool_big_on), pooled as
// it is — joining its pooled neighbours is the sweep's work — up to vgc_max_pooled_pages (an
// oversized single-object arena waits for the sweep).
@[inline]
fn vgc_large_free_claims(span &VGC_Span) bool {
	return vgc_large_free_pool_on != 0 && span.class_idx == 0 && span.nelems == 1
		&& span.npages > 0 && (span.npages < u32(vgc_pool_merge_min)
		|| (vgc_large_free_pool_big_on != 0 && span.npages <= u32(vgc_max_pooled_pages)))
		&& span.on_central == 0
		&& span.perm == 0 && span.perm_cand == unsafe { nil } && C.vgc_get_cache_idx() >= 0
}

// vgc_large_free_pool gives a freed large object's span back to the pool at the free
// (cx-examples#249), hot: into this thread's stash when it holds no span of that length, else at
// the head of the length's pooled list — the next large request of that length, this thread's
// or another's, takes it instead of carving the arena.
//
// Before it, the free cleared the object's alloc bit and took its bytes out of heap_live, and the
// span stayed in use and empty until a sweep recycled it. The frees kept heap_live under the
// goal, so no collection was due: a loop that made a 48 KB buffer and freed it, one live at a
// time, carved 65 MB for 2,000 buffers and held 56 MB resident (dev2 arm64,
// vgc_large_free_reuse_test). cx's interpreter frees a [par] map row's 2,000-node list (48 KB)
// this way on 28 threads.
//
// The caller holds the span's in-flight claim (inflight CAS 0 -> 1, taken BEFORE the alloc bit was
// cleared): the sweep passes an in-flight span over, so between the free and this call no
// collection recycles it — whether this thread ran on, parked at a poll, or was suspended as a
// straggler. The pool is changed under free_spans_lock, as a mutator's pops and its stash's
// drain are; the collector holds that lock from its stop to its resume, so a collection is
// either before this push or after it. With a collection in flight (the phase is not off: a
// concurrent middle beside the mutators, or a stop that waits for this thread) the claim is
// dropped and the span waits for its sweep, as before.
fn vgc_large_free_pool(span &VGC_Span) {
	mut s := unsafe { &VGC_Span(span) }
	C.vgc_mutex_lock(&vgc_heap.free_spans_lock)
	if C.vgc_atomic_load_u32(&vgc_heap.gc_phase) != vgc_phase_off
		|| C.vgc_atomic_load_u32(&vgc_walk_active) != 0 || !s.in_use || s.alloc_count != 0
		|| s.pooled {
		C.vgc_atomic_store_u32(&s.inflight, 0)
		C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
		return
	}
	// under the merge floor no neighbour joins; over it (cx-home/v#99) the span is pooled as it
	// is — the merge rewrites page_span and retires a descriptor, the sweep's work under the stop
	vgc_put_free_span_opt(mut s, false) // it drops the claim
	// This thread's next request of the length takes the span from its own stash, with no
	// lock and whatever the other threads take meanwhile: a pooled span is another thread's
	// batch at its next refill (vgc_tpool_batch: up to 16 for a thread past 1 MB), and eight
	// threads that each freed one buffer and made the next carved 4.6 MB. One span a length:
	// a thread that frees what another makes (a hand-over) pools the rest for the maker. The
	// stash goes back to the pool at every stop and at the thread's exit, as its batches do.
	ci := C.vgc_get_cache_idx()
	if ci >= 0 && ci < vgc_heap.ncaches && s.npages <= u32(vgc_tpool_max_pages) && s.pooled {
		mut c := unsafe { vgc_cache(ci) }
		if unsafe { c.tpool[s.npages] } == unsafe { nil } {
			vgc_pool_unlink(mut s)
			unsafe {
				s.next = c.tpool[s.npages]
				c.tpool[s.npages] = s
			}
			c.tpool_n++
		}
	}
	C.vgc_mutex_unlock(&vgc_heap.free_spans_lock)
	C.vgc_atomic_add_u64(&vgc_lfree_pooled, 1)
	C.vgc_atomic_add_u64(&vgc_lfree_total_pooled, 1)
}

fn vgc_free(ptr voidptr) {
	$if vgc_coarse_alloc ? {
		relock := C.vgc_alloc_try_enter() != 0
		if relock {
			C.vgc_mutex_lock(&vgc_alloc_lock)
		}
		defer {
			if relock {
				C.vgc_mutex_unlock(&vgc_alloc_lock)
				C.vgc_alloc_exit()
			}
		}
	}
	if ptr == unsafe { nil } {
		return
	}
	// cx-home/v#26: a thread whose first heap operation is a free — one that
	// received the object from another thread and never allocated — must be a
	// registered mutator before it touches the span: unregistered, it is never
	// stopped or scanned, and this free would run through mark and sweep. One
	// TLS read when already registered (the common case); never waits.
	vgc_register_at_entry()
	// In a GC environment, explicit free is optional.
	// The object will be collected if unreachable.
	// However, we can mark it as free immediately for reuse.
	span := vgc_find_span(ptr)
	if span == unsafe { nil } {
		return
	}
	if span.elem_size == 0 {
		return
	}
	// TINY-BLOCK SAFETY: the tiny allocator (vgc_malloc_noscan_opts) packs several
	// independently-allocated sub-objects (each < vgc_tiny_size) into a SINGLE span
	// slot, Go-style. A tiny-packed slot is therefore NOT solely owned by the object
	// whose pointer was passed here: `obj_idx` below maps every packed sub-object
	// (and any interior pointer) to the same slot, so honoring this free would clear
	// the alloc bit for the whole slot and let a later allocation reuse it while
	// sibling sub-objects are still live -> their bytes get overwritten. (Observed as
	// map corruption: a map's `delete` frees one short string key's char buffer,
	// which shares a tiny block with other live keys.) Like Go, tiny objects are
	// never reclaimed by an individual free; only the tracing collector reclaims a
	// tiny block, and only once NONE of its packed sub-objects is reachable. So skip
	// the eager-free hint for any span the tiny allocator carved from.
	if span.is_tiny {
		return
	}
	obj_idx := u32((usize(ptr) - span.base) / usize(span.elem_size))
	$if vgc_unaligned_audit ? {
		// cx-home/v#74 piece 4: a freed slot handed to a new object is not the
		// object an unaligned word named
		if obj_idx < span.nelems {
			vgc_ua_forget(span.base + usize(obj_idx) * usize(span.elem_size))
		}
	}
	// Serialize the span-metadata mutation (alloc_bits / alloc_count / free_index)
	// under the per-size-class central lock — the SAME lock the allocator
	// (vgc_central_get_span) takes when it pops spans of this class off the
	// partial list and reads their alloc_count, and the
	// SAME lock the collector pre-acquires (for ALL 136 classes) before stopping the
	// world. Without it, an eager Perceus free racing a concurrent allocation of the
	// same class can interleave the bitmap clear / count decrement with the
	// allocator's reads -> a corrupt alloc_count or a doubly-handed-out slot. It was
	// only latent because Perceus frees are rare and the front line is thread-local.
	// This obeys the lock-before-suspend discipline: the hold is brief and does NO
	// allocation / blocking / safepoint (vgc_acct_free is lock-free), so a mutator
	// frozen here releases promptly and the collector — which acquires every central
	// lock while mutators still run, then never re-enters them — cannot deadlock.
	span_class := int(span.class_idx) * 2 + (if span.noscan { 1 } else { 0 })
	if span_class < 0 || span_class >= 136 {
		return
	}
	if obj_idx >= span.nelems || span.alloc_bits == unsafe { nil } {
		return
	}
	$if vgc_cm_verify ? {
		// https://github.com/cx-home/v/issues/121 S1f: the verifier's build holds
		// the slot until the next re-marked cycle's sweep (vgc_cmv_fh_take doc)
		if vgc_cmv_fh_take(span, obj_idx) {
			C.vgc_keep_alive(ptr)
			return
		}
	}
	// B19 free-path scaling: a span that is NOT on a central partial/full list
	// (on_central == 0 — i.e. resident in a thread mcache, or dropped and awaiting
	// sweep) has no central-list membership to guard, and its bitmap + count mutations
	// are each individually atomic, so the per-class central lock is unnecessary here.
	// Skipping it removes the dominant serializer of a same-class free storm: N threads
	// dropping objects of the same size class were N-way serialized on one lock
	// (bench_scalar anti-scaled 35->7 Mops/s T1->T8). The atomic fetch_and's PRIOR value
	// gates the count decrement, so even a (buggy) double-free cannot double-subtract —
	// only the caller that actually cleared the set bit decrements. free_index stays a
	// racy-but-safe hint (the two-pass scan in vgc_span_alloc_obj tolerates a stale
	// value). on_central is stably 0 for a mutator-owned span: it is set to 0 at
	// carve/central-pop BEFORE the span reaches the mutator (happens-before via handoff),
	// and mutators never push a span onto a central list — only the COLLECTOR does,
	// relinking swept partially-free orphans onto central.partial under STW (cx #360),
	// which cannot race this path (the world is stopped, and a span it relinks is by
	// construction not mutator-owned). Spans actually ON a central list (on_central
	// != 0) keep the lock, preserving central-list consistency AND the
	// collector's lock-before-suspend fence for them. Validated against the residual-#4
	// churn reproducer + TSan (the exact race the lock was added for).
	mask := u8(1) << (obj_idx & 7)
	byte_ptr := unsafe { &u8(voidptr(usize(span.alloc_bits) + usize(obj_idx >> 3))) }
	$if vgc_concurrent ? {
		// https://github.com/cx-home/v/issues/124: the span is no longer
		// settled, before any bit of it changes (a stop that freezes this
		// thread after the store walks the span in full)
		vgc_perm_unsettle(span)
		// cx-home/v#15: a permanent object freed here leaves the permanent
		// generation BEFORE its slot can be reused — the slot's next occupant is
		// an ordinary young object (traced, swept), not a pre-marked one whose
		// initializing stores no barrier covers. The clear walk takes the bit
		// away at the next cycle; the stale mark bit until then only keeps the
		// slot out of that cycle's garbage, which the free already accounted.
		// cx-core-code#392 K3: a freed candidate leaves the epoch (as a swept one
		// does): its slot's next occupant, born after the snapshot, is never
		// promoted (a survivor epoch's window is 16 collections, a freed slot
		// may be handed out again inside it)
		cand := span.perm_cand
		if cand != unsafe { nil } {
			unsafe {
				_ = C.vgc_atomic_fetch_and_u8(&u8(voidptr(usize(cand) + usize(obj_idx >> 3))),
					~mask)
			}
		}
		if span.perm != 0 && span.perm_bits != unsafe { nil } {
			unsafe {
				_ = C.vgc_atomic_fetch_and_u8(&u8(voidptr(usize(span.perm_bits) +
					usize(obj_idx >> 3))), ~mask)
				_ = C.vgc_atomic_fetch_and_u8(&u8(voidptr(usize(span.perm_bits) + 136 +
					usize(obj_idx >> 3))), ~mask)
			}
		}
		$if vgc_cm_verify ? {
			vgc_cmv_shadow_forget(span, obj_idx) // https://github.com/cx-home/v/issues/132
		}
		// https://github.com/cx-home/v/issues/114 Y5: under the young regime a
		// mark bit is the object's age, and a freed old object's stale bit made
		// the slot's next occupant old at birth with the phase off — no stop
		// names it, the hook never sees it, its initialising stores carry no
		// card. The bit goes with the free (as the permanent bit above): the next
		// occupant is born young. The regime off: one compare. The guard is the mode, as
		// the birth hook's: a free in the concurrent middle of the full cycle that arms the
		// regime leaves the same stale bit (https://github.com/cx-home/v/issues/155).
		if vgc_young_mode != 0 && span.mark_bits != unsafe { nil } {
			unsafe {
				_ = C.vgc_atomic_fetch_and_u8(&u8(voidptr(usize(span.mark_bits) +
					usize(obj_idx >> 3))), ~mask)
			}
		}
		// a freed candidate leaves the epoch: the slot's next occupant is born after it.
		// https://github.com/cx-home/v/issues/128: the field is read ONCE — the end
		// of an epoch nils it under this thread (another thread's
		// vgc_set_permanent, or a stop that suspended this one between a test
		// and a second read), and the clear then went through nil + the byte's
		// offset. The row a stale read names stays mapped (vgc_perm_cand_park).
		cand2 := span.perm_cand
		if cand2 != unsafe { nil } {
			unsafe {
				_ = C.vgc_atomic_fetch_and_u8(&u8(voidptr(usize(cand2) + usize(obj_idx >> 3))),
					~mask)
			}
		}
	}
	if span.on_central == 0 {
		$if vgc_birthcheck ? {
			vgc_bw_check(usize(byte_ptr), mask, 0xc1ea1)
		}
		// cx-examples#249: a large object's span is claimed before its alloc bit is
		// cleared, so no sweep recycles it under this free (vgc_large_free_pool)
		mut claimed := false
		if vgc_large_free_claims(span) {
			mut idle := u32(0)
			claimed = C.vgc_atomic_cas_u32(&span.inflight, &idle, 1)
		}
		// cx-home/v#97: the span's fields are read HERE, before the clear. The decrement below
		// can empty the span, and an empty span no claim holds is the next sweep's to recycle
		// (vgc_put_free_span: nelems, elem_size, class_idx = 0) and the pool's to hand to another
		// thread — while this thread, stopped inside this function, comes back to read them.
		// Read after the decrement, the large-free count was lost (one free in ~16,000 on eight
		// threads: nelems read 0) and vgc_acct_free took another object's size, or 0, out of
		// this thread's delta. After the decrement an unclaimed span is not touched again.
		elem := u64(span.elem_size)
		large := span.class_idx == 0 && span.nelems == 1
		span_bytes := u64(span.npages) * u64(vgc_page_size)
		obj_addr := span.base + usize(obj_idx) * usize(span.elem_size)
		old := C.vgc_atomic_fetch_and_u8(byte_ptr, ~mask)
		if (old & mask) == 0 && claimed {
			C.vgc_atomic_store_u32(&span.inflight, 0) // freed before: not this free's span
			claimed = false
		}
		if (old & mask) != 0 {
			// the hint before the decrement: the slot is free and the count still holds the span
			unsafe {
				if obj_idx < span.free_index {
					span.free_index = obj_idx
				}
			}
			C.vgc_atomic_sub_u32(&u32(voidptr(&span.alloc_count)), 1)
			// cx-home/v#96: a large object's span the free does not pool stays in use, empty,
			// until a sweep — its bytes stay resident, so they stay in heap_live (the pacer's
			// count) until that sweep resets it to the marked bytes. Taken out at the free, a
			// loop of made-and-freed buffers held heap_live under the goal and no sweep came:
			// 2,000 x 200 KB carved 324,688 KB (vgc_large_free_reuse_test). A pooled span
			// (claimed) leaves the count: the next buffer of its length takes it.
			if claimed || vgc_large_free_acct_on == 0 || !large {
				vgc_acct_free(elem)
			}
			if large {
				C.vgc_atomic_add_u64(&vgc_lfree_n, 1)
				C.vgc_atomic_add_u64(&vgc_lfree_total_n, 1)
				C.vgc_atomic_add_u64(&vgc_lfree_bytes, span_bytes)
			}
			$if vgc_freering ? {
				vgc_freering_record(obj_addr, usize(C.vgc_ra0()), usize(C.vgc_ra1()),
					usize(C.vgc_ra2()))
			}
			if claimed {
				vgc_large_free_pool(span) // under its in-flight claim: no sweep recycles it
			}
		}
		// cx-home/v#97: the pointer stays in this frame from the entry until the bit is cleared —
		// a thread stopped before the clear with the pointer in no register or stack word would
		// leave the object unmarked: the sweep frees it, the slot goes to another thread, and
		// the clear above would take that thread's live object's bit.
		C.vgc_keep_alive(ptr)
		return
	}
	// cx-home/v#16 (fable-v16): a span on a central list is freed with the same
	// atomics as a cache-resident one, without the class lock. The lock
	// protected nothing these atomics do not: the claim side is a lock-free
	// atomic OR (vgc_span_alloc_obj, which pairs itself with this AND), the
	// count is atomic, free_index is a hint, and the list fields a pop or the
	// sweep's relink touch (next/prev/on_central) are not read here. The
	// double-free guard is the AND's old value. Every Perceus free of an
	// object outliving its span's cache residency took this lock; at T16 it
	// was part of the 9 % yield tier on central[].lock.
	// Atomic clear (AND ~mask) + atomic count: pairs with the lock-free
	// atomic OR in vgc_span_alloc_obj so a free racing a concurrent
	// mcache allocation of a sibling slot in the same byte cannot lose
	// either update. (central.lock still serializes free-vs-free for
	// double-free idempotency and guards the central-list reads.)
	$if vgc_birthcheck ? {
		vgc_bw_check(usize(byte_ptr), mask, 0xc1ea1)
	}
	// cx-home/v#97: as above — the fields before the clear, the hint before the decrement, and
	// nothing of the span after it (a sweep takes an empty span off its central list and
	// recycles it)
	elem := u64(span.elem_size)
	obj_addr := span.base + usize(obj_idx) * usize(span.elem_size)
	old := C.vgc_atomic_fetch_and_u8(byte_ptr, ~mask)
	if (old & mask) != 0 {
		unsafe {
			if obj_idx < span.free_index {
				span.free_index = obj_idx
			}
		}
		C.vgc_atomic_sub_u32(&u32(voidptr(&span.alloc_count)), 1)
		vgc_acct_free(elem)
		$if vgc_freering ? {
			vgc_freering_record(obj_addr, usize(C.vgc_ra0()), usize(C.vgc_ra1()),
			usize(C.vgc_ra2()))
		}
	}
	C.vgc_keep_alive(ptr)
}

fn vgc_is_allocated(ptr voidptr) u64 {
	if ptr == unsafe { nil } {
		return 0
	}
	span := vgc_find_span(ptr)
	if span == unsafe { nil } {
		return 0
	}
	if span.elem_size == 0 {
		return 2 // span exists but elem_size 0
	}
	obj_idx := u32((usize(ptr) - span.base) / usize(span.elem_size))
	mut st := u64(0)
	if span.in_use {
		st |= 2
	}
	if obj_idx < span.nelems && span.alloc_bits != unsafe { nil } {
		if C.vgc_bitmap_get(span.alloc_bits, obj_idx) != 0 {
			st |= 1
		}
	}
	st |= u64(span.alloc_count) << 8
	return st
}

// ── #57/#58 FREE-PROVENANCE RING (-d vgc_freering) ──────────────────────────
// Attributes a bf1 UAF catch to the event that cleared the victim's alloc bit:
// an EXPLICIT vgc_free (Perceus drop / builtin free / map internals) vs the GC
// sweep. Every successful explicit clear records (ptr, ra0, ra1, ra2) in a
// lock-free global ring; vgc_uaf_check_buf scans the ring on a catch.
//   0xfee0 victim ptr found in ring => EXPLICITLY FREED while live (NOT a GC
//          root-scan bug); 0xfee1/2/3 = return-address chain of the freeing
//          call (symbolicate offline via the 0xba5e anchor); 0xfee5 = byte
//          delta ring-ptr→victim; 0xfee4 = age in frees.
//   0x5e77 not in ring => the clear came from sweep (or pre-ring history);
//          0x5e78 = total explicit frees so far (eviction-risk check).
// Ring writes are racy-by-design (slot overwrite, torn entries tolerable in a
// diagnostic); cost per free is 4 plain stores + 1 atomic increment => far
// below the masking threshold. Compiled out of default builds entirely.
const vgc_freering_size = 262144 // 2^18 entries (~8 MB total side tables)

__global vgc_freering_ptrs = [262144]usize{}
__global vgc_freering_ra0s = [262144]usize{}
__global vgc_freering_ra1s = [262144]usize{}
__global vgc_freering_ra2s = [262144]usize{}
__global vgc_freering_idx = u32(0)
__global vgc_freering_anchor_said = u32(0)

@[inline]
fn vgc_freering_record(ptr usize, ra0 usize, ra1 usize, ra2 usize) {
	i := C.vgc_atomic_add_u32(&vgc_freering_idx, 1) - 1
	slot := int(i & u32(vgc_freering_size - 1))
	vgc_freering_ptrs[slot] = ptr
	vgc_freering_ra0s[slot] = ra0
	vgc_freering_ra1s[slot] = ra1
	vgc_freering_ra2s[slot] = ra2
}

// vgc_freering_lookup: on a bf1 catch, walk the ring newest→oldest for an entry
// whose recorded base ptr is at/just-below the victim address (an explicit free
// records the object base; the victim char-buffer read may sit at base). Emits
// the verdict tags above. Bounded (one pass over ≤2^18 slots) and only runs on
// the rare catch path — cannot mask.
fn vgc_freering_lookup(strptr usize) {
	if vgc_freering_anchor_said == 0 {
		vgc_freering_anchor_said = 1
		C.vgc_say(0xba5e, u64(usize(C.vgc_ra_anchor()))) // text anchor for ASLR slide
	}
	total := C.vgc_atomic_load_u32(&vgc_freering_idx)
	mut n := u32(vgc_freering_size)
	if total < n {
		n = total
	}
	for k in 0 .. int(n) {
		i := int((total - 1 - u32(k)) & u32(vgc_freering_size - 1))
		p := vgc_freering_ptrs[i]
		if p != 0 && strptr >= p && strptr - p < 64 {
			C.vgc_say(0xfee0, u64(strptr))
			C.vgc_say(0xfee1, u64(vgc_freering_ra0s[i]))
			C.vgc_say(0xfee2, u64(vgc_freering_ra1s[i]))
			C.vgc_say(0xfee3, u64(vgc_freering_ra2s[i]))
			C.vgc_say(0xfee4, u64(u32(k)))
			C.vgc_say(0xfee5, u64(strptr - p))
			return
		}
	}
	C.vgc_say(0x5e77, u64(strptr))
	C.vgc_say(0x5e78, u64(total))
}

// DIAGNOSTIC (residual live-object-reclamation probe): watch one heap address
// across GC cycles and record whether the collector treated it as a root, marked
// it, swept it, or decommitted its span. A test sets the watch per wave (e.g.
// vgc_set_watch(c)) and reads vgc_watch_report() at a stall. Gated by
// vgc_watch_addr != 0 so it is a no-op (one compare) when unused.
__global vgc_watch_addr = usize(0)
__global vgc_watch_in_root = u32(0)
// UNUSED (the per-shade hook perturbed timing; removed)
__global vgc_watch_marked = u32(0)
// vgc_shade() set the mark bit for the watched object
__global vgc_watch_swept = u32(0)
// vgc_sweep_span() cleared the watched object's alloc bit
__global vgc_watch_decommit = u32(0)
// vgc_put_free_span() returned the watched object's span
__global vgc_watch_cycles = u32(0)
// GC cycles observed since the watch was set

// ROOT-SCAN-MISS localizers (set ONLY in the bounded root-scan paths
// vgc_mark_roots / vgc_scan_suspended_roots / the spawn-root shade loop — NEVER
// in the per-word vgc_shade mark drain, so they do not perturb the timing-
// sensitive residual). Each records WHICH scanned root (if any) held a pointer to
// the watched object this cycle; combined with vgc_watch_marked they pin whether
// the miss is "no root held it" vs "a root held it but the mark/sweep dropped it".
__global vgc_watch_in_stack = u32(0)
// (thread idx+1) whose [stack_lo,stack_hi] held a word == watch_addr
__global vgc_watch_in_reg = u32(0)
// (thread idx+1) whose captured registers held watch_addr
__global vgc_watch_in_spawn = u32(0)
// bit0=a spawn-root ptr == watch_addr; bit1=a spawn-root OBJECT held a word == watch_addr
__global vgc_watch_rng_cov = u32(0)
// (thread idx+1) whose [stack_lo,stack_hi] numerically COVERS watch_addr

// vgc_set_watch arms the diagnostic GC watch on the object at `ptr`, resetting the
// per-watch counters (root/marked/swept/decommit/cycles/stack hits) so a single
// object can be tracked across collection cycles. It is a debugging aid for the
// vgc backend and has no effect on normal allocation or collection.
@[markused]
pub fn vgc_set_watch(ptr voidptr) {
	vgc_watch_in_root = 0
	vgc_watch_marked = 0
	vgc_watch_swept = 0
	vgc_watch_decommit = 0
	vgc_watch_cycles = 0
	vgc_watch_in_stack = 0
	vgc_watch_in_reg = 0
	vgc_watch_in_spawn = 0
	vgc_watch_rng_cov = 0
	for i in 0 .. 8 {
		vgc_watch_stage[i] = 0
		vgc_watch_stage_span[i] = 0
	}
	C.vgc_atomic_fence()
	vgc_watch_addr = usize(ptr)
}

// DIAGNOSTIC: scan a root range [lo,hi) for a word whose value == vgc_watch_addr
// (a stack/heap-resident pointer to the watched object) and record the 1-based
// thread index. Also records numeric range coverage. Runs ONLY when a watch is
// set and ONLY over bounded root ranges (the stacks, the spawn-arg objects) — it
// is NOT on the per-word mark-drain path, so it leaves the residual's timing
// intact (the earlier per-shade hook masked the bug; this does not).
fn vgc_watch_scan_range(lo usize, hi usize, idx int) {
	w := vgc_watch_addr
	if w == 0 || lo == 0 || hi <= lo {
		return
	}
	if w >= lo && w < hi {
		vgc_watch_rng_cov = u32(idx + 1)
	}
	start := (lo + sizeof(usize) - 1) & ~(usize(sizeof(usize)) - 1)
	mut addr := start
	for addr + sizeof(usize) <= hi {
		val := C.vgc_load_word(addr)
		if val == w {
			vgc_watch_in_stack = u32(idx + 1)
			return
		}
		addr += sizeof(usize)
	}
}

// DIAGNOSTIC: does spawn-arg object p hold a pointer to the watched object
// (i.e. does shading the arg actually reach c via arg->...->c)? Sets bit1 of
// vgc_watch_in_spawn. Bounded to one span elem; gated on a live watch.
fn vgc_watch_scan_obj(p usize) {
	w := vgc_watch_addr
	if w == 0 || p == 0 {
		return
	}
	span := vgc_find_span(voidptr(p))
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0 {
		return
	}
	end := p + usize(span.elem_size)
	mut addr := p & ~(usize(sizeof(usize)) - 1)
	for addr + sizeof(usize) <= end {
		val := C.vgc_load_word(addr)
		if val == w {
			vgc_watch_in_spawn |= 2
			return
		}
		addr += sizeof(usize)
	}
}

// Packed report: bit0=in_root bit1=marked bit2=swept bit3=decommit, high bits=cycles.
@[markused]
fn vgc_watch_report() u64 {
	mut r := u64(0)
	if vgc_watch_in_root != 0 {
		r |= 1
	}
	if vgc_watch_marked != 0 {
		r |= 2
	}
	if vgc_watch_swept != 0 {
		r |= 4
	}
	if vgc_watch_decommit != 0 {
		r |= 8
	}
	r |= u64(vgc_watch_cycles) << 8
	return r
}

// Packed root-scan localizer report: byte0=in_stack(thread idx+1),
// byte1=in_reg(thread idx+1), byte2=in_spawn(bit0 direct / bit1 via-arg-object),
// byte3=rng_cov(thread idx+1). All zero ⇒ NO scanned root held a pointer to the
// watched object this cycle = a genuine root-scan miss. Nonzero in_stack/in_reg/
// in_spawn while vgc_watch_marked==0 ⇒ a root held it but the mark/sweep dropped it.
@[markused]
fn vgc_watch_roots_report() u64 {
	mut r := u64(vgc_watch_in_stack & 0xff)
	r |= u64(vgc_watch_in_reg & 0xff) << 8
	r |= u64(vgc_watch_in_spawn & 0xff) << 16
	r |= u64(vgc_watch_rng_cov & 0xff) << 24
	return r
}

// STAGED mark-probe: now that root discovery is proven to FIND c (vgc_watch_roots
// shows c in main's reg + a worker stack + the spawn arg), pin WHERE the mark
// fails. vgc_watch_snapshot(stage) records the watched object's span state at a
// checkpoint in vgc_gc_start; per-stage packed bits: bit0=span found, bit1=in_use,
// bit2=alloc_bit set, bit3=mark_bit set. vgc_watch_stage_span carries span.base
// (identity) so we can see if mark and sweep operate on DIFFERENT spans. 6 calls
// per cycle — off the per-word hot path.
__global vgc_watch_stage = [8]u64{}
__global vgc_watch_stage_span = [8]u64{}

fn vgc_watch_snapshot(stage int) {
	if vgc_watch_addr == 0 || stage < 0 || stage >= 8 {
		return
	}
	w := vgc_watch_addr
	mut v := u64(0)
	mut sbase := u64(0)
	span := vgc_find_span(voidptr(w))
	if span != unsafe { nil } {
		v |= 1
		sbase = u64(span.base)
		if span.in_use {
			v |= 2
		}
		if span.elem_size != 0 {
			obj_idx := u32((w - span.base) / usize(span.elem_size))
			if obj_idx < span.nelems {
				if span.alloc_bits != unsafe { nil }
					&& C.vgc_bitmap_get(span.alloc_bits, obj_idx) != 0 {
					v |= 4
				}
				if span.mark_bits != unsafe { nil }
					&& C.vgc_bitmap_get(span.mark_bits, obj_idx) != 0 {
					v |= 8
				}
			}
		}
		if span.noscan {
			v |= 32 // bit5: span is noscan (would never be scanned for outgoing ptrs)
		}
	}
	// bit4: does w pass vgc_shade's FAST-REJECT arena-bounds gate? vgc_shade
	// returns immediately (never marks) if this fails — yet find_span (bit0) and
	// sweep use the independent addr_map. A bit0=1,bit4=0 stage = the smoking gun:
	// the object is a real heap object that vgc_shade refuses to mark.
	if w >= vgc_arena_lo && w < vgc_arena_hi {
		v |= 16
	}
	vgc_watch_stage[stage] = v
	vgc_watch_stage_span[stage] = sbase
}

@[markused]
fn vgc_watch_stage_report(stage int) u64 {
	if stage < 0 || stage >= 8 {
		return 0
	}
	return vgc_watch_stage[stage]
}

@[markused]
fn vgc_watch_stage_span_report(stage int) u64 {
	if stage < 0 || stage >= 8 {
		return 0
	}
	return vgc_watch_stage_span[stage]
}

@[markused]
fn vgc_arena_lo_report() u64 {
	return u64(vgc_arena_lo)
}

@[markused]
fn vgc_arena_hi_report() u64 {
	return u64(vgc_arena_hi)
}

// Calloc (zero-initialized allocation)
fn vgc_calloc(n usize) voidptr {
	return vgc_malloc(n) // vgc_malloc already zeroes memory
}

// Typed memdup: allocate with pointer map and copy source data.
// Used by HEAP_vgc() macro for struct allocations with known layout.
@[markused]
fn vgc_memdup_typed(src voidptr, n isize, ptrmap u64, ptr_words u8) voidptr {
	if src == unsafe { nil } || n <= 0 {
		return unsafe { nil }
	}
	mem := vgc_malloc_typed_opts(usize(n), ptrmap, ptr_words, false)
	if mem != unsafe { nil } {
		$if vgc_concurrent ? {
			vgc_wb_store_into(mem) // concurrent-mark barrier: dup'd bytes may hold pointers
		}
		unsafe { C.memcpy(mem, src, n) }
	}
	return mem
}

// Memdup variants that skip zero-fill when the destination will be overwritten.
@[markused]
fn vgc_memdup(src voidptr, n isize) voidptr {
	if src == unsafe { nil } || n <= 0 {
		return unsafe { nil }
	}
	mem := vgc_malloc_typed_opts(usize(n), 0, 0, false)
	if mem != unsafe { nil } {
		$if vgc_concurrent ? {
			vgc_wb_store_into(mem) // concurrent-mark barrier: dup'd bytes may hold pointers
		}
		unsafe { C.memcpy(mem, src, n) }
	}
	return mem
}

@[markused]
fn vgc_memdup_noscan(src voidptr, n isize) voidptr {
	if src == unsafe { nil } || n <= 0 {
		return unsafe { nil }
	}
	mem := vgc_malloc_noscan_opts(usize(n), false)
	if mem != unsafe { nil } {
		unsafe { C.memcpy(mem, src, n) }
	}
	return mem
}

// ============================================================
// Span lookup (find which span owns an address) - O(1) via address map
// ============================================================

// vgc_find_arena_scans counts vgc_find_arena's linear scans of the arena table;
// read by vgc_find_arena_selftest.
__global vgc_find_arena_scans = u64(0)

// vgc_find_arena resolves addr to the index of the arena it lies in, or -1
// (the arena resolution of vgc_find_span, which the card barrier shares —
// cx-home/v#56 step 1).
fn vgc_find_arena(addr usize) int {
	// The addr_map is a COARSE 1GB-granularity hint (VGC_ADDR_SHIFT=30) but arenas
	// are only 64MB (vgc_arena_size), so up to 16 arenas share one chunk and each
	// new arena's vgc_addr_map_register OVERWRITES the chunk's single entry. The
	// hint therefore resolves only the NEWEST arena in a shared chunk; an address
	// in an older arena of that chunk would otherwise be reported as "no span".
	// That asymmetry is fatal: vgc_shade(addr) bails on a nil span and never marks
	// the object, while vgc_do_sweep walks allspans directly and frees it -> a
	// live, reachable object is reclaimed (the residual P3 bug). So: use the hint,
	// but if it does not actually contain addr, fall back to a linear scan over all
	// arenas (narenas <= vgc_max_arenas; the entries are dense ~32 B structs now —
	// cx #282 — so even the full table is a ~32 KB stride) so find_span is as
	// complete as the allspans sweep. (Collection is rare behind the Perceus front
	// line; the scan only runs on a hint miss.)
	// ACQUIRE-load narenas (paired with the RELEASE store in vgc_span_alloc): if we
	// observe a given count, we also observe the fully-initialized arenas[] entries
	// + page maps it gates. A plain read here raced the locked writer (TSan).
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	mut arena_idx := C.vgc_addr_to_arena(addr)
	// cx-platform-store#55: a chunk with no first entry is a chunk no arena
	// touches (vgc_addr_map_register fills the first entry of every chunk an
	// arena covers) — the address is in no arena, no scan (the mark's
	// non-pointer words between hundreds of arenas each scanned the table)
	if arena_idx < 0 && (addr >> 26) < 65536 {
		return -1
	}
	if arena_idx < 0 || arena_idx >= nar || addr < vgc_heap.arenas[arena_idx].base
		|| addr >= vgc_heap.arenas[arena_idx].base + vgc_heap.arenas[arena_idx].size {
		// the chunk's second arena (cx-home/v#15 lever 3: an arena straddles
		// two chunks, so the one entry missed for the older arena's part of a
		// shared chunk and every such lookup scanned the arenas linearly)
		arena_idx = C.vgc_addr_to_arena2(addr)
	}
	if arena_idx < 0 || arena_idx >= nar || addr < vgc_heap.arenas[arena_idx].base
		|| addr >= vgc_heap.arenas[arena_idx].base + vgc_heap.arenas[arena_idx].size {
		arena_idx = -1
		C.vgc_atomic_add_u64(&vgc_find_arena_scans, 1)
		for i in 0 .. nar {
			a := unsafe { &vgc_heap.arenas[i] }
			if addr >= a.base && addr < a.base + a.size {
				arena_idx = i
				break
			}
		}
	}
	return arena_idx
}

// vgc_arena_at: arena idx's record, by address — an indexed read of the fixed
// table is bounds checked even inside unsafe; the caller holds idx inside
// [0, narenas).
@[inline]
fn vgc_arena_at(idx int) &VGC_Arena {
	return unsafe { &VGC_Arena(voidptr(usize(voidptr(&vgc_heap.arenas[0])) + usize(idx) * sizeof(VGC_Arena))) }
}

// vgc_find_span: the span that owns ptr's page, or nil. The common case is
// answered in line (https://github.com/cx-home/v/issues/134 slice V4): the
// address map's first entry for the chunk names an arena (one load), the
// arena's record holds the address (base and size read without a bounds
// check: the index was tested against the published arena count), and the
// span is one load from the arena's page map. Every other case — the chunk's
// second arena, a chunk with a third, an address in no arena, a page past the
// map — takes vgc_find_span_far, the full search (vgc_find_arena), which
// answers the same for an address the fast path answers: the first entry is
// the arena vgc_find_arena tries first, under the same two tests.
// The drain's vgc_shade, the promotion scan and the re-scan's full path call
// this for every heap pointer they read; as an out-of-line vgc_find_arena
// with bounds-checked reads of the arena record it was 119 instructions a
// call in the release cx (the issue's split).
@[inline]
fn vgc_find_span(ptr voidptr) &VGC_Span {
	addr := usize(ptr)
	idx := C.vgc_addr_to_arena(addr)
	// ACQUIRE-load narenas (paired with the RELEASE store in vgc_span_alloc):
	// an index under the count is an arena whose record and page map are
	// initialised (the address map is registered before the count is stored)
	if idx >= 0 && idx < int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas)))) {
		a := vgc_arena_at(idx)
		// addr below a.base wraps to a page index past the map
		page_idx := (addr - a.base) / vgc_page_size
		if page_idx < a.size / vgc_page_size {
			// ACQUIRE-load the slot (see vgc_find_span_far)
			return unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[page_idx]))))) }
		}
	}
	return vgc_find_span_far(ptr)
}

@[noinline]
fn vgc_find_span_far(ptr voidptr) &VGC_Span {
	addr := usize(ptr)
	arena_idx := vgc_find_arena(addr)
	if arena_idx < 0 {
		return unsafe { nil }
	}
	a := unsafe { &vgc_heap.arenas[arena_idx] }
	page_idx := (addr - a.base) / vgc_page_size
	// Bound = the arena's own page count (maps are sized size/vgc_page_size —
	// cx #282), so interior pointers into an oversized single-object arena
	// resolve past the first 64 MB too (the old fixed bound returned nil there).
	if page_idx < a.size / vgc_page_size {
		// ACQUIRE-load the page_span slot (paired with vgc_span_alloc's RELEASE
		// store). This reader is lock-free (the collector calls it during STW and
		// the mutator calls it from vgc_free/vgc_realloc), so it cannot take
		// vgc_heap.lock; the per-slot atomic gives the happens-before that the
		// locked writer's plain store lacked for existing-arena span carves. The
		// one extra dependent load (the out-of-line map pointer) is on the
		// free/realloc/shade path, NOT the mcache alloc fast path.
		return unsafe { &VGC_Span(voidptr(C.vgc_atomic_load_u64(&u64(voidptr(&a.page_span[page_idx]))))) }
	}
	return unsafe { nil }
}

// Get the allocation size of an object
fn vgc_get_obj_size(ptr voidptr) usize {
	span := vgc_find_span(ptr)
	if span == unsafe { nil } {
		return 0
	}
	return usize(span.elem_size)
}

// Check if an address is within the GC heap - O(1) with fast bounds reject
fn vgc_is_heap_ptr(addr usize) bool {
	// Fast reject: most words on the stack are NOT heap pointers
	if addr < vgc_arena_lo || addr >= vgc_arena_hi {
		return false
	}
	// ACQUIRE-load narenas (paired with vgc_span_alloc's RELEASE store).
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	arena_idx := C.vgc_addr_to_arena(addr)
	if arena_idx >= 0 && arena_idx < nar {
		a := unsafe { &vgc_heap.arenas[arena_idx] }
		if addr >= a.base && addr < a.base + a.used {
			return true
		}
	}
	// the chunk's second arena (see vgc_find_span)
	arena2 := C.vgc_addr_to_arena2(addr)
	if arena2 < 0 || arena2 >= nar {
		return false
	}
	a2 := unsafe { &vgc_heap.arenas[arena2] }
	return addr >= a2.base && addr < a2.base + a2.used
}

// Safepoint: called when GC needs threads to stop. Spills callee-saved
// registers (vgc_park_spill) before recording the stack range, so roots that
// live only in registers are scanned. Marks stopped, then spins until the
// collector finishes the (full) stop-the-world mark+sweep.
fn vgc_safepoint() {
	cache_idx := C.vgc_get_cache_idx()
	if cache_idx < 0 {
		return
	}
	unsafe {
		C.vgc_park_spill(&vgc_heap.gc_stop_flag, &vgc_heap.gc_stop_seq, &vgc_heap.gc_stopped_count,
			&vgc_cache(cache_idx).stopped, &vgc_cache(cache_idx).park_seq,
			&vgc_cache(cache_idx).stack_lo, &vgc_cache(cache_idx).stack_hi,
			&vgc_cache(cache_idx).spill_hi, vgc_cache(cache_idx).stack_base)
	}
}

// ── Schedule perturbation (cx-private#1923 §2) ──────────────────────────────
// A perturbation point gives the core up at random, at the per-mille the mode was
// set to (VGC_PERTURB at start-up, or vgc_perturb_set), so the interleavings a quiet
// box never produces are produced on purpose and the stress corpus runs under them.
// The points: the allocator's poll (vgc_maybe_gc) and every caller of vgc_perturb
// (cx's channel locks). One yielding draw in eight sleeps 50 us instead of only
// giving the core up. Off, a point is one atomic load and a branch.

// vgc_perturb_parse reads VGC_PERTURB's value: a per-mille clamped to 1000; absent,
// negative or not a number is 0 (off).
pub fn vgc_perturb_parse(s &char) u32 {
	if s == unsafe { nil } {
		return 0
	}
	v := C.atoll(s)
	if v <= 0 {
		return 0
	}
	if v > 1000 {
		return 1000
	}
	return u32(v)
}

// vgc_perturb_set sets the mode: the per-mille of points that yield (clamped to
// 1000) and the seed; every thread reseeds its draw at its next point.
pub fn vgc_perturb_set(permille u32, seed u64) {
	C.vgc_atomic_store_u32(&vgc_perturb_permille, 0)
	C.vgc_atomic_store_u64(&vgc_perturb_seed, seed)
	C.vgc_atomic_add_u64(&vgc_perturb_gen, 1)
	C.vgc_atomic_store_u32(&vgc_perturb_permille, if permille > 1000 {
		u32(1000)
	} else {
		permille
	})
}

// vgc_perturb_taken: how many perturbation points have yielded since start-up
pub fn vgc_perturb_taken() u64 {
	return C.vgc_atomic_load_u64(&vgc_perturb_count)
}

// vgc_perturb is a perturbation point (exported for C callers under that name)
@[export: 'vgc_perturb']
pub fn vgc_perturb() {
	pm := C.vgc_atomic_load_u32(&vgc_perturb_permille)
	if pm == 0 {
		return
	}
	d := C.vgc_perturb_draw(pm, C.vgc_atomic_load_u64(&vgc_perturb_seed), C.vgc_atomic_load_u64(&vgc_perturb_gen))
	if d == 0 {
		return
	}
	C.vgc_atomic_add_u64(&vgc_perturb_count, 1)
	if d == 2 {
		C.vgc_usleep(50)
	} else {
		C.vgc_yield()
	}
}

// ── GC-safe blocking regions (cx #316) ──────────────────────────────────────
// vgc_safe_region_enter marks THIS thread as parked in a GC-safe blocking
// region: it records its entry-time stack prefix [sp, stack_base] and spills
// its callee-saved registers into the off-stack per-thread snapshot, then
// publishes safe=1. While safe, the cooperative collector excludes the thread
// from the STW park wait AND from mach suspend/resume — its roots are the
// recorded prefix + snapshot, both immutable for the region's duration by the
// caller contract (documented in full at vgc_safe_enter_spill in
// vgc_platform.h: no allocation, no GC-pointer stores, no new GC references
// carried across exit). Cheap: setjmp + a bounded word copy + one seq_cst
// store — suitable for a per-park hot path. No-op for unregistered threads
// (they are invisible to the collector anyway).
// The register snapshot is taken in C, at the first statement of
// vgc_safe_region_enter_capture (VGC_ENTRY_REGS in vgc_platform.h), where the
// callee-saved registers are still the caller's; this wrapper takes no
// argument and only calls it. The frames below the caller die when the entry
// returns; the snapshot holds the caller's registers for the region in the
// record's 40 words (vgc_safe_region_callee_saved_test,
// vgc_safe_region_record_size_test).
fn vgc_safe_region_enter() {
	C.vgc_safe_region_enter_capture()
}

// vgc_safe_region_enter_with is the rest of the entry, under a fixed C name
// for vgc_safe_region_enter_capture: entry_regs is its snapshot
// (vgc_safe_spill_words words).
@[export: 'vgc_safe_region_enter_with']
fn vgc_safe_region_enter_with(entry_regs voidptr) {
	cache_idx := C.vgc_get_cache_idx()
	if cache_idx < 0 {
		return
	}
	vgc_safe_cache_flush(cache_idx)
	unsafe {
		vgc_cache(cache_idx).parked_us -= u32(C.vgc_now_ns() / 1000)
		vgc_cache(cache_idx).parked_open = true
		C.vgc_safe_enter_spill(&vgc_cache(cache_idx).safe, &vgc_cache(cache_idx).stack_lo,
			&vgc_cache(cache_idx).stack_hi, vgc_cache(cache_idx).stack_base, &usize(entry_regs),
			&vgc_cache(cache_idx).safe_regs[0], vgc_safe_spill_words)
	}
}

// vgc_safe_cache_flush hands this thread's cached spans to the other threads as
// it enters a GC-safe region, once per collection cycle (cx-home/v#36). A
// parked channel worker had touched about ten size classes, and each class left
// a fresh 8 KB span in its cache a few objects in. 10,000 parked workers held
// 1.25 GB against a 63 MB live set, because no other thread could allocate into
// those free slots. Each span with free slots goes onto its class's
// central.partial list, where the next refill of that class (any thread's)
// takes it. A full span is dropped: it stays in allspans and the sweep returns
// it to circulation, the B18 case of vgc_cache_get_span. The thread refills
// each class it touches after the region, once.
// SOUND: the read of alloc[sc], the push and the clear all happen under
// central[sc].lock. The collector takes every central lock before it stops the
// world and holds them through mark and sweep, so no sweep can run between the
// read and the push. Until the push the span is this cache's, protected like
// any cached span. Only the owner writes its alloc[] outside a stop. The
// semaphore waits enter the region holding sem.mtx, and that adds no lock
// cycle: a mutator holds a central lock only for one push or pop, the
// collector takes it before the stop (a mutator spinning on it then is
// suspended like any allocating thread), and neither ever waits for a user
// semaphore. The tiny cursor stays: its block is an allocated object, and
// vgc_protect_cached_spans stamps its span.
fn vgc_safe_cache_flush(cache_idx int) {
	mut c := unsafe { vgc_cache(cache_idx) }
	gen := u32(vgc_heap.gc_cycle) + 1
	if c.flush_gen == gen {
		return
	}
	c.flush_gen = gen
	vgc_safe_cache_quarantine(cache_idx)
	vgc_cache_spans_release(cache_idx)
}

// vgc_cache_spans_release hands the spans a cache holds to the other threads:
// each span with free slots onto its class's central.partial list, where the
// next refill of that class (any thread's) takes it; a full span dropped (it
// stays in allspans and the sweep returns it to circulation). The body of
// vgc_safe_cache_flush (its locking argument above), read at a thread's exit
// too (cx-home/v#65): the exit callback drained the stash and released the
// slot, and the next registration cleared the slot's span pointers, so every
// span the dead thread had touched — a fresh 8 KB span per size class, a few
// objects in — stayed in use and out of every cache until a sweep relinked
// it, and the pacer saw nothing to collect for (a short thread's garbage is
// a few KB; the spans it strands 25–85 KB): a program spawning a thread per
// request read 85 MB resident after 1,000 threads and 145 MB after 5,000,
// against 3.6 MB for the same work inline. Caller: the slot's owner, the
// slot still registered (only the owner writes its alloc[] outside a stop).
fn vgc_cache_spans_release(cache_idx int) {
	mut c := unsafe { vgc_cache(cache_idx) }
	for sc in 0 .. 136 {
		if unsafe { c.alloc[sc] } == 0 {
			continue
		}
		central := unsafe { &vgc_heap.central[sc] }
		C.vgc_mutex_lock(&central.lock)
		mut s := vgc_cache_span(c, sc)
		if s != unsafe { nil } {
			if s.in_use && s.alloc_count < s.nelems && s.on_central == 0 && s.class_idx != 0 {
				unsafe {
					s.next = central.partial
					s.prev = nil
					if s.next != nil {
						s.next.prev = s
					}
					vgc_heap.central[sc].partial = s
					s.on_central = 1
				}
			}
			unsafe {
				c.alloc[sc] = 0
			}
		}
		C.vgc_mutex_unlock(&central.lock)
	}
}

// vgc_safe_cache_quarantine claims, before vgc_safe_cache_flush hands this
// thread's cached spans to the other threads, every FREE slot of those spans
// that a word on this thread's own stack or in its registers points into, and
// zeroes it (cx-private#1886). A thread entering a safe region keeps its live
// frames, and their stale words (an uninitialised slot, a dead temporary) are
// roots for the whole region: while the span was this thread's, a stale word
// at a free slot was harmless — only this thread, blocked, could fill it. Once
// the span is on central.partial another thread fills that slot, and the stale
// word roots the new object and everything it reaches: a thread joining a
// list-builder kept a 240 MB doubly-linked list alive through one main-stack
// word (vgc_metadata_roots_test with the join a safe region: 245,760,xxx B
// retained, the word 0xC8 below the test's local, an early list node's slot).
// A claimed slot is an allocated, zeroed object: the stale word keeps it
// (it reaches nothing), the other threads never get it, and the first sweep
// after the word is gone frees it. Only the owner writes a cached span's
// alloc bits outside a stop (the atomic OR pairs with vgc_free's atomic AND).
fn vgc_safe_cache_quarantine(cache_idx int) {
	mut c := unsafe { vgc_cache(cache_idx) }
	mut any := false
	for sc in 0 .. 136 {
		s := vgc_cache_span(c, sc)
		if s != unsafe { nil } && s.in_use && s.alloc_count < s.nelems && s.class_idx != 0 {
			any = true
			break
		}
	}
	if !any {
		return
	}
	mut regs := [vgc_safe_spill_words]usize{}
	sp := C.vgc_spill_regs(&regs[0], vgc_safe_spill_words)
	for k in 0 .. vgc_safe_spill_words {
		vgc_quarantine_word(mut c, regs[k])
	}
	hi := c.stack_base
	if hi > sp {
		w := usize(sizeof(usize))
		mut a := (sp + w - 1) & ~(w - 1)
		for a + w <= hi {
			vgc_quarantine_word(mut c, C.vgc_load_word(a))
			a += w
		}
	}
}

// vgc_quarantine_word claims the free slot `v` points into when that slot is in
// one of this cache's partly-free spans (vgc_safe_cache_quarantine).
@[inline]
fn vgc_quarantine_word(mut c VGC_Cache, v usize) {
	if v < vgc_arena_lo || v >= vgc_arena_hi {
		return
	}
	mut span := vgc_find_span(voidptr(v))
	if span == unsafe { nil } || !span.in_use || span.class_idx == 0 || span.elem_size == 0
		|| span.alloc_bits == unsafe { nil } {
		return
	}
	spc := int(span.class_idx) * 2 + if span.noscan { 1 } else { 0 } // the span class (vgc_central_get_fresh)
	if unsafe { c.alloc[spc] } != span.slot + 1 {
		return
	}
	idx := u32((v - span.base) / usize(span.elem_size))
	if idx >= span.nelems {
		return
	}
	byte_i := idx >> 3
	mask := u8(1) << (idx & 7)
	old := unsafe { C.vgc_atomic_fetch_or_u8(&u8(voidptr(usize(span.alloc_bits) + usize(byte_i))), mask) }
	if (old & mask) != 0 {
		return
	}
	unsafe {
		C.vgc_atomic_add_u32(&u32(voidptr(&span.alloc_count)), 1)
		C.memset(voidptr(span.base + usize(idx) * usize(span.elem_size)), 0, span.elem_size)
	}
	vgc_alloc_black_hook(span, idx)
}

// vgc_safe_region_exit leaves the safe region via the Dekker handshake
// (vgc_safe_exit_handshake): announce safe=0 first, then block until any
// in-progress cooperative STW resumes the world. The snapshot is cleared
// afterwards so a long-running thread does not keep pinning objects it
// referenced at its LAST park (the vgc_heap data-segment scan shades the
// snapshot conservatively every cycle). Clearing after the handshake is
// sound: no cycle is scanning the snapshot once the flag dropped, and a
// back-to-back cycle that starts mid-clear covers this thread as a normal
// running mutator (safe==0) — a torn snapshot is then at most over-retention.
fn vgc_safe_region_exit() {
	cache_idx := C.vgc_get_cache_idx()
	if cache_idx < 0 {
		return
	}
	unsafe {
		C.vgc_safe_exit_handshake(&vgc_cache(cache_idx).safe, &vgc_heap.gc_stop_flag)
		if vgc_cache(cache_idx).parked_open {
			vgc_cache(cache_idx).parked_us += u32(C.vgc_now_ns() / 1000)
			vgc_cache(cache_idx).parked_open = false
		}
		for w in 0 .. vgc_safe_spill_words {
			vgc_cache(cache_idx).safe_regs[w] = 0
		}
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// #63/#145 PASSIVE CAPTURE INSTRUMENT — masking-proof sweep-while-live ORACLE.
// Ported (verbatim semantics) from diagnostic branch issue63-passive-instrument
// (commit f3e962e6fb) onto the SHIPPING cooperative-safepoint collector so the
// concurrency-soundness gate exercises the real shipping binary (the prior gate
// built these defines as silent no-ops — the fork lacked the instrument, so the
// 0xbf1 grep could never match). Includes ONLY: (1) UAF detector at the crash-path
// read, (2) swept-log written by the sweep free-path (vgc_slog_record), (3) GOLD
// correlation (read-after-free vs swept-log). EXCLUDES arming/quarantine/holder-
// find/forced-collects (those masked the crash). Function bodies always compile;
// only CALLED from `$if vgc_passive ?` sites (map.v/string.v/sweep), so the default
// build is unaffected. Tags: 0xbf1=freed buf ptr, 0xbf2=len, 0xbf3=size-class;
// 0xc0de=GOLD victim, 0xc0d1=freed-at-gen; 0xda1-3/0xdb0/0xdc0=absurd-len report.
// ─────────────────────────────────────────────────────────────────────────────

const vgc_slog_n = 65536

__global vgc_slog_addr = [65536]usize{}
// freed small-buffer addrs (ring)
__global vgc_slog_gen = [65536]u32{}
// gc gen when freed
__global vgc_slog_sc = [65536]u32{}
// size class
__global vgc_slog_head = u32(0)
__global vgc_slog_total = u64(0)
// total small frees recorded (stat)
__global vgc_uaf_count = u32(0)
__global vgc_gold_total = u64(0)
// total GOLD correlations (swept -> read-after-free)

// vgc_slog_record: called from the sweep free-path (STW) for each freed small
// noscan buffer. Lock-free ring push (collector is the only writer during STW).
fn vgc_slog_record(addr usize, sc u32) {
	vgc_slog_total++
	h := vgc_slog_head % u32(vgc_slog_n)
	vgc_slog_addr[h] = addr
	vgc_slog_gen[h] = u32(vgc_heap.gc_cycle)
	vgc_slog_sc[h] = sc
	vgc_slog_head = h + 1
}

// vgc_slog_find: was `addr` recorded as swept-freed? Returns gen+1 if so, else 0.
fn vgc_slog_find(addr usize) u64 {
	for i in 0 .. vgc_slog_n {
		if vgc_slog_addr[i] == addr {
			return u64(vgc_slog_gen[i]) + 1
		}
	}
	return 0
}

// vgc_uaf_classify: report size class + alloc/mark/noscan state of the GC object
// at `addr` (or a sentinel if non-arena / not a live span object).
fn vgc_uaf_classify(tag u64, addr usize) {
	if addr < vgc_arena_lo || addr >= vgc_arena_hi {
		C.vgc_say(tag, u64(0xffffffffffffffff)) // not in GC arena (C/anon/stack)
		return
	}
	span := vgc_find_span(voidptr(addr))
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0 {
		C.vgc_say(tag, u64(0xdeadbeef))
		return
	}
	idx := u32((addr - span.base) / usize(span.elem_size))
	mut a := u32(9)
	mut m := u32(9)
	if span.alloc_bits != unsafe { nil } && idx < span.nelems {
		a = u32(C.vgc_bitmap_get(span.alloc_bits, idx))
	}
	if span.mark_bits != unsafe { nil } && idx < span.nelems {
		m = u32(C.vgc_bitmap_get(span.mark_bits, idx))
	}
	C.vgc_say(tag, u64(span.elem_size))
	C.vgc_say(tag + 1, (u64(a) << 4) | u64(m))
	C.vgc_say(tag + 2, if span.noscan { u64(1) } else { u64(0) })
}

// vgc_uaf_report: an absurd .len was read from a key struct (struct freed + span
// reused with payload bytes). Reports the read + classifies the holder + buffer.
fn vgc_uaf_report(loc usize, slen int, strptr usize) {
	vgc_uaf_count++
	if vgc_uaf_count > 60 {
		return
	}
	C.vgc_say(0xda1, u64(loc))
	C.vgc_say(0xda2, u64(u32(slen)))
	C.vgc_say(0xda3, u64(strptr))
	vgc_uaf_classify(0xdb0, loc)
	vgc_uaf_classify(0xdc0, strptr)
}

// vgc_addr_in_arena reports whether `addr` lies inside one of the heap's
// arenas — the union of [base, base + size), not the [vgc_arena_lo,
// vgc_arena_hi) span that also covers the foreign mappings between them
// (cx-private#2011). Diagnostic path only (the oracle's nil-span case).
fn vgc_addr_in_arena(addr usize) bool {
	nar := int(C.vgc_atomic_load_u32(&u32(voidptr(&vgc_heap.narenas))))
	for i in 0 .. nar {
		a := unsafe { &vgc_heap.arenas[i] }
		if addr >= a.base && addr < a.base + a.size {
			return true
		}
	}
	return false
}

// vgc_uaf_check_buf: inspects ONLY span metadata for the char buffer at `strptr`
// (never the possibly-unmapped data page — crash-safe), reporting whether it has
// been freed (alloc bit clear) or its span recycled. Returns true on a freed
// buffer = a direct buffer-UAF. A swept-log hit ⇒ GOLD (sweep-freed → read).
fn vgc_uaf_check_buf(strptr usize, slen int) bool {
	if strptr < vgc_arena_lo || strptr >= vgc_arena_hi {
		return false // literal / malloc / non-GC memory — not a vgc free
	}
	span := vgc_find_span(voidptr(strptr))
	// cx-private#2011: [vgc_arena_lo, vgc_arena_hi) is the SPAN of the arenas,
	// not their union. Other mappings sit between them — on Linux glibc's
	// per-thread malloc arenas (64 MB-aligned mmaps, one per contended thread)
	// land there, and cx-platform-net's picoev C.mallocs its request buffers
	// in them. A nil span at such an address is foreign memory, not a
	// recycled span: the reactor's header/method/path clones read as 200
	// "freed" catches per run (0xbf3 = 0xdec0) with no free behind them.
	// Only a nil span INSIDE an arena is a decommitted vgc span.
	if span == unsafe { nil } && !vgc_addr_in_arena(strptr) {
		return false
	}
	if span == unsafe { nil } || !span.in_use || span.elem_size == 0 {
		vgc_uaf_count++
		if vgc_uaf_count <= 200 {
			C.vgc_say(0xbf1, u64(strptr))
			C.vgc_say(0xbf2, u64(u32(slen)))
			C.vgc_say(0xbf3, u64(0xdec0)) // span recycled/decommitted
			g := vgc_slog_find(strptr)
			if g != 0 { // GOLD: sweep-freed at gen g-1 → read-after-free
				vgc_gold_total++
				C.vgc_say(0xc0de, u64(strptr))
				C.vgc_say(0xc0d1, g - 1)
			}
			$if vgc_freering ? {
				vgc_freering_lookup(strptr)
			}
		}
		$if cx_watch_keytext ? {
			vgc_watch_addr = strptr // #145 deep-fix A: re-arm on the PROVEN victim slot
		}
		return true
	}
	idx := u32((strptr - span.base) / usize(span.elem_size))
	mut a := u32(9)
	if span.alloc_bits != unsafe { nil } && idx < span.nelems {
		a = u32(C.vgc_bitmap_get(span.alloc_bits, idx))
	}
	if a == 0 {
		vgc_uaf_count++
		if vgc_uaf_count <= 200 {
			C.vgc_say(0xbf1, u64(strptr))
			C.vgc_say(0xbf2, u64(u32(slen)))
			C.vgc_say(0xbf3, u64(span.elem_size)) // size class of the freed buffer
			g := vgc_slog_find(strptr)
			if g != 0 { // GOLD correlation
				vgc_gold_total++
				C.vgc_say(0xc0de, u64(strptr))
				C.vgc_say(0xc0d1, g - 1)
			}
			$if vgc_freering ? {
				vgc_freering_lookup(strptr)
			}
		}
		$if cx_watch_keytext ? {
			vgc_watch_addr = strptr // #145 deep-fix A: re-arm on the PROVEN victim slot
		}
		return true
	}
	return false
}
