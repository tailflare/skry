// Calls everything in calls.skry through the generated header. Only compiles outside Windows.

#include <cstring>

#include "calls.hpp"
#include "check.hpp"
#ifdef CALLS_LOADED
#  include "missing.hpp"
#endif

// MSVC's methods return structs through a pointer after `this`, so other compilers have to say so
#if defined(_WIN32) && !defined(_MSC_VER)
#  define RESULT_AFTER_THIS 1
#endif

struct Counter final : Calls::ICounter {
    uint32_t refs = 1, sum = 0;

    int32_t SKRY_SYSTEM QueryInterface(const Skry::Guid *iid, uint8_t **out) override {
        if (std::memcmp(iid, &Calls::ICounter::IID, sizeof *iid) && std::memcmp(iid, &Calls::IUnknown::IID, sizeof *iid)) {
            *out = nullptr;
            return int32_t(0x80004002u);
        }
        refs++;
        *out = reinterpret_cast<uint8_t *>(this);
        return 0;
    }
    uint32_t SKRY_SYSTEM AddRef() override { return ++refs; }
    uint32_t SKRY_SYSTEM Release() override { return --refs; }
    uint32_t SKRY_SYSTEM add(uint32_t n) override { return sum += n; }
    uint32_t SKRY_SYSTEM total() override { return sum; }
#ifdef RESULT_AFTER_THIS
    Calls::Span *SKRY_SYSTEM range(Calls::Span *out) override {
        *out = { refs, sum };
        return out;
    }
#else
    Calls::Span SKRY_SYSTEM range() override { return { refs, sum }; }
#endif
    Calls::Span *SKRY_SYSTEM span() override { return reinterpret_cast<Calls::Span *>(&refs); }
};

struct Square final : Calls::Shape {
    float side;
    explicit Square(float s) : side(s) {}
    void SKRY_THISCALL destroy() override { side = 0; }
    float SKRY_THISCALL area(float scale) override { return side * side * scale; }
#ifdef RESULT_AFTER_THIS
    Calls::Span *SKRY_THISCALL bounds(Calls::Span *out) override {
        *out = { 0, uint32_t(side) };
        return out;
    }
#else
    Calls::Span SKRY_THISCALL bounds() override { return { 0, uint32_t(side) }; }
#endif
};

#ifdef SKRY_ORACLE
extern "C" Calls::ICounter *skry_oracle_counter(void *at);
extern "C" Calls::Shape *skry_oracle_square(void *at, float side);

// Calls C++ built for MSVC's ABI
static void against_msvc() {
    alignas(16) uintptr_t counter_at[4];
    Calls::ICounter *c = skry_oracle_counter(counter_at);
    c->add(2);
    CHECK(c->add(3) == 5 && c->total() == 5);
    Calls::Span span = c->range();
    CHECK(span.lo == 1 && span.hi == 5);
    CHECK(c->span()->hi == 5);
    alignas(16) uintptr_t square_at[4];
    Calls::Shape *s = skry_oracle_square(square_at, 3);
    CHECK(s->area(2) == 18 && s->bounds().hi == 3);
    auto *t = reinterpret_cast<Calls::Tile *>(s);
    CHECK(t->area(2) == 18 && t->bounds().hi == 3);
}
#endif

int main() {
    CHECK(Calls::processId() != 0);
    CHECK(Calls::processId_find() != nullptr);

    char text[32];
    Calls::format(reinterpret_cast<uint8_t *>(text), "%d-%s", 42, "x");
    CHECK(std::strcmp(text, "42-x") == 0);

#ifdef _WIN32
    CHECK(Calls::MulDiv(10, 6, 3) == 20);
    CHECK(Calls::VerSetConditionMask(0, 1, 3) == 0x8000000000000003ull);
    CHECK(Calls::NlsAnsiCodePage() != 0);

    Calls::Kernel kernel = Calls::Kernel::load(Calls::module("kernel32.dll"));
    CHECK(kernel.GetCurrentProcessId() == Calls::processId());
    CHECK(kernel.GetTickCount() != 0 && kernel.has_GetTickCount());
    // This program, which has no exports
    Calls::Kernel none = Calls::Kernel::load(nullptr);
    CHECK(!none.has_GetTickCount());
#endif

    Counter counter;
    Calls::ICounter *c = &counter;
    c->add(2);
    CHECK(c->add(3) == 5 && c->total() == 5);
    Calls::Span span = c->range();
    CHECK(span.lo == 1 && span.hi == 5);
    CHECK(c->span()->hi == 5);
    uint8_t *again = nullptr;
    CHECK(c->QueryInterface(&Calls::IUnknown::IID, &again) == 0 && again == reinterpret_cast<uint8_t *>(c));
    CHECK(c->Release() == 1);
    static const Skry::Guid other = { 1, 2, 3, { 4 } };
    CHECK(c->QueryInterface(&other, &again) != 0 && again == nullptr);

    Square square(3);
    Calls::Shape *s = &square;
    CHECK(s->area(2) == 18 && s->bounds().hi == 3);
    auto *tile = reinterpret_cast<Calls::Corner *>(s);
    CHECK(tile->area(2) == 18 && tile->bounds().hi == 3 && tile->area_find()(tile, 1) == 9);
    s->destroy();
    CHECK(square.side == 0);

#ifdef SKRY_ORACLE
    against_msvc();
#endif

#ifdef CALLS_LOADED
    CHECK(Missing::gone_find() == nullptr);
    CHECK(Missing::maybe() == nullptr);
    CHECK(Missing::nothing_find() == nullptr);
#endif

    return done();
}
