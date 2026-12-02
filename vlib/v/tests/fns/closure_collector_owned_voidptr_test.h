// cx-home/v#105 R2: a C "library" that keeps an untyped (void *) callback in
// calloc'd memory, which the collector never scans, and calls it later.
#include <stdlib.h>
typedef int (*v105p_cb)(int);
static void** v105p_cell;
static void v105p_keep(void* f) {
	if (!v105p_cell) {
		v105p_cell = (void**)calloc(1, sizeof(void*));
	}
	*v105p_cell = f;
}
static int v105p_call(int x) { return ((v105p_cb)(*v105p_cell))(x); }
