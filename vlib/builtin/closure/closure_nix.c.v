module closure

$if !freestanding && !vinix {
	#include <sys/mman.h>
	#insert "@VEXEROOT/vlib/builtin/closure/closure_once_nix.h"

	fn C.v_closure_init_once(ClosureInitFn)
}

struct ClosureMutex {
	closure_mtx [128]u8
}

@[inline]
fn closure_mtx_ptr_platform() voidptr {
	return unsafe { voidptr(&g_closure.closure_mtx[0]) }
}

@[inline]
fn closure_alloc_platform() &u8 {
	mut p := &u8(unsafe { nil })
	$if freestanding {
		// Freestanding environments (no OS) use simple malloc
		p = unsafe { malloc(g_closure.v_page_size * 2) }
		if isnil(p) {
			return unsafe { nil }
		}
	} $else {
		$if vgc_closure_owned ? {
			return closure_region_carve()
		}
		// Main OS environments use mmap to get aligned pages
		p = unsafe {
			C.mmap(0, g_closure.v_page_size * 2, C.PROT_READ | C.PROT_WRITE,
				C.MAP_ANONYMOUS | C.MAP_PRIVATE, -1, 0)
		}
		if p == &u8(C.MAP_FAILED) {
			return unsafe { nil }
		}
	}
	return p
}

@[inline]
fn closure_memory_protect_platform(ptr voidptr, size isize, attr MemoryProtectAtrr) {
	$if freestanding {
		// No memory protection in freestanding mode
	} $else {
		match attr {
			.read_exec {
				unsafe { C.mprotect(ptr, size, C.PROT_READ | C.PROT_EXEC) }
			}
			.read_write {
				unsafe { C.mprotect(ptr, size, C.PROT_READ | C.PROT_WRITE) }
			}
		}
	}
}

@[inline]
fn get_page_size_platform() int {
	// Determine system page size
	mut page_size := 0x4000
	$if !freestanding {
		// Query actual page size in OS environments
		page_size = unsafe { int(C.sysconf(C._SC_PAGESIZE)) }
	}
	// Calculate required allocation size
	page_size = page_size * (((assumed_page_size - 1) / page_size) + 1)
	return page_size
}

@[inline]
fn closure_mtx_lock_init_platform() {
	$if !freestanding || vinix {
		C.pthread_mutex_init(closure_mtx_ptr_platform(), 0)
	}
}

@[inline]
fn closure_mtx_lock_platform() {
	$if !freestanding || vinix {
		C.pthread_mutex_lock(closure_mtx_ptr_platform())
	}
}

@[inline]
fn closure_mtx_unlock_platform() {
	$if !freestanding || vinix {
		C.pthread_mutex_unlock(closure_mtx_ptr_platform())
	}
}

@[inline]
fn closure_current_thread_id_platform() u64 {
	$if !freestanding {
		return u64(C.pthread_self())
	}
	return u64(0)
}

@[inline]
fn closure_init_once_platform() {
	$if freestanding || vinix {
		if isnil(g_closure.closure_ptr) {
			closure_init_body()
		}
	} $else {
		C.v_closure_init_once(closure_init_body)
	}
}

// cx-home/v#105: under -d vgc_closure_owned every slot page pair comes from one
// reserved range, so the collector can tell a closure pointer by one compare
// (builtin.vgc_closure_region) and shade the context its slot holds. The range
// is reserved PROT_NONE once; each pair is made read-write as it is carved and
// the collector's bound grows with it (it reads only carved pages). R3: 16 GB
// on a 64-bit target, as the nursery reserves (vgc_nursery_reserve) — 1 GB was
// a wall at ~16.7 M live closures, where closure_region_carve panics; 1 GB on a
// 32-bit target. Only carved pairs are committed. Slice C: under an
// address-space limit (ulimit -v) the reserve halves on failure, down to
// closure_region_floor, before it panics; g_closure_region_size is what was had.
@[inline]
fn closure_region_want() usize {
	if sizeof(usize) == 8 {
		return usize(u64(1) << 34)
	}
	return usize(1) << 30
}

const closure_region_floor = usize(64) << 20

__global g_closure_region_lo = &u8(unsafe { nil })
__global g_closure_region_used = usize(0)
__global g_closure_region_size = usize(0)

// closure_region_reserve reserves the closure range: closure_region_want(),
// halved on each failure while it stays at or above closure_region_floor.
fn closure_region_reserve() {
	mut size := closure_region_want()
	for size >= closure_region_floor {
		mut r := unsafe {
			&u8(C.mmap(0, size, C.PROT_NONE, C.MAP_ANONYMOUS | C.MAP_PRIVATE, -1, 0))
		}
		if r != &u8(C.MAP_FAILED) {
			g_closure_region_lo = r
			g_closure_region_size = size
			return
		}
		size >>= 1
	}
	panic('closure: cannot reserve the closure range (cx-home/v#105)')
}

fn closure_region_carve() &u8 {
	pair := usize(g_closure.v_page_size) * 2
	if isnil(g_closure_region_lo) {
		closure_region_reserve()
	}
	if g_closure_region_used + pair > g_closure_region_size {
		panic('closure: the closure range is full (cx-home/v#105)')
	}
	p := unsafe { g_closure_region_lo + g_closure_region_used }
	if unsafe { C.mprotect(p, pair, C.PROT_READ | C.PROT_WRITE) } != 0 {
		return unsafe { nil }
	}
	g_closure_region_used += pair
	$if vgc_closure_owned ? {
		vgc_closure_region(g_closure_region_lo, g_closure_region_used,
			usize(g_closure.v_page_size), usize(closure_size))
	}
	return p
}

// closure_pin_c pins the context of a capturing closure handed to C
// (cx-home/v#105 part 5 / R2): C memory and the stacks of threads C starts are
// not scanned, so such a context lives until closure.release, as every context
// did before the collector owned them. cgen wraps each fn-typed or voidptr
// argument of a C call (and builtin at_exit's) in it under -d vgc_closure_owned;
// anything outside the closure range (a plain function, data, nil) comes back
// as is after one range compare.
@[inline; markused]
fn closure_pin_c(f voidptr) voidptr {
	$if vgc_closure_owned ? {
		if usize(closure_exec_ptr(f)) - usize(g_closure_region_lo) < g_closure_region_used {
			closure_pin_c_slow(f)
		}
	}
	return f
}

@[markused; noinline]
fn closure_pin_c_slow(f voidptr) {
	$if vgc_closure_owned ? {
		exec := closure_exec_ptr(f)
		closure_mtx_lock_platform()
		key := closure_live_key(exec)
		if mut info := g_closure.live[key] {
			if !info.pinned {
				data := closure_slot_data(exec)
				if !isnil(data) {
					vgc_closure_pin(data)
				}
				info.pinned = true
				g_closure.live[key] = info
			}
		}
		closure_mtx_unlock_platform()
	}
}

__global g_closure_reclaim_at = usize(0)
// the collector result (vgc_closure_results) the last reclaim walk read
__global g_closure_walk_result = u64(0)
// cx-home/v#106 P2: slots handed out (carved or reused) since the last
// collection (g_closure_handed_result = the result they count from), and the
// slots in use after the last walk
__global g_closure_handed = u64(0)
__global g_closure_handed_result = u64(0)
__global g_closure_in_use = u64(0)

const closure_ask_min_slots = u64(32768)

// closure_handed_note (cx-home/v#106 P2; closure mutex held) counts a slot
// handed out. Once max(32,768, a quarter of the slots in use after the last
// walk, the bytes the last collection marked / 256) were handed out since the
// last collection, it asks the collector for one (vgc_closure_ask): the
// closures made, not the rest of the heap, pace the collections a reclaim walk
// needs, so the range stays near the closures made per 32,768 (2-4 MB at 1,000
// live) instead of per heap-paced collection. P2m: an asked collection marks
// the whole live heap, so it is paid for by at least one closure made per 256
// bytes it marks (vgc_closure_marked = vgc_heap.heap_marked; inactive under
// 8 MB marked) — a 256 MB live heap is asked once per 1 M closures, not per
// 32,768.
fn closure_handed_note() {
	$if vgc_closure_owned ? {
		vgc_closure_made_note() // JOB-ONLY: cx-home/v#106 R7 / R8 trace (v106/stack-trace)
		result := vgc_closure_results()
		if result != g_closure_handed_result {
			g_closure_handed_result = result
			g_closure_handed = 0
		}
		g_closure_handed++
		mut budget := g_closure_in_use / 4
		if budget < closure_ask_min_slots {
			budget = closure_ask_min_slots
		}
		by_marked := vgc_closure_marked() / 256
		if budget < by_marked {
			budget = by_marked
		}
		if g_closure_handed >= budget {
			g_closure_handed = 0
			vgc_closure_ask()
		}
	}
}

// closure_region_reclaim (cx-home/v#105 part 2; closure mutex held): before a
// new page pair is carved, every slot whose context the collector has freed
// goes back on the free list and leaves the live map. R3: a freed context's
// block is often handed to the next context at once, so its allocation bit
// reads set again; a tagged context (closure_create_tagged) whose first word
// no longer holds its slot's tag tells the slot is dead all the same. The tag
// is written under the closure mutex, so a slot in use always shows it while
// its context lives; a wrong word can only keep a dead slot, never free a
// live one. A slot is in use while
// its function word is set (release clears it); its context word is the first
// metadata word. A walk that finds less than a quarter of the slots free puts
// the next walk off until the range has grown by half, so the walks stay
// linear in the closures created.
// cx-home/v#106 P1: a walk is made only when a collection has finished since
// the last one (vgc_closure_results moved). Without a new result a walk can
// free nothing new; it found under a quarter free and climbed the back-off a
// rung for good (page pairs 140 / 210 / 315 / 473), and the range settled on
// the first rung at or above the closures made per collection. Now no result:
// no walk, the carve goes ahead and g_closure_reclaim_at stays; the back-off is
// for a walk that had a new result and still freed under a quarter.
fn closure_region_reclaim() int {
	$if vgc_closure_owned ? {
		if g_closure_region_used == 0 || g_closure_region_used < g_closure_reclaim_at {
			return 0
		}
		result := vgc_closure_results()
		if result == g_closure_walk_result {
			return 0
		}
		g_closure_walk_result = result
		page := usize(g_closure.v_page_size)
		per := page / usize(closure_size)
		mut seen := 0
		mut freed := 0
		mut pair := usize(0)
		for pair < g_closure_region_used {
			exec_page := usize(g_closure_region_lo) + pair + page
			for k in usize(0) .. per {
				exec := voidptr(exec_page + k * usize(closure_size))
				unsafe {
					mut p := closure_slot_meta(exec)
					if isnil(p[1]) {
						continue
					}
					seen++
					ctx := p[0]
					if isnil(ctx) {
						continue
					}
					if !vgc_closure_ctx_freed(ctx) {
						// R3: the block reads allocated. A tagged context
						// still holding this slot's tag is the slot's; one
						// that does not was freed and handed out again (or
						// its span let go), so the slot is dead.
						if vgc_closure_ctx_word(ctx) == closure_slot_tag(exec) {
							continue
						}
						info := g_closure.live[closure_live_key(exec)] or { continue }
						if !info.tagged {
							continue
						}
					}
					closure_live_delete(exec)
					p[1] = nil
					p[0] = g_closure.free_closure_ptr
					g_closure.free_closure_ptr = exec
				}
				freed++
			}
			pair += page * 2
		}
		vgc_closure_walk_note(u64(g_closure_region_used / (page * 2) * per))
		g_closure_in_use = u64(seen - freed)
		if freed * 4 < seen {
			g_closure_reclaim_at = g_closure_region_used + g_closure_region_used / 2
		}
		return freed
	}
	return 0
}
