// Finds located.skry's declarations with its own locators, and checks when they're asked.

#include <cstdarg>
#include <cstring>

#include "check.hpp"
#include "located.hpp"

static int32_t twice_found(int32_t n) { return 2 * n; }

static int32_t sum_found(uint32_t count, ...) {
    va_list args;
    va_start(args, count);
    int32_t total = 0;
    for (uint32_t i = 0; i < count; i++) total += va_arg(args, int32_t);
    va_end(args);
    return total;
}

/// `narrow`, whose callers have to pass whole registers.
static int32_t narrow_found(uint32_t a, int32_t b, uint32_t c, uint32_t d, uint32_t e, int32_t f) {
    return a == 0xFFFE && b == -2 && c == 200 && d == 1 && e == 255 && f == -3;
}

static uint32_t bump_found(Located::Manager *self, uint32_t by) { return self->id += by; }

/// `Manager::range`, as each platform's C++ makes it.
#if defined(_WIN32)
static Located::Range *SKRY_THISCALL range_found(Located::Manager *self, Located::Range *out, uint32_t by) {
    *out = { self->id, self->id + by };
    return out;
}
#else
static Located::Range SKRY_THISCALL range_found(Located::Manager *self, uint32_t by) { return { self->id, self->id + by }; }
#endif

static uint32_t data[4] = { 0, 7, 0, 0 };
static Located::Manager manager = { 7 };
static Located::Manager *current = &manager;
static int looked;
static uintptr_t *twice_slot;

static uintptr_t by_sig(void *context, const char *name, const Located::Sig *where, uintptr_t *slot) {
    ++*static_cast<int *>(context);
    if (where->pattern.view() == "twice") {
        CHECK(std::strcmp(name, "Located.twice") == 0 && !where->offset);
        twice_slot = slot;
        return *slot = reinterpret_cast<uintptr_t>(twice_found);
    }
    if (where->pattern.view() == "counter") {
        CHECK(where->offset && *where->offset == 4);
        return reinterpret_cast<uintptr_t>(data) + uintptr_t(*where->offset);
    }
    if (where->pattern.view() == "manager") {
        CHECK(std::strcmp(name, "Located.Manager.instance") == 0);
        return reinterpret_cast<uintptr_t>(current);
    }
    if (where->pattern.view() == "bump") {
        CHECK(std::strcmp(name, "Located.Manager.bump") == 0);
        return *slot = reinterpret_cast<uintptr_t>(bump_found);
    }
    if (where->pattern.view() == "range") {
        CHECK(std::strcmp(name, "Located.Manager.range") == 0);
        return *slot = reinterpret_cast<uintptr_t>(range_found);
    }
    if (where->pattern.view() == "narrow") return *slot = reinterpret_cast<uintptr_t>(narrow_found);
    *slot = 1;
    return 0;
}

static uintptr_t by_rva(void *context, const char *name, const Located::Rva *where, uintptr_t *slot) {
    CHECK(!context);
    CHECK(std::strcmp(name, "Located.sum") == 0);
    CHECK(where->at == (sizeof(void *) == 4 ? 0x10u : 0x20u));
    return *slot = reinterpret_cast<uintptr_t>(sum_found);
}

/// What's at the start of a widget, as a game would have it.
struct Widget {
    uint32_t before[2] = {};
    float scale = 1.5f;
    bool shown = true;
    uint8_t bits = 10;
    Widget *parent = nullptr;
};

static uintptr_t by_prop(void *, const char *, const Located::Prop *where, uintptr_t *slot) {
    static const struct { std::string_view name; Skry::FieldPlace place; } places[] = {
        { "scale", { offsetof(Widget, scale), 0 } }, { "shown", { offsetof(Widget, shown), 0 } }, { "bit", { offsetof(Widget, bits), 4 } },
        { "inner", { offsetof(Widget, bits), 0 } }, { "parent", { offsetof(Widget, parent), 0 } },
    };
    for (auto &p : places) if (p.name == std::string_view(where->name)) return *slot = reinterpret_cast<uintptr_t>(&p.place);
    *slot = 1;
    return 0;
}

static void fields() {
    Located::Prop::set_locator(nullptr, by_prop);
    Widget parent, child;
    auto *widget = reinterpret_cast<Located::Widget *>(&child);
    CHECK(widget->scale() == 1.5f && widget->shown() && !widget->solid());
    widget->scale_set(4);
    widget->shown_set(false);
    widget->solid_set(true);
    CHECK(child.scale == 4 && !child.shown && child.bits == 14);
    widget->solid_set(false);
    CHECK(child.bits == 10);
    widget->parent_set(reinterpret_cast<Located::Thing *>(&parent));
    CHECK(child.parent == &parent && widget->parent()->scale() == 1.5f);
    CHECK(static_cast<void *>(widget->inner()) == &child.bits);
    CHECK(widget->lost() == nullptr && Located::Widget::lost_place() == nullptr);
}

// In located_c.c, a C file with C's header
extern "C" void set_from_c(void *context, decltype(&by_sig) locate);
extern "C" int32_t twice_from_c(int32_t n);

int main() {
    // What either language sets, both use
    set_from_c(&looked, by_sig);
    CHECK(Located::twice(4) == 8);
    *twice_slot = 0;
    looked = 0;
    Located::Sig::set_locator(&looked, by_sig);
    CHECK(twice_from_c(3) == 6);
    *twice_slot = 0;
    looked = 0;

    // Like a loader would
    Located_Rva_set_locator(nullptr, by_rva);

    CHECK(Located::twice(21) == 42);
    CHECK(Located::twice(5) == 10);
    CHECK(looked == 1);
    *twice_slot = 0;
    CHECK(Located::twice(1) == 2);
    CHECK(looked == 2);

    CHECK(Located::counter() == 7);
    CHECK(Located::counter() == 7);
    CHECK(looked == 4);

    CHECK(Located::nowhere() == nullptr);
    CHECK(Located::nowhere() == nullptr);
    CHECK(Located::gone_find() == nullptr);
    CHECK(looked == 6);

    // With junk above each
    volatile uint64_t junk = 0xDEADBEEFCAFE0000;
    CHECK(Located::narrow(uint16_t(junk | 0xFFFE), int8_t(junk | 0xFE), Located::Small(uint8_t(junk | 200)), (junk | 1) != 0, uint8_t(junk | 255), int16_t(junk | 0xFFFD)));
    looked = 6;

    CHECK(Located::Manager::instance()->id == 7 && Located::Manager::instance_find() == &manager);
    CHECK(looked == 8);
    CHECK(Located::Missing::instance_find() == nullptr && Located::Missing::instance() == nullptr);

    // A struct's functions are its members
    CHECK(Located::Manager::instance()->bump(2) == 9 && manager.id == 9);
    CHECK(Located::Manager::bump_find() == &bump_found);
    CHECK(manager.range(3).lo == 9 && manager.range(3).hi == 12);
    Located::Lead lead = {};
    lead.base.id = 2;
    CHECK(lead.range(3).hi == 5);

    // A big-endian file
    alignas(4) unsigned char file[] = { 0x3F, 0xC0, 0, 0, 0, 2, 1, 0, 0, 7 };
    auto *records = reinterpret_cast<Located::Records *>(file);
    CHECK(records->scale.get() == 1.5f && records->count.get() == 2 && records->items()[0].get() == 256 && records->items()[1].get() == 7);
    CHECK(std::memcmp(&Located::written, file, 6) == 0);
    current = nullptr;
    CHECK(Located::Manager::instance() == nullptr);

    CHECK(Located::sum(3, 1, 2, 3) == 6);

    fields();

    return done();
}
