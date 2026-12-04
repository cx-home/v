// perm_init_loop.v — https://github.com/cx-home/v/issues/113: an `init:` loop
// whose expression allocates runs across collections, so the array it fills
// can be promoted (VGC_PERM_CYCLE) or aged (VGC_YOUNG=1) while the loop still
// stores fresh objects into it. Every such store must reach the barrier, or the
// collector never traces those elements and sweeps them while they are live.
// After the fill, garbage drives more cycles so a swept slot is reused, then
// every element is read back. PASS = bad=0.
module main

const magic = u64(0xC0FFEE_D00D_F00D)

struct Child {
mut:
	id    u64
	check u64
	magic u64
	pad   []u8
}

struct Node {
mut:
	id    u64
	check u64
	child &Child = unsafe { nil }
}

fn checksum(id u64) u64 {
	return (id ^ u64(0x9E3779B97F4A7C15)) * u64(0x2545F4914F6CDD1D)
}

fn make_node(id u64) &Node {
	c := &Child{
		id:    id
		check: checksum(id)
		magic: magic
		pad:   []u8{len: 24, init: u8(id & 0xff)}
	}
	return &Node{
		id:    id
		check: checksum(id)
		child: c
	}
}

fn churn(rounds int) int {
	mut kept := 0
	for r in 0 .. rounds {
		mut g := []&Child{}
		for i in 0 .. 64 {
			g << &Child{
				id:    u64(i)
				check: checksum(u64(i))
				magic: 0
				pad:   []u8{len: 24, init: u8(0x5a)}
			}
		}
		kept += g.len + r - r
	}
	return kept
}

fn main() {
	n := 100000
	// the fill: each element allocates a Node, a Child and its pad buffer, so
	// the loop crosses several collections before it ends
	nodes := []&Node{len: n, init: make_node(u64(index))}
	k := churn(4000)
	mut bad := 0
	for i in 0 .. nodes.len {
		nd := nodes[i]
		if nd == unsafe { nil } || nd.id != u64(i) || nd.check != checksum(nd.id) {
			bad++
			continue
		}
		c := nd.child
		if c == unsafe { nil } || c.magic != magic || c.check != checksum(c.id) || c.pad.len != 24
			|| c.pad[0] != u8(c.id & 0xff) {
			bad++
		}
	}
	println('perm_init_loop: n=${n} churn=${k} bad=${bad}')
}
