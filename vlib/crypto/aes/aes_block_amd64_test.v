module aes

import encoding.hex
import rand

// new_cipher on the x86-64 AES-NI instructions where the processor has them
// (aes_block_amd64.h) and the generic code agree byte for byte on every key
// size, in both directions and in place
// (https://github.com/cx-home/cx-platform-store/issues/135 S2). The CBC rate
// lines are aes_block_arm64_test.v's test_bench_cbc_35008_and_key_schedule.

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

// Every x86-64 box this tree is tested on (ardec-dev3, Rosetta 2) has AES-NI:
// on x86-64 under cc, new_cipher must answer the instructions' cipher.
fn test_amd64_new_cipher_takes_the_instructions() {
	$if amd64 && !tinyc {
		assert aes_amd64_available(), 'cpuid: no AES-NI path'
		for key_len in [16, 24, 32] {
			c := new_cipher(rand.bytes(key_len)!)
			if c is AesCipher {
				assert c.hw, '${key_len * 8}-bit key: generic schedule'
			} else {
				assert false, 'new_cipher answered ${typeof(c).name}'
			}
		}
	}
}

fn test_amd64_fips197_appendix_c() {
	for v in fips197_vectors {
		key := hex.decode(v.key)!
		pt := hex.decode(v.pt)!
		block := new_cipher(key)
		mut ct := []u8{len: block_size}
		block.encrypt(mut ct, pt)
		assert ct.hex() == v.ct, 'encrypt, ${key.len * 8}-bit key'
		mut back := []u8{len: block_size}
		block.decrypt(mut back, ct)
		assert back.hex() == v.pt, 'decrypt, ${key.len * 8}-bit key'
		mut buf := pt.clone()
		block.encrypt(mut buf, buf)
		assert buf.hex() == v.ct, 'in-place encrypt, ${key.len * 8}-bit key'
		block.decrypt(mut buf, buf)
		assert buf.hex() == v.pt, 'in-place decrypt, ${key.len * 8}-bit key'
	}
}

fn test_amd64_random_keys_and_blocks_match_generic() {
	for key_len in [16, 24, 32] {
		for _ in 0 .. 1000 {
			key := rand.bytes(key_len)!
			block := new_cipher(key)
			generic := new_cipher_generic(key)
			src := rand.bytes(block_size)!
			mut a := []u8{len: block_size}
			mut b := []u8{len: block_size}
			block.encrypt(mut a, src)
			generic.encrypt(mut b, src)
			assert a == b, 'encrypt, key ${key.hex()} block ${src.hex()}'
			block.decrypt(mut a, src)
			generic.decrypt(mut b, src)
			assert a == b, 'decrypt, key ${key.hex()} block ${src.hex()}'
			// in place, the way cipher.Cbc calls them
			mut buf := src.clone()
			block.encrypt(mut buf, buf)
			generic.encrypt(mut b, src)
			assert buf == b, 'in-place encrypt, key ${key.hex()}'
			block.decrypt(mut buf, buf)
			assert buf == src, 'in-place decrypt, key ${key.hex()}'
		}
	}
}
