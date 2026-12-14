#ifndef VIOLET_FRAME_ATOMICS_H
#define VIOLET_FRAME_ATOMICS_H

#include <stdint.h>

static inline uint32_t violet_atomic_load_acquire_u32(const uint32_t *ptr) {
    return __atomic_load_n((const volatile uint32_t *)ptr, __ATOMIC_ACQUIRE);
}

static inline uint32_t violet_atomic_load_relaxed_u32(const uint32_t *ptr) {
    return __atomic_load_n((const volatile uint32_t *)ptr, __ATOMIC_RELAXED);
}

static inline void violet_atomic_store_release_u32(uint32_t *ptr, uint32_t value) {
    __atomic_store_n((volatile uint32_t *)ptr, value, __ATOMIC_RELEASE);
}

static inline void violet_atomic_store_relaxed_u32(uint32_t *ptr, uint32_t value) {
    __atomic_store_n((volatile uint32_t *)ptr, value, __ATOMIC_RELAXED);
}

static inline uint64_t violet_atomic_load_acquire_u64(const uint64_t *ptr) {
    return __atomic_load_n((const volatile uint64_t *)ptr, __ATOMIC_ACQUIRE);
}

static inline uint64_t violet_atomic_load_relaxed_u64(const uint64_t *ptr) {
    return __atomic_load_n((const volatile uint64_t *)ptr, __ATOMIC_RELAXED);
}

static inline void violet_atomic_store_release_u64(uint64_t *ptr, uint64_t value) {
    __atomic_store_n((volatile uint64_t *)ptr, value, __ATOMIC_RELEASE);
}

static inline void violet_atomic_store_relaxed_u64(uint64_t *ptr, uint64_t value) {
    __atomic_store_n((volatile uint64_t *)ptr, value, __ATOMIC_RELAXED);
}

static inline void violet_atomic_fence_seq_cst(void) {
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
}

#endif
