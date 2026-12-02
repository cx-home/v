// vtest vflags: -gc vgc -d vgc_closonly
// vtest build: !windows
// cx-home/v#105 S8: under the closure verifier's flag a recycled span starts
// zeroed. The S8 soak's two NOSCAN 'c105' lines were a span's newest slot
// (free_index = slot + 1) whose owner was stopped between the slot's claim and
// its memset, still holding the previous size class's context words; the
// collector never reads a noscan slot, but the verifier did. Drives the
// white-box self-check in module builtin (vgc_span_init_zero_selftest).
//
//   ../../v -gc vgc -d vgc_closonly test bench/parallel-alloc/vgc_closonly_span_zero_test.v
module main

fn test_a_recycled_span_starts_zeroed_under_the_closure_verifier() {
	left := vgc_span_init_zero_selftest()
	assert left >= 0, 'no live span found'
	assert left == 0, 'vgc_span_init left ${left} bytes of the previous use: a slot claimed and not yet zeroed shows them to the verifier'
}
