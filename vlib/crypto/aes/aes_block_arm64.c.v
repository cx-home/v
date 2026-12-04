module aes

// The ARMv8 AES instructions where the processor has them (aes_block_arm64.h):
// Apple silicon always, Linux arm64 by HWCAP_AES. new_cipher / encrypt /
// decrypt fall back to the generic code elsewhere, and under tcc.
// https://github.com/cx-home/cx-platform-store/issues/135
#include "@VEXEROOT/vlib/crypto/aes/aes_block_arm64.h"

fn C.v_aes_arm64_available() int
fn C.v_aes_arm64_expand_key(key &u8, key_len int, enc &u32, dec &u32) int
fn C.v_aes_arm64_encrypt_block(rk &u32, nr int, dst &u8, src &u8) int
fn C.v_aes_arm64_decrypt_block(dk &u32, nr int, dst &u8, src &u8) int

fn aes_arm64_available() bool {
	$if arm64 && !tinyc {
		return C.v_aes_arm64_available() == 1
	}
	return false
}

// new_cipher_arm64 answers the cipher on the instructions' schedule, or none
// where they are absent.
fn new_cipher_arm64(key []u8) ?AesCipher {
	if !aes_arm64_available() {
		return none
	}
	n := key.len + 28
	mut c := AesCipher{
		enc:  []u32{len: n}
		dec:  []u32{len: n}
		hw:   true
	}
	if unsafe { C.v_aes_arm64_expand_key(&key[0], key.len, &c.enc[0], &c.dec[0]) } != 1 {
		return none
	}
	return c
}

// hw_inexact_overlap is subtle.inexact_overlap(dst[..block_size], src[..block_size])
// on the two data pointers, without building the slices.
@[inline]
fn hw_inexact_overlap(dst []u8, src []u8) bool {
	d := u64(dst.data)
	s := u64(src.data)
	if d == s {
		return false
	}
	return if d > s { d - s < block_size } else { s - d < block_size }
}
