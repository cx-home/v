module aes

// The x86-64 AES-NI block step and key schedule (block_amd64.h), chosen at run
// time by cpuid; on any other architecture, under tcc, or on a CPU without
// AES-NI the C functions answer 0 and the callers run the generic code.
#include "@VEXEROOT/vlib/crypto/aes/block_amd64.h"

fn C.v_aes_amd64_available() int
fn C.v_aes_amd64_encrypt_block(xk &u32, nwords int, dst &u8, src &u8) int
fn C.v_aes_amd64_decrypt_block(xk &u32, nwords int, dst &u8, src &u8) int
fn C.v_aes_amd64_expand_key(key &u8, keylen int, enc &u32, dec &u32, nwords int) int

@[inline]
fn aes_hw_available() bool {
	return C.v_aes_amd64_available() == 1
}

// expand_key_hw fills enc and dec in expand_key_generic's layout; false when
// there is no hardware path (enc and dec untouched).
fn expand_key_hw(key []u8, mut enc []u32, mut dec []u32) bool {
	if enc.len != key.len + 28 || (dec.len != 0 && dec.len != enc.len) {
		return false
	}
	dp := if dec.len == 0 { &u32(unsafe { nil }) } else { unsafe { &dec[0] } }
	return unsafe { C.v_aes_amd64_expand_key(&key[0], key.len, &enc[0], dp, enc.len) } == 1
}

@[inline]
fn encrypt_block_hw(xk []u32, mut dst []u8, src []u8) bool {
	return unsafe { C.v_aes_amd64_encrypt_block(&xk[0], xk.len, &dst[0], &src[0]) } == 1
}

@[inline]
fn decrypt_block_hw(xk []u32, mut dst []u8, src []u8) bool {
	return unsafe { C.v_aes_amd64_decrypt_block(&xk[0], xk.len, &dst[0], &src[0]) } == 1
}
