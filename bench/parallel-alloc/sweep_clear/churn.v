// churn.v — the fixture of vgc_sweep_clear_test (https://github.com/cx-home/v/issues/125 V1d).
// A live set of 3,000 linked nodes, each with a payload of 24 B to 48 KB (small spans and large
// objects, a few hundred spans in use), a tenth replaced before each of 120 collections. Every
// node's payload and its link are checked after every collection: an object the cycle failed to
// trace (a mark bit left set from the last cycle makes a newborn look traced) is freed while
// live and its bytes or its neighbour's read wrong.
module main

@[heap]
struct Node {
mut:
	id      int
	payload []u8
	next    &Node = unsafe { nil }
}

fn size_of(id int) int {
	return match id % 7 {
		0 { 49152 }
		1 { 24 }
		2 { 96 }
		3 { 640 }
		4 { 4000 }
		5 { 16 }
		else { 12000 }
	}
}

fn make(id int, next &Node) &Node {
	mut p := []u8{len: size_of(id)}
	for i in 0 .. p.len {
		p[i] = u8(id + i)
	}
	return &Node{
		id:      id
		payload: p
		next:    next
	}
}

fn check(n &Node) bool {
	if n.payload.len != size_of(n.id) {
		return false
	}
	// every 61st byte and the last: a freed and reused payload reads wrong within a few bytes
	for i := 0; i < n.payload.len; i += 61 {
		if n.payload[i] != u8(n.id + i) {
			return false
		}
	}
	last := n.payload.len - 1
	return n.payload[last] == u8(n.id + last)
}

fn main() {
	mut nodes := []&Node{}
	mut id := 1
	for _ in 0 .. 3000 {
		prev := if nodes.len > 0 { nodes[nodes.len - 1] } else { unsafe { &Node(nil) } }
		nodes << make(id, prev)
		id++
	}
	mut seed := u32(12345)
	for round in 0 .. 120 {
		for _ in 0 .. 300 {
			seed = seed * 1103515245 + 12345
			k := int((seed >> 8) % u32(nodes.len))
			// the new node links to the node before it (a pointer from the newborn into the
			// old set) and the node after it is re-linked to the newborn
			prev := if k > 0 { nodes[k - 1] } else { unsafe { &Node(nil) } }
			nodes[k] = make(id, prev)
			id++
			if k + 1 < nodes.len {
				nodes[k + 1].next = nodes[k]
			}
		}
		gc_collect()
		for k, n in nodes {
			if !check(n) || (n.next != unsafe { nil } && !check(n.next)) {
				println('BAD round ${round} node ${k} id ${n.id}')
				exit(1)
			}
		}
	}
	println('ok ${id}')
}
