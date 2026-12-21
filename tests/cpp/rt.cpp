// Uses skry_rt from C++ through its generated header and its C++ library.

#include <cstdlib>

#include "check.hpp"
#include "skry_rt.hpp"

struct Point { int32_t x; float y; };

static const char source[] =
    "namespace T;\n"
    "[Locates, On(fn)] attribute At { n: u32 }\n"
    "struct Point { x: i32, y: f32 }\n"
    "const origin: Point = { x: 3, y: -1.5 };\n"
    "[At(2)] fn add(a: i32, b: i32) i32;\n";

static int32_t add(int32_t a, int32_t b) { return a + b; }

// Finds `add` by its `At`'s number.
struct Finder {
    size_t locate(SkryRt::Unit unit, std::string_view decl, uint32_t attribute) {
        SkryRt::Value v;
        uint64_t n = 0;
        if (unit.argument(decl, attribute, "n", &v) != SkryRt::Status::ok) return 0;
        if (unit.uint(v, &n) != SkryRt::Status::ok) return 0;
        return n == 2 ? reinterpret_cast<size_t>(&add) : 0;
    }
};

#if defined(__cpp_impl_coroutine)
// A coroutine that starts right away and frees itself.
struct Fire {
    struct promise_type {
        Fire get_return_object() { return {}; }
        std::suspend_never initial_suspend() noexcept { return {}; }
        std::suspend_never final_suspend() noexcept { return {}; }
        void return_void() {}
        void unhandled_exception() { std::abort(); }
    };
};

static Fire take(Skry::Promise<uint32_t> p, uint32_t *out, bool *finished) {
    auto t = co_await p;
    if (t) *out = *t;
    *finished = true;
}

static Fire finish(Skry::Done d, Skry::Failure *out) {
    auto t = co_await d;
    *out = t ? Skry::Failure{} : t.error();
}

// Coroutines that are promises
static Skry::Promise<uint32_t> doubled(uint32_t n) { co_return n * 2; }

static Skry::Promise<uint32_t> after(Skry::Promise<uint32_t> p) {
    auto v = co_await p;
    co_return v ? *v + 1 : 0;
}

static Skry::Done nothing() { co_return; }

static Skry::Promise<Skry::Failure> fine() { co_return {}; }

static Skry::Promise<Skry::Result<Skry::Failure, uint32_t>> refused() { co_return std::unexpected(Skry::Failure::unsupported); }

static Fire check(Skry::Promise<Skry::Failure> ok, Skry::Promise<Skry::Result<Skry::Failure, uint32_t>> no, bool *right) {
    auto a = co_await ok;
    auto b = co_await no;
    *right = a && !b && b.error().error == Skry::Failure::unsupported && b.error().failure == Skry::Failure{};
}

static Fire empty(Skry::Promise<uint32_t> p, bool *gone) {
    auto t = co_await p;
    *gone = !t && t.error() == Skry::Failure::gone;
}
#endif

int main() {
    SkryRt::Runtime rt = SkryRt::runtime();
    CHECK(rt);
    if (!rt) return done();
    const SkryRt::Source sources[] = { { "t.skry", source } };
    Skry::String problems{};
    auto unit = rt.load(sources, {}, {}, &problems);
    CHECK(unit);
    if (!unit) return done();

    SkryRt::Type point{};
    CHECK(unit->type_named("T.Point", &point) == SkryRt::Status::ok);
    CHECK(unit->size_of(point) == sizeof(Point));

    Point p = { 7, 2.5f };
    SkryRt::Value v = { point, reinterpret_cast<size_t>(&p), {} };
    SkryRt::Value field{};
    int64_t n = 0;
    CHECK(unit->field(v, "x", &field) == SkryRt::Status::ok);
    CHECK(unit->int_(field, &n) == SkryRt::Status::ok && n == 7);
    CHECK(unit->set_int(field, 9) == SkryRt::Status::ok && p.x == 9);

    SkryRt::Value origin{};
    double y = 0;
    CHECK(unit->constant("T.origin", &origin) == SkryRt::Status::ok);
    CHECK(unit->field(origin, "y", &field) == SkryRt::Status::ok);
    CHECK(unit->float_(field, &y) == SkryRt::Status::ok && y == -1.5);

    Finder finder;
    CHECK(rt.set_locator("At", SkryRt::Locator::from(&finder)) == SkryRt::Status::ok);
    SkryRt::Function f{};
    int32_t a = 40, b = 2, sum = 0;
    void *const args[] = { &a, &b };
    CHECK(unit->function("T.add", &f) == SkryRt::Status::ok);
    CHECK(f && f.call(args, &sum) == SkryRt::Status::ok && sum == 42);

#if defined(__cpp_impl_coroutine)
    // Awaits promises
    auto pending = skry_rt::make<uint32_t>(rt);
    CHECK(pending.promise);
    uint32_t got = 0;
    bool finished = false;
    take(pending.promise, &got, &finished);
    CHECK(!finished);
    skry_rt::resolve(pending.resolver, uint32_t{ 7 });
    CHECK(finished && got == 7);

    auto failing = skry_rt::make_done(rt);
    Skry::Failure failure{};
    finish(failing.promise, &failure);
    skry_rt::explain(rt, "NotFound", "no apple");
    failing.resolver.fail(Skry::Failure::internal);
    CHECK(failure == Skry::Failure::internal);
    CHECK(skry_rt::explanation(rt, "NotFound") == "no apple");
    CHECK(skry_rt::explanation(rt, "NotFound").empty());

    // A coroutine is a promise, settled by `co_return`
    got = 0;
    finished = false;
    take(doubled(4), &got, &finished);
    CHECK(finished && got == 8);
    auto first = skry_rt::make<uint32_t>(rt);
    auto then = after(first.promise);
    CHECK(!then.settled());
    finished = false;
    take(then, &got, &finished);
    skry_rt::resolve(first.resolver, uint32_t{ 5 });
    CHECK(finished && got == 6);
    failure = Skry::Failure::internal;
    finish(nothing(), &failure);
    CHECK(failure == Skry::Failure{});
    bool right = false;
    check(fine(), refused(), &right);
    CHECK(right);
    bool gone = false;
    empty(Skry::Promise<uint32_t>{}, &gone);
    CHECK(gone);

    // Dropped before it settles, it goes once it does
    auto second = skry_rt::make<uint32_t>(rt);
    auto dropped = after(second.promise);
    CHECK(!dropped.cancel());
    skry_rt::resolve(second.resolver, uint32_t{ 1 });
#endif

    SkryRt::Owner owner{};
    SkryRt::Owner child{ 0, &owner };
    {
        skry_rt::Entered in(&child);
        CHECK(in && owner.calls == 1);
    }
    rt.close(&owner);
    CHECK(!skry_rt::Entered(&child) && child.calls == 0);

    unit.reset();
    rt.drop();
    return done();
}
