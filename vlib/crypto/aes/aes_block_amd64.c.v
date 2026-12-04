module aes

// The x86-64 AES-NI instructions where the processor has them
// (aes_block_amd64.h, cpuid at run time). new_cipher / encrypt / decrypt fall
// back to the generic code elsewhere, and under tcc.
// https://github.com/cx-home/cx-platform-store/issues/135 S2
#include "@VEXEROOT/vlib/crypto/aes/aes_block_amd64.h"

fn C.v_aes_amd64_available() int
fn C.v_aes_amd64_expand_key(key &u8, key_len int, enc &u32, dec &u32) int
fn C.v_aes_amd64_encrypt_block(rk &u32, nr int, dst &u8, src &u8) int
fn C.v_aes_amd64_decrypt_block(dk &u32, nr int, dst &u8, src &u8) int

fn aes_amd64_available() bool {
	$if amd64 && !tinyc {
		return C.v_aes_amd64_available() == 1
	}
	return false
}

// new_cipher_amd64 answers the cipher on the instructions' schedule, or none
// where they are absent.
fn new_cipher_amd64(key []u8) ?AesCipher {
	if !aes_amd64_available() {
		return none
	}
	n := key.len + 28
	mut c := AesCipher{
		enc: []u32{len: n}
		dec: []u32{len: n}
		hw:  true
	}
	if unsafe { C.v_aes_amd64_expand_key(&key[0], key.len, &c.enc[0], &c.dec[0]) } != 1 {
		return none
	}
	return c
}
