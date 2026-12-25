module builtin

// vgc_wb_store is the concurrent-mark write barrier of the `-gc e` (vgc) backend.
// Its real definition lives in vgc_gc_d_vgc.c.v, which is only compiled when the
// `vgc` define is set (i.e. under `-gc e`). The call sites in array.v and map.v
// are wrapped in `$if vgc_concurrent ? { ... }`, so they emit no code in ordinary
// builds — but the checker still walks those comptime branches, and `v -os cross`
// emits every branch into the generated v.c. Both paths therefore need the symbol
// to resolve in non-vgc builds (boehm/none/...), where this no-op stands in.
// Only V code calls it here (the C barrier of assign.v is emitted under vgc
// alone), so it is kept by @[markused] under its V name: an @[export] made a
// public `vgc_wb_store` in every -is_o object, and two of them linked together
// were a duplicate symbol (vlib/v/gen/c/link_generated_c_files_test.v,
// cx-private#1894).
@[markused]
fn vgc_wb_store(obj voidptr) {
}

// vgc_wb_store_into is the bulk mutators' call (array.v, map.v; cx-home/v#56
// lever 7 gates it on the young range under vgc): the same no-op here.
@[markused]
fn vgc_wb_store_into(obj voidptr) {
}

// vgc_wb_epoch_read and vgc_wb_store_after are the hand-written sites' second
// gate under vgc (cx-home/v#120; the doc in vgc_d_vgc.c.v): no-ops here.
@[markused]
fn vgc_wb_epoch_read() usize {
	return 0
}

@[markused]
fn vgc_wb_store_after(obj voidptr, e usize) {
}

// vgc_fill_done is the call after a fill made without a gate
// (https://github.com/cx-home/v/issues/121 S1c; the doc at vgc_age_large in
// vgc_d_vgc.c.v): a no-op here.
@[markused]
fn vgc_fill_done(p voidptr, n usize) {
}

// vgc_fill_after is vgc_fill_done's form inside a fill whose loop allocates
// (the same doc): a no-op here.
@[markused]
fn vgc_fill_after(p voidptr, n usize, e usize) {
}

// vgc_buf_note is array.v's and map.v's call for a buffer they allocated
// (https://github.com/cx-home/v/issues/121 S1c as narrowed; the doc at
// vgc_age_skip_unflagged in vgc_d_vgc.c.v): a no-op here.
@[markused]
fn vgc_buf_note(raw voidptr) {
}
