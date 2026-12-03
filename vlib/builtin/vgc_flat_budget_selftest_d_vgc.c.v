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

// vgc_flat_budget_selftest_gate sets the grow gate's share (vgc_grow_gate_pct: one collection
// before an arena is carved once the heap has grown that % of the way to the goal; 0: off) and
// answers the previous one. The test builds a step with it off so that no collection meets the
// step before the one it reads; a budget keeps the gate.
pub fn vgc_flat_budget_selftest_gate(pct u64) u64 {
	prev := vgc_grow_gate_pct
	vgc_grow_gate_pct = pct
	return prev
}
