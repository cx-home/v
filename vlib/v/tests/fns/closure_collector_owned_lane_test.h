#ifndef V105_LANE_TEST_H
#define V105_LANE_TEST_H

// v105_lane_hold moves *src into the float lane a closure thunk hands its
// context in (d17 on arm64, xmm15 on x86-64) without the value passing through
// a general register, clears *src, spins until *go is set and answers the lane.
// While it spins the lane is the only place the value lives.
static __attribute__((noinline)) void* v105_lane_hold(void** src, volatile int* go) {
	void* out = 0;
#if defined(__x86_64__)
	__asm__ volatile(
		"movq (%[src]), %%xmm15\n\t"
		"movq $0, (%[src])\n\t"
		"1:\n\t"
		"pause\n\t"
		"cmpl $0, (%[go])\n\t"
		"je 1b\n\t"
		"movq %%xmm15, %[out]\n\t"
		: [out] "=&r"(out)
		: [src] "r"(src), [go] "r"(go)
		: "xmm15", "memory", "cc");
#elif defined(__aarch64__)
	__asm__ volatile(
		"ldr d17, [%[src]]\n\t"
		"str xzr, [%[src]]\n\t"
		"1:\n\t"
		"ldr w9, [%[go]]\n\t"
		"cbz w9, 1b\n\t"
		"fmov %[out], d17\n\t"
		: [out] "=&r"(out)
		: [src] "r"(src), [go] "r"(go)
		: "v17", "x9", "memory", "cc");
#else
	out = *src;
	while (!*go) {
	}
#endif
	return out;
}

#endif
