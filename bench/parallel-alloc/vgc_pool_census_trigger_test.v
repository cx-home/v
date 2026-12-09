// vgc_pool_census_trigger_test.v — cx-core-code#368 S5: the pool census reads
// the heap at the TRIGGER (a sweep's start, before anything is freed), not at
// the cycle's end.
//
// The VGC_GCTRACE=2 phase line's spans_in_use is a popcount taken when the
// line is written, after the sweep, so `spans - spans_in_use` is the pool the
// sweep has just refilled. Read as "free at the trigger" it named 478 free
// spans on the a-std kit walk where the census at the trigger finds 23 hot
// (S5's census, issuecomment-7541558981). This test pins the difference on a
// load burst followed by a steady phase:
//   - at the trigger of a steady-phase collection the free committed spans
//     (hot pooled + not pooled) are a small share of the spans in use: the
//     steady phase spends the swept pool before the next trigger;
//   - the census's in-use count at the trigger is larger than the in-use count
//     after the same collection's sweep (vgc_spans_in_use) by the spans the
//     sweep freed;
//   - the in-use spans' free slots and tails are counted (non-zero after a load
//     burst whose classes the steady phase does not use).
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_pool_census_trigger_test.v
module main

struct Row {
	a int
	b string
}

@[noinline]
fn load_burst(mut keep []voidptr) {
	sizes := [16, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048]
	for i in 0 .. 200000 {
		p := unsafe { malloc(sizes[(i * 7) % sizes.len]) }
		if i % 10 < 3 {
			keep << p
		}
	}
}

@[noinline]
fn steady(rounds int) int {
	mut ring := []&Row{len: 2048, init: unsafe { nil }}
	mut acc := 0
	for r in 0 .. rounds {
		for i in 0 .. 2048 {
			ring[i] = &Row{r, 'v${i}'}
			acc += ring[i].a
		}
	}
	return acc
}

fn test_census_reads_the_trigger_not_the_swept_pool() {
	mut keep := []voidptr{cap: 70000}
	load_burst(mut keep)
	gc_collect()
	vgc_pool_census_set(true)
	mut seen := 0
	mut worst_free := u64(0)
	mut worst_used := u64(0)
	mut gap_ok := 0
	mut slack_kb := u64(0)
	start := gc_cycles()
	for _ in 0 .. 200 {
		before := gc_cycles()
		steady(20)
		after := gc_cycles()
		if after == before || after < start + 3 {
			continue
		}
		free, _, _, used, fslot, tail := vgc_pool_census_last()
		post := vgc_spans_in_use()
		seen++
		if free * 1000 / (used + 1) > worst_free * 1000 / (worst_used + 1) {
			worst_free = free
			worst_used = used
		}
		if used > post {
			gap_ok++
		}
		slack_kb = fslot + tail
		if seen >= 20 {
			break
		}
	}
	vgc_pool_census_set(false)
	println('census: ${seen} steady collections; worst free ${worst_free} of ${worst_used} in use; trigger > post-sweep in ${gap_ok}; slack ${slack_kb} KB; keep ${keep.len}')
	assert seen >= 10, 'too few steady collections (${seen})'
	// a steady phase spends the swept pool: free committed spans at the trigger <= 10 % of the spans in use
	assert worst_free * 10 <= worst_used, 'free committed spans at the trigger ${worst_free} of ${worst_used} in use'
	// the sweep frees spans: the trigger's in-use count is above the post-sweep one
	assert gap_ok * 10 >= seen * 9, 'census in-use above post-sweep in only ${gap_ok} of ${seen}'
	assert slack_kb > 0, 'in-use slack not counted'
}
