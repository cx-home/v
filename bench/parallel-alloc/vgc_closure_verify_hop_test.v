// vtest vflags: -gc vgc -d vgc_closure_owned
// vtest build: !windows
// cx-home/v#105 R4: the mark-closure verifier (-d vgc_verify's soundness
// oracle) follows a closure word to the slot's context, as every mark path
// does since the collector owns closure contexts — else 'marked holder ->
// closure -> unmarked context' is invisible to it. Drives the white-box
// self-check in module builtin (vgc_verify_closure_hop_selftest).
//
//   ../../v -gc vgc -d vgc_closure_owned test bench/parallel-alloc/vgc_closure_verify_hop_test.v
module main

fn C.builtin__closure__closure_data(f voidptr) voidptr

struct Holder {
mut:
	pad int
	cb  fn (int) int = unsafe { nil }
}

@[noinline]
fn make_holder(seed int) &Holder {
	a := []int{len: 1000, init: seed}
	return &Holder{
		cb: fn [a] (x int) int {
			return a[0] + x
		}
	}
}

fn test_the_verifier_follows_a_closure_word_to_its_context() {
	h := make_holder(7)
	assert h.cb(1) == 8
	ctx := C.builtin__closure__closure_data(voidptr(h.cb))
	assert !isnil(ctx)
	gc_collect()
	rc, n_marked, n_unmarked := vgc_verify_closure_hop_selftest(voidptr(h), ctx)
	assert rc == 0, 'vgc_verify_closure_hop_selftest lookup ${rc}'
	assert n_unmarked == n_marked + 1, 'the verifier counted ${n_unmarked} with the context unmarked, ${n_marked} with it marked: it does not follow the closure word'
	assert h.cb(2) == 9
}
