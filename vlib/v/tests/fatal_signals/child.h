// the C part of the child of fatal_signals_test.v: a fault of each kind, three
// calls deep, in functions the compiler must keep
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#define KEEP __attribute__((noinline, used))
static volatile int fatal_sink;

// a thread in user code that touches a fresh page every 4096 turns: a signal
// sent to it often comes on an interrupt after a soft page fault, and finds that
// fault's data abort in the saved ESR (https://github.com/cx-home/cx-private/issues/2394)
KEEP static void fatal_touch_forever(void) {
	const size_t len = (size_t)64 << 20, pg = 16384;
	volatile char *m = 0;
	size_t off = len;
	for (unsigned long i = 0;; i++) {
		if ((i & 4095) == 0) {
			if (off >= len) {
				if (m) munmap((void *)m, len);
				m = (volatile char *)mmap(0, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
				off = 0;
			}
			m[off] = 1;
			off += pg;
		}
		fatal_sink++;
	}
}

static void *fatal_toucher(void *a) {
	(void)a;
	fatal_touch_forever();
	return 0;
}

static volatile uintptr_t fatal_zero; // 0, read at run time

KEEP static void fatal_innermost(const char *how) {
	if (!strcmp(how, "segv")) *(volatile int *)8 = 1;
	if (!strcmp(how, "ill")) {
#if defined(__aarch64__)
		__asm__ volatile(".long 0");
#else
		__asm__ volatile("ud2");
#endif
	}
	if (!strcmp(how, "bus")) { // a mapped file with no byte in it
		char p[] = "/tmp/fatal_signals_XXXXXX";
		int f = mkstemp(p);
		unlink(p);
		volatile char *m = (volatile char *)mmap(0, 16384, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0);
		m[0] = 1;
	}
	if (!strcmp(how, "abrt")) abort();
	if (!strcmp(how, "fpe")) pthread_kill(pthread_self(), SIGFPE);
	if (!strcmp(how, "trap")) pthread_kill(pthread_self(), SIGTRAP);
	// sent, not made by an instruction: macOS gives these the si_code of a fault
	if (!strcmp(how, "sentsegv")) pthread_kill(pthread_self(), SIGSEGV);
	if (!strcmp(how, "sentbus")) pthread_kill(pthread_self(), SIGBUS);
	if (!strcmp(how, "sentill")) pthread_kill(pthread_self(), SIGILL);
	// made by an instruction: a read at 0, a jump to 0, a write to a read-only page
	if (!strcmp(how, "segv0")) fatal_sink += *(volatile int *)fatal_zero;
	if (!strcmp(how, "jump0")) ((void (*)(void))fatal_zero)();
#if defined(__x86_64__)
	if (!strcmp(how, "div0")) fatal_sink += 7 / (int)fatal_zero; // a divide fault
#endif
	if (!strcmp(how, "robus")) {
		volatile char *r = (volatile char *)mmap(0, 16384, PROT_READ, MAP_PRIVATE | MAP_ANON, -1, 0);
		r[0] = 1;
	}
	// sent to a thread in user code: by another thread of the program, or (ksent)
	// by the test with kill(2)
	if (!strcmp(how, "xsentsegv") || !strcmp(how, "xsentbus")) {
		pthread_t t;
		pthread_create(&t, 0, fatal_toucher, 0);
		usleep(100000 + (useconds_t)(getpid() % 50) * 1000);
		pthread_kill(t, how[5] == 's' ? SIGSEGV : SIGBUS);
		for (;;) pause();
	}
	if (!strcmp(how, "ksentsegv")) fatal_touch_forever();
	fatal_sink++;
}

KEEP static void fatal_middle(const char *how) {
	fatal_innermost(how);
	fatal_sink++;
}

static volatile int fatal_said; // 1 while a thread writes where the functions are, 2 after

static void fatal_start(const char *how) {
	// once, and before any fault: a second line would fall into the report of the first fault
	if (__sync_bool_compare_and_swap(&fatal_said, 0, 1)) {
		fprintf(stderr, "innermost %p middle %p\n", (void *)fatal_innermost, (void *)fatal_middle);
		fflush(stderr);
		__sync_synchronize();
		fatal_said = 2;
	}
	while (fatal_said != 2) usleep(100);
	fatal_middle(how);
	fatal_sink++;
}
