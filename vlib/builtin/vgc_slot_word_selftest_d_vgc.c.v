module builtin

// White-box hook for bench/parallel-alloc/vgc_metadata_roots_test.v
// (https://github.com/cx-home/v/issues/148): a cache slot's stack words
// (stack_base, stack_lo, stack_hi, spill_hi, the two stack limits, thread_id)
// are bounds and an OS thread id, not references. No program can reach a slot,
// so the test plants through here.

// vgc_slot_word_plant stores `a` in every stack word of each cache slot no
// thread is registered in (the slot of a thread that has exited) and returns
// the number of slots written; `a` = 0 clears them again. A slot is filled in
// anew when a thread registers in it.
pub fn vgc_slot_word_plant(a usize) int {
	mut n := 0
	C.vgc_mutex_lock(&vgc_heap.cache_lock)
	for ci in 0 .. vgc_heap.ncaches {
		mut c := unsafe { vgc_cache(ci) }
		if c.registered {
			continue
		}
		c.stack_base = a
		c.stack_lo = a
		c.stack_hi = a
		c.spill_hi = a
		c.stack_limit_lo = a
		c.stack_limit_hi = a
		c.thread_id = u64(a)
		n++
	}
	C.vgc_mutex_unlock(&vgc_heap.cache_lock)
	return n
}
