// vgc_resident_reserve_test.v — the heap keeps the spans a program freed,
// resident, up to the peak it already reached, and hands them out again before
// it maps or touches anything new (https://github.com/cx-home/cx-core-code/issues/273,
// design piece P1b).
//
// A cx query is a one-run process: the load allocates its columns and scratch,
// frees the scratch, and the first statement then allocates answer arrays of the
// same sizes. The pool trim (vgc_pool_trim, cx #360) returned the load's freed
// spans to the OS once they had sat pooled for two collections, so the first
// statement's arrays faulted every page back in (first-use cost: 54-100 % of
// every TPC-H row's miss on pbm1). Under the resident reserve (the high-water of
// the committed span pages) neither the trim nor the carve-side compensation
// decommits; above it they still do, and gc_collect() still returns the whole
// pool (an explicit request).
//
// Shape: hold 96 buffers of 512 KB (the "load"), drop them, run four collections
// the way the pacer runs them (vgc_resident_collect, never gc_collect()), then
// allocate 96 buffers of the same size (the "statement"): 0 arenas mapped, no
// buffer carved off an arena tail (fewer new pages than one buffer: a size
// class may refill a page), 0 pooled spans decommitted since the load.
//
// Run: ./v -gc e test bench/parallel-alloc/vgc_resident_reserve_test.v
module main

const nbuf = 96
const buf_len = 512 * 1024
const mask = usize(0x5a5a_5a5a_5a5a_5a5a)

@[noinline]
fn scrub_stack() u64 {
	mut buf := [8192]u64{}
	for i in 0 .. buf.len {
		buf[i] = u64(i) ^ 0x3c3c
	}
	return buf[8191]
}

// load allocates and touches nbuf buffers, keeps them while it reads the
// heap, and drops them; it answers the checksum and the stats while held.
@[noinline]
fn load() (u64, u64, u64, u64) {
	mut keep := [][]u8{cap: nbuf}
	for i in 0 .. nbuf {
		keep << []u8{len: buf_len, init: u8(i)}
	}
	mut sum := u64(0)
	for b in keep {
		sum += b[b.len - 1]
	}
	pages, arenas, decommits, _ := vgc_resident_reserve_stats()
	for i in 0 .. keep.len {
		keep[i] = []u8{}
	}
	unsafe { keep.free() }
	return sum, pages, arenas, decommits
}

@[noinline]
fn statement() u64 {
	mut keep := [][]u8{cap: nbuf}
	for i in 0 .. nbuf {
		keep << []u8{len: buf_len, init: u8(i + 1)}
	}
	mut sum := u64(0)
	for b in keep {
		sum += b[0]
	}
	return sum
}

fn test_a_freed_load_is_reused_resident_by_the_next_statement() {
	_, pages0, arenas0, dec0 := load()
	_ := scrub_stack()
	for _ in 0 .. 4 {
		vgc_resident_collect()
	}
	_, _, dec1, pool1 := vgc_resident_reserve_stats()
	println('after the load: carved ${pages0} pages in ${arenas0} arenas; pool ${pool1 / 1024} KB; decommitted spans +${dec1 - dec0}')
	assert dec1 == dec0, 'the collections decommitted ${dec1 - dec0} pooled spans under the reserve'
	assert pool1 >= u64(nbuf / 2) * u64(buf_len), 'the collections pooled only ${pool1} bytes of the ${nbuf} dropped buffers'
	s := statement()
	assert s > 0
	pages2, arenas2, dec2, _ := vgc_resident_reserve_stats()
	println('after the statement: carved ${pages2} pages in ${arenas2} arenas; decommitted spans +${dec2 - dec0}')
	// the statement's own small objects (its slice header, this line's strings)
	// may refill a size class from a page or two of tail; no buffer is carved
	assert pages2 - pages0 < u64(buf_len / 8192), 'the statement carved ${pages2 - pages0} new arena pages beside the pool'
	assert arenas2 == arenas0, 'the statement mapped ${arenas2 - arenas0} new arenas'
	assert dec2 == dec0, 'the heap decommitted ${dec2 - dec0} pooled spans under the reserve'
}
