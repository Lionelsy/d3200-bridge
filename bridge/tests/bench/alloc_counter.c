/*
 * Allocation counter for the bridge hot-path benchmark.
 *
 * Installs a temporary callback in libmalloc's malloc_logger slot without
 * touching CoreAudio, a debugger or any external tool. Only allocation events
 * (MALLOC_LOG_TYPE_ALLOCATE, 0x2) are counted while counting is enabled; the
 * callback itself performs no allocation. The previous callback is restored
 * on uninstall.
 *
 * Exported C interface (declared with @_silgen_name in dsp_bench.swift):
 *   int32_t bench_alloc_install(void)   returns 1 on success, 0 if unavailable
 *   void    bench_alloc_uninstall(void)
 *   void    bench_alloc_reset(void)
 *   void    bench_alloc_begin(void)
 *   void    bench_alloc_end(void)
 *   int64_t bench_alloc_count(void)
 */

#include <dlfcn.h>
#include <stdint.h>
#include <stdatomic.h>

typedef void (*bench_malloc_logger_t)(uint32_t type, uintptr_t arg1,
                                      uintptr_t arg2, uintptr_t arg3,
                                      uintptr_t result,
                                      uint32_t num_hundreds_of_ns,
                                      uintptr_t stack);

static bench_malloc_logger_t *g_slot = NULL;
static bench_malloc_logger_t g_previous = NULL;
static _Atomic int g_counting = 0;
static _Atomic int64_t g_count = 0;

static const uint32_t kAllocateEvent = 0x2;

static void bench_malloc_logger(uint32_t type, uintptr_t arg1, uintptr_t arg2,
                                uintptr_t arg3, uintptr_t result,
                                uint32_t num_hundreds_of_ns, uintptr_t stack) {
    if (atomic_load_explicit(&g_counting, memory_order_relaxed) != 0 &&
        (type & kAllocateEvent) != 0) {
        atomic_fetch_add_explicit(&g_count, 1, memory_order_relaxed);
    }
    bench_malloc_logger_t previous = g_previous;
    if (previous != NULL) {
        previous(type, arg1, arg2, arg3, result, num_hundreds_of_ns, stack);
    }
}

int32_t bench_alloc_install(void) {
    if (g_slot != NULL) {
        return 1;
    }
    void *symbol = dlsym(RTLD_DEFAULT, "malloc_logger");
    if (symbol == NULL) {
        return 0;
    }
    g_slot = (bench_malloc_logger_t *)symbol;
    g_previous = *g_slot;
    atomic_store_explicit(&g_count, 0, memory_order_relaxed);
    atomic_store_explicit(&g_counting, 0, memory_order_relaxed);
    *g_slot = bench_malloc_logger;
    return 1;
}

void bench_alloc_uninstall(void) {
    if (g_slot == NULL) {
        return;
    }
    atomic_store_explicit(&g_counting, 0, memory_order_relaxed);
    if (*g_slot == bench_malloc_logger) {
        *g_slot = g_previous;
    }
    g_slot = NULL;
    g_previous = NULL;
}

void bench_alloc_reset(void) {
    atomic_store_explicit(&g_count, 0, memory_order_relaxed);
}

void bench_alloc_begin(void) {
    atomic_store_explicit(&g_count, 0, memory_order_relaxed);
    atomic_store_explicit(&g_counting, 1, memory_order_relaxed);
}

void bench_alloc_end(void) {
    atomic_store_explicit(&g_counting, 0, memory_order_relaxed);
}

int64_t bench_alloc_count(void) {
    return atomic_load_explicit(&g_count, memory_order_relaxed);
}
