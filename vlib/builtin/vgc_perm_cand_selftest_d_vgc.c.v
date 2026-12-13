// vgc_perm_cand_audit — a white-box read of the epoch's candidate rows for
// bench/parallel-alloc/vgc_free_epoch_drop_test.v's arm D
// (https://github.com/cx-home/v/issues/128): the spans whose perm_cand names
// memory outside the live epoch's slab (with no epoch: any span that still
// names a row). Call it with no epoch change or collection in flight. NOT
// @[markused]: -skip-unused prunes it from every program that does not call it.
module builtin

pub fn vgc_perm_cand_audit() int {
	mut bad := 0
	$if vgc_concurrent ? {
		lo := vgc_perm_cand_slab
		hi := lo + vgc_perm_cand_slab_len
		for i in 0 .. vgc_heap.nspans {
			span := unsafe { vgc_heap.allspans[i] }
			if span == unsafe { nil } || span.perm_cand == unsafe { nil } {
				continue
			}
			p := usize(span.perm_cand)
			if lo == 0 || p < lo || p + 136 > hi {
				bad++
			}
		}
	}
	return bad
}
