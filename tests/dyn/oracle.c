// Functions Zig can't define itself or calls differently, with C callers for them.
#include <stdarg.h>
#include "dyn.h"

double dyn_sum(uint32_t n, ...) {
    va_list ap;
    va_start(ap, n);
    double total = 0;
    for (uint32_t i = 0; i < n; i++) {
        total += va_arg(ap, int32_t);
        total += va_arg(ap, double);
    }
    va_end(ap);
    return total;
}

static uint64_t SKRY_SYSTEM dyn_system(uint32_t a, Dyn_Pair p) { return a + (uint64_t)p.a + (uint64_t)p.b; }

static uint32_t SKRY_THISCALL dyn_thiscall(uint32_t *self, uint32_t add, Dyn_Pair p) { return *self + add + (uint32_t)p.a; }

typedef uint64_t(SKRY_SYSTEM *SystemFn)(uint32_t, Dyn_Pair);
typedef uint32_t(SKRY_THISCALL *ThiscallFn)(uint32_t *, uint32_t, Dyn_Pair);

void *dyn_system_at = (void *)dyn_system;
void *dyn_thiscall_at = (void *)dyn_thiscall;

uint64_t dyn_call_system(void *f) {
    Dyn_Pair p = {.a = 4, .b = 5};
    return ((SystemFn)f)(3, p);
}

uint32_t dyn_call_thiscall(void *f, uint32_t *self) {
    Dyn_Pair p = {.a = 100, .b = 0};
    return ((ThiscallFn)f)(self, 1, p);
}
