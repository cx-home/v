// An empty array allocates nothing under vgc (https://github.com/cx-home/v/issues/126).
//
// A managed array under vgc always names a real buffer, never nil (the
// conservative-retention contract of cx #657, see __new_array in array.v).
// Before this issue every zero-capacity array took a 16-byte block of its own
// for that; now they all name one buffer the process holds for its whole life.
// These tests pin the three things that sharing must keep true:
//   1. making an empty array, as a literal or as a struct field default,
//      allocates no bytes;
//   2. growing an empty array moves it to a buffer of its own, and neither
//      growth nor free() ever releases or writes the shared buffer;
//   3. a slice of an empty array changes nothing another empty array can see.
// Under any other collector an empty array's data is nil and the tests only
// check that it still is.
import strings

const n_literals = 40_000
const n_holders = 20_000 // three array fields each: 60,000 arrays

struct Leaf {
	id int
}

struct Holder {
	ints  []int
	names []string
	kids  []&Leaf
}

// shared is the buffer every empty array names under vgc, read from a fresh literal.
fn shared() voidptr {
	a := []int{}
	return a.data
}

// len_of and lens_of are calls the compiler cannot see through, so the arrays
// handed to them are really made.
@[noinline]
fn len_of(a []int) int {
	return a.len + a.cap
}

@[noinline]
fn lens_of(h &Holder) int {
	return h.ints.len + h.names.len + h.kids.len + h.ints.cap + h.names.cap + h.kids.cap
}

@[noinline]
fn check_empty(a []int, want voidptr) int {
	assert a.len == 0
	assert a.cap == 0
	assert a.data == want
	return a.len
}

@[noinline]
fn check_holder(h &Holder, want voidptr) int {
	assert h.ints.len == 0 && h.names.len == 0 && h.kids.len == 0
	assert h.ints.cap == 0 && h.names.cap == 0 && h.kids.cap == 0
	assert h.ints.data == want
	assert h.names.data == want
	assert h.kids.data == want
	return h.ints.len + h.names.len + h.kids.len
}

fn test_empty_arrays_allocate_nothing() {
	want := shared()
	$if vgc ? {
		assert !isnil(want)
	} $else {
		assert isnil(want)
	}
	// the bytes first, with no assert inside the loops: these are the numbers
	// the issue is about.
	// Two counters: the bytes this thread asked for (9 an array: the header
	// word and one byte) and the heap those requests took (a 16-byte block
	// each, so 1.6 MB of pages for the 100,000).
	mut sum := 0
	heap_before := gc_heap_usage().heap_size
	before := gc_thread_allocated()
	for _ in 0 .. n_literals {
		a := []int{}
		sum += len_of(a)
	}
	for _ in 0 .. n_holders {
		h := Holder{}
		sum += lens_of(&h)
	}
	allocated := gc_thread_allocated() - before
	heap_after := gc_heap_usage().heap_size
	heap_grown := if heap_after > heap_before { heap_after - heap_before } else { usize(0) }
	println('empty arrays: ${n_literals + 3 * n_holders} made, ${allocated} bytes asked for, heap grown by ${heap_grown} bytes')
	assert sum == 0
	assert allocated == 0
	assert heap_grown == 0
	// then that each of them names the one buffer
	for _ in 0 .. n_literals {
		a := []int{}
		sum += check_empty(a, want)
	}
	for _ in 0 .. n_holders {
		h := Holder{}
		sum += check_holder(&h, want)
	}
	assert sum == 0
}

fn test_every_empty_constructor_names_the_shared_buffer() {
	want := shared()
	a := []string{}
	b := []&Leaf{}
	c := []u8{}
	d := []f64{len: 0}
	e := []int{len: 0, init: 7}
	f := [][]int{}
	g := []map[string]int{}
	assert a.data == want
	assert b.data == want
	assert c.data == want
	assert d.data == want
	assert e.data == want
	assert f.data == want
	assert g.data == want
	// with a capacity an array has a buffer of its own
	h := []int{cap: 4}
	assert h.data != want
	assert !isnil(h.data)
}

fn test_growth_leaves_the_shared_buffer() {
	want := shared()
	mut a := []int{}
	mut b := []string{}
	a << 42
	b << 'x'
	assert a == [42]
	assert b == ['x']
	assert a.data != want
	assert b.data != want
	mut c := []int{}
	c.insert(0, 7)
	assert c == [7]
	assert c.data != want
	mut d := []int{}
	d << [1, 2, 3]
	assert d == [1, 2, 3]
	assert d.data != want
	mut e := []int{}
	unsafe { e.grow_len(2) }
	assert e.len == 2
	assert e.data != want
	// an array that never had slices frees its old buffer when it grows; the
	// shared buffer is not that array's to free
	mut f := []int{}
	unsafe { f.flags.set(.noslices) }
	f << 1
	assert f == [1]
	assert f.data != want
	// what another empty array sees is what it saw before
	assert shared() == want
	fresh := []int{}
	assert fresh.len == 0 && fresh.cap == 0
	$if vgc ? {
		unsafe {
			assert *(&u64(want)) == 0
			assert *(&u64(&u8(want) - sizeof(voidptr))) == 0
		}
	}
}

fn test_free_leaves_the_shared_buffer() {
	want := shared()
	for _ in 0 .. 1000 {
		a := []int{}
		unsafe { a.free() }
		assert a.len == 0 && a.cap == 0
	}
	mut sb := strings.new_builder(0)
	unsafe { sb.free() }
	// the buffer is still there, still zero, and a fresh empty array still grows from it
	assert shared() == want
	$if vgc ? {
		unsafe {
			assert *(&u64(want)) == 0
			assert *(&u64(&u8(want) - sizeof(voidptr))) == 0
		}
	}
	mut b := []string{}
	b << 'after free'
	assert b == ['after free']
	assert b.data != want
}

fn test_a_slice_of_an_empty_array_marks_nothing() {
	want := shared()
	a := []int{}
	s := unsafe { a[..] }
	assert s.len == 0
	// the mark a slice leaves on its source's buffer must not land on the buffer
	// every empty array shares: clear() on an unrelated empty array would read it
	mut other := []int{}
	other.clear()
	assert other.data == want
	assert other.flags.has(.managed) || isnil(want)
	$if vgc ? {
		unsafe {
			assert *(&u64(&u8(want) - sizeof(voidptr))) == 0
		}
	}
	// the slice grows to a buffer of its own, as any empty array does
	mut t := unsafe { a[..] }
	t << 5
	assert t == [5]
	assert t.data != want
	assert a.len == 0
}

fn test_shrinking_and_clearing_do_not_touch_the_shared_buffer() {
	want := shared()
	mut a := []int{}
	a.clear()
	a.trim(0)
	unsafe { a.reset() }
	a.sort()
	a.reverse_in_place()
	assert a.len == 0
	assert a.data == want
	b := a.reverse()
	assert b.len == 0
	c := a.clone()
	assert c.len == 0 && c.cap == 0
	d := a.repeat(3)
	assert d.len == 0
	$if vgc ? {
		unsafe {
			assert *(&u64(want)) == 0
			assert *(&u64(&u8(want) - sizeof(voidptr))) == 0
		}
	}
}

fn worker(want voidptr, rounds int) int {
	mut kept := 0
	for i in 0 .. rounds {
		mut a := []int{}
		assert a.data == want
		s := unsafe { a[..] }
		kept += s.len
		if i % 3 == 0 {
			a << i
			assert a.data != want
			a.delete(0)
			kept += a.len
		} else if i % 3 == 1 {
			unsafe { a.free() }
		}
	}
	return kept
}

fn test_many_threads_share_the_buffer() {
	want := shared()
	mut ts := []thread int{}
	for _ in 0 .. 8 {
		ts << spawn worker(want, 20_000)
	}
	for t in ts {
		assert t.wait() == 0
	}
	assert shared() == want
	$if vgc ? {
		unsafe {
			assert *(&u64(want)) == 0
			assert *(&u64(&u8(want) - sizeof(voidptr))) == 0
		}
	}
}
