// free_reuse.v — https://github.com/cx-home/v/issues/114 step Y5b: under
// VGC_YOUNG=1 a mark bit is an object's age, and vgc_free kept a freed old
// object's bit, so the slot's next occupant was old at birth with no cycle
// running: its initialising stores carry no card and no list holds it. Four
// workers replace the child of their nodes in an old array with a fresh
// `&Child{..., pad: []u8{...}}` and FREE the replaced child, so the slots of
// children that survived a cycle are taken again all through the run — while a
// cycle marks or sweeps and between cycles — and garbage drives minor cycles.
// Every child's pad is read back at the end (bad=); built with
// -d vgc_cm_verify the minor cycles' verify counts every object a minor
// missed (missed=, the last minor line). PASS = bad=0, and missed=0 in the
// verify build.
module main

const pad_len = 24

struct Child {
mut:
	id  u64
	pad []u8
}

struct Node {
mut:
	id    u64
	child &Child = unsafe { nil }
}

fn make_child(id u64) &Child {
	return &Child{
		id:  id
		pad: []u8{len: pad_len, init: u8(id & 0xff)}
	}
}

__global (
	nodes []&Node
)

const per_worker = 25000
const iters = 200

fn worker(wid int) {
	base := wid * per_worker
	mut fresh := u64(wid) << 48
	for _ in 0 .. iters {
		for k in 0 .. per_worker {
			fresh++
			old := nodes[base + k].child
			nodes[base + k].child = make_child(fresh)
			// the replaced child is unreachable now (only this worker's node
			// held it): its slot goes back at once, marked if it survived a cycle
			unsafe { free(old) }
		}
		mut garbage := []&Child{}
		for _ in 0 .. 64 {
			garbage << &Child{
				id:  0
				pad: []u8{len: 2048}
			}
		}
		if garbage.len == 99999 {
			println('unreachable')
		}
	}
}

fn main() {
	nworkers := 4
	nodes = []&Node{len: nworkers * per_worker, init: &Node{
		id:    u64(index)
		child: make_child(u64(index))
	}}
	mut threads := []thread{}
	for w in 0 .. nworkers {
		threads << spawn worker(w)
	}
	for t in threads {
		t.wait()
	}
	mut bad := 0
	for n in nodes {
		c := n.child
		if c == unsafe { nil } || c.pad.len != pad_len {
			bad++
			continue
		}
		want := u8(c.id & 0xff)
		for b in c.pad {
			if b != want {
				bad++
				break
			}
		}
	}
	println('free_reuse: nodes=${nodes.len} iters=${iters} bad=${bad} minors=${vgc_minor_cycles_count()} missed=${vgc_cm_verify_missed_count()}')
}
