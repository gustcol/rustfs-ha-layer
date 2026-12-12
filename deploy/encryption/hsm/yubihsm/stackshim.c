/* LD_PRELOAD shim for the OpenBao container.
 *
 * musl gives new threads a 128 KiB stack. The YubiHSM PKCS#11 module needs more than 256 KiB in
 * C_Initialize (checked: it crashes at 128 and 256 KiB and works at 1 MiB), and the OpenBao
 * seal calls it from a Go cgo thread, so OpenBao dies with SIGSEGV. Go reads the stack size
 * back from the attribute it initialized (pthread_attr_getstacksize), so raising the default
 * here gives the thread a real 8 MiB stack and Go knows about it. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>

int pthread_attr_init(pthread_attr_t *a)
{
	static int (*real)(pthread_attr_t *);
	int r;

	if (!real)
		real = (int (*)(pthread_attr_t *))dlsym(RTLD_NEXT, "pthread_attr_init");
	r = real(a);
	if (r == 0)
		pthread_attr_setstacksize(a, 8u << 20);
	return r;
}
