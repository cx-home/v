// cx-home/cx-platform-store#135 bench: the parts of one store aead_seal / aead_open
// that crypto.aes runs — AES-256-CBC over one 35 KB rollup, over one 48 B wrapped
// data key, and the AES-256 key schedule. Prints KB/s and us per op.
//   v run vlib/crypto/aes/bench/bench.v          (test build)
//   v -prod run vlib/crypto/aes/bench/bench.v    (shipped build)
module main

import crypto.aes
import crypto.cipher
import rand
import time

fn cbc_kbps(key []u8, iv []u8, size int, reps int, decrypt bool) f64 {
	data := rand.bytes(size) or { panic(err) }
	mut out := []u8{len: size}
	block := aes.new_cipher(key)
	sw := time.new_stopwatch()
	for _ in 0 .. reps {
		mut c := cipher.new_cbc(block, iv)
		if decrypt {
			c.decrypt_blocks(mut out, data)
		} else {
			c.encrypt_blocks(mut out, data)
		}
	}
	secs := f64(sw.elapsed().nanoseconds()) / 1e9
	return f64(size) * reps / 1024.0 / secs
}

fn us_per_op(reps int, f fn ()) f64 {
	sw := time.new_stopwatch()
	for _ in 0 .. reps {
		f()
	}
	return f64(sw.elapsed().nanoseconds()) / 1e3 / reps
}

fn main() {
	key := rand.bytes(32) or { panic(err) }
	iv := rand.bytes(16) or { panic(err) }
	size := 35 * 1024
	reps := 200
	cbc_kbps(key, iv, size, 5, false) // warm
	enc := cbc_kbps(key, iv, size, reps, false)
	dec := cbc_kbps(key, iv, size, reps, true)
	small := rand.bytes(48) or { panic(err) }
	mut sout := []u8{len: 48}
	sblock := aes.new_cipher(key)
	small_us := us_per_op(20000, fn [sblock, iv, small, mut sout] () {
		mut c := cipher.new_cbc(sblock, iv)
		c.encrypt_blocks(mut sout, small)
	})
	ks_us := us_per_op(20000, fn [key] () {
		_ := aes.new_cipher(key)
	})
	mut arch := 'other'
	$if amd64 {
		arch = 'amd64'
	} $else $if arm64 {
		arch = 'arm64'
	}
	println('[s135 bench] arch=${arch} AES-256-CBC 35 KB encrypt ${enc:.0f} KB/s decrypt ${dec:.0f} KB/s; 48 B encrypt ${small_us:.2f} us; key schedule ${ks_us:.2f} us')
}
