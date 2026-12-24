module builtin

// Stub declarations for VGC functions, so that V does not error
// because of the missing definitions in $if vgc ? { } blocks.
// Note: they will NOT be called, since calls to them are wrapped with `$if vgc ? { }`.

fn vgc_malloc(n usize) voidptr {
	return unsafe { nil }
}

fn vgc_malloc_noscan(n usize) voidptr {
	return unsafe { nil }
}

fn vgc_malloc_typed_opts(n usize, ptrmap u64, ptr_words u8, zero_fill bool) voidptr {
	return unsafe { nil }
}

fn vgc_malloc_noscan_opts(n usize, zero_fill bool) voidptr {
	return unsafe { nil }
}

fn vgc_memdup(src voidptr, n isize) voidptr {
	return unsafe { nil }
}

fn vgc_memdup_noscan(src voidptr, n isize) voidptr {
	return unsafe { nil }
}

fn vgc_realloc(old_ptr voidptr, new_size usize) voidptr {
	return unsafe { nil }
}

fn vgc_calloc(n usize) voidptr {
	return unsafe { nil }
}

fn vgc_free(ptr voidptr) {
}

fn vgc_heap_usage() (usize, usize, usize, usize, usize) {
	return 0, 0, 0, 0, 0
}

fn vgc_memory_use() usize {
	return 0
}

// vgc_empty_array_data is read only inside `$if vgc ? {}` arms of array.v
// (cx-home/v#126): without vgc an empty array's data is nil.
fn vgc_empty_array_data() voidptr {
	return unsafe { nil }
}

fn vgc_safe_region_enter() {
}

fn vgc_safe_region_exit() {
}

// The names below are read only inside `$if vgc ? {}` arms (and the cx_* / vgc_*
// diagnostic arms in map.v and string.v). A normal build drops those arms before
// checking them, but `-cross` (and `-os cross`) checks EVERY top-level branch, so
// without these declarations a cross build of any program failed in builtin with
// "unknown function: vgc_pin" / "undefined ident: vgc_heap" (cx-private#1888).
// The stubs are never reached: the C they produce sits under the vgc #if.

struct VGC_Heap {
mut:
	total_alloc u64
	gc_cycle    u64
	gc_percent  int
	next_gc     u64
	heap_live   u64
}

struct VGC_Span {
mut:
	base      usize
	elem_size u32
}

struct VGC_Cache {
mut:
	stack_limit_lo usize
	stack_limit_hi usize
}

__global vgc_heap = VGC_Heap{}
__global vgc_arena_lo = usize(0)
__global vgc_arena_hi = usize(0)
__global vgc_watch_addr = usize(0)
__global vgc_goal_floor_bytes = u64(0)
__global vgc_prog_headroom_floor = u64(0)
__global vgc_prog_headroom_cap = u64(0)
__global vgc_flat_budget_bytes = u64(0)
// gc_set_cm_bg / gc_cm_bg read it in their vgc arms (-cross checks them)
__global vgc_cm_bg_on = int(0)

fn C.vgc_atomic_load_u64(ptr &u64) u64
fn C.vgc_atomic_store_u64(ptr &u64, val u64)
fn C.vgc_atomic_store_u32(ptr &u32, val u32)
fn C.vgc_atomic_cas_u32(ptr &u32, expected &u32, desired u32) bool
fn C.vgc_atomic_cas_u64(ptr &u64, expected &u64, desired u64) bool
fn C.vgc_say(tag u64, v u64)
fn C.vgc_get_cache_idx() int
fn C.vgc_clear_dead_stack(limit_lo usize, limit_hi usize)
fn C.vgc_clear_caller_dead_stack()

// cx-home/v#72: gc_collect (cx-home/v#51), gc_total_allocated (cx-home/v#56) and
// gc_thread_allocated (cx-home/v#62) read these in their `$if vgc ? {}` arms.
fn vgc_cache(idx int) &VGC_Cache {
	return unsafe { nil }
}

fn vgc_total_allocated() u64 {
	return 0
}

fn vgc_thread_allocated() u64 {
	return 0
}

fn vgc_pin(p voidptr) {
}

fn vgc_unpin(p voidptr) {
}

fn vgc_force_collect_release_os() {
}

fn vgc_find_span(ptr voidptr) &VGC_Span {
	return unsafe { nil }
}

fn vgc_uaf_report(loc usize, slen int, strptr usize) {
}

fn vgc_uaf_check_buf(strptr usize, slen int) bool {
	return false
}

fn vgc_spchk_report(pkey voidptr, myframe usize) {
}

// the gc_set_* knobs in allocation.c.v (gc_set_percent, gc_set_goal_floor_mb,
// gc_set_flat_budget_mb, gc_set_headroom_floor_mb, gc_pin_headroom_mb) and the owned closure contexts of
// builtin.closure (cx-home/v#105) read these inside their vgc arms.
fn vgc_pin_headroom(bytes u64) {
}

fn vgc_set_gc_percent(percent int) int {
	return 0
}

fn vgc_set_goal_floor(bytes u64) u64 {
	return 0
}

fn vgc_set_flat_budget(bytes u64) u64 {
	return 0
}

fn vgc_set_headroom_floor(bytes u64) u64 {
	return 0
}

fn vgc_set_headroom_cap(bytes u64) u64 {
	return 0
}

fn vgc_pinned_headroom_mb() int {
	return 0
}

pub fn vgc_closure_region(lo voidptr, len usize, page usize, slot usize) {
}

pub fn vgc_closure_pin(ctx voidptr) {
}

pub fn vgc_closure_unpin(ctx voidptr) {
}

pub fn vgc_closure_ctx_freed(ctx voidptr) bool {
	return false
}

pub fn vgc_closure_ctx_word(ctx voidptr) usize {
	return 0
}

pub fn vgc_closure_walk_note(slots u64) {
}

pub fn vgc_closure_results() u64 {
	return 0
}

pub fn vgc_closure_ask() {
}

pub fn vgc_closure_marked() u64 {
	return 0
}

pub fn vgc_closure_stats() (u64, u64, u64, u64) {
	return 0, 0, 0, 0
}
