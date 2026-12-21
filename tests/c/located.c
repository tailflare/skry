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
        return *slot = (uintptr_t)&current;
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

    CHECK(Located_Manager_instance()->id == 7 && Located_Manager_instance_find() == &current);
    CHECK(looked == 7);
    current = NULL;
    CHECK(Located_Manager_instance() == NULL);
    CHECK(Located_Missing_instance_find() == NULL && Located_Missing_instance() == NULL);

    CHECK(Located_sum(3, 1, 2, 3) == 6);

    if (!failed) puts("ok");
    return failed;
}
