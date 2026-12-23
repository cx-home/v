// https://github.com/cx-home/v/issues/147: under -gc e, Perceus freed the local result
// of `.map(it.field)` or `.filter(…)` at its last use together with its elements. Those
// elements are the source list's own strings (V copies only their headers), so the
// source then read freed, reused memory. A list that shares its elements is never
// freed early, and neither is a list whose elements another value still shares.
struct Act {
	hash string
	n    int
}

struct Wrap {
	act Act
	k   int
}

struct Num {
	n int
	f f64
}

fn want(i int) string {
	return 'sha2-256:${i:064}'
}

fn acts() []Act {
	mut o := []Act{}
	for i in 0 .. 42 {
		o << Act{want(i), i}
	}
	return o
}

// reuse allocates strings of the same size, so that a freed one is written over
fn reuse() int {
	mut keep := []string{}
	for i in 0 .. 5000 {
		keep << want(900000 + i)
	}
	return keep.len
}

// changed counts the source's strings that no longer read as written
fn changed(src []Act) int {
	assert reuse() == 5000
	mut n := 0
	for i, a in src {
		if a.hash != want(i) {
			n++
		}
	}
	return n
}

fn test_a_mapped_list_leaves_its_source_whole() {
	src := acts()
	x := src.map(it.hash)
	assert x.len == 42
	assert changed(src) == 0
}

fn test_a_filtered_list_leaves_its_source_whole() {
	src := acts()
	x := src.filter(it.n >= 0)
	assert x.len == 42
	assert changed(src) == 0
}

fn test_a_mapped_list_of_clones_leaves_its_source_whole() {
	src := acts()
	x := src.map(it.hash.clone())
	assert x.len == 42
	assert changed(src) == 0
}

fn test_a_list_mapped_to_whole_elements_leaves_its_source_whole() {
	src := acts()
	x := src.map(it)
	assert x.len == 42
	assert changed(src) == 0
}

fn test_a_list_mapped_to_structs_leaves_its_source_whole() {
	src := acts()
	x := src.map(Wrap{ act: it, k: 1 })
	assert x.len == 42
	assert changed(src) == 0
}

fn test_a_list_mapped_by_a_function_leaves_its_source_whole() {
	src := acts()
	x := src.map(fn (a Act) string {
		return a.hash
	})
	assert x.len == 42
	assert changed(src) == 0
}

fn test_numbers_mapped_to_held_strings_leave_the_holder_whole() {
	src := acts()
	ids := []int{len: 42, init: index}
	x := ids.map(src[it].hash)
	assert x.len == 42
	assert changed(src) == 0
}

fn generic_filter[T](src []T) int {
	x := src.filter(true)
	return x.len
}

fn generic_map[T](src []T) int {
	x := src.map(it)
	return x.len
}

fn test_a_generic_filter_and_map_leave_their_source_whole() {
	src := acts()
	assert generic_filter[Act](src) == 42
	assert changed(src) == 0
	assert generic_map[Act](src) == 42
	assert changed(src) == 0
}

fn one(i int) string {
	return want(i)
}

// the source itself is a local that nothing else holds: its last read is the call
fn test_a_filtered_list_outlives_its_source() {
	src := [Act{one(0), 0}, Act{one(1), 1}, Act{one(2), 2}]
	x := src.filter(it.n >= 0)
	assert changed(x) == 0
}

fn test_a_mapped_list_outlives_its_source() {
	src := [Act{one(0), 0}, Act{one(1), 1}, Act{one(2), 2}]
	x := src.map(it.hash)
	assert reuse() == 5000
	assert x == [want(0), want(1), want(2)]
}

@[heap]
struct Keeper {
mut:
	kept []string
}

fn (mut k Keeper) keep(s string) int {
	k.kept << s
	return s.len
}

fn test_strings_kept_by_a_map_body_outlive_the_source() {
	mut k := &Keeper{}
	src := [Act{one(0), 0}, Act{one(1), 1}, Act{one(2), 2}]
	x := src.map(k.keep(it.hash))
	assert x == [73, 73, 73]
	assert reuse() == 5000
	assert k.kept == [want(0), want(1), want(2)]
}

fn test_a_struct_element_outlives_its_list() {
	src := [Act{one(0), 0}, Act{one(1), 1}, Act{one(2), 2}]
	a := src[1]
	assert reuse() == 5000
	assert a.hash == want(1)
}

fn test_lists_of_numbers_still_map_and_filter() {
	src := [Num{1, 1.5}, Num{2, 2.5}, Num{3, 3.5}]
	x := src.filter(it.n > 1)
	assert x.len == 2
	y := src.map(it.n * 2)
	assert y == [2, 4, 6]
}

fn (mut k Keeper) keep_act(a Act) {
	s := a.hash
	k.kept << s
}

fn test_a_string_kept_from_a_struct_argument_outlives_the_list() {
	mut k := &Keeper{}
	src := [Act{one(0), 0}, Act{one(1), 1}, Act{one(2), 2}]
	k.keep_act(src[1])
	assert reuse() == 5000
	assert k.kept == [want(1)]
}

fn test_a_string_read_by_an_if_guard_outlives_its_map() {
	src := {
		'k': one(1)
	}
	mut out := ''
	if s := src['k'] {
		out = s
	}
	assert reuse() == 5000
	assert out == want(1)
}

fn test_a_struct_read_by_an_if_guard_outlives_its_list() {
	src := [Act{one(0), 0}, Act{one(1), 1}, Act{one(2), 2}]
	mut out := Act{}
	if a := src[1] {
		out = a
	}
	assert reuse() == 5000
	assert out.hash == want(1)
}

fn test_a_struct_chosen_by_a_branch_outlives_its_list() {
	src := [Act{one(0), 0}, Act{one(1), 1}, Act{one(2), 2}]
	a := if src.len > 2 { src[1] } else { src[0] }
	assert reuse() == 5000
	assert a.hash == want(1)
}

fn test_a_struct_read_by_an_or_block_outlives_its_list() {
	none_here := []Act{}
	src := [Act{one(0), 0}, Act{one(1), 1}, Act{one(2), 2}]
	a := none_here[7] or { src[1] }
	assert reuse() == 5000
	assert a.hash == want(1)
}
