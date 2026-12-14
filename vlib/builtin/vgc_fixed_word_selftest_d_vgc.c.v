module builtin

// vgc_fixed_word_selftest — white-box check that a const or global whose type
// is a fixed array of a pointer-free element is not a root
// (https://github.com/cx-home/v/issues/133).
//
// cgen's vnoscan section (Gen.vgc_noscan_storage, cx-home/cx-core-code#278)
// took scalars only, so a `[2]u64` tally, a `[65536]u8` flag table or a const
// table of powers stayed in the scanned data, and the data-segment root scan
// reads that data as 8-byte words: a `u64` element in the arenas' address
// range, or two adjacent `u32` elements that make one, rooted whatever was
// carved there. https://github.com/cx-home/v/issues/132 was one such word
// (vgc_mtr_defer[1]); a cx build carried 91 such arrays, 300,772 B, outside
// the section and the collector's own lists.
//
// The check, in vgc_const_word_selftest's shape: a 4 MB noscan block is
// allocated in a frame of its own, its address written into one probe (the
// value saved and restored), the frame returns, a forced collection runs, and
// the live heap must have dropped the block. A control round with no word
// naming it first proves the block is otherwise unreachable. The probes: a
// `[2]u64` global, a `[4]u32` global holding the address as two halves at an
// 8-byte boundary, a const `[2]u64` table, and the static data of a const
// array of literals (`[u64(7), 9]`: cgen keeps its elements as static C data,
// cx-home/cx-private#2068). Then each probe's address is read against the
// excluded ranges. A last round keeps the rule's other half:
// a `[2]usize` global is address-sized, stays scanned, and must keep the block.
//
// Driven by bench/parallel-alloc/vgc_fixed_word_test.v (module main). Only
// compiled under -d vgc / -gc e (the `_d_vgc` filename suffix).
//
// Return codes: 0 = ok
//   1 = precondition: main thread not vgc-registered
//   2 = the control round kept the block (something else roots it)
//   3 = the `[2]u64` global naming the block kept it alive
//   4 = the `[4]u32` global naming the block in two halves kept it alive
//   5 = the const `[2]u64` table naming the block kept it alive
//   6 / 7 / 8 = the `[2]u64` global / the `[4]u32` global / the const table
//       is not in an excluded range
//   9 = the `[2]usize` global naming the block did not keep it (an
//       address-sized array must stay a root)
//   10 = the const array's static data naming the block kept it alive
//   11 = the const array's static data is not in an excluded range

const vgc_fixed_word_block = 4 * 1024 * 1024

const vgc_fixed_word_ctab = [u64(3), 5]!
const vgc_fixed_word_dtab = [u64(7), 9]

__global vgc_fixed_word_g64 = [2]u64{}
__global vgc_fixed_word_g32 = [4]u32{}
__global vgc_fixed_word_gaddr = [2]usize{}

// vgc_fixed_word_set_const writes the const table's storage (a const is a
// plain global in C); in a frame of its own, as vgc_const_word_set is.
@[noinline]
fn vgc_fixed_word_set_const(v u64) {
	unsafe {
		mut w := &u64(voidptr(&vgc_fixed_word_ctab[0]))
		w[1] = v
	}
}

// vgc_fixed_word_set_halves writes v as two u32 halves at the 8-byte boundary
// inside vgc_fixed_word_g32 (the array is 4-aligned: elements 0,1 or 1,2), so
// the scan's word at that boundary reads v (little-endian).
@[noinline]
fn vgc_fixed_word_set_halves(v u64) {
	i := if usize(voidptr(&vgc_fixed_word_g32[0])) % 8 == 0 { 0 } else { 1 }
	vgc_fixed_word_g32[i] = u32(v)
	vgc_fixed_word_g32[i + 1] = u32(v >> 32)
}

// vgc_fixed_word_set_data writes the second element of the const array's data.
@[noinline]
fn vgc_fixed_word_set_data(v u64) {
	unsafe {
		mut w := &u64(vgc_fixed_word_dtab.data)
		w[1] = v
	}
}

@[noinline]
fn vgc_fixed_word_carve(which int) {
	p := unsafe { malloc_noscan(vgc_fixed_word_block) }
	match which {
		1 { vgc_fixed_word_g64[1] = u64(p) }
		2 { vgc_fixed_word_set_halves(u64(p)) }
		3 { vgc_fixed_word_set_const(u64(p)) }
		4 { vgc_fixed_word_gaddr[1] = usize(p) }
		5 { vgc_fixed_word_set_data(u64(p)) }
		else {}
	}
}

// vgc_fixed_word_live answers the live heap after one forced collection that
// follows a carve whose address only `which` names (0: nothing names it).
fn vgc_fixed_word_live(which int) u64 {
	vgc_force_collect()
	vgc_fixed_word_carve(which)
	vgc_force_collect()
	return C.vgc_atomic_load_u64(&vgc_heap.heap_live)
}

// vgc_fixed_word_selftest returns 0 when no pointer-free fixed-array probe
// roots the block it names, each lies in an excluded range, and the
// address-sized array still roots it; else the failed check's code (file
// header).
pub fn vgc_fixed_word_selftest() u32 {
	if C.vgc_get_cache_idx() < 0 {
		return 1
	}
	csaved := vgc_fixed_word_ctab[1]
	defer {
		vgc_fixed_word_g64[1] = 0
		vgc_fixed_word_set_halves(0)
		vgc_fixed_word_set_const(csaved)
		vgc_fixed_word_gaddr[1] = 0
		vgc_fixed_word_set_data(9)
	}
	half := u64(vgc_fixed_word_block / 2)
	if vgc_fixed_word_live(0) >= half {
		return 2
	}
	if vgc_fixed_word_live(1) >= half {
		return 3
	}
	vgc_fixed_word_g64[1] = 0
	if vgc_fixed_word_live(2) >= half {
		return 4
	}
	vgc_fixed_word_set_halves(0)
	if vgc_fixed_word_live(3) >= half {
		return 5
	}
	vgc_fixed_word_set_const(csaved)
	if !vgc_noscan_word(usize(voidptr(&vgc_fixed_word_g64[0]))) {
		return 6
	}
	if !vgc_noscan_word(usize(voidptr(&vgc_fixed_word_g32[0]))) {
		return 7
	}
	if !vgc_noscan_word(usize(voidptr(&vgc_fixed_word_ctab[0]))) {
		return 8
	}
	if vgc_fixed_word_live(4) < half {
		return 9
	}
	vgc_fixed_word_gaddr[1] = 0
	if vgc_fixed_word_live(5) >= half {
		return 10
	}
	vgc_fixed_word_set_data(9)
	if !vgc_noscan_word(usize(vgc_fixed_word_dtab.data)) {
		return 11
	}
	return 0
}
