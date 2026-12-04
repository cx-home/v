// perm_struct_init.v — https://github.com/cx-home/v/issues/113: a heap struct
// literal `&Pair{a: leaf(i), b: leaf(i)}` is allocated first and its fields are
// stored one by one; a field's expression allocates, so a collection can run
// between the allocation and the last store, or inside the allocation itself.
// The pair, live from the frame, is then promoted (VGC_PERM_CYCLE) or aged
// (VGC_YOUNG=1), and a leaf stored after that stop is reached only through the
// barrier. The pairs go into `pairs` by push (a barriered store), so only the
// literal's own stores are under test. Garbage then drives more cycles so a
// swept leaf's slot is reused, and every leaf is read back. PASS = bad=0.
module main

struct Leaf {
mut:
	id  u64
	sum u64
	buf []u8
}

struct Pair {
mut:
	a &Leaf = unsafe { nil }
	b &Leaf = unsafe { nil }
}

fn leaf(id u64) &Leaf {
	return &Leaf{
		id:  id
		sum: id * 7 + 3
		buf: []u8{len: 40, init: u8(id & 0xff)}
	}
}

fn ok(l &Leaf, id u64) bool {
	return l != unsafe { nil } && l.id == id && l.sum == id * 7 + 3 && l.buf.len == 40
		&& l.buf[0] == u8(id & 0xff) && l.buf[39] == u8(id & 0xff)
}

fn main() {
	n := 60000
	mut pairs := []&Pair{cap: n}
	for i in 0 .. n {
		pairs << &Pair{
			a: leaf(u64(2 * i))
			b: leaf(u64(2 * i + 1))
		}
	}
	mut junk := 0
	for _ in 0 .. 4000 {
		mut g := []&Leaf{}
		for j in 0 .. 64 {
			g << leaf(u64(j))
		}
		junk += g.len
	}
	mut bad := 0
	for i, p in pairs {
		if !ok(p.a, u64(2 * i)) || !ok(p.b, u64(2 * i + 1)) {
			bad++
		}
	}
	println('perm_struct_init: n=${n} junk=${junk} bad=${bad}')
}
