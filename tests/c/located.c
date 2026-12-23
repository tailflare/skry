/* Finds located.skry's declarations through locators of its own, and checks each is looked
 * for once, again after its slot is cleared, every time if it's kept out of it, and not at all once
 * it isn't there. */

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
    CHECK(Located_Missing_instance_find() == NULL && Located_Missing_instance() == NULL);

    CHECK(Located_sum(3, 1, 2, 3) == 6);

    fields();

    if (!failed) puts("ok");
    return failed;
}
