// map_reserve_store_test.v — https://github.com/cx-home/cx-private/issues/2052: reserve(n) sizes the
// map's key/value store as well as its hash table, in one allocation each. reserve grew only the
// hash table: the store still began at 8 slots and doubled, and under a collector that does not
// free the old block at a realloc a map filled to N entries touched about twice its final store
// (a cx module scope's table of 128 defs, 232 bytes a value: 29,696 bytes kept, 27,840 abandoned).
// A writer that knows its count now pays for the count: no regrowth, no rehash, no slack.

struct ReserveDenseLayout {
	key_bytes   int
	value_bytes int
mut:
	cap         int
	len         int
	deletes     u32
	all_deleted &u8 = unsafe { nil }
	keys        &u8 = unsafe { nil }
	values      &u8 = unsafe { nil }
}

struct ReserveMapLayout {
	key_bytes   int
	value_bytes int
mut:
	even_index      u32
	cached_hashbits u8
	shift           u8
	key_values      ReserveDenseLayout
	metas           &u32 = unsafe { nil }
	extra_metas     u32
	has_string_keys bool
	hash_fn         voidptr
	key_eq_fn       voidptr
	clone_fn        voidptr
	free_fn         voidptr
pub mut:
	len int
}

struct Wide {
mut:
	a [29]u64
}

fn test_reserve_on_an_empty_map_makes_the_store_once() {
	mut m := map[string]Wide{}
	m.reserve(128)
	r := unsafe { &ReserveMapLayout(&m) }
	assert r.key_values.cap == 128, 'the store holds the count asked for, no more'
	keys0, values0, metas0 := r.key_values.keys, r.key_values.values, r.metas
	for i in 0 .. 128 {
		mut w := Wide{}
		w.a[0] = u64(i)
		m['k${i}'] = w
	}
	assert m.len == 128
	assert r.key_values.keys == keys0 && r.key_values.values == values0, 'the store was not regrown'
	assert r.metas == metas0, 'the hash table was not rebuilt'
	assert r.key_values.cap == 128
	for i in 0 .. 128 {
		assert m['k${i}'].a[0] == u64(i)
	}
	// the 129th entry grows it as any map grows
	m['more'] = Wide{}
	assert m.len == 129 && r.key_values.cap > 128
	assert m['k127'].a[0] == 127
}

fn test_reserve_shapes_the_hash_table_as_inserts_would() {
	// the same entries read the same way from a reserved map and from a grown one, at every size
	// around the table's growth points
	for n in [1, 7, 8, 9, 12, 13, 24, 25, 26, 51, 52, 100, 205, 206, 1000, 3000] {
		mut a := map[int]int{}
		mut b := map[int]int{}
		a.reserve(u32(n))
		for i in 0 .. n {
			a[i * 7] = i
			b[i * 7] = i
		}
		ra := unsafe { &ReserveMapLayout(&a) }
		rb := unsafe { &ReserveMapLayout(&b) }
		assert ra.even_index == rb.even_index, 'n=${n}: the table a reserve makes is the one inserts make'
		assert ra.shift == rb.shift && ra.cached_hashbits == rb.cached_hashbits, 'n=${n}'
		assert a == b, 'n=${n}'
		for i in 0 .. n {
			assert a[i * 7] == i
		}
		assert (n * 7) !in a
	}
}

fn test_reserve_on_a_map_with_entries_keeps_them() {
	mut m := map[string]int{}
	for i in 0 .. 10 {
		m['k${i}'] = i
	}
	m.reserve(300)
	r := unsafe { &ReserveMapLayout(&m) }
	assert r.key_values.cap == 300
	keys0, values0, metas0 := r.key_values.keys, r.key_values.values, r.metas
	for i in 10 .. 300 {
		m['k${i}'] = i
	}
	assert r.key_values.keys == keys0 && r.key_values.values == values0 && r.metas == metas0
	assert m.len == 300
	for i in 0 .. 300 {
		assert m['k${i}'] == i
	}
	assert m.keys()[0] == 'k0' && m.keys()[299] == 'k299', 'insertion order stands'
}

fn test_reserve_counts_live_entries_past_deleted_slots() {
	mut m := map[string]int{}
	for i in 0 .. 20 {
		m['k${i}'] = i
	}
	for i in 0 .. 20 {
		if i % 3 == 1 {
			m.delete('k${i}')
		}
	}
	live := m.len
	m.reserve(100)
	r := unsafe { &ReserveMapLayout(&m) }
	keys0, values0 := r.key_values.keys, r.key_values.values
	for i in 100 .. 100 + (100 - live) {
		m['k${i}'] = i
	}
	assert m.len == 100
	assert r.key_values.keys == keys0 && r.key_values.values == values0, 'room for 100 live entries'
	for i in 0 .. 20 {
		if i % 3 == 1 {
			assert 'k${i}' !in m
		} else {
			assert m['k${i}'] == i
		}
	}
	m.delete('k100')
	assert 'k100' !in m && m['k101'] == 101
	mut seen := 0
	for _, _ in m {
		seen++
	}
	assert seen == 99
}

fn test_a_smaller_reserve_changes_nothing() {
	mut m := map[string]int{}
	m.reserve(64)
	r := unsafe { &ReserveMapLayout(&m) }
	keys0, metas0, cap0 := r.key_values.keys, r.metas, r.key_values.cap
	m.reserve(10)
	m.reserve(0)
	assert r.key_values.keys == keys0 && r.metas == metas0 && r.key_values.cap == cap0
	// an empty map reserved for nothing, or for a few, is the map the first insert makes
	mut e := map[string]int{}
	e.reserve(0)
	e['a'] = 1
	mut f := map[string]int{}
	f.reserve(3)
	f['a'] = 1
	assert e == f && e['a'] == 1
	assert unsafe { &ReserveMapLayout(&f) }.key_values.cap == 8
}

fn test_a_reserved_map_clones_clears_and_moves() {
	mut m := map[string][]int{}
	m.reserve(40)
	for i in 0 .. 30 {
		m['k${i}'] = [i]
	}
	c := m.clone()
	assert c.len == 30 && c['k29'] == [29]
	mut mv := m.move()
	assert mv.len == 30 && mv['k3'] == [3]
	mv.clear()
	assert mv.len == 0 && 'k3' !in mv
	mv['z'] = [1]
	assert mv['z'] == [1]
}
