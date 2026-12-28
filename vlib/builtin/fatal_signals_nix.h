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
//
// With v_fatal_report_set (builtin.fatal_report_set) the same text, after a
// header the program wrote at start-up, also goes to one new file
// <dir>/<prefix>-<UTC stamp>-<pid>.crash, mode 0600; stderr names it last
// (https://github.com/cx-home/cx-private/issues/2136). open, mkdir and
// clock_gettime are async-signal-safe; the stamp is plain arithmetic.
#ifndef V_FATAL_SIGNALS
// tcc, the other systems, a freestanding build and -d use_libbacktrace keep
// v_segmentation_fault_handler of builtin.c.v, for SIGSEGV alone.
#if (defined(__APPLE__) || defined(__linux__)) && !defined(__TINYC__) && !defined(V_FATAL_OFF) && __STDC_HOSTED__ == 1
#define V_FATAL_SIGNALS 1
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <sys/stat.h>
#include <time.h>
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

// the report: set once at start-up, read by the handler
#define V_FATAL_DIR_MAX 1024
#define V_FATAL_PREFIX_MAX 64
#define V_FATAL_HEADER_MAX 4096
static char v_fatal_dir[V_FATAL_DIR_MAX];
static char v_fatal_prefix[V_FATAL_PREFIX_MAX];
static char v_fatal_header[V_FATAL_HEADER_MAX];
static char v_fatal_path[V_FATAL_DIR_MAX + V_FATAL_PREFIX_MAX + 64];
static int v_fatal_rfd = -1; // the report file while the handler writes it

static void v_fatal_copy(char *to, size_t max, const char *from) {
	size_t n = 0;
	if (from) {
		while (from[n] && n + 1 < max) {
			to[n] = from[n];
			n++;
		}
	}
	to[n] = 0;
}

// v_fatal_report_set: '' or NULL dir = no report. Not for a signal handler.
void v_fatal_report_set(const char *dir, const char *prefix, const char *header) {
	v_fatal_dir[0] = 0;
	v_fatal_copy(v_fatal_prefix, V_FATAL_PREFIX_MAX, prefix && prefix[0] ? prefix : "crash");
	v_fatal_copy(v_fatal_header, V_FATAL_HEADER_MAX, header);
	v_fatal_copy(v_fatal_dir, V_FATAL_DIR_MAX, dir);
}

static void v_fatal_write(int fd, const char *s) {
	size_t n = 0;
	while (s[n]) n++;
	while (n > 0) {
		ssize_t r = write(fd, s, n);
		if (r < 0 && errno == EINTR) continue;
		if (r <= 0) return;
		s += r;
		n -= (size_t)r;
	}
}

// to stderr, and to the report while it is open
static void v_fatal_put(const char *s) {
	v_fatal_write(2, s);
	if (v_fatal_rfd >= 0) v_fatal_write(v_fatal_rfd, s);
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

// v_fatal_fmt writes v as `width` decimal digits into p
static char *v_fatal_fmt(char *p, uint64_t v, int width) {
	for (int i = width - 1; i >= 0; i--) {
		p[i] = (char)('0' + v % 10);
		v /= 10;
	}
	return p + width;
}

// v_fatal_stamp writes now as 20261227T213204Z (UTC) into p (17 bytes with the 0)
static void v_fatal_stamp(char *p) {
	struct timespec ts = {0};
	clock_gettime(CLOCK_REALTIME, &ts);
	int64_t t = (int64_t)ts.tv_sec, d = t / 86400, s = t % 86400;
	if (s < 0) {
		s += 86400;
		d--;
	}
	// days to a civil date (Howard Hinnant's days_from_civil, inverted)
	int64_t z = d + 719468, era = (z >= 0 ? z : z - 146096) / 146097;
	int64_t doe = z - era * 146097, yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
	int64_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153;
	int64_t day = doy - (153 * mp + 2) / 5 + 1, mon = mp < 10 ? mp + 3 : mp - 9;
	int64_t year = yoe + era * 400 + (mon <= 2);
	p = v_fatal_fmt(p, (uint64_t)year, 4);
	p = v_fatal_fmt(p, (uint64_t)mon, 2);
	p = v_fatal_fmt(p, (uint64_t)day, 2);
	*p++ = 'T';
	p = v_fatal_fmt(p, (uint64_t)(s / 3600), 2);
	p = v_fatal_fmt(p, (uint64_t)(s / 60 % 60), 2);
	p = v_fatal_fmt(p, (uint64_t)(s % 60), 2);
	*p++ = 'Z';
	*p = 0;
}

// v_fatal_report_open makes the folder and the file; -1 with errno when it cannot
static int v_fatal_report_open(void) {
	char *p = v_fatal_path;
	size_t n = 0;
	while (v_fatal_dir[n]) {
		p[n] = v_fatal_dir[n];
		n++;
	}
	p[n] = 0;
	for (size_t i = 1; i <= n; i++) { // each folder of the path, as `mkdir -p`
		if (p[i] != '/' && p[i] != 0) continue;
		char c = p[i];
		p[i] = 0;
		if (mkdir(p, 0700) != 0 && errno != EEXIST) {
			p[i] = c;
			return -1;
		}
		p[i] = c;
	}
	if (n && p[n - 1] != '/') p[n++] = '/';
	for (size_t i = 0; v_fatal_prefix[i]; i++) p[n++] = v_fatal_prefix[i];
	p[n++] = '-';
	v_fatal_stamp(p + n);
	while (p[n]) n++;
	p[n++] = '-';
	char num[24];
	int k = 23;
	num[k] = 0;
	uint64_t pid = (uint64_t)getpid();
	do {
		num[--k] = (char)('0' + pid % 10);
		pid /= 10;
	} while (pid);
	for (int i = k; num[i]; i++) p[n++] = num[i];
	const char *ext = ".crash";
	for (int i = 0; ext[i]; i++) p[n++] = ext[i];
	p[n] = 0;
	return open(p, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
}

static const char *v_fatal_errno_name(int e) {
	switch (e) {
	case EACCES: return "EACCES";
	case EEXIST: return "EEXIST";
	case ENOENT: return "ENOENT";
	case ENOSPC: return "ENOSPC";
	case ENOTDIR: return "ENOTDIR";
	case EROFS: return "EROFS";
	case EMFILE: return "EMFILE";
	case ENAMETOOLONG: return "ENAMETOOLONG";
	}
	return "errno";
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
	int report_errno = 0;
	if (v_fatal_dir[0]) {
		int fd = v_fatal_report_open();
		if (fd < 0) {
			report_errno = errno ? errno : EIO;
		} else {
			char st[24];
			v_fatal_write(fd, v_fatal_header);
			v_fatal_write(fd, "ended ");
			v_fatal_stamp(st);
			v_fatal_write(fd, st);
			v_fatal_write(fd, "\n");
			v_fatal_rfd = fd;
		}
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
	if (v_fatal_rfd >= 0) backtrace_symbols_fd(a, n, v_fatal_rfd);
#else
	for (int i = 0; i < n; i++) {
		v_fatal_hex("0x", (uintptr_t)a[i]);
		v_fatal_put("\n");
	}
#endif
#endif
	if (v_fatal_rfd >= 0) {
		close(v_fatal_rfd);
		v_fatal_rfd = -1;
		v_fatal_write(2, "crash report: ");
		v_fatal_write(2, v_fatal_path);
		v_fatal_write(2, "\n");
	} else if (v_fatal_dir[0]) {
		v_fatal_write(2, "crash report: not written (");
		v_fatal_write(2, v_fatal_errno_name(report_errno));
		v_fatal_write(2, " ");
		v_fatal_num((uint64_t)report_errno, 10);
		v_fatal_write(2, ")\n");
	}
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
#if !defined(V_FATAL_SIGNALS)
// no handler of this header in this build: the report is not written
void v_fatal_report_set(const char *dir, const char *prefix, const char *header) {
	(void)dir;
	(void)prefix;
	(void)header;
}
#endif
#endif
