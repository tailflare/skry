// Compiles the generated header and tries each kind of type.

#include "types.hpp"

static_assert(Example::Flags_busy.bits == 0x101B, "a bitfield's constant is its number");
static_assert(Example::Flags_enabled.on(), "an alias is its bit");
static_assert(Example::Flags_top.bits == 0xF000, "a mask is its number");
static_assert((Example::Flags_top | Example::Flags_enabled).bits == 0xF001, "bits join");

int example_use() {
    Example::Flags flags{};
    flags.set_level(5);
    flags.set_job(Example::Job::b);
    Example::Tagged tagged = Example::Tagged::of_float(1.0);
    if (Example::Tagged::of_none().tag != Example::Kind::none || *Example::Tagged::of_int(3).as_int() != 3) return 100;
    Example::Builtins builtins{};
    builtins.got = Skry::Result<Example::Fail, uint64_t>::fail(Example::Fail::busy);
    builtins.hp = Skry::some(3u);
    static const uint32_t three[] = { 1, 2, 3 };
    builtins.items = three;
    Example::Text text{ "hi", 0 };
    text.s = text.s.len == 2 ? "abc" : nullptr;
    Example::Window window = Example::none;
    Example::UsesGenerics generics{};
    generics.ring.items[7] = 1;
    uint32_t sum = 0;
    for (uint32_t x : builtins.items) sum += x;
    return flags.level() + int(flags.job()) + int(*tagged.as_float()) + (tagged.as_int() != nullptr) + int(builtins.got.error) + int(Example::count) + int(Example::primes.len) + int(Example::shelf.books.ptr[1].pages) + int(sum) + int(*builtins.hp) +
           int(text.s.len) + int(window) + int(Example::origin.y) + int(Example::IID_Example.data4[7]) + int(Example::greeting.view().size()) + generics.ring.items[7] + int(*Example::picked.as_int()) + (Example::unset.tag == Example::Kind::none);
}
