// AES on the ARMv8 cryptography extension (AESE, AESD, AESMC, AESIMC): the key
// schedule (SubWord by AESE on a zero key, no table) and one-block encrypt and
// decrypt, byte-identical to block_generic (https://github.com/cx-home/cx-platform-store/issues/135).
// Apple silicon: compiled in by __ARM_FEATURE_AES. Linux arm64: gcc and clang do
// not turn the extension on by default, so the functions carry a target
// attribute and run only when getauxval(AT_HWCAP) has HWCAP_AES. Everywhere
// else (x86, tcc, an arm64 without the extension) every function answers 0 and
// the caller runs the generic code. No lookup tables: the instructions are
// constant-time (upstream removed the tables for cache timing, 383812bfbf).
//
// Round keys are kept in the byte order the instructions read: rk[i] is the
// 16 bytes of round key i. The decryption schedule is the equivalent inverse
// cipher's: dk[0] = rk[nr], dk[i] = InvMixColumns(rk[nr - i]), dk[nr] = rk[0].
// The rounds are inline assembly, not intrinsics, so the test build (C
// without optimisation) runs the same instructions as -prod.
#ifndef V_AES_BLOCK_ARM64_H
#define V_AES_BLOCK_ARM64_H
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#if defined(__aarch64__) && !defined(__TINYC__) && (defined(__clang__) || defined(__GNUC__)) \
	&& defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ \
	&& (defined(__ARM_FEATURE_AES) || defined(__linux__))
#define V_AES_ARM64 1
#if defined(__ARM_FEATURE_AES)
#define V_AES_ARM64_TARGET
static int v_aes_arm64_available(void) {
	return 1;
}
#else
#include <sys/auxv.h>
#ifndef HWCAP_AES
#define HWCAP_AES (1 << 3)
#endif
#if defined(__clang__)
#define V_AES_ARM64_TARGET __attribute__((target("aes")))
#else
#define V_AES_ARM64_TARGET __attribute__((target("+aes")))
#endif
static int v_aes_arm64_available(void) {
	static int have = -1;
	if (have < 0) {
		have = (getauxval(AT_HWCAP) & HWCAP_AES) ? 1 : 0;
	}
	return have;
}
#endif

// SubWord(w) for the four bytes of w in memory order: AESE on a zero key is
// SubBytes then ShiftRows; with w in every column ShiftRows changes nothing.
V_AES_ARM64_TARGET static uint32_t v_aes_arm64_subword(uint32_t w) {
	uint32_t r;
	__asm__(
		"dup v0.4s, %w[w]\n"
		"movi v1.16b, #0\n"
		"aese v0.16b, v1.16b\n"
		"umov %w[r], v0.s[0]\n"
		: [r] "=r"(r)
		: [w] "r"(w)
		: "v0", "v1");
	return r;
}

V_AES_ARM64_TARGET static void v_aes_arm64_imc(uint8_t *dst, const uint8_t *src) {
	__asm__ volatile(
		"ld1 {v0.16b}, [%[s]]\n"
		"aesimc v0.16b, v0.16b\n"
		"st1 {v0.16b}, [%[d]]\n"
		:
		: [d] "r"(dst), [s] "r"(src)
		: "v0", "memory");
}

// v_aes_arm64_expand_key fills enc and dec with 4 * (nr + 1) words each
// (nr = 10, 12, 14 for a 16-, 24-, 32-byte key) as 16-byte round keys; answers 0
// (and writes nothing) where the extension is absent.
V_AES_ARM64_TARGET static int v_aes_arm64_expand_key(const uint8_t *key, int key_len, uint32_t *enc,
	uint32_t *dec) {
	if (!v_aes_arm64_available() || (key_len != 16 && key_len != 24 && key_len != 32)) {
		return 0;
	}
	int nk = key_len / 4;
	int nr = nk + 6;
	int n = 4 * (nr + 1);
	uint32_t rcon = 1;
	memcpy(enc, key, (size_t)key_len);
	for (int i = nk; i < n; i++) {
		uint32_t t = enc[i - 1];
		if (i % nk == 0) {
			// RotWord on memory order is a rotate right by 8 of the little-endian word.
			t = v_aes_arm64_subword((t >> 8) | (t << 24)) ^ rcon;
			rcon = (rcon << 1) ^ (((rcon >> 7) & 1) * 0x11b);
		} else if (nk > 6 && i % nk == 4) {
			t = v_aes_arm64_subword(t);
		}
		enc[i] = enc[i - nk] ^ t;
	}
	memcpy(dec, enc + 4 * nr, 16);
	for (int i = 1; i < nr; i++) {
		v_aes_arm64_imc((uint8_t *)(dec + 4 * i), (const uint8_t *)(enc + 4 * (nr - i)));
	}
	memcpy(dec + 4 * nr, enc, 16);
	return 1;
}

// v_aes_arm64_encrypt_block encrypts the 16 bytes at src into dst (they may be
// the same) with nr (10, 12, 14) rounds of the schedule rk. All round keys are
// loaded before the rounds: the last 11 into v20-v30, the 2 or 4 leading ones of
// AES-192 / AES-256 into v1-v2 first.
V_AES_ARM64_TARGET static int v_aes_arm64_encrypt_block(const uint32_t *rk, int nr, uint8_t *dst,
	const uint8_t *src) {
	const uint32_t *k = rk;
	__asm__ volatile(
		"ld1 {v0.16b}, [%[s]]\n"
		"cmp %w[nr], #10\n"
		"b.eq 2f\n"
		"cmp %w[nr], #12\n"
		"b.eq 1f\n"
		"ld1 {v1.16b, v2.16b}, [%[k]], #32\n"
		"aese v0.16b, v1.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v2.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"1:\n"
		"ld1 {v1.16b, v2.16b}, [%[k]], #32\n"
		"aese v0.16b, v1.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v2.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"2:\n"
		"ld1 {v20.16b, v21.16b, v22.16b, v23.16b}, [%[k]], #64\n"
		"ld1 {v24.16b, v25.16b, v26.16b, v27.16b}, [%[k]], #64\n"
		"ld1 {v28.16b, v29.16b, v30.16b}, [%[k]]\n"
		"aese v0.16b, v20.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v21.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v22.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v23.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v24.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v25.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v26.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v27.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v28.16b\n"
		"aesmc v0.16b, v0.16b\n"
		"aese v0.16b, v29.16b\n"
		"eor v0.16b, v0.16b, v30.16b\n"
		"st1 {v0.16b}, [%[d]]\n"
		: [k] "+r"(k)
		: [s] "r"(src), [d] "r"(dst), [nr] "r"(nr)
		: "v0", "v1", "v2", "v20", "v21", "v22", "v23", "v24", "v25", "v26", "v27", "v28", "v29",
		  "v30", "memory", "cc");
	return 1;
}

// v_aes_arm64_decrypt_block decrypts the 16 bytes at src into dst (they may be
// the same) with the equivalent-inverse schedule dk, loaded as encrypt's.
V_AES_ARM64_TARGET static int v_aes_arm64_decrypt_block(const uint32_t *dk, int nr, uint8_t *dst,
	const uint8_t *src) {
	const uint32_t *k = dk;
	__asm__ volatile(
		"ld1 {v0.16b}, [%[s]]\n"
		"cmp %w[nr], #10\n"
		"b.eq 2f\n"
		"cmp %w[nr], #12\n"
		"b.eq 1f\n"
		"ld1 {v1.16b, v2.16b}, [%[k]], #32\n"
		"aesd v0.16b, v1.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v2.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"1:\n"
		"ld1 {v1.16b, v2.16b}, [%[k]], #32\n"
		"aesd v0.16b, v1.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v2.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"2:\n"
		"ld1 {v20.16b, v21.16b, v22.16b, v23.16b}, [%[k]], #64\n"
		"ld1 {v24.16b, v25.16b, v26.16b, v27.16b}, [%[k]], #64\n"
		"ld1 {v28.16b, v29.16b, v30.16b}, [%[k]]\n"
		"aesd v0.16b, v20.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v21.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v22.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v23.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v24.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v25.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v26.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v27.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v28.16b\n"
		"aesimc v0.16b, v0.16b\n"
		"aesd v0.16b, v29.16b\n"
		"eor v0.16b, v0.16b, v30.16b\n"
		"st1 {v0.16b}, [%[d]]\n"
		: [k] "+r"(k)
		: [s] "r"(src), [d] "r"(dst), [nr] "r"(nr)
		: "v0", "v1", "v2", "v20", "v21", "v22", "v23", "v24", "v25", "v26", "v27", "v28", "v29",
		  "v30", "memory", "cc");
	return 1;
}
#else
static int v_aes_arm64_available(void) {
	return 0;
}
static int v_aes_arm64_expand_key(const uint8_t *key, int key_len, uint32_t *enc, uint32_t *dec) {
	(void)key;
	(void)key_len;
	(void)enc;
	(void)dec;
	return 0;
}
static int v_aes_arm64_encrypt_block(const uint32_t *rk, int nr, uint8_t *dst, const uint8_t *src) {
	(void)rk;
	(void)nr;
	(void)dst;
	(void)src;
	return 0;
}
static int v_aes_arm64_decrypt_block(const uint32_t *dk, int nr, uint8_t *dst, const uint8_t *src) {
	(void)dk;
	(void)nr;
	(void)dst;
	(void)src;
	return 0;
}
#endif
#endif
