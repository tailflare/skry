// Compiles the generated header and tries each kind of type.

#include "types.hpp"

static_assert(Example::Flags_busy.bits == 0x101B, "a bitfield's constant is its number");
static_assert(Example::Flags_enabled.on(), "an alias is its bit");
static_assert(Example::Flags_top.bits == 0xF000, "a mask is its number");
static_assert((Example::Flags_top | Example::Flags_enabled).bits == 0xF001, "bits join");

// A big-endian struct's values are as usual, its bytes in a file's order
static_assert(Example::Header{}.magic.get() == 0x01020304 && Example::Header{}.magic.swapped == 0x04030201);
static_assert(Example::Header{}.order.get() == Example::Order::first && Example::Header{}.flags.get().last() && Example::Header{}.scale.get() == 1.5f);
static_assert(Example::Header{}.sizes[1].get() == -2);
static_assert(Example::header.magic.get() == 5 && Example::header.order.get() == Example::Order::second && Example::header.wide.get() == 7);

// A 16-bit float's bits
static_assert(Example::half.bits == 0xBE00 && Example::Halves{}.color[2].bits == 0x7BFF && Example::Halves{}.big.get().bits == 0x3E00);

int example_use() {
    if (Example::half != -1.5f || Skry::Half::of(65520).bits != 0x7C00) return 102;
    Example::Half half{};
    half.big.set(3);
    if (half.big.swapped != 3u << 24 || half.little != 0) return 101;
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
