/* Finds located.skry's declarations with its own locators, and checks when they're asked. */

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#include "located.h"

static int failed;

#define CHECK(c) \
    do { \
        if (!(c)) { \
            fprintf(stderr, "failed: %s, line %d\n", #c, __LINE__); \
            failed = 1; \
        } \
    } while (0)

static int32_t twice(int32_t n) { return 2 * n; }

static int32_t sum(uint32_t count, ...) {
    va_list args;
    va_start(args, count);
    int32_t total = 0;
    for (uint32_t i = 0; i < count; i++) total += va_arg(args, int32_t);
    va_end(args);
    return total;
}

/* narrow, whose callers have to pass whole registers */
static int32_t narrow(uint32_t a, int32_t b, uint32_t c, uint32_t d, uint32_t e, int32_t f) {
    return a == 0xFFFE && b == -2 && c == 200 && d == 1 && e == 255 && f == -3;
}

/* Manager.range, as each platform's C++ makes it */
#if defined(_WIN32)
static Located_Range *SKRY_THISCALL range(Located_Manager *m, Located_Range *out, uint32_t by) {
    out->lo = m->id;
    out->hi = m->id + by;
    return out;
}
#else
static Located_Range SKRY_THISCALL range(Located_Manager *m, uint32_t by) {
    Located_Range out = { m->id, m->id + by };
    return out;
}
#endif

static uint32_t data[4] = { 0, 7, 0, 0 };
static Located_Manager manager = { 7 };
static Located_Manager *current = &manager;
static int looked;
static uintptr_t *twice_slot;

static uintptr_t by_sig(void *context, const char *name, const Located_Sig *where, uintptr_t *slot) {
    ++*(int *)context;
    if (!strcmp(where->pattern.ptr, "twice")) {
        CHECK(!strcmp(name, "Located.twice") && !where->offset.has);
        twice_slot = slot;
        return *slot = (uintptr_t)twice;
    }
    if (!strcmp(where->pattern.ptr, "counter")) {
        CHECK(where->offset.has && where->offset.value == 4);
        return (uintptr_t)data + (uintptr_t)where->offset.value;
    }
    if (!strcmp(where->pattern.ptr, "manager")) {
        CHECK(!strcmp(name, "Located.Manager.instance"));
        return (uintptr_t)current;
    }
    if (!strcmp(where->pattern.ptr, "range")) {
        CHECK(!strcmp(name, "Located.Manager.range"));
        return *slot = (uintptr_t)range;
    }
    if (!strcmp(where->pattern.ptr, "narrow")) return *slot = (uintptr_t)narrow;
    *slot = 1;
    return 0;
}

static uintptr_t by_rva(void *context, const char *name, const Located_Rva *where, uintptr_t *slot) {
    CHECK(!context);
    CHECK(!strcmp(name, "Located.sum"));
    CHECK(where->at == (sizeof(void *) == 4 ? 0x10u : 0x20u));
    return *slot = (uintptr_t)sum;
}

/* What's at the start of a widget, as a game would have it. */
typedef struct Widget {
    uint32_t before[2];
    float scale;
    bool shown;
    uint8_t bits;
    struct Widget *parent;
} Widget;

static uintptr_t by_prop(void *context, const char *name, const Located_Prop *where, uintptr_t *slot) {
    static const struct { const char *name; Skry_FieldPlace place; } places[] = {
        { "scale", { .offset = offsetof(Widget, scale), .mask = 0 } }, { "shown", { .offset = offsetof(Widget, shown), .mask = 0 } }, { "bit", { .offset = offsetof(Widget, bits), .mask = 4 } },
        { "inner", { .offset = offsetof(Widget, bits), .mask = 0 } }, { "parent", { .offset = offsetof(Widget, parent), .mask = 0 } },
    };
    (void)context, (void)name;
    for (size_t i = 0; i < sizeof places / sizeof *places; i++)
        if (!strcmp(places[i].name, where->name.ptr)) return *slot = (uintptr_t)&places[i].place;
    *slot = 1;
    return 0;
}

static void fields(void) {
    Located_Prop_set_locator(NULL, by_prop);
    Widget parent = { { 0, 0 }, 1.5f, true, 10, NULL };
    Widget child = { { 0, 0 }, 1.5f, true, 10, NULL };
    Located_Widget *widget = (Located_Widget *)&child;
    CHECK(Located_Widget_scale(widget) == 1.5f && Located_Widget_shown(widget) && !Located_Widget_solid(widget));
    Located_Widget_scale_set(widget, 4);
    Located_Widget_shown_set(widget, false);
    Located_Widget_solid_set(widget, true);
    CHECK(child.scale == 4 && !child.shown && child.bits == 14);
    Located_Widget_solid_set(widget, false);
    CHECK(child.bits == 10);
    Located_Widget_parent_set(widget, (Located_Thing *)&parent);
    CHECK(child.parent == &parent && Located_Thing_scale(Located_Widget_parent(widget)) == 1.5f);
    CHECK((void *)Located_Widget_inner(widget) == &child.bits);
    CHECK(!Located_Widget_lost(widget) && !Located_Widget_lost_place());
}

int main(void) {
    Located_Sig_set_locator(&looked, by_sig);
    Located_Rva_set_locator(NULL, by_rva);

    CHECK(Located_twice(21) == 42);
    CHECK(Located_twice(5) == 10);
    CHECK(looked == 1);
    *twice_slot = 0;
    CHECK(Located_twice(1) == 2);
    CHECK(looked == 2);

    CHECK(*Located_counter() == 7);
    CHECK(*Located_counter() == 7);
    CHECK(looked == 4);

    CHECK(Located_nowhere() == NULL);
    CHECK(Located_nowhere() == NULL);
    CHECK(Located_gone_find() == NULL);
    CHECK(looked == 6);

    CHECK(Located_Manager_instance()->id == 7 && Located_Manager_instance_find() == &manager);
    CHECK(looked == 8);
    current = NULL;
    CHECK(Located_Manager_instance() == NULL);
    CHECK(Located_Manager_range(&manager, 3).hi == 10);
    Located_Lead lead = { .base = { 2 }, .rank = 1 };
    CHECK(Located_Lead_range(&lead, 3).hi == 5);

    /* A big-endian file */
    static const union { uint8_t bytes[10]; float aligned; } file = { { 0x3F, 0xC0, 0, 0, 0, 2, 1, 0, 0, 7 } };
    const Located_Records *records = (const Located_Records *)&file;
    CHECK(Skry_Big_f32_get(records->scale) == 1.5f && Skry_Big_u16_get(records->count) == 2);
    CHECK(Skry_Big_u16_get(Located_Records_items(records)[0]) == 256 && Skry_Big_u16_get(Located_Records_items(records)[1]) == 7);
    CHECK(memcmp(&Located_written, &file, 6) == 0);
    Skry_Big_u16 seven = Skry_Big_u16_of(7);
    CHECK(memcmp(&seven, file.bytes + 8, 2) == 0);
    CHECK(Located_Missing_instance_find() == NULL && Located_Missing_instance() == NULL);

    CHECK(Located_sum(3, 1, 2, 3) == 6);

    /* With junk above each */
    volatile uint64_t junk = 0xDEADBEEFCAFE0000;
    CHECK(Located_narrow((uint16_t)(junk | 0xFFFE), (int8_t)(junk | 0xFE), (Located_Small)(uint8_t)(junk | 200), (junk | 1) != 0, (uint8_t)(junk | 255), (int16_t)(junk | 0xFFFD)));

    fields();

    if (!failed) puts("ok");
    return failed;
}
