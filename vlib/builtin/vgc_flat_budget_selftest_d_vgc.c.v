module builtin

// vgc_flat_budget_selftest_goal — white-box read of the pacer for
// bench/parallel-alloc/vgc_flat_budget_test.v (gc_set_flat_budget_mb,
// https://github.com/cx-home/cx-platform-store/issues/99): the marked set of
// the last collection and the goal its trigger set (the heap size the next
// collection starts at), in bytes. Read right after gc_collect() on the
// collecting thread's return, both are the ones that collection left.
pub fn vgc_flat_budget_selftest_goal() (u64, u64) {
	return C.vgc_atomic_load_u64(&vgc_heap.heap_marked), C.vgc_atomic_load_u64(&vgc_heap.next_gc)
}
