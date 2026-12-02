// cx-home/v#105 part 5: a C "library" that keeps callbacks in C memory
// (malloc'd, never scanned by the collector) and calls them later.
#include <stdlib.h>
typedef int (*v105_cb)(int);
typedef struct V105Holder {
	v105_cb cb;
	int pad;
} V105Holder;
static v105_cb* v105_registry;
static void v105_register(v105_cb f) {
	if (!v105_registry) {
		v105_registry = (v105_cb*)calloc(1, sizeof(v105_cb));
	}
	*v105_registry = f;
}
static int v105_call_registered(int x) { return (*v105_registry)(x); }
static V105Holder* v105_holder_new(void) { return (V105Holder*)calloc(1, sizeof(V105Holder)); }
static void v105_holder_set(V105Holder* h, V105Holder v) { *h = v; }
static int v105_holder_call(V105Holder* h, int x) { return h->cb(x); }
