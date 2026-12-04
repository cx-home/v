// AES-128/192/256 block step and key schedule on the x86-64 AES-NI instructions
// (AESENC, AESENCLAST, AESDEC, AESDECLAST, AESIMC, AESKEYGENASSIST) — the x86-64
// half of cx-home/cx-platform-store#135. The functions carry a target("aes,ssse3")
// attribute, so they build without -maes (gcc and clang leave the extension off by
// default) and run only where cpuid leaf 1 reports AES and SSSE3; everywhere else,
// and on any other compiler or architecture, they answer 0 and the caller runs the
// generic code. Constant-time like the instructions; no tables.
//
// Round keys stay in the generic code's layout (block_generic.v): enc[] holds the
// FIPS-197 schedule as big-endian words, dec[] the same round keys in reverse round
// order with no InvMixColumns applied. A round key's bytes are therefore its four
// words byte-swapped, and the decrypt step applies AESIMC to the middle rounds
// itself (AESDEC is the equivalent inverse cipher). Output is byte-identical to
// encrypt_block_generic / decrypt_block_generic / expand_key_generic.
#ifndef V_AES_BLOCK_AMD64_H
#define V_AES_BLOCK_AMD64_H
#include <stdint.h>
#include <stddef.h>
#if defined(__x86_64__) && (defined(__clang__) || defined(__GNUC__)) && !defined(__TINYC__)
#define V_AES_AMD64 1
#include <cpuid.h>
#include <wmmintrin.h>
#include <tmmintrin.h>

#define V_AES_AMD64_TARGET __attribute__((target("aes,ssse3")))

static int v_aes_amd64_state = -1; // -1 unknown, 0 absent, 1 present

static int v_aes_amd64_available(void) {
	int s = __atomic_load_n(&v_aes_amd64_state, __ATOMIC_RELAXED);
	if (s < 0) {
		unsigned int a = 0, b = 0, c = 0, d = 0;
		s = 0;
		if (__get_cpuid(1, &a, &b, &c, &d)) {
			// ECX bit 25 = AES, bit 9 = SSSE3 (pshufb)
			s = ((c >> 25) & 1) && ((c >> 9) & 1);
		}
		__atomic_store_n(&v_aes_amd64_state, s, __ATOMIC_RELAXED);
	}
	return s;
}

// The 16 bytes of round key r: words xk[4r..4r+3], each byte-swapped.
V_AES_AMD64_TARGET static inline __m128i v_aes_amd64_rk(const uint32_t *xk, int r) {
	const __m128i bswap32 = _mm_set_epi8(12, 13, 14, 15, 8, 9, 10, 11, 4, 5, 6, 7, 0, 1, 2, 3);
	return _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(xk + 4 * r)), bswap32);
}

V_AES_AMD64_TARGET static int v_aes_amd64_encrypt_block(const uint32_t *xk, int nwords, uint8_t *dst, const uint8_t *src) {
	if (!v_aes_amd64_available()) {
		return 0;
	}
	int nr = nwords / 4 - 1;
	if (nr != 10 && nr != 12 && nr != 14) {
		return 0;
	}
	__m128i s = _mm_xor_si128(_mm_loadu_si128((const __m128i *)src), v_aes_amd64_rk(xk, 0));
	for (int r = 1; r < nr; r++) {
		s = _mm_aesenc_si128(s, v_aes_amd64_rk(xk, r));
	}
	s = _mm_aesenclast_si128(s, v_aes_amd64_rk(xk, nr));
	_mm_storeu_si128((__m128i *)dst, s);
	return 1;
}

V_AES_AMD64_TARGET static int v_aes_amd64_decrypt_block(const uint32_t *xk, int nwords, uint8_t *dst, const uint8_t *src) {
	if (!v_aes_amd64_available()) {
		return 0;
	}
	int nr = nwords / 4 - 1;
	if (nr != 10 && nr != 12 && nr != 14) {
		return 0;
	}
	__m128i s = _mm_xor_si128(_mm_loadu_si128((const __m128i *)src), v_aes_amd64_rk(xk, 0));
	for (int r = 1; r < nr; r++) {
		s = _mm_aesdec_si128(s, _mm_aesimc_si128(v_aes_amd64_rk(xk, r)));
	}
	s = _mm_aesdeclast_si128(s, v_aes_amd64_rk(xk, nr));
	_mm_storeu_si128((__m128i *)dst, s);
	return 1;
}

// SubWord(w) for a word whose bytes are in memory order (little-endian load):
// AESKEYGENASSIST's dword 0 is SubWord(dword 1 of its input).
V_AES_AMD64_TARGET static inline uint32_t v_aes_amd64_subword(uint32_t w) {
	return (uint32_t)_mm_cvtsi128_si32(_mm_aeskeygenassist_si128(_mm_set_epi32(0, 0, (int)w, 0), 0));
}

// FIPS-197 Figure 11 with the S-box from AESKEYGENASSIST. w[] holds the schedule
// as memory-order words; enc[] / dec[] get the generic layout (see the top).
V_AES_AMD64_TARGET static int v_aes_amd64_expand_key(const uint8_t *key, int keylen, uint32_t *enc, uint32_t *dec, int nwords) {
	if (!v_aes_amd64_available()) {
		return 0;
	}
	if ((keylen != 16 && keylen != 24 && keylen != 32) || nwords != keylen + 28) {
		return 0;
	}
	static const uint8_t rcon[10] = {0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36};
	uint32_t w[60];
	int nk = keylen / 4;
	for (int i = 0; i < nk; i++) {
		w[i] = (uint32_t)key[4 * i] | (uint32_t)key[4 * i + 1] << 8 | (uint32_t)key[4 * i + 2] << 16 | (uint32_t)key[4 * i + 3] << 24;
	}
	for (int i = nk; i < nwords; i++) {
		uint32_t t = w[i - 1];
		if (i % nk == 0) {
			// RotWord then SubWord; byte 0 in memory is the low byte here
			t = v_aes_amd64_subword((t >> 8) | (t << 24)) ^ (uint32_t)rcon[i / nk - 1];
		} else if (nk > 6 && i % nk == 4) {
			t = v_aes_amd64_subword(t);
		}
		w[i] = w[i - nk] ^ t;
	}
	for (int i = 0; i < nwords; i++) {
		enc[i] = __builtin_bswap32(w[i]);
	}
	if (dec != NULL) {
		for (int i = 0; i < nwords; i += 4) {
			int ei = nwords - i - 4;
			for (int j = 0; j < 4; j++) {
				dec[i + j] = enc[ei + j];
			}
		}
	}
	return 1;
}
#endif // x86-64 gcc/clang

#ifndef V_AES_AMD64
static int v_aes_amd64_available(void) { return 0; }
static int v_aes_amd64_encrypt_block(const uint32_t *xk, int nwords, uint8_t *dst, const uint8_t *src) { (void)xk; (void)nwords; (void)dst; (void)src; return 0; }
static int v_aes_amd64_decrypt_block(const uint32_t *xk, int nwords, uint8_t *dst, const uint8_t *src) { (void)xk; (void)nwords; (void)dst; (void)src; return 0; }
static int v_aes_amd64_expand_key(const uint8_t *key, int keylen, uint32_t *enc, uint32_t *dec, int nwords) { (void)key; (void)keylen; (void)enc; (void)dec; (void)nwords; return 0; }
#endif
#endif // V_AES_BLOCK_AMD64_H
