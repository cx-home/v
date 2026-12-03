// vtest vflags: -gc vgc -d vgc_closure_owned
// cx-home/v#106 P2m: a collection the closure runtime asks for (P2: every
// max(32,768, a quarter of the slots in use) slots handed out) must be paid
// for by the closures made against the heap it marks — at least one closure
// per 256 bytes the last collection marked. Without that term a program with a
// large live heap is asked for a full collection every 32,768 closures: 2 M
// closures over a 256 MB live heap ask ~61. With it the budget is 1 M slots
// there: asks <= 4, the range <= 65,536 KB (1 M slots of 64 bytes of page pair),
// wrong 0. R3 (closure_collector_owned_reclaim_test) keeps its 8,192 KB and
// <= 31 asks per 1 M: the term is inactive under 8 MB marked.
const live = 1000
const total = 2_000_000
const heap_mb = 256
const bound_kb = 65536
const asks_max = 4

type IntFn = fn (int) int

@[noinline]
fn mk(x int, a []u8) IntFn {
	return fn [x, a] (j int) int {
		return x + j + a.len
	}
}

@[noinline]
fn mk2(x int, y u64, z u64, a []u8) IntFn {
	return fn [x, y, z, a] (j int) int {
		return x + j + a.len + int(y - z)
	}
}

fn test_asked_collections_are_paid_for_by_the_marked_heap() {
	// the live heap: built before the churn, held to the end
	mut heap := [][]u8{cap: heap_mb}
	for k in 0 .. heap_mb {
		mut b := []u8{len: 1 << 20}
		b[0] = u8(k)
		heap << b
	}
	gc_collect()
	mut ring := []IntFn{len: live, init: mk(index, []u8{})}
	mut want := []int{len: live, init: index}
	mut bad := 0
	cycles0, asks0, walks0, _ := vgc_closure_stats()
	for i in 0 .. total {
		k := i % live
		a := []u8{len: i & 31}
		if i & 3 == 0 {
			ring[k] = mk2(i, u64(i) + 7, u64(i), a)
			want[k] = i + a.len + 7
		} else {
			ring[k] = mk(i, a)
			want[k] = i + a.len
		}
		if i & 1023 == 0 {
			k2 := int((i64(i % live) * 7919) % live)
			if ring[k2](1) != want[k2] + 1 {
				bad++
			}
		}
	}
	for k in 0 .. live {
		if ring[k](1) != want[k] + 1 {
			bad++
		}
	}
	range_at := vgc_closure_region_bytes() >> 10
	cycles1, asks1, walks1, _ := vgc_closure_stats()
	mut held := 0
	for k in 0 .. heap_mb {
		if heap[k].len == 1 << 20 && heap[k][0] == u8(k) {
			held++
		}
	}
	cycles := cycles1 - cycles0
	asks := asks1 - asks0
	walks := walks1 - walks0
	println('marked heap ${heap_mb} MB (${held} MB held): ${total} closures, ${live} live -> ${asks} asked for by closures, ${cycles} collections, ${walks} walks, range ${range_at} KB (bound ${bound_kb} KB); bad ${bad}')
	assert held == heap_mb, 'the live heap was not held (${held} of ${heap_mb} MB)'
	assert bad == 0, '${bad} closures answered wrong'
	assert asks <= asks_max, '${asks} collections asked for by ${total} closures over a ${heap_mb} MB live heap (${cycles} collections)'
	assert range_at <= bound_kb, 'the closure range is ${range_at} KB after ${total} closures with ${live} live over a ${heap_mb} MB live heap'
}
