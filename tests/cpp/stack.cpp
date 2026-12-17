// Only links if the header's stdcall names match the compiler's.

#include "stack.hpp"

extern "C" uint32_t SKRY_SYSTEM maybe(Skry::Optional<uint32_t> count, Skry::Optional<double> scale) {
    return (count ? *count : 0) + (scale ? uint32_t(*scale) : 0);
}

extern "C" uint32_t SKRY_SYSTEM outcome(Skry::Result<Stack::Fail, uint64_t> got, Stack::Fail done) {
    return uint32_t(got.value) + uint32_t(got.error) + uint32_t(done);
}

extern "C" uint32_t SKRY_FASTCALL quick(uint32_t a, uint8_t b, uint32_t c) { return a + b + c; }

extern "C" uint32_t SKRY_VECTORCALL wide(uint32_t a, double b, uint8_t c) { return a + uint32_t(b) + c; }

extern "C" uint32_t SKRY_THISCALL method(uint32_t *self, uint32_t add) { return *self + add; }

int main() {
    uint32_t base = 4;
    if (Stack::quick(1, 2, 4) != 7) return 3;
    if (Stack::wide(1, 2.0, 4) != 7) return 4;
    if (Stack::method(&base, 3) != 7) return 5;
    if (Stack::maybe(Skry::some(3u), Skry::some(4.0)) != 7) return 1;
    if (Stack::outcome(Skry::Result<Stack::Fail, uint64_t>::of(5), Stack::Fail::busy) != 7) return 2;
    return 0;
}
