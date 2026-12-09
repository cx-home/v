// SHA-256 block step on the x86 SHA extensions (SHA-NI: SHA256RNDS2, SHA256MSG1, SHA256MSG2),
// chosen at run time: the step is compiled with a target attribute where the compiler is clang or
// gcc on x86-64, and runs only when CPUID leaf 7 reports SHA (and leaf 1 SSSE3 + SSE4.1). Intel
// from Ice Lake / Goldmont, every AMD Zen. Everywhere else the function answers 0 and the caller
// runs block_generic. The digest is byte-identical to block_generic's (sha256block_x86_test.v).
#ifndef V_SHA256_BLOCK_X86_H
#define V_SHA256_BLOCK_X86_H
#include <stdint.h>
#include <stddef.h>
#if defined(__x86_64__) && (defined(__clang__) || defined(__GNUC__)) && !defined(__TINYC__)
#include <cpuid.h>
#include <immintrin.h>
static const uint32_t v_sha256_x86_k[64] __attribute__((aligned(16))) = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};
// -1 = not probed yet, 0 = no SHA-NI, 1 = SHA-NI. A race between two first callers writes the
// same answer twice.
static volatile int v_sha256_x86_has_sha = -1;

static int v_sha256_x86_probe(void) {
	unsigned int a = 0, b = 0, c = 0, d = 0;
	if (!__get_cpuid(1, &a, &b, &c, &d)) {
		return 0;
	}
	int ssse3 = (c >> 9) & 1;
	int sse41 = (c >> 19) & 1;
	if (__get_cpuid_max(0, 0) < 7) {
		return 0;
	}
	__cpuid_count(7, 0, a, b, c, d);
	int sha = (b >> 29) & 1;
	return ssse3 && sse41 && sha;
}

// One four-round group: W + K for rounds 4g..4g+3 into the two SHA256RNDS2 halves.
#define V_SHA256_X86_ROUNDS(w, g)                                                              \
	do {                                                                                       \
		__m128i wk_ = _mm_add_epi32((w), _mm_load_si128((const __m128i *)&v_sha256_x86_k[4 * (g)])); \
		s1 = _mm_sha256rnds2_epu32(s1, s0, wk_);                                               \
		wk_ = _mm_shuffle_epi32(wk_, 0x0E);                                                    \
		s0 = _mm_sha256rnds2_epu32(s0, s1, wk_);                                               \
	} while (0)
// The next four message words from the four before: m0 = W[t-16..t-13] (overwritten),
// m1 = W[t-12..t-9], m2 = W[t-8..t-5], m3 = W[t-4..t-1].
#define V_SHA256_X86_SCHED(m0, m1, m2, m3)                                                     \
	do {                                                                                       \
		m0 = _mm_sha256msg1_epu32(m0, m1);                                                     \
		m0 = _mm_add_epi32(m0, _mm_alignr_epi8(m3, m2, 4));                                    \
		m0 = _mm_sha256msg2_epu32(m0, m3);                                                     \
	} while (0)

__attribute__((target("sha,sse4.1,ssse3"))) static void v_sha256_x86_blocks(uint32_t *state,
		const uint8_t *data, size_t nblocks) {
	const __m128i mask = _mm_set_epi64x(0x0c0d0e0f08090a0bULL, 0x0405060700010203ULL);
	// state h0..h7 -> s0 = ABEF, s1 = CDGH (the lane order SHA256RNDS2 reads)
	__m128i t = _mm_loadu_si128((const __m128i *)&state[0]);
	__m128i s1 = _mm_loadu_si128((const __m128i *)&state[4]);
	t = _mm_shuffle_epi32(t, 0xB1);
	s1 = _mm_shuffle_epi32(s1, 0x1B);
	__m128i s0 = _mm_alignr_epi8(t, s1, 8);
	s1 = _mm_blend_epi16(s1, t, 0xF0);
	while (nblocks > 0) {
		__m128i abef = s0;
		__m128i cdgh = s1;
		__m128i m0 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(data + 0)), mask);
		__m128i m1 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(data + 16)), mask);
		__m128i m2 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(data + 32)), mask);
		__m128i m3 = _mm_shuffle_epi8(_mm_loadu_si128((const __m128i *)(data + 48)), mask);
		V_SHA256_X86_ROUNDS(m0, 0);
		V_SHA256_X86_ROUNDS(m1, 1);
		V_SHA256_X86_ROUNDS(m2, 2);
		V_SHA256_X86_ROUNDS(m3, 3);
		V_SHA256_X86_SCHED(m0, m1, m2, m3); V_SHA256_X86_ROUNDS(m0, 4);
		V_SHA256_X86_SCHED(m1, m2, m3, m0); V_SHA256_X86_ROUNDS(m1, 5);
		V_SHA256_X86_SCHED(m2, m3, m0, m1); V_SHA256_X86_ROUNDS(m2, 6);
		V_SHA256_X86_SCHED(m3, m0, m1, m2); V_SHA256_X86_ROUNDS(m3, 7);
		V_SHA256_X86_SCHED(m0, m1, m2, m3); V_SHA256_X86_ROUNDS(m0, 8);
		V_SHA256_X86_SCHED(m1, m2, m3, m0); V_SHA256_X86_ROUNDS(m1, 9);
		V_SHA256_X86_SCHED(m2, m3, m0, m1); V_SHA256_X86_ROUNDS(m2, 10);
		V_SHA256_X86_SCHED(m3, m0, m1, m2); V_SHA256_X86_ROUNDS(m3, 11);
		V_SHA256_X86_SCHED(m0, m1, m2, m3); V_SHA256_X86_ROUNDS(m0, 12);
		V_SHA256_X86_SCHED(m1, m2, m3, m0); V_SHA256_X86_ROUNDS(m1, 13);
		V_SHA256_X86_SCHED(m2, m3, m0, m1); V_SHA256_X86_ROUNDS(m2, 14);
		V_SHA256_X86_SCHED(m3, m0, m1, m2); V_SHA256_X86_ROUNDS(m3, 15);
		s0 = _mm_add_epi32(s0, abef);
		s1 = _mm_add_epi32(s1, cdgh);
		data += 64;
		nblocks--;
	}
	// ABEF / CDGH -> h0..h7
	t = _mm_shuffle_epi32(s0, 0x1B);
	s1 = _mm_shuffle_epi32(s1, 0xB1);
	s0 = _mm_blend_epi16(t, s1, 0xF0);
	s1 = _mm_alignr_epi8(s1, t, 8);
	_mm_storeu_si128((__m128i *)&state[0], s0);
	_mm_storeu_si128((__m128i *)&state[4], s1);
}
#undef V_SHA256_X86_ROUNDS
#undef V_SHA256_X86_SCHED

// 1 when block() takes the SHA-NI step on this CPU (sha256block_x86_test.v).
static int v_sha256_x86_available(void) {
	if (v_sha256_x86_has_sha < 0) {
		v_sha256_x86_has_sha = v_sha256_x86_probe();
	}
	return v_sha256_x86_has_sha;
}

static int v_sha256_block_x86(uint32_t *state, const uint8_t *data, size_t nblocks) {
	int has = v_sha256_x86_has_sha;
	if (has < 0) {
		has = v_sha256_x86_probe();
		v_sha256_x86_has_sha = has;
	}
	if (!has) {
		return 0;
	}
	if (nblocks > 0) {
		v_sha256_x86_blocks(state, data, nblocks);
	}
	return 1;
}
#else
static int v_sha256_block_x86(uint32_t *state, const uint8_t *data, size_t nblocks) {
	(void)state;
	(void)data;
	(void)nblocks;
	return 0;
}
static int v_sha256_x86_available(void) {
	return 0;
}
#endif
#endif
