struct DenseArrayLayoutForTest {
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

struct MapLayoutForTest {
	key_bytes   int
	value_bytes int
mut:
	even_index      u32
	cached_hashbits u8
	shift           u8
	key_values      DenseArrayLayoutForTest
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

fn test_map_delete_reclaims_dense_array_tail() {
	mut m := map[string]string{}
	raw := unsafe { &MapLayoutForTest(&m) }
	// an empty map has no key/value store until its first insert (cx-private#2068)
	m['first'] = 'first'
	m.delete('first')
	initial_cap := raw.key_values.cap
	for i in 0 .. 100 {
		key := i.str()
		m[key] = key
		m.delete(key)
		assert m.len == 0
		assert raw.key_values.len == 0
		assert raw.key_values.deletes == 0
		assert raw.key_values.cap == initial_cap
		assert raw.key_values.all_deleted == unsafe { nil }
	}
}

// cx-home/v#122: a deleted slot's value bytes are cleared with its key bytes,
// so a collector scanning the dense array no longer reads the old value word.
fn slot_value_word(raw &MapLayoutForTest, i int) voidptr {
	return unsafe { *(&voidptr(raw.key_values.values + i * raw.key_values.value_bytes)) }
}

fn ptr_map(n int) (map[int]&int, []&int) {
	mut m := map[int]&int{}
	mut held := []&int{}
	for i in 0 .. n {
		p := &int(unsafe { malloc(8) })
		unsafe {
			*p = 100 + i
		}
		held << p
		m[i] = p
	}
	return m, held
}

fn test_map_delete_clears_the_value_of_a_middle_slot() {
	mut m, held := ptr_map(5)
	raw := unsafe { &MapLayoutForTest(&m) }
	assert slot_value_word(raw, 1) == voidptr(held[1])
	m.delete(1)
	assert raw.key_values.len == 5
	assert raw.key_values.deletes == 1
	assert slot_value_word(raw, 1) == unsafe { nil }
	for i in [0, 2, 3, 4] {
		assert slot_value_word(raw, i) == voidptr(held[i])
		assert *m[i] == 100 + i
	}
}

fn test_map_delete_clears_the_value_of_the_tail_slot() {
	mut m, held := ptr_map(5)
	raw := unsafe { &MapLayoutForTest(&m) }
	m.delete(4)
	assert raw.key_values.len == 4
	assert slot_value_word(raw, 4) == unsafe { nil }
	// a middle delete then the tail: trim_deleted_tail drops both slots
	m.delete(2)
	m.delete(3)
	assert raw.key_values.len == 2
	assert slot_value_word(raw, 2) == unsafe { nil }
	assert slot_value_word(raw, 3) == unsafe { nil }
	assert slot_value_word(raw, 0) == voidptr(held[0])
	assert slot_value_word(raw, 1) == voidptr(held[1])
}

fn test_map_clear_clears_every_value_slot() {
	mut m, _ := ptr_map(6)
	raw := unsafe { &MapLayoutForTest(&m) }
	cap := raw.key_values.cap
	m.clear()
	for i in 0 .. cap {
		assert slot_value_word(raw, i) == unsafe { nil }
	}
	m[7] = &int(unsafe { malloc(8) })
	assert m.len == 1
}

// the readers skip a deleted slot by its deleted flag, never by its value bytes
fn test_map_readers_with_deleted_slots() {
	mut m := map[int]int{}
	for i in 0 .. 20 {
		m[i] = 1000 + i
	}
	for i in 0 .. 20 {
		if i % 3 == 0 {
			m.delete(i)
		}
	}
	mut want_keys := []int{}
	mut want_values := []int{}
	for i in 0 .. 20 {
		if i % 3 != 0 {
			want_keys << i
			want_values << 1000 + i
		}
	}
	assert m.len == want_keys.len
	assert m.keys() == want_keys
	assert m.values() == want_values
	c := m.clone()
	assert c.len == want_keys.len
	assert c.keys() == want_keys
	assert c.values() == want_values
	mut seen := []int{}
	for k, v in m {
		assert v == 1000 + k
		seen << k
	}
	assert seen == want_keys
	// a zero value stored by the program is still read as stored
	m[3] = 0
	assert m[3] == 0
	assert 3 in m
}

// compaction (more than 32 slots, half deleted) moves the live slots down
fn test_map_delete_compaction_keeps_the_values() {
	mut m, held := ptr_map(80)
	for i in 0 .. 80 {
		if i % 2 == 1 {
			m.delete(i)
		}
	}
	raw := unsafe { &MapLayoutForTest(&m) }
	assert raw.key_values.deletes == 0 // zeros_to_end ran
	assert m.len == 40
	for i in 0 .. 80 {
		if i % 2 == 0 {
			assert m[i] == held[i]
			assert *m[i] == 100 + i
		} else {
			assert i !in m
		}
	}
	for i in 0 .. raw.key_values.cap {
		if i >= raw.key_values.len {
			assert slot_value_word(raw, i) == unsafe { nil }
		}
	}
}

// deleting while iterating: the body reads the value copied before it runs
fn test_map_delete_while_iterating_reads_the_stored_values() {
	mut m := map[string]&int{}
	for i in 0 .. 10 {
		p := &int(unsafe { malloc(8) })
		unsafe {
			*p = i * 7
		}
		m['k${i}'] = p
	}
	mut n := 0
	for k, v in m {
		m.delete(k)
		assert *v == k[1..].int() * 7
		n++
	}
	assert n == 10
	assert m.len == 0
}
