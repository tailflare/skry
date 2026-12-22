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

static uint32_t bump_found(Located::Manager *self, uint32_t by) { return self->id += by; }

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
    *slot = 1;
    return 0;
}

static uintptr_t by_rva(void *context, const char *name, const Located::Rva *where, uintptr_t *slot) {
    CHECK(!context);
    CHECK(std::strcmp(name, "Located.sum") == 0);
    CHECK(where->at == (sizeof(void *) == 4 ? 0x10u : 0x20u));
    return *slot = reinterpret_cast<uintptr_t>(sum_found);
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

    CHECK(Located::Manager::instance()->id == 7 && Located::Manager::instance_find() == &manager);
    CHECK(looked == 8);
    CHECK(Located::Missing::instance_find() == nullptr && Located::Missing::instance() == nullptr);

    // A struct's functions are its members
    CHECK(Located::Manager::instance()->bump(2) == 9 && manager.id == 9);
    CHECK(Located::Manager::bump_find() == &bump_found);
    current = nullptr;
    CHECK(Located::Manager::instance() == nullptr);

    CHECK(Located::sum(3, 1, 2, 3) == 6);

    return done();
}
