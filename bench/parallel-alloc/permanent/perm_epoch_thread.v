// perm_epoch_thread.v — https://github.com/cx-home/v/issues/113: the epoch of
// vgc_set_permanent is taken while a second thread sits inside an `init:` loop
// whose expression allocates (each element a struct literal with an allocating
// field). The buffer and the half-built element were allocated before the
// epoch, so they are its candidates; the promoting stop (gc_collect) suspends
// the worker in the fill, and the worker's later stores land in objects the
// promotion would have made permanent. After the fill, garbage drives more
// cycles so a swept slot is reused, and every element is read back. PASS = bad=0.
module main

struct Leaf {
mut:
	id  u64
	buf []u8
}

struct Node {
mut:
	id   u64
	leaf &Leaf = unsafe { nil }
}

fn mk(i int, ch chan int) &Node {
	if i == 2000 {
		ch <- 1
	}
	return &Node{
		id:   u64(i)
		leaf: &Leaf{
			id:  u64(i)
			buf: []u8{len: 40, init: u8(i & 0xff)}
		}
	}
}

fn fill(n int, ch chan int) []&Node {
	return []&Node{len: n, init: mk(index, ch)}
}

fn ok(nd &Node, i int) bool {
	if nd == unsafe { nil } || nd.id != u64(i) || nd.leaf == unsafe { nil } {
		return false
	}
	l := nd.leaf
	return l.id == u64(i) && l.buf.len == 40 && l.buf[0] == u8(i & 0xff)
		&& l.buf[39] == u8(i & 0xff)
}

fn main() {
	n := 400000
	ch := chan int{cap: 1}
	t := spawn fill(n, ch)
	_ := <-ch
	vgc_set_permanent()
	gc_collect()
	nodes := t.wait()
	mut junk := 0
	for _ in 0 .. 4000 {
		mut g := []&Leaf{}
		for j in 0 .. 64 {
			g << &Leaf{
				id:  u64(j)
				buf: []u8{len: 40}
			}
		}
		junk += g.len
	}
	mut bad := 0
	for i, nd in nodes {
		if !ok(nd, i) {
			bad++
		}
	}
	println('perm_epoch_thread: n=${n} junk=${junk} bad=${bad}')
}
