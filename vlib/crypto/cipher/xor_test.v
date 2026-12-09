module cipher

// safe_xor_bytes / xor_bytes (eight bytes at a time, then the tail) give the byte
// loop's answer for every length 0..40 and every offset 0..7, also in place (dst = a).
fn test_xor_matches_the_byte_loop() {
	mut seed := u32(12345)
	for off in 0 .. 8 {
		for n in 0 .. 41 {
			mut a := []u8{len: n + off}
			mut b := []u8{len: n + off}
			for i in 0 .. a.len {
				seed = seed * 1103515245 + 12345
				a[i] = u8(seed >> 16)
				seed = seed * 1103515245 + 12345
				b[i] = u8(seed >> 16)
			}
			xa := a[off..]
			bs := b[off..]
			mut want := []u8{len: n}
			for i in 0 .. n {
				want[i] = xa[i] ^ bs[i]
			}
			mut got := []u8{len: n}
			assert xor_bytes(mut got, xa, bs) == n
			assert got == want, 'n=${n} off=${off}'
			mut inplace := xa.clone()
			safe_xor_bytes(mut inplace, inplace, bs, n)
			assert inplace == want, 'in place n=${n} off=${off}'
			mut w := []u8{len: n}
			xor_words(mut w, xa, bs)
			assert w == want
		}
	}
}

fn test_xor_bytes_takes_the_shorter_input() {
	mut dst := []u8{len: 10}
	assert xor_bytes(mut dst, []u8{len: 10, init: 0xff}, []u8{len: 3, init: 0x0f}) == 3
	assert dst == [u8(0xf0), 0xf0, 0xf0, 0, 0, 0, 0, 0, 0, 0]
}
