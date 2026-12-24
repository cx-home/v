// A map header carries no unwritten bytes (https://github.com/cx-home/v/issues/148).
//
// The header is 120 bytes with four gaps between its fields: 2 bytes after
// `shift`, 4 after the dense array's `deletes`, 3 after `has_string_keys` and 4
// after `len`. As compiler padding a struct literal does not write them, so a
// header kept what the stack held where it was built. The last gap shares a
// machine word with `len`: stale bytes there made the word read as an address
// `X_0000_0nnn`, and under vgc a header in a global or in a heap struct then
// rooted the object carved at a 4 GB boundary of the arenas.
//
// Each case fills the stack with a non-zero pattern, builds a map into a heap
// struct through a call chain of its own and reads the header's gap bytes.

struct Holder {
mut:
	before u64
	m      map[string]int
	n      map[int]string
	after  u64
}

const gap_offsets = [14, 15, 36, 37, 38, 39, 77, 78, 79, 116, 117, 118, 119]

@[noinline]
fn dirty_stack(depth int) u64 {
	mut a := [256]u64{}
	for i in 0 .. 256 {
		a[i] = 0xa5c3a5c3a5c3a5c3 ^ u64(depth)
	}
	mut s := u64(0)
	if depth > 0 {
		s = dirty_stack(depth - 1)
	}
	for i in 0 .. 256 {
		s ^= a[i]
	}
	return s
}

@[noinline]
fn build_holder() &Holder {
	return &Holder{
		before: 1
		m:      map[string]int{}
		n:      map[int]string{}
		after:  2
	}
}

@[noinline]
fn build_filled() &Holder {
	mut h := &Holder{}
	h.m = {
		'a': 1
		'b': 2
	}
	h.n = {
		1: 'a'
	}
	return h
}

@[noinline]
fn build_clone(src &Holder) &Holder {
	mut h := &Holder{}
	h.m = src.m.clone()
	h.n = src.n.clone()
	return h
}

fn gap_bytes_set(m voidptr) []int {
	mut set := []int{}
	p := unsafe { &u8(m) }
	for off in gap_offsets {
		if unsafe { p[off] } != 0 {
			set << off
		}
	}
	return set
}

fn check(h &Holder, what string) {
	a := gap_bytes_set(unsafe { voidptr(&h.m) })
	b := gap_bytes_set(unsafe { voidptr(&h.n) })
	assert a.len == 0, '${what}: the header of a map[string]int holds unwritten bytes at offsets ${a}'
	assert b.len == 0, '${what}: the header of a map[int]string holds unwritten bytes at offsets ${b}'
}

fn test_the_header_is_120_bytes() {
	assert sizeof(map[string]int) == 120
}

fn test_an_empty_map_built_into_a_heap_struct_has_no_unwritten_header_bytes() {
	for round in 0 .. 8 {
		_ := dirty_stack(4 + round)
		h := build_holder()
		check(h, 'empty map, round ${round}')
	}
}

fn test_a_filled_map_has_no_unwritten_header_bytes() {
	for round in 0 .. 8 {
		_ := dirty_stack(4 + round)
		h := build_filled()
		check(h, 'filled map, round ${round}')
		assert h.m.len == 2 && h.n.len == 1
	}
}

fn test_a_cloned_map_has_no_unwritten_header_bytes() {
	src := build_filled()
	for round in 0 .. 8 {
		_ := dirty_stack(4 + round)
		h := build_clone(src)
		check(h, 'cloned map, round ${round}')
		assert h.m['b'] == 2
	}
}
