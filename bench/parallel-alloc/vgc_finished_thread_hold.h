// vgc_finished_thread_hold.h — the exit-path holder for vgc_finished_thread_roots_test.v
// (https://github.com/cx-home/cx-platform-store/issues/99). The key is created by a C constructor,
// before the V runtime creates its own exit key (vgc_install_thread_exit), so on the
// platforms that run key destructors in key order its destructor runs first, while the
// exiting thread is still registered with the collector. The destructor keeps the value it
// was armed with in a volatile stack slot — the stale word an exit path leaves over the dead
// frames of the thread's work — reports whether the thread was still registered, and spins
// until released.
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>

extern size_t builtin__vgc_my_stack_base(void);

static pthread_key_t vgc_fth_key;
static volatile int32_t vgc_fth_key_ok = 0;
static volatile int32_t vgc_fth_in_exit = 0; // 1 = in the destructor, registered; 2 = unregistered
static volatile int32_t vgc_fth_release = 0;

static void vgc_fth_dtor(void* p) {
	void* volatile hold = p;
	__atomic_store_n(&vgc_fth_in_exit, builtin__vgc_my_stack_base() != 0 ? 1 : 2, __ATOMIC_SEQ_CST);
	while (__atomic_load_n(&vgc_fth_release, __ATOMIC_SEQ_CST) == 0) {
	}
	hold = 0;
	(void)hold;
}

__attribute__((constructor)) static void vgc_fth_ctor(void) {
	vgc_fth_key_ok = pthread_key_create(&vgc_fth_key, vgc_fth_dtor) == 0;
}

static void vgc_fth_arm(void* p) {
	pthread_setspecific(vgc_fth_key, p);
}

static int32_t vgc_fth_state(void) {
	return __atomic_load_n(&vgc_fth_in_exit, __ATOMIC_SEQ_CST);
}

static void vgc_fth_reset(void) {
	__atomic_store_n(&vgc_fth_in_exit, 0, __ATOMIC_SEQ_CST);
	__atomic_store_n(&vgc_fth_release, 0, __ATOMIC_SEQ_CST);
}

static void vgc_fth_let_go(void) {
	__atomic_store_n(&vgc_fth_release, 1, __ATOMIC_SEQ_CST);
}
