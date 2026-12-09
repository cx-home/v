// Copyright (c) 2019-2024 Alexander Medvednikov. All rights reserved.
// Use of this source code is governed by an MIT license
// that can be found in the LICENSE file.
module cipher

// NOTE: Implement other versions (joe-c)
// xor_bytes xors the bytes in a and b. The destination should have enough
// space, otherwise xor_bytes will panic. Returns the number of bytes xor'd.
pub fn xor_bytes(mut dst []u8, a []u8, b []u8) int {
	mut n := a.len
	if b.len < n {
		n = b.len
	}
	if n == 0 {
		return 0
	}
	safe_xor_bytes(mut dst, a, b, n)
	return n
}

// safe_xor_bytes XORs the bytes in `a` and `b` into `dst` it does so `n` times.
// Please note: `n` needs to be smaller or equal than the length of `a` and `b`.
//
// It reads and writes eight bytes at a time (an unaligned u64 load / store each, then the
// tail byte by byte): the byte loop with a bounds check per index was 18 % of an encrypted
// s3 store open on x86-64 (CBC decrypt, 16-byte blocks; cx-platform-store#167). `dst` may
// be `a` or `b` itself (CBC xors in place); a partial overlap is the caller's error, as before.
pub fn safe_xor_bytes(mut dst []u8, a []u8, b []u8, n int) {
	if n <= 0 {
		return
	}
	if n > dst.len || n > a.len || n > b.len {
		panic('crypto.cipher: xor of ${n} bytes past a buffer (dst ${dst.len}, a ${a.len}, b ${b.len})')
	}
	unsafe {
		pd := &u8(dst.data)
		pa := &u8(a.data)
		pb := &u8(b.data)
		mut i := 0
		for i + 8 <= n {
			mut x := u64(0)
			mut y := u64(0)
			vmemcpy(&x, pa + i, 8)
			vmemcpy(&y, pb + i, 8)
			x ^= y
			vmemcpy(pd + i, &x, 8)
			i += 8
		}
		for i < n {
			pd[i] = pa[i] ^ pb[i]
			i++
		}
	}
}

// xor_words XORs multiples of 4 or 8 bytes (depending on architecture.)
// The slice arguments `a` and `b` are assumed to be of equal length.
pub fn xor_words(mut dst []u8, a []u8, b []u8) {
	safe_xor_bytes(mut dst, a, b, b.len)
}
