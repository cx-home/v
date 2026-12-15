// vgc_pool_burst_return_test.v — the sized spans a burst frees go back to the OS
// at the end of the first collection after it when the committed span pages are
// past the goal (https://github.com/cx-home/v/issues/125 V4).
//
// Shape: a 3 MB live set of small linked nodes is built and held; one 6 MB burst
// of 32 KB to 256 KB pointer-free objects (each its own sized span, 4 to 32
// pages) is allocated, held, and dropped; then 20 pages of small allocation
// (1 MB of 64-byte transients each) stream past, so collections run and sweep
// the burst into the pool. The store's journal row at 768,000 records has this
// shape at a rotation page: a burst of ~5 MB against a 5 to 7 MB goal, whose
// freed spans sat committed in the hot pool (highest 5,840 KB against a
// 2,048 KB headroom) because vgc_pool_trim returned a sized span only after two
// full collections (vgc_pool_trim_age) — only oversized spans went at once past
// the goal (cx-private#2052) — and the next burst carved beside them.
//
// The bar: at the end of the first collection that starts after the drop, the
// hot pool (vgc_pool_stats: the pool at the end of that collection's trim) is
// no more than the pacer's headroom, and the cold pool (gc_heap_usage's
// unmapped_bytes) has grown by at least half the burst.
//
// Run: ./v test bench/parallel-alloc/vgc_pool_burst_return_test.v
module main

struct Node {
mut:
	next &Node = unsafe { nil }
	pad  [6]u64
}

const kb = 1024
const mb = 1024 * 1024
const live_bytes = 3 * mb
const node_bytes = 56
const burst_bytes = 6 * mb
const pages = 20
const page_bytes = 1 * mb
const transient = 64 // a Node is 56 bytes, a 64-byte size class

fn build_live() &Node {
	mut head := &Node(unsafe { nil })
	for i in 0 .. live_bytes / node_bytes {
		mut n := &Node{
			next: head
		}
		n.pad[0] = u64(i)
		head = n
	}
	return head
}

// burst allocates ~6 MB of 32 KB to 256 KB objects, holds them all at once and
// drops them; answers the bytes it allocated.
@[noinline]
fn burst() u64 {
	mut held := [][]u8{cap: 128}
	mut total := u64(0)
	mut k := 0
	for total < burst_bytes {
		sz := (32 + (k * 37) % 225) * kb // 32 KB .. 256 KB
		held << []u8{len: sz, init: u8(k)}
		total += u64(sz)
		k++
	}
	mut sink := u64(0)
	for h in held {
		sink += h[h.len - 1]
	}
	assert sink > 0 || sink == 0
	return total
}

// scrub overwrites the stack the burst's frames used, so no stale slot keeps
// a dropped object marked (a conservative stack scan reads unwritten slots).
@[noinline]
fn scrub() u64 {
	mut a := [4096]u64{}
	for i in 0 .. a.len {
		a[i] = u64(i)
	}
	return a[a.len - 1]
}

// small_page allocates 1 MB of 64-byte heap nodes, each kept in a 256-slot
// ring until it is overwritten (so none is freed before a collection finds it)
@[noinline]
fn small_page(mut ring []&Node, seed int) u64 {
	mut sink := u64(0)
	for i in 0 .. page_bytes / transient {
		mut n := &Node{}
		n.pad[0] = u64(i + seed)
		ring[i % ring.len] = n
		sink += ring[(i * 7) % ring.len].pad[0]
	}
	return sink
}

fn test_a_burst_s_sized_spans_return_at_the_end_of_the_first_collection_past_the_goal() {
	live := build_live()
	mut ring := []&Node{len: 256, init: &Node{}}
	mut sink := u64(0)
	// settle: the pacer's goal follows the 3 MB live set
	for p in 0 .. 8 {
		sink += small_page(mut ring, p)
	}
	unmapped0 := u64(gc_heap_usage().unmapped_bytes)
	got := burst()
	sink += scrub()
	_, _, _, c0, _, _ := vgc_pool_stats()
	mut first_pool := u64(0)
	mut first_headroom := u64(0)
	mut first_unmapped := u64(0)
	mut first_seen := false
	mut over := 0
	mut highest := u64(0)
	for p in 0 .. pages {
		sink += small_page(mut ring, p)
		hot, _, headroom, _, end_pool, end_cycle := vgc_pool_stats()
		if end_cycle > c0 && !first_seen {
			first_seen = true
			first_pool = end_pool
			first_headroom = headroom
			first_unmapped = u64(gc_heap_usage().unmapped_bytes)
		}
		if end_pool > highest {
			highest = end_pool
		}
		if end_cycle > c0 && end_pool > headroom {
			over++
		}
		println('page=${p} cycle=${end_cycle} trim_end_pool_kb=${end_pool / kb} hot_kb=${hot / kb} headroom_kb=${headroom / kb}')
	}
	mut kept := 0
	for n := unsafe { live }; n != unsafe { nil }; n = n.next {
		kept++
	}
	unmapped_up := if first_unmapped > unmapped0 { first_unmapped - unmapped0 } else { u64(0) }
	println('vgc_pool_burst_return: burst=${got / kb}KB first_pool=${first_pool / kb}KB headroom=${first_headroom / kb}KB unmapped_up=${unmapped_up / kb}KB pages_over_headroom=${over} highest_pool=${highest / kb}KB kept=${kept} sink=${sink}')
	assert first_seen, 'no collection ran in ${pages} pages after the burst'
	assert first_pool <= first_headroom, 'the hot pool at the end of the first collection after a ${got / kb} KB burst read ${first_pool / kb} KB against the headroom ${first_headroom / kb} KB: the burst s sized spans stayed committed'
	assert unmapped_up >= got / 2, 'the cold pool grew ${unmapped_up / kb} KB by the first collection after a ${got / kb} KB burst (bound: half the burst)'
}
