// vgc_pool_paced_floor_test.v — https://github.com/cx-home/v/issues/139: a paced
// collection keeps no more than a floor of free spans committed in its pool.
//
// cx-platform-connector#75's row (sync:run of 12,000 records, ~15 MB marked,
// ~88 paced cycles a run, 22 KB texts dropped each step) read
// `pool=4560KB trimmed=1144KB` on its last paced cycle: vgc_pool_trim returns
// a pooled span only once it has sat 2 full cycles, and a workload that
// re-pops its pool every cycle never lets one age, so ~4.5 MB of free spans
// stayed committed. Only an explicit gc_collect() (vgc_pool_trim_all) gave
// them back: the same run with one gc_collect() per segment put read
// `pool=0KB` and a peak 1.02 MB lower. A paced cycle now trims the hot pool
// down to a floor (vgc_pool_floor: 256 KB, or 1/64 of the marked set when
// that is more) after its aged pass.
//
// The shape: ~15 MB of 22 KB texts kept live, then a loop that replaces one
// kept text with a fresh one (the old one is garbage), so the collector paces
// itself; right after each paced cycle the committed free pool (the arenas'
// carved bytes less the in-use spans and the trimmed cold spans) is read. The
// median of those reads must be at most what gc_collect()'s whole-pool trim
// leaves plus 256 KB. RED on V c1831e16a8 (the pool rides at ~4 MB).
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_pool_paced_floor_test.v
module main

const text_bytes = 22 * 1024
const live_texts = 15 * 1024 * 1024 / text_bytes
const steps = 60_000
const slack = i64(256 * 1024)

@[heap]
struct Keeper {
mut:
	texts []string
}

// pool_committed is the free pool still committed: carved arena bytes less
// the in-use spans and less the spans the trim returned (cold).
fn pool_committed() i64 {
	u := gc_heap_usage()
	return i64(gc_memory_use()) - i64(u.unmapped_bytes) - i64(u.heap_size)
}

@[noinline]
fn fresh_text(i int) string {
	return u8(97 + i % 26).ascii_str().repeat(text_bytes)
}

fn median(xs []i64) i64 {
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

fn test_a_paced_cycle_trims_its_pool_to_the_floor() {
	$if !vgc ? {
		return
	}
	mut k := &Keeper{}
	for i in 0 .. live_texts {
		k.texts << fresh_text(i)
	}
	mut reads := []i64{}
	mut prev := gc_heap_usage().bytes_since_gc
	mut cycles := 0
	for i in 0 .. steps {
		k.texts[(i * 7919) % live_texts] = fresh_text(i)
		since := gc_heap_usage().bytes_since_gc
		if since < prev {
			// a paced cycle has just finished
			cycles++
			if cycles > 3 {
				reads << pool_committed()
			}
		}
		prev = since
	}
	gc_collect()
	after_collect := pool_committed()
	assert reads.len >= 5, 'only ${reads.len} paced cycles were read'
	paced := median(reads)
	mut hi := reads[0]
	for r in reads {
		if r > hi {
			hi = r
		}
	}
	println('vgc_pool_paced_floor: ${cycles} paced cycles, ${k.texts.len} texts live; committed free pool after a paced cycle median ${paced / 1024} KB (max ${hi / 1024} KB), after gc_collect ${after_collect / 1024} KB')
	assert paced <= after_collect + slack, 'a paced cycle left ${paced / 1024} KB of free spans committed (median of ${reads.len}); gc_collect() leaves ${after_collect / 1024} KB; bound +${slack / 1024} KB'
}
