#ifndef MUTX_SHARED_H
#define MUTX_SHARED_H

#include <stdint.h>
#include <sys/types.h>

// What the shared disk index needs from C. Swift's own atomics need macOS 15 and the map is read with a seqlock
// from macOS 14; shm_open is variadic, which Swift can't call. Static inline, so each atomic is one instruction.

static inline uint64_t mutx_load_acquire(const uint64_t *address) {
    return __atomic_load_n(address, __ATOMIC_ACQUIRE);
}

static inline uint64_t mutx_load_relaxed(const uint64_t *address) {
    return __atomic_load_n(address, __ATOMIC_RELAXED);
}

static inline void mutx_store_release(uint64_t *address, uint64_t value) {
    __atomic_store_n(address, value, __ATOMIC_RELEASE);
}

static inline void mutx_store_relaxed(uint64_t *address, uint64_t value) {
    __atomic_store_n(address, value, __ATOMIC_RELAXED);
}

static inline void mutx_fence_acquire(void) { __atomic_thread_fence(__ATOMIC_ACQUIRE); }

static inline void mutx_fence_release(void) { __atomic_thread_fence(__ATOMIC_RELEASE); }

/// shm_open with an explicit mode. Returns -1 and sets errno on failure.
int mutx_shm_open(const char *name, int flags, mode_t mode);

#endif
