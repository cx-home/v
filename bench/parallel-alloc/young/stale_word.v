// The fixture of bench/parallel-alloc/vgc_young_stale_word_test.v
// (https://github.com/cx-home/v/issues/150): the white-box self-check in module
// builtin, its return code printed and returned. Run under VGC_YOUNG=1.
module main

fn main() {
	rc, left := vgc_young_stale_word_selftest()
	println('young_stale_word rc=${rc} left=${left}')
	exit(int(rc))
}
