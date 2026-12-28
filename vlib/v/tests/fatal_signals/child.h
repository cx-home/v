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
