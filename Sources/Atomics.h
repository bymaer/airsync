// Tiny relaxed atomics shared between the UI thread and the real-time IO thread.
#include <stdint.h>
#include <string.h>

static inline int64_t as_load64(const int64_t *p) { return __atomic_load_n(p, __ATOMIC_RELAXED); }
static inline void as_store64(int64_t *p, int64_t v) { __atomic_store_n(p, v, __ATOMIC_RELAXED); }

static inline float as_loadf(const float *p) {
    uint32_t b = __atomic_load_n((const uint32_t *)p, __ATOMIC_RELAXED); float f; memcpy(&f, &b, 4); return f;
}
static inline void as_storef(float *p, float v) {
    uint32_t b; memcpy(&b, &v, 4); __atomic_store_n((uint32_t *)p, b, __ATOMIC_RELAXED);
}
static inline float as_exchangef(float *p, float v) {
    uint32_t b; memcpy(&b, &v, 4);
    uint32_t o = __atomic_exchange_n((uint32_t *)p, b, __ATOMIC_RELAXED); float f; memcpy(&f, &o, 4); return f;
}
