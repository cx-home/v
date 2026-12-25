// range_bitmap.v — what the permanent range keeps under the young regime
// (https://github.com/cx-home/v/issues/121 S5a, `-gc e`). A start-up set of
// small records (class spans: the nursery's under VGC_YOUNG=1) and one large
// buffer (a general arena's) is made permanent and promoted by a full cycle,
// so the permanent range [vgc_perm_lo, vgc_perm_hi) runs from the general
// arena to the nursery's — two reservations the kernel places hundreds of GB
// apart. Prints bytes= (vgc_perm_pages_bytes: what the range keeps beside its
// two bounds), arenas= (the carved arenas) and nursery= (the records of the
// set that lie in the nursery's range); the test bounds bytes by the arenas.
module main

@[heap]
struct Rec {
mut:
	id   int
	name string
	next &Rec = unsafe { nil }
}

fn main() {
	mut head := &Rec{
		id: -1
	}
	mut cur := head
	for k in 0 .. 4000 {
		cur.next = &Rec{
			id:   k
			name: 'rec-${k}'
		}
		cur = cur.next
	}
	big := []u64{len: 64 * 1024, init: u64(index)}
	vgc_set_permanent()
	gc_collect()
	mut bad := 0
	mut n := 0
	mut in_nursery := 0
	cur = head.next
	for cur != unsafe { nil } {
		if cur.id != n || cur.name != 'rec-${n}' {
			bad++
		}
		if vgc_in_nursery(cur) {
			in_nursery++
		}
		n++
		cur = cur.next
	}
	if n != 4000 || big[64 * 1024 - 1] != u64(64 * 1024 - 1) {
		bad++
	}
	println('done bad=${bad} bytes=${vgc_perm_pages_bytes()} arenas=${vgc_arenas_count()} nursery=${in_nursery}')
}
