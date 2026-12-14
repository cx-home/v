// The fixture of bench/parallel-alloc/vgc_stale_word_test.v
// (https://github.com/cx-home/v/issues/132): the white-box self-check in module
// builtin, its return code printed and returned.
module main

fn main() {
	rc := vgc_stale_word_selftest()
	println('stale_word rc=${rc}')
	exit(int(rc))
}
