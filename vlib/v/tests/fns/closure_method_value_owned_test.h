// cx-home/v#106 W: a C "library" that keeps one callback in C memory (calloc'd,
// never scanned by the collector) and calls it later; and the closure
// runtime's live map entry count (one entry per slot in use).
#include <stdlib.h>
typedef int (*v106_cb)(int);
static v106_cb* v106_registry;
static void v106_register(v106_cb f) {
	if (!v106_registry) {
		v106_registry = (v106_cb*)calloc(1, sizeof(v106_cb));
	}
	*v106_registry = f;
}
static int v106_call_registered(int x) { return (*v106_registry)(x); }
#define V106_LIVE_LEN(c) ((int)(((builtin__closure__Closure*)(c))->live.len))
