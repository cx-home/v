// cx-home/v#108: a span request walked the pooled spans of the other kind before it found one of its own kind
// (or gave up and carved). The store#99 1M put-docs window: with the pool thin in small spans (18.8-20.4k against
// 27.5-31.2k on a fast run) the main thread's vgc_get_free_span_cached took 24-40 samples in calls 16-40, the
// self time in vgc_arena_of / vgc_span_kind — one arena lookup per pooled span passed, per request.
// Drives the white-box self-check in module builtin (vgc_pool_kind_thin_selftest): one small span filed behind
// 1,000 plain ones, on a sized list and on the oversized list; a small request looks at one span on each.
//
//   ../../v -gc e test bench/parallel-alloc/vgc_pool_kind_thin_test.v
module main

fn test_a_small_request_does_not_step_over_plain_spans() {
	mut keep := []string{}
	for i in 0 .. 64 {
		keep << 'small ${i}' // a small arena exists
	}
	rc, sized_steps, over_steps := vgc_pool_kind_thin_selftest(1000)
	assert rc == 0, 'vgc_pool_kind_thin_selftest check ${rc}'
	assert sized_steps == 1 && over_steps == 1, 'a small request among 1,000 plain spans and one small looked at ${sized_steps} spans on the sized list, ${over_steps} on the oversized list (want 1 and 1)'
	assert keep.len == 64
}
