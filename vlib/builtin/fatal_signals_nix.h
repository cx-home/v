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
//
// This header holds the declarations alone, and goes into every C unit of a
// build; the definitions are in fatal_signals_nix.c, compiled into one unit
// only (a -usecache build links one object per module: a definition here
// would be linked twice, and a static one would give the setter and the
// handler two different states).
#ifndef V_FATAL_SIGNALS_H
#define V_FATAL_SIGNALS_H 1
// tcc, the other systems, a freestanding build and -d use_libbacktrace keep
// v_segmentation_fault_handler of builtin.c.v, for SIGSEGV alone.
#if (defined(__APPLE__) || defined(__linux__)) && !defined(__TINYC__) && !defined(V_FATAL_OFF) && __STDC_HOSTED__ == 1
#define V_FATAL_SIGNALS 1
// main() calls it first (cgen.v); one definition, in builtin's unit
void v_fatal_signals_install(void);
#endif
// v_fatal_report_set: '' or NULL dir = no report. Not for a signal handler.
void v_fatal_report_set(const char *dir, const char *prefix, const char *header);
#endif
