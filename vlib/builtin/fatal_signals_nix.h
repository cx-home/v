// fatal_signals_nix.h: what a program writes when a fatal signal ends it
// (https://github.com/cx-home/cx-private/issues/2324, 2323). One line and the
// stack from the frame at fault go to stderr by write(2); then the process ends
// by the same signal, on the thread that took it, so that the system's own crash
// report names that thread too.
//
// Rules (https://github.com/cx-home/cx-private/issues/2036): the process must
// die. A fault often means a spoiled heap, so nothing here allocates or waits on
// a lock another thread holds, but for the names of the frames; these are bounded
// by a watchdog (SIGALRM). Never exit(): its teardown runs under live threads.
#ifndef V_FATAL_SIGNALS
// tcc, the other systems, a freestanding build and -d use_libbacktrace keep
// v_segmentation_fault_handler of builtin.c.v, for SIGSEGV alone.
#if (defined(__APPLE__) || defined(__linux__)) && !defined(__TINYC__) && !defined(V_FATAL_OFF) && __STDC_HOSTED__ == 1
#define V_FATAL_SIGNALS 1
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <mach-o/dyld.h>
#include <sys/ucontext.h>
#else
#include <ucontext.h>
#endif
#if !defined(V_FATAL_NO_BACKTRACE) && (defined(__APPLE__) || defined(__GLIBC__))
#include <execinfo.h>
#define V_FATAL_NAMES 1
#endif

#define V_FATAL_FRAMES 256
#define V_FATAL_WATCHDOG_SECONDS 3

static volatile uintptr_t v_fatal_owner; // the thread whose fault is written

static void v_fatal_put(const char *s) {
	size_t n = 0;
	while (s[n]) n++;
	ssize_t r = write(2, s, n);
	(void)r;
}

static void v_fatal_num(uint64_t v, unsigned base) {
	char b[24];
	int i = 23;
	b[i] = 0;
	do {
		b[--i] = "0123456789abcdef"[v % base];
		v /= base;
	} while (v);
	v_fatal_put(b + i);
}

static void v_fatal_hex(const char *name, uintptr_t v) {
	v_fatal_put(name);
	v_fatal_num(v, 16);
}

static const char *v_fatal_name(int sig) {
	switch (sig) {
	case SIGSEGV: return "segmentation fault";
	case SIGBUS: return "bus error";
	case SIGABRT: return "aborted";
	case SIGILL: return "illegal instruction";
	case SIGFPE: return "arithmetic fault";
	case SIGTRAP: return "trap";
	}
	return "fatal signal";
}

static void v_fatal_default(int sig) {
	struct sigaction sa = {0};
	sa.sa_handler = SIG_DFL;
	sigemptyset(&sa.sa_mask);
	sigaction(sig, &sa, 0);
}

// the names of the frames took too long: end the process with SIGSEGV
static void v_fatal_watchdog(int sig) {
	(void)sig;
	v_fatal_put("fatal signal handler: backtrace timed out\n");
	v_fatal_default(SIGSEGV);
	kill(getpid(), SIGSEGV);
}

// v_fatal_regs reads pc, link register (0 where there is none), frame and stack pointer
static void v_fatal_regs(void *ctx, uintptr_t *pc, uintptr_t *lr, uintptr_t *fp, uintptr_t *sp) {
	*pc = *lr = *fp = *sp = 0;
	if (!ctx) return;
	ucontext_t *uc = (ucontext_t *)ctx;
	(void)uc;
#if defined(__APPLE__) && defined(__aarch64__)
	*pc = (uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
	*lr = (uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss);
	*fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(uc->uc_mcontext->__ss);
	*sp = (uintptr_t)__darwin_arm_thread_state64_get_sp(uc->uc_mcontext->__ss);
#elif defined(__APPLE__) && defined(__x86_64__)
	*pc = (uintptr_t)uc->uc_mcontext->__ss.__rip;
	*fp = (uintptr_t)uc->uc_mcontext->__ss.__rbp;
	*sp = (uintptr_t)uc->uc_mcontext->__ss.__rsp;
#elif defined(__linux__) && defined(__aarch64__)
	*pc = (uintptr_t)uc->uc_mcontext.pc;
	*lr = (uintptr_t)uc->uc_mcontext.regs[30];
	*fp = (uintptr_t)uc->uc_mcontext.regs[29];
	*sp = (uintptr_t)uc->uc_mcontext.sp;
#elif defined(__linux__) && defined(__x86_64__)
	*pc = (uintptr_t)uc->uc_mcontext.gregs[REG_RIP];
	*fp = (uintptr_t)uc->uc_mcontext.gregs[REG_RBP];
	*sp = (uintptr_t)uc->uc_mcontext.gregs[REG_RSP];
#endif
}

// v_fatal_stack fills `a` with the frames, the one at fault first
static int v_fatal_stack(void **a, int max, uintptr_t pc, uintptr_t fp, uintptr_t sp) {
	int n = 0;
#if defined(__APPLE__)
	// the chain of frame pointers, inside this thread's stack only
	uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
	a[n++] = (void *)pc;
	while (n < max && fp >= sp && fp % sizeof(void *) == 0 && fp + 2 * sizeof(void *) <= top) {
		uintptr_t *f = (uintptr_t *)fp;
		if (!f[1]) break;
		a[n++] = (void *)f[1];
		if (f[0] <= fp) break;
		fp = f[0];
	}
#elif defined(V_FATAL_NAMES)
	(void)fp;
	(void)sp;
	n = backtrace(a, max);
	for (int i = 0; i < n; i++) {
		if ((uintptr_t)a[i] == pc) { // the frames above are those of the handler
			for (int k = i; k < n; k++) a[k - i] = a[k];
			return n - i;
		}
	}
#else
	(void)fp;
	(void)sp;
	if (max > 0) a[n++] = (void *)pc;
#endif
	return n;
}

static void v_fatal_handler(int sig, siginfo_t *si, void *ctx) {
	uintptr_t me = (uintptr_t)pthread_self();
	uintptr_t was = __sync_val_compare_and_swap(&v_fatal_owner, (uintptr_t)0, me);
	if (was == me) { // a fault while the first one is written
		v_fatal_default(sig);
		pthread_kill(pthread_self(), sig);
		return;
	}
	if (was) { // another thread is at it, and ends the process
		for (;;) pause();
	}
	v_fatal_put("signal ");
	v_fatal_num((uint64_t)sig, 10);
	v_fatal_put(": ");
	v_fatal_put(v_fatal_name(sig));
	v_fatal_put("\n");
	struct sigaction wd = {0};
	wd.sa_handler = v_fatal_watchdog;
	sigemptyset(&wd.sa_mask);
	sigaction(SIGALRM, &wd, 0);
	sigset_t al;
	sigemptyset(&al);
	sigaddset(&al, SIGALRM);
	pthread_sigmask(SIG_UNBLOCK, &al, 0);
	alarm(V_FATAL_WATCHDOG_SECONDS);
	uintptr_t pc, lr, fp, sp;
	v_fatal_regs(ctx, &pc, &lr, &fp, &sp);
	int code = si ? si->si_code : 0;
	// made by the kernel for an instruction of this thread, not sent by a call
	int made = code > 0 && code < 0x10000;
	v_fatal_hex("at pc 0x", pc);
	if (lr) v_fatal_hex(" lr 0x", lr);
	if (made && si) v_fatal_hex(" address 0x", (uintptr_t)si->si_addr);
	if (!made && si && si->si_pid) {
		v_fatal_put(" sent by pid ");
		v_fatal_num((uint64_t)si->si_pid, 10);
	}
#if defined(__APPLE__)
	uint64_t tid = 0;
	pthread_threadid_np(0, &tid);
	v_fatal_put(" thread ");
	v_fatal_num(tid, 10);
	v_fatal_hex(" image 0x", (uintptr_t)_dyld_get_image_header(0));
#endif
	v_fatal_put("\n");
#if defined(V_FATAL_HANG_TEST)
	for (;;) pause();
#endif
#if !defined(V_FATAL_NO_BACKTRACE)
	void *a[V_FATAL_FRAMES];
	int n = v_fatal_stack(a, V_FATAL_FRAMES, pc, fp, sp);
#if defined(V_FATAL_NAMES)
	backtrace_symbols_fd(a, n, 2);
#else
	for (int i = 0; i < n; i++) {
		v_fatal_hex("0x", (uintptr_t)a[i]);
		v_fatal_put("\n");
	}
#endif
#endif
	v_fatal_default(sig);
	// A fault made by an instruction comes again when the handler returns, on
	// this thread and with its address. All else is sent to this thread, where it
	// waits until the return (after a trap the program would go on). The alarm
	// stays set: it ends the process if neither does.
	if (!made || sig == SIGTRAP) pthread_kill(pthread_self(), sig);
}

__attribute__((unused)) static void v_fatal_signals_install(void) {
	static const int sigs[] = {SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP};
	for (unsigned i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
		struct sigaction sa = {0};
		sa.sa_sigaction = v_fatal_handler;
		sa.sa_flags = SA_SIGINFO;
		sigemptyset(&sa.sa_mask);
		sigaction(sigs[i], &sa, 0);
	}
}
#endif
#endif
