// Only links if the header's stdcall names match the compiler's.
#include "stack.h"

uint32_t SKRY_SYSTEM maybe(Skry_Opt_u32 count, Skry_Opt_f64 scale) {
    return (count.has ? count.value : 0) + (scale.has ? (uint32_t)scale.value : 0);
}

uint32_t SKRY_SYSTEM outcome(Skry_Result_Stack_Fail_u64 got, Stack_Fail done) {
    return (uint32_t)got.value + got.error + done;
}

uint32_t SKRY_FASTCALL quick(uint32_t a, uint8_t b, uint32_t c) { return a + b + c; }

uint32_t SKRY_VECTORCALL wide(uint32_t a, double b, uint8_t c) { return a + (uint32_t)b + c; }

uint32_t SKRY_THISCALL method(uint32_t *self, uint32_t add) { return *self + add; }

int main(void) {
    uint32_t base = 4;
    if (Stack_quick(1, 2, 4) != 7) return 3;
    if (Stack_wide(1, 2.0, 4) != 7) return 4;
    if (Stack_method(&base, 3) != 7) return 5;
    Skry_Opt_u32 count = {.value = 3, .has = true};
    Skry_Opt_f64 scale = {.value = 4.0, .has = true};
    Skry_Result_Stack_Fail_u64 got = {.value = 5, .error = 0};
    if (Stack_maybe(count, scale) != 7) return 1;
    if (Stack_outcome(got, Stack_Fail_busy) != 7) return 2;
    return 0;
}
