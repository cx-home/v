// vgc_answer_frag_told_test.v — P6 r3's told-only frag rule
// (https://github.com/cx-home/cx-core-code/issues/309 DESIGN-309 4 (c), slice T3;
// https://github.com/cx-home/cx-core-code/issues/273 P6).
//
// P6 r1 (gc_answer_bytes) moved the goal by the answer bytes a grouped pass tells, so q21's
// answer no longer crosses the goal — and a frag-gate collection took that stop's place
// (pbm1-pc273p6n: `[gate 14]` marked 68 MB, live 133, goal 165), a 0.3-0.7 ms stop inside the
// timed statement that frees nothing the answer needs. The rule: while bytes the engine told are
// still outstanding, a frag-gate deferral for a pointer-free request that fits in them carves
// instead of collecting, and the carve spends them; the next cycle ends them. A program that
// told nothing never reaches the rule, so the frag gate's collection — the vehicle of the pool
// merge (cx-home/v#12, cx-private#1892) — keeps V main's behaviour by construction
// (vgc_grow_gate_defrag_test, vgc_frame_arena_reuse_test, vgc_pool_defrag_test).
//
// vgc_frag_told_selftest drives vgc_frag_gate_defers on a synthetic heap under the heap lock:
// told 32 MB, a fragmented pool, a pointer-free request <= the outstanding told bytes -> no
// deferral (0 collections; red before the rule: 1); the same state untold, a request with
// pointers, or one past the outstanding bytes -> the frag gate defers, as on V main; the carves
// spend the told bytes. After the next collection nothing is outstanding: the untold arm again.
//
//   ./v -gc vgc test bench/parallel-alloc/vgc_answer_frag_told_test.v
module main

fn test_told_answer_bytes_let_a_pointer_free_carve_pass_the_frag_gate() {
	$if !vgc ? {
		eprintln('skip: not a vgc build')
		return
	}
	gc_collect()
	assert gc_answer_bytes(0) == 0
	rc := vgc_frag_told_selftest(true)
	assert rc == 0, 'vgc_frag_told_selftest(told 32 MB) case ${rc}'
	// the next cycle ends the told bytes: the frag gate defers again for the same request
	assert gc_answer_bytes(8 * 1024 * 1024) == 8 * 1024 * 1024
	gc_collect()
	assert gc_answer_bytes(0) == 0, 'the next cycle ends the lift'
	rc2 := vgc_frag_told_selftest(false)
	assert rc2 == 0, 'vgc_frag_told_selftest(untold, after the next cycle) case ${rc2}'
}
