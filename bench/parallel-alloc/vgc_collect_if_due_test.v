// https://github.com/cx-home/v/issues/107 L5 (gc_collect_if_due): a program that calls
// gc_collect_if_due(pct) at a boundary takes the collection there when the heap is pct % or
// more of the way to the trigger, so the work after the boundary runs without one. The heap is
// paced at a pinned 40 MB headroom; each round allocates garbage to 90 % of the way from the
// last cycle's heap to the trigger, calls gc_collect_if_due(80), then allocates 15 % more:
// one collection at the call, none in the second part, 20 rounds. The control (no call)
// takes a collection inside the second part, and a call at 0 % of the way runs none.
//
//   ./v -gc e test bench/parallel-alloc/vgc_collect_if_due_test.v
module main

struct Sink {
mut:
	b []u8
	n u64
}

fn way_pct() u64 {
	base, live, goal, _ := vgc_due_probe()
	if goal <= base || live <= base {
		return 0
	}
	return (live - base) * 100 / (goal - base)
}

// to_pct allocates 1 KB garbage blocks until the heap is pct % of the way to the trigger,
// starting over when a collection runs on the way; answers the cycle count it reached it at
fn to_pct(mut s Sink, pct u64) u64 {
	for way_pct() < pct {
		s.b = []u8{len: 1024}
		s.n += u64(s.b.len)
	}
	return gc_cycles()
}

fn alloc_bytes(mut s Sink, n u64) {
	mut done := u64(0)
	for done < n {
		s.b = []u8{len: 1024}
		s.n += u64(s.b.len)
		done += 1024
	}
}

fn range_bytes() u64 {
	base, _, goal, _ := vgc_due_probe()
	return goal - base
}

fn test_a_call_at_90_percent_takes_the_collection_and_the_next_15_percent_runs_none() {
	gc_pin_headroom_mb(40)
	gc_collect()
	mut s := Sink{}
	for round in 0 .. 20 {
		assert range_bytes() >= 32 * 1024 * 1024, 'round ${round}: a ${range_bytes()} byte range, not the pinned 40 MB'
		c1 := to_pct(mut s, 90)
		ran := gc_collect_if_due(80)
		c2 := gc_cycles()
		assert ran, 'round ${round}: no collection at ${way_pct()} %'
		assert c2 == c1 + 1, 'round ${round}: ${c2 - c1} collections at the call'
		alloc_bytes(mut s, range_bytes() * 15 / 100)
		c3 := gc_cycles()
		assert c3 == c2, 'round ${round}: ${c3 - c2} collections inside the second part'
	}
	_, _, _, runs := vgc_due_probe()
	assert runs >= 20
}

fn test_without_the_call_the_second_part_takes_a_collection() {
	gc_pin_headroom_mb(40)
	gc_collect()
	mut s := Sink{}
	mut inside := 0
	for _ in 0 .. 5 {
		c1 := to_pct(mut s, 90)
		alloc_bytes(mut s, range_bytes() * 15 / 100)
		if gc_cycles() != c1 {
			inside++
		}
	}
	assert inside == 5, 'control: ${inside} of 5 second parts took a collection'
}

fn test_a_call_below_pct_runs_none() {
	gc_pin_headroom_mb(40)
	gc_collect()
	c0 := gc_cycles()
	assert !gc_collect_if_due(80)
	assert !gc_collect_if_due(0)
	assert gc_cycles() == c0
}
