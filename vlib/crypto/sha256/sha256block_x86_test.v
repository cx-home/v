module sha256

import os

// On an x86-64 Mac whose CPU reports the SHA extensions (machdep.cpu.leaf7_features
// lists SHA: ardec-dev3's Ice Lake i7-1068NG7), block() takes the SHA-NI step, and
// that step agrees with block_generic on every block count and a chained state
// (sha256block_arm64_test.v reads block == block_generic on any CPU).
fn test_x86_sha_extensions_are_taken_where_the_cpu_has_them() {
	$if amd64 && macos && !tinyc {
		r := os.execute('sysctl -n machdep.cpu.leaf7_features')
		if r.exit_code != 0 {
			return
		}
		has := r.output.split(' ').any(it.trim_space() == 'SHA')
		assert (C.v_sha256_x86_available() == 1) == has, 'cpu leaf7 SHA=${has}'
	}
}

fn test_x86_step_matches_generic_on_long_runs() {
	for nblocks in [1, 4, 5, 64, 1000] {
		mut data := []u8{len: nblocks * chunk}
		mut seed := u32(nblocks * 40503 + 7)
		for i in 0 .. data.len {
			seed = seed * 1664525 + 1013904223
			data[i] = u8(seed >> 24)
		}
		mut a := new()
		mut b := new()
		for _ in 0 .. 3 {
			block(mut a, data)
			block_generic(mut b, data)
		}
		assert a.h == b.h, 'state after 3 x ${nblocks} blocks'
	}
	// known answer through the public API (FIPS 180-2, two blocks)
	assert sum('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'.bytes()).hex() == '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1'
}
