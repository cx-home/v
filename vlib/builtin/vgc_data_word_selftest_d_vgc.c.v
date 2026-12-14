module builtin

// vgc_data_word_selftest — white-box check that -d vgc_cm_verify does not
// count the object a data-segment word names when the collector itself wrote
// that word between the cycle's root scan and the verifier's
// (https://github.com/cx-home/v/issues/132, the class of its first and third
// causes: vgc_mtr_defer, vgc_perm_len).
//
// Both scans run inside one stop, so no mutator runs between them: a data word
// whose value differs at the verifier's scan from the value the cycle's scan
// read was written by the collector — an integer of its own, never a
// reference the cycle owed a mark. The verifier keeps the bytes the cycle's
// scan read (vgc_scan_touched) and does not present a word that changed.
//
// The check: the permanent regime is switched on (the verifier runs at its
// full collections), a dead 1 MB noscan block is carved, and the verifier's
// probe hook (vgc_cmv_ds_probe_at / _val) writes the block's address into a
// scanned data word after the cycle's root scan of a forced collection. The
// verifier must count no miss (rc 3 before the fix: it followed the word).
// That an unchanged data word is still followed is vgc_stale_word_selftest's
// last step: its holder is held by a data word alone.
// In a build without -d vgc_cm_verify there is no verifier: rc 0.
//
// Driven by bench/parallel-alloc/vgc_data_word_test.v through the fixture
// bench/parallel-alloc/permanent/data_word.v (built with -d vgc_cm_verify).
// Only compiled under -d vgc / -gc e (the `_d_vgc` filename suffix).
//
// Return codes: 0 = ok
//   1 = precondition: main thread not vgc-registered
//   2 = precondition: no verifier ran in four probed collections
//   3 = the verifier counted the object a collector-written data word names

const vgc_data_word_block = 1024 * 1024

// the scanned data word the probe writes
__global vgc_data_word_probe = usize(0)

// a dead block; its address is left, inverted, in the probe's value alone
@[noinline]
fn vgc_data_word_carve() {
	p := unsafe { malloc_noscan(vgc_data_word_block) }
	vgc_cmv_ds_probe_val = ~usize(p)
}

// overwrites the dead frames below the caller (the block's address left there
// would be a root at the next collection)
@[noinline]
fn vgc_data_word_scrub() usize {
	mut a := [1024]usize{}
	mut s := usize(0)
	for i in 0 .. 1024 {
		a[i] = usize(i)
		s += a[i]
	}
	return s
}

// vgc_data_word_selftest returns 0 when the verifier leaves a data word the
// collector wrote between the two scans, else the failed check's code (file
// header).
pub fn vgc_data_word_selftest() u32 {
	if C.vgc_get_cache_idx() < 0 {
		return 1
	}
	$if vgc_cm_verify ? {
		vgc_set_permanent()
		for _ in 0 .. 5 {
			vgc_force_collect()
		}
		m0 := vgc_cm_verify_missed_count()
		mut seen := false
		for _ in 0 .. 4 {
			vgc_data_word_carve()
			vgc_data_word_scrub()
			vgc_cmv_ds_probe_at = usize(voidptr(&vgc_data_word_probe))
			vgc_force_collect()
			vgc_cmv_ds_probe_at = 0
			wrote := vgc_data_word_probe != 0
			vgc_data_word_probe = 0
			vgc_cmv_ds_probe_val = 0
			if !wrote {
				continue // no verifier ran in that collection
			}
			seen = true
			if vgc_cm_verify_missed_count() != m0 {
				return 3
			}
		}
		if !seen {
			return 2
		}
	}
	return 0
}
