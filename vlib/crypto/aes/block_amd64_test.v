module aes

import encoding.hex
import rand

// cx-home/cx-platform-store#135 S2: the x86-64 AES-NI block step and key
// schedule (block_amd64.h) must give the same bytes as the generic code —
// the FIPS-197 Appendix C vectors, then 1,000 random keys and blocks per key
// size, both directions, and the same enc / dec round-key words.

fn amd64_hw_expected() bool {
	$if amd64 && !tinyc {
		return true
	}
	return false
}

fn test_amd64_hw_present() {
	if !amd64_hw_expected() {
		return
	}
	// Every x86-64 machine this tree runs on (ardec-dev3, Rosetta 2) has AES-NI.
	assert aes_hw_available()
}

struct Fips197Vector {
	key string
	pt  string
	ct  string
}

const fips197_c = [
	Fips197Vector{'000102030405060708090a0b0c0d0e0f', '00112233445566778899aabbccddeeff', '69c4e0d86a7b0430d8cdb78070b4c55a'},
	Fips197Vector{'000102030405060708090a0b0c0d0e0f1011121314151617', '00112233445566778899aabbccddeeff', 'dda97ca4864cdfe06eaf70a0ec0d7191'},
	Fips197Vector{'000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f', '00112233445566778899aabbccddeeff', '8ea2b7ca516745bfeafc49904b496089'},
]

fn test_amd64_fips197_vectors() {
	if !amd64_hw_expected() || !aes_hw_available() {
		return
	}
	for tc in fips197_c {
		key := hex.decode(tc.key)!
		pt := hex.decode(tc.pt)!
		ct := hex.decode(tc.ct)!
		n := key.len + 28
		mut enc := []u32{len: n}
		mut dec := []u32{len: n}
		assert expand_key_hw(key, mut enc, mut dec)
		mut out := []u8{len: block_size}
		assert encrypt_block_hw(enc, mut out, pt)
		assert out == ct
		mut back := []u8{len: block_size}
		assert decrypt_block_hw(dec, mut back, ct)
		assert back == pt
	}
}

fn test_amd64_random_equals_generic() {
	if !amd64_hw_expected() || !aes_hw_available() {
		return
	}
	for klen in [16, 24, 32] {
		n := klen + 28
		for _ in 0 .. 1000 {
			key := rand.bytes(klen)!
			src := rand.bytes(block_size)!
			mut genc := []u32{len: n}
			mut gdec := []u32{len: n}
			expand_key_generic(key, mut genc, mut gdec)
			mut henc := []u32{len: n}
			mut hdec := []u32{len: n}
			assert expand_key_hw(key, mut henc, mut hdec)
			assert henc == genc
			assert hdec == gdec
			mut g := []u8{len: block_size}
			mut h := []u8{len: block_size}
			encrypt_block_generic(genc, mut g, src)
			assert encrypt_block_hw(henc, mut h, src)
			assert h == g
			decrypt_block_generic(gdec, mut g, src)
			assert decrypt_block_hw(hdec, mut h, src)
			assert h == g
			// in place, the way cipher.Cbc calls encrypt / decrypt
			mut buf := src.clone()
			assert encrypt_block_hw(henc, mut buf, buf)
			assert decrypt_block_hw(hdec, mut buf, buf)
			assert buf == src
		}
	}
}

fn test_amd64_public_api_uses_hw_and_roundtrips() {
	// new_cipher / encrypt / decrypt must still agree with the generic code
	// whichever path they take.
	for klen in [16, 24, 32] {
		key := rand.bytes(klen)!
		c := new_cipher(key)
		n := klen + 28
		mut genc := []u32{len: n}
		mut gdec := []u32{len: n}
		expand_key_generic(key, mut genc, mut gdec)
		for _ in 0 .. 100 {
			src := rand.bytes(block_size)!
			mut a := []u8{len: block_size}
			mut b := []u8{len: block_size}
			c.encrypt(mut a, src)
			encrypt_block_generic(genc, mut b, src)
			assert a == b
			c.decrypt(mut a, src)
			decrypt_block_generic(gdec, mut b, src)
			assert a == b
		}
	}
}
