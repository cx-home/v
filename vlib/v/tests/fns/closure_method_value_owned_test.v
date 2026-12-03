// vtest vflags: -gc vgc -enable-globals
// vtest build: macos || linux
import builtin.closure

#include "@DIR/closure_method_value_owned_test.h"

// cx-home/v#106 W: a method value (`obj.method`) is a capturing closure. Under
// owned closure contexts (the vgc default) its context is a wrapper whose
// first word is the slot tag: { tag, receiver copy } for a value receiver,
// { tag, receiver pointer } for a pointer receiver; R3's reclaim then gives
// its slot back once the wrapper is freed. The wrapper must keep the receiver
// (and whatever the receiver points at) alive while the method value is held
// anywhere: a channel, a struct field, an array, C memory. Each method value
// below answers from a 4 KB payload it reaches only through its receiver, and
// answers 0xbad once that payload was freed and reused (churn fills freed
// blocks with 0xee). The same file runs under -d vgc_closure_pinned (today's
// untagged contexts) and -prod.

type V106Cb = fn (int) int

fn C.v106_register(f V106Cb)
fn C.v106_call_registered(x int) int
fn C.V106_LIVE_LEN(c voidptr) int

const payload_len = 4096

type IntFn = fn (int) int

type ZeroFn = fn () int

fn payload_ok(p []u8, seed u8) bool {
	if p.len != payload_len {
		return false
	}
	for b in p {
		if b != seed {
			return false
		}
	}
	return true
}

@[heap]
struct Obj {
	x       int
	seed    u8
	payload []u8
}

fn new_obj(seed u8) &Obj {
	return &Obj{
		x:       int(seed) * 10
		seed:    seed
		payload: []u8{len: payload_len, init: seed}
	}
}

fn val_obj(seed u8) Obj {
	return Obj{
		x:       int(seed) * 10
		seed:    seed
		payload: []u8{len: payload_len, init: seed}
	}
}

fn (o Obj) val(j int) int {
	if !payload_ok(o.payload, o.seed) {
		return 0xbad
	}
	return o.x + j
}

fn (o &Obj) ptr(j int) int {
	if !payload_ok(o.payload, o.seed) {
		return 0xbad
	}
	return o.x + 2 * j
}

interface Shape {
	area() int
}

struct Sq {
	seed    u8
	payload []u8
}

fn (q Sq) area() int {
	if !payload_ok(q.payload, q.seed) {
		return 0xbad
	}
	return int(q.seed) * int(q.seed)
}

struct Gen[T] {
	v       T
	seed    u8
	payload []u8
}

fn (g Gen[T]) get(j int) int {
	if !payload_ok(g.payload, g.seed) {
		return 0xbad
	}
	return int(g.v) + j
}

struct Base {
	seed    u8
	payload []u8
}

fn (b Base) bx(j int) int {
	if !payload_ok(b.payload, b.seed) {
		return 0xbad
	}
	return int(b.seed) + 3 * j
}

@[heap]
struct Outer {
	Base
	y int
}

struct Holder {
mut:
	cb IntFn = unsafe { nil }
}

fn churn() {
	// garbage of the payloads' size class and of the wrappers' (16 / 48 B),
	// so a freed block is handed out again and overwritten
	for _ in 0 .. 64 {
		mut g := []u8{len: payload_len, init: u8(0xee)}
		g[0] = 0xee
	}
	for _ in 0 .. 4096 {
		mut s := []u64{len: 2, init: 0xeeee_eeee_eeee_eeee}
		s[0] = 0xeeee_eeee_eeee_eeee
		mut t := []u64{len: 6, init: 0xeeee_eeee_eeee_eeee}
		t[0] = 0xeeee_eeee_eeee_eeee
	}
	gc_collect()
}

fn churn2() {
	churn()
	churn()
}

// each maker drops every reference to the receiver but the method value
@[noinline]
fn make_val(seed u8) IntFn {
	o := val_obj(seed)
	return o.val
}

@[noinline]
fn make_ptr(seed u8) IntFn {
	o := new_obj(seed)
	return o.ptr
}

@[noinline]
fn make_val_from_ptr(seed u8) IntFn {
	o := new_obj(seed)
	return o.val
}

@[noinline]
fn make_iface(seed u8) ZeroFn {
	s := Shape(Sq{
		seed:    seed
		payload: []u8{len: payload_len, init: seed}
	})
	return s.area
}

@[noinline]
fn make_generic(seed u8) IntFn {
	g := Gen[int]{
		v:       int(seed) + 1
		seed:    seed
		payload: []u8{len: payload_len, init: seed}
	}
	return g.get
}

@[noinline]
fn make_embedded(seed u8) IntFn {
	o := &Outer{
		Base: Base{
			seed:    seed
			payload: []u8{len: payload_len, init: seed}
		}
		y:    1
	}
	return o.Base.bx
}

@[noinline]
fn make_non_lvalue(seed u8) IntFn {
	return val_obj(seed).val
}

@[noinline]
fn make_index(seed u8) IntFn {
	objs := [val_obj(seed - 1), val_obj(seed)]
	return objs[1].val
}

@[noinline]
fn make_index_ptr(seed u8) IntFn {
	objs := [new_obj(seed - 1), new_obj(seed)]
	return objs[1].ptr
}

fn test_receivers_survive_collections_while_held() {
	for r in 0 .. 3 {
		s := u8(20 + r * 10)
		fv := make_val(s)
		fp := make_ptr(s + 1)
		fvp := make_val_from_ptr(s + 2)
		fi := make_iface(s + 3)
		fg := make_generic(s + 4)
		fe := make_embedded(s + 5)
		fnl := make_non_lvalue(s + 6)
		fx := make_index(s + 7)
		fxp := make_index_ptr(s + 8)
		churn2()
		assert fv(1) == int(s) * 10 + 1, 'value receiver, round ${r}'
		assert fp(1) == int(s + 1) * 10 + 2, 'pointer receiver, round ${r}'
		assert fvp(1) == int(s + 2) * 10 + 1, 'value receiver through a pointer, round ${r}'
		assert fi() == int(s + 3) * int(s + 3), 'interface receiver, round ${r}'
		assert fg(1) == int(s + 4) + 2, 'generic receiver, round ${r}'
		assert fe(1) == int(s + 5) + 3, 'embedded receiver, round ${r}'
		assert fnl(1) == int(s + 6) * 10 + 1, 'non-lvalue receiver, round ${r}'
		assert fx(1) == int(s + 7) * 10 + 1, 'index receiver, round ${r}'
		assert fxp(1) == int(s + 8) * 10 + 2, 'index pointer receiver, round ${r}'
	}
}

fn test_held_only_in_a_channel_across_2_collections() {
	ch := chan IntFn{cap: 2}
	ch <- make_ptr(41)
	ch <- make_val(42)
	churn2()
	f1 := <-ch
	f2 := <-ch
	assert f1(1) == 412
	assert f2(1) == 421
}

fn test_held_only_in_a_struct_field_across_2_collections() {
	mut h := &Holder{}
	h.cb = make_ptr(51)
	churn2()
	assert h.cb(1) == 512
	h.cb = make_val(52)
	churn2()
	assert h.cb(1) == 521
}

fn test_held_only_in_an_array_across_2_collections() {
	mut fs := []IntFn{}
	for i in 0 .. 8 {
		if i & 1 == 0 {
			fs << make_ptr(u8(60 + i))
		} else {
			fs << make_val(u8(60 + i))
		}
	}
	churn2()
	for i, f in fs {
		want := if i & 1 == 0 { (60 + i) * 10 + 2 } else { (60 + i) * 10 + 1 }
		assert f(1) == want, 'array element ${i}'
	}
}

@[noinline]
fn register_ptr_with_c(seed u8) {
	o := new_obj(seed)
	C.v106_register(o.ptr)
}

@[noinline]
fn register_val_with_c(seed u8) {
	o := val_obj(seed)
	C.v106_register(o.val)
}

fn test_handed_to_c_is_pinned_and_called_back() {
	for r in 0 .. 2 {
		s := u8(71 + 2 * r)
		register_ptr_with_c(s)
		for _ in 0 .. 10 {
			churn()
		}
		got := C.v106_call_registered(1)
		assert got == int(s) * 10 + 2, 'pointer receiver held by C, round ${r} (got ${got:x})'
		register_val_with_c(s + 1)
		for _ in 0 .. 10 {
			churn()
		}
		got2 := C.v106_call_registered(1)
		assert got2 == int(s + 1) * 10 + 1, 'value receiver held by C, round ${r} (got ${got2:x})'
	}
}

fn test_release_frees_the_wrapper_never_the_receiver() {
	o := new_obj(91)
	f := o.ptr
	assert f(1) == 912
	closure.release(voidptr(f))
	churn2()
	assert o.x == 910
	assert payload_ok(o.payload, 91), 'the receiver was freed with its method value'
	v := val_obj(92)
	g := v.val
	assert g(1) == 921
	closure.release(voidptr(g))
	churn2()
	assert payload_ok(v.payload, 92)
	// the receiver is used again through a fresh method value
	h := o.ptr
	assert h(2) == 914
}

// blocks of the contexts' size classes (16-64 B), held until replaced
fn refill() [][]u64 {
	mut h := [][]u64{cap: 4096}
	for j in 0 .. 4096 {
		mut b := []u64{len: 2 + 2 * (j & 3), init: 0xeeee_eeee_eeee_eeee}
		b[0] = 0xeeee_eeee_eeee_eeee
		h << b
	}
	return h
}

// a dead method value's slot comes back: 100,000 made with 64 live, a
// collection every 512 made; the slots in use (live map entries) stay under
// 8,192 (dev1 pv106w2 on v106/wrap-onp: 1,391 with W, 24,229 without).
// Under the pinned contexts (untagged) nothing is asserted: that build never
// reclaims slots by walking.
fn test_dead_method_value_slots_come_back() {
	made := 100_000
	live := 64
	mut ring := []IntFn{len: live}
	mut want := []int{len: live}
	o0 := new_obj(1)
	for k in 0 .. live {
		ring[k] = o0.ptr
		want[k] = 12
	}
	mut bad := 0
	mut hold := [][]u64{}
	for i in 0 .. made {
		k := i % live
		s := u8(2 + i % 200)
		if i & 1 == 0 {
			o := val_obj(s)
			ring[k] = o.val
			want[k] = int(s) * 10 + 1
		} else {
			o := new_obj(s)
			ring[k] = o.ptr
			want[k] = int(s) * 10 + 2
		}
		if i & 511 == 511 {
			gc_collect()
			// hand the contexts' freed blocks out again and keep them until
			// the next collection, past the reclaim walks in between: an
			// untagged context then reads allocated and its slot is kept
			hold = refill()
			k2 := (k * 37) % live
			if ring[k2](1) != want[k2] {
				bad++
			}
		}
	}
	for k in 0 .. live {
		if ring[k](1) != want[k] {
			bad++
		}
	}
	gc_collect()
	n := C.V106_LIVE_LEN(&g_closure)
	println('method values made ${made}, live ${live}: live map ${n} entries, closure range ${vgc_closure_region_bytes() >> 10} KB, bad ${bad}')
	assert bad == 0
	$if vgc_closure_owned ? {
		assert n < 8192, 'dead method-value slots kept: ${n} of ${made} made still in the live map'
	}
}
