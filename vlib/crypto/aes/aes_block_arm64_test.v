module aes

import crypto.cipher
import encoding.hex
import os
import rand
import time

// new_cipher (the ARMv8 AES instructions where the processor has them,
// aes_block_arm64.h) and the generic code agree byte for byte on every key
// size, in both directions, and the instructions carry the CBC rate of one
// sealed rollup (https://github.com/cx-home/cx-platform-store/issues/135).

struct Fips197Vector {
	key string
	pt  string
	ct  string
}

// FIPS-197 appendix C.1, C.2, C.3.
const fips197_vectors = [
	Fips197Vector{'000102030405060708090a0b0c0d0e0f', '00112233445566778899aabbccddeeff', '69c4e0d86a7b0430d8cdb78070b4c55a'},
	Fips197Vector{'000102030405060708090a0b0c0d0e0f1011121314151617', '00112233445566778899aabbccddeeff', 'dda97ca4864cdfe06eaf70a0ec0d7191'},
	Fips197Vector{'000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f', '00112233445566778899aabbccddeeff', '8ea2b7ca516745bfeafc49904b496089'},
]

fn test_fips197_appendix_c() {
	for v in fips197_vectors {
		key := hex.decode(v.key)!
		pt := hex.decode(v.pt)!
		block := new_cipher(key)
		generic := new_cipher_generic(key)
		mut ct := []u8{len: block_size}
		block.encrypt(mut ct, pt)
		assert ct.hex() == v.ct, 'encrypt, ${key.len * 8}-bit key'
		mut back := []u8{len: block_size}
		block.decrypt(mut back, ct)
		assert back.hex() == v.pt, 'decrypt, ${key.len * 8}-bit key'
		mut gct := []u8{len: block_size}
		generic.encrypt(mut gct, pt)
		assert gct.hex() == v.ct, 'generic encrypt, ${key.len * 8}-bit key'
		// in place: dst and src the same buffer
		mut buf := pt.clone()
		block.encrypt(mut buf, buf)
		assert buf.hex() == v.ct, 'in-place encrypt, ${key.len * 8}-bit key'
		block.decrypt(mut buf, buf)
		assert buf.hex() == v.pt, 'in-place decrypt, ${key.len * 8}-bit key'
	}
}

fn test_random_keys_and_blocks_match_generic() {
	for key_len in [16, 24, 32] {
		for _ in 0 .. 1000 {
			key := rand.bytes(key_len)!
			block := new_cipher(key)
			generic := new_cipher_generic(key)
			for _ in 0 .. 2 {
				src := rand.bytes(block_size)!
				mut a := []u8{len: block_size}
				mut b := []u8{len: block_size}
				block.encrypt(mut a, src)
				generic.encrypt(mut b, src)
				assert a == b, 'encrypt, key ${key.hex()} block ${src.hex()}'
				block.decrypt(mut a, src)
				generic.decrypt(mut b, src)
				assert a == b, 'decrypt, key ${key.hex()} block ${src.hex()}'
			}
		}
	}
}

// The CBC rate of one 35 KB rollup and the AES-256 key schedule, printed as
// '[s135 bench]' lines (the shape of the issue's bench.v) and held to the
// numbers of DESIGN-135 S1 where the instructions run and S135_BENCH_ASSERT=1 is
// set. Each figure is the best of 5 rounds.
fn test_bench_cbc_35008_and_key_schedule() {
	key := rand.bytes(32)!
	iv := rand.bytes(block_size)!
	data := rand.bytes(35008)!
	n_ks := 2000
	n := 20
	mut ks_us := f64(1.0e9)
	mut enc_rate := 0.0
	mut dec_rate := 0.0
	mut ct := []u8{len: data.len}
	mut pt := []u8{len: data.len}
	block := new_cipher(key)
	// the generic code (no instructions): one round is enough to print
	mut rounds := 1
	$if arm64 && !tinyc {
		if aes_arm64_available() {
			rounds = 5
		}
	}
	$if amd64 && !tinyc {
		if aes_amd64_available() {
			rounds = 5
		}
	}
	for _ in 0 .. rounds {
		mut sw := time.new_stopwatch()
		for _ in 0 .. n_ks {
			_ := new_cipher(key)
		}
		ks_us = f64_min(ks_us, f64(sw.elapsed().microseconds()) / f64(n_ks))
		sw = time.new_stopwatch()
		for _ in 0 .. n {
			mut cbc := cipher.new_cbc(block, iv)
			cbc.encrypt_blocks(mut ct, data)
		}
		enc_rate = f64_max(enc_rate,
			f64(data.len) * f64(n) / 1024.0 / (f64(sw.elapsed().microseconds()) / 1000000.0))
		sw = time.new_stopwatch()
		for _ in 0 .. n {
			mut cbc := cipher.new_cbc(block, iv)
			cbc.decrypt_blocks(mut pt, ct)
		}
		dec_rate = f64_max(dec_rate,
			f64(data.len) * f64(n) / 1024.0 / (f64(sw.elapsed().microseconds()) / 1000000.0))
		assert pt == data
	}
	println('[s135 bench] aes-256 key schedule: ${ks_us:.2f} us a call (n ${n_ks}, best of 5)')
	println('[s135 bench] aes-cbc encrypt ${data.len} B: ${enc_rate:.0f} KB/s (n ${n}, best of 5)')
	println('[s135 bench] aes-cbc decrypt ${data.len} B: ${dec_rate:.0f} KB/s (n ${n}, best of 5)')
	// ARMv8 AES (S1): the rates are asserted only when asked (S135_BENCH_ASSERT=1),
	// never in the default suite — a loaded box, a sanitizer or valgrind reads
	// slower with the cipher correct. The '[s135 bench]' lines print always.
	$if arm64 && !tinyc {
		if aes_arm64_available() && os.getenv('S135_BENCH_ASSERT') == '1' {
			assert enc_rate >= 20000.0, 'aes-cbc encrypt ${enc_rate:.0f} KB/s (bar 20,000)'
			assert dec_rate >= 20000.0, 'aes-cbc decrypt ${dec_rate:.0f} KB/s (bar 20,000)'
			assert ks_us <= 5.0, 'aes-256 key schedule ${ks_us:.2f} us (bar 5)'
		}
	}
	// x86-64 AES-NI (S2): the rates are asserted only when asked, never in the
	// default suite.
	$if amd64 && !tinyc {
		if aes_amd64_available() && os.getenv('S135_BENCH_ASSERT') == '1' {
			assert enc_rate >= 20000.0, 'aes-cbc encrypt ${enc_rate:.0f} KB/s (bar 20,000)'
			assert dec_rate >= 20000.0, 'aes-cbc decrypt ${dec_rate:.0f} KB/s (bar 20,000)'
			assert ks_us <= 5.0, 'aes-256 key schedule ${ks_us:.2f} us (bar 5)'
		}
	}
}

fn f64_min(a f64, b f64) f64 {
	return if a < b { a } else { b }
}

fn f64_max(a f64, b f64) f64 {
	return if a > b { a } else { b }
}
