// https://github.com/cx-home/v/issues/121 S6a: the data root scan's word loop
// (vgc_word_candidates, thirdparty/vgc/vgc_platform.h) has a vector pass on
// arm64 (the doc at vgc_data_vec in vlib/builtin/vgc_d_vgc.c.v). The vector
// pass and the scalar pass must write the same addresses, in the same order,
// and stop at the same word when the cap is reached.
module main

fn test_the_vector_pass_answers_as_the_scalar_pass() {
	assert vgc_word_candidates_selftest() == 0
	$if arm64 && !tinyc {
		assert vgc_word_candidates_vector()
	}
}
