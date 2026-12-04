// AES on the x86-64 AES-NI instructions (AESENC, AESENCLAST, AESDEC, AESDECLAST,
// AESIMC, AESKEYGENASSIST): the key schedule (SubWord by AESKEYGENASSIST, no
// table) and one-block encrypt and decrypt, byte-identical to block_generic
// (https://github.com/cx-home/cx-platform-store/issues/135 S2). gcc and clang do
// not turn AES-NI on by default, so the functions carry a target("aes,sse2")
// attribute and run only where cpuid leaf 1 reports AES (ECX bit 25). Everywhere
// else (arm64, tcc, other compilers, an x86-64 without AES-NI) every function
// answers 0 and the caller runs the generic code. No lookup tables: the
// instructions are constant-time (upstream removed the tables for cache timing,
// 383812bfbf).
//
// Round keys are kept in the byte order the instructions read, as in
// aes_block_arm64.h: rk[i] is the 16 bytes of round key i. The decryption
// schedule is the equivalent inverse cipher's: dk[0] = rk[nr],
// dk[i] = InvMixColumns(rk[nr - i]) (AESIMC), dk[nr] = rk[0].
#ifndef V_AES_BLOCK_AMD64_H
#define V_AES_BLOCK_AMD64_H
#include <stdint.h>
#include <stddef.h>
#if defined(__x86_64__) && !defined(__TINYC__) && (defined(__clang__) || defined(__GNUC__))
#define V_AES_AMD64 1
#include <cpuid.h>
#include <wmmintrin.h>
#include <emmintrin.h>

#define V_AES_AMD64_TARGET __attribute__((target("aes,sse2")))

static int v_aes_amd64_available(void) {
	static int have = -1;
	int h = __atomic_load_n(&have, __ATOMIC_RELAXED);
	if (h < 0) {
		unsigned int a = 0, b = 0, c = 0, d = 0;
		h = (__get_cpuid(1, &a, &b, &c, &d) && ((c >> 25) & 1)) ? 1 : 0;
		__atomic_store_n(&have, h, __ATOMIC_RELAXED);
	}
	return h;
}

// SubWord(w) for the four bytes of w in memory order (a little-endian load):
// AESKEYGENASSIST's dword 0 is SubWord of its input's dword 1.
V_AES_AMD64_TARGET static uint32_t v_aes_amd64_subword(uint32_t w) {
	return (uint32_t)_mm_cvtsi128_si32(_mm_aeskeygenassist_si128(_mm_set_epi32(0, 0, (int)w, 0), 0));
}

// FIPS-197 figure 11 on memory-order words; enc gets rk, dec gets dk (see top).
V_AES_AMD64_TARGET static int v_aes_amd64_expand_key(const uint8_t *key, int key_len, uint32_t *enc, uint32_t *dec) {
	static const uint8_t rcon[10] = {0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80, 0x1b, 0x36};
	if (!v_aes_amd64_available() || (key_len != 16 && key_len != 24 && key_len != 32)) {
		return 0;
	}
	int nk = key_len / 4;
	int nr = nk + 6;
	int nw = 4 * (nr + 1);
	for (int i = 0; i < nk; i++) {
		enc[i] = (uint32_t)key[4 * i] | (uint32_t)key[4 * i + 1] << 8 | (uint32_t)key[4 * i + 2] << 16
			| (uint32_t)key[4 * i + 3] << 24;
	}
	for (int i = nk; i < nw; i++) {
		uint32_t t = enc[i - 1];
		if (i % nk == 0) {
			// RotWord (memory byte 0 is the low byte) then SubWord, then Rcon on byte 0
			t = v_aes_amd64_subword((t >> 8) | (t << 24)) ^ (uint32_t)rcon[i / nk - 1];
		} else if (nk > 6 && i % nk == 4) {
			t = v_aes_amd64_subword(t);
		}
		enc[i] = enc[i - nk] ^ t;
	}
	if (dec != NULL) {
		const __m128i *rk = (const __m128i *)enc;
		__m128i *dk = (__m128i *)dec;
		_mm_storeu_si128(dk, _mm_loadu_si128(rk + nr));
		for (int i = 1; i < nr; i++) {
			_mm_storeu_si128(dk + i, _mm_aesimc_si128(_mm_loadu_si128(rk + nr - i)));
		}
		_mm_storeu_si128(dk + nr, _mm_loadu_si128(rk));
	}
	return 1;
}

V_AES_AMD64_TARGET static int v_aes_amd64_encrypt_block(const uint32_t *rk, int nr, uint8_t *dst, const uint8_t *src) {
	if (nr != 10 && nr != 12 && nr != 14) {
		return 0;
	}
	const __m128i *k = (const __m128i *)rk;
	__m128i s = _mm_xor_si128(_mm_loadu_si128((const __m128i *)src), _mm_loadu_si128(k));
	for (int i = 1; i < nr; i++) {
		s = _mm_aesenc_si128(s, _mm_loadu_si128(k + i));
	}
	s = _mm_aesenclast_si128(s, _mm_loadu_si128(k + nr));
	_mm_storeu_si128((__m128i *)dst, s);
	return 1;
}

V_AES_AMD64_TARGET static int v_aes_amd64_decrypt_block(const uint32_t *dk, int nr, uint8_t *dst, const uint8_t *src) {
	if (nr != 10 && nr != 12 && nr != 14) {
		return 0;
	}
	const __m128i *k = (const __m128i *)dk;
	__m128i s = _mm_xor_si128(_mm_loadu_si128((const __m128i *)src), _mm_loadu_si128(k));
	for (int i = 1; i < nr; i++) {
		s = _mm_aesdec_si128(s, _mm_loadu_si128(k + i));
	}
	s = _mm_aesdeclast_si128(s, _mm_loadu_si128(k + nr));
	_mm_storeu_si128((__m128i *)dst, s);
	return 1;
}
#else
static int v_aes_amd64_available(void) {
	return 0;
}
static int v_aes_amd64_expand_key(const uint8_t *key, int key_len, uint32_t *enc, uint32_t *dec) {
	(void)key;
	(void)key_len;
	(void)enc;
	(void)dec;
	return 0;
}
static int v_aes_amd64_encrypt_block(const uint32_t *rk, int nr, uint8_t *dst, const uint8_t *src) {
	(void)rk;
	(void)nr;
	(void)dst;
	(void)src;
	return 0;
}
static int v_aes_amd64_decrypt_block(const uint32_t *dk, int nr, uint8_t *dst, const uint8_t *src) {
	(void)dk;
	(void)nr;
	(void)dst;
	(void)src;
	return 0;
}
#endif
#endif
