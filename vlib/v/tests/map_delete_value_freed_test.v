// vtest vflags: -gc vgc -enable-globals
// cx-home/v#122: map.delete zeroed the deleted slot's key bytes and left its
// value bytes in the dense array. A map of 32 entries or fewer is never
// compacted, so the collector read the old value word as a live reference: a
// long-lived map[K]&T (a global registry) kept every deleted value, and all it
// reaches, alive (cx-platform-store#191: 27.6 MB held by g_jrun_bg_jobs).
// A global map of two entries, each reaching a 1 MiB block: after the delete of
// one and two full collections the collector's live bytes drop by that block;
// the control entry (never deleted) stays, its block intact.
const blk_bytes = 1 << 20

struct Blk {
	tag  int
	data []u8
}

__global g_reg = map[int]&Blk{}

@[noinline]
fn put(k int) {
	mut d := []u8{len: blk_bytes}
	d[0] = u8(k)
	d[blk_bytes - 1] = u8(k)
	g_reg[k] = &Blk{
		tag:  k
		data: d
	}
}

@[noinline]
fn drop(k int) {
	g_reg.delete(k)
}

// live_after_two reads the collector's live bytes after two full collections,
// from a frame below the caller's so no stale word of the caller's is a root.
@[noinline]
fn live_after_two() u64 {
	gc_collect()
	gc_collect()
	return u64(gc_heap_usage().total_bytes)
}

fn test_a_deleted_value_is_freed_and_the_control_stays() {
	put(1) // the control: never deleted
	put(2)
	before := live_after_two()
	assert before >= 2 * blk_bytes, 'both blocks live before the delete: ${before}'
	drop(2)
	after := live_after_two()
	println('map_delete_value_freed: live before ${before} B, after ${after} B, freed ${i64(before) - i64(after)} B (block ${blk_bytes})')
	assert i64(before) - i64(after) >= i64(blk_bytes) * 9 / 10, 'the deleted value still reaches its block: live ${before} -> ${after} B'
	assert after >= blk_bytes, 'the control block was freed: live ${after} B'
	c := g_reg[1] or { panic('control entry missing') }
	assert c.tag == 1
	assert c.data.len == blk_bytes
	assert c.data[0] == 1 && c.data[blk_bytes - 1] == 1
	assert 2 !in g_reg
}
