// vtest vflags: -gc vgc -d vgc_closure_owned
// cx-home/v#105 R3: a dead closure's slot must come back even when its
// context's block was handed to the next context of the same size class
// before the slot was looked at. Under a steady churn (1,000 closures live in
// a ring, millions created and dropped) the closure range, and with it the
// live map (one entry per slot), must level off. Before the exact reclaim the
// range grew ~30 MB per million created: every dead context's block was
// reused at once, so "the context's allocation bit is clear" never read true.
// The range is a high-water mark of the closures made between two collections,
// so under load it can step once (384 -> 1,984 KB seen on dev2); its growth bar
// (<= 1 MB from 5 M to 20 M created) is read on a quiet box, not here.
// cx-home/v#106 slice P: the bound is 8,192 KB again. Without P the reclaim
// walk's 1.5x back-off settled on a ladder rung (page pairs 140 / 210 / 315 /
// 473 = 4,480 / 6,720 / 10,080 / 15,136 KB): a walk made before a collection's
// result was in found under a quarter free and climbed a rung for good (10,080
// KB at 8 M on b8c3143465). The walks are counted too: a walk only on a new
// collector result (walks <= collections + 12), slots visited by walks <= 4 x
// closures made, collections the closure runtime asks for <= 31 per 1 M
// closures at 1,000 live. Before R3's exact reclaim the range read ~240,000 KB.
const live = 1000
const total = 8_000_000
const first_read = 2_000_000
const bound_kb = 8192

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

fn range_kb() u64 {
	return vgc_closure_region_bytes() >> 10
}

fn test_the_closure_range_levels_off_under_churn() {
	mut ring := []IntFn{len: live, init: mk(index, []u8{})}
	mut want := []int{len: live, init: index}
	mut bad := 0
	mut at_first := u64(0)
	cycles0, asks0, walks0, visited0 := vgc_closure_stats()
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
		if i + 1 == first_read {
			at_first = range_kb()
		}
	}
	for k in 0 .. live {
		if ring[k](1) != want[k] + 1 {
			bad++
		}
	}
	gc_collect()
	at_end := range_kb()
	cycles1, asks1, walks1, visited1 := vgc_closure_stats()
	cycles := cycles1 - cycles0
	asks := asks1 - asks0
	walks := walks1 - walks0
	visited := visited1 - visited0
	made := u64(total + live)
	println('closure range: ${at_first} KB at ${first_read} created, ${at_end} KB at ${total} (bound ${bound_kb} KB); ${cycles} collections, ${asks} asked for by closures, ${walks} walks, ${visited} slots visited by walks; bad ${bad}')
	assert bad == 0, '${bad} closures answered wrong'
	assert at_end <= bound_kb, 'the closure range is ${at_end} KB after ${total} closures with ${live} live (${cycles} collections, ${walks} walks)'
	assert walks <= cycles + 12, '${walks} reclaim walks for ${cycles} collections'
	assert visited <= 4 * made, '${visited} slots visited by walks for ${made} closures made'
	assert asks * 1_000_000 <= 31 * made, '${asks} collections asked for by closures for ${made} closures made'
}
