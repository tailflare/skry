/* Calls what calls.skry declares. Only Windows runs it. CALLS_LOADED is set when its exports are loaded. */

#include <stdio.h>
#include <string.h>

#include "calls.h"
#ifdef CALLS_LOADED
#  include "missing.h"
#endif

static int failed;

#define CHECK(c) \
    do { \
        if (!(c)) { \
            fprintf(stderr, "failed: %s, line %d\n", #c, __LINE__); \
            failed = 1; \
        } \
    } while (0)

/* A COM object in C: its table, then its own fields. */
typedef struct Counter {
    Calls_ICounter base;
    uint32_t refs;
    uint32_t total;
} Counter;

static int32_t SKRY_SYSTEM counter_query(Calls_ICounter *self, const Skry_Guid *iid, uint8_t **out) {
    if (memcmp(iid, &Calls_ICounter_IID, sizeof *iid) && memcmp(iid, &Calls_IUnknown_IID, sizeof *iid)) {
        *out = NULL;
        return (int32_t)0x80004002u;
    }
    ((Counter *)self)->refs++;
    *out = (uint8_t *)self;
    return 0;
}

static uint32_t SKRY_SYSTEM counter_add_ref(Calls_ICounter *self) { return ++((Counter *)self)->refs; }
static uint32_t SKRY_SYSTEM counter_release(Calls_ICounter *self) { return --((Counter *)self)->refs; }
static uint32_t SKRY_SYSTEM counter_add(Calls_ICounter *self, uint32_t n) { return ((Counter *)self)->total += n; }
static uint32_t SKRY_SYSTEM counter_total(Calls_ICounter *self) { return ((Counter *)self)->total; }
#ifdef _WIN32
/* As MSVC's methods give structs: through a pointer after `this`, given back. */
static Calls_Span *SKRY_SYSTEM counter_range(Calls_ICounter *self, Calls_Span *out) {
    out->lo = ((Counter *)self)->refs;
    out->hi = ((Counter *)self)->total;
    return out;
}
#else
static Calls_Span SKRY_SYSTEM counter_range(Calls_ICounter *self) {
    Calls_Span s = { ((Counter *)self)->refs, ((Counter *)self)->total };
    return s;
}
#endif

static Calls_Span *SKRY_SYSTEM counter_span(Calls_ICounter *self) { return (Calls_Span *)&((Counter *)self)->refs; }

static const Calls_ICounter_Vtbl counter_vtbl = {
    .QueryInterface = counter_query,
    .AddRef = counter_add_ref,
    .Release = counter_release,
    .add = counter_add,
    .total = counter_total,
    .range = counter_range,
    .span = counter_span,
};

/* A C++ class's table, thiscall on 32-bit Windows. */
typedef struct Square {
    Calls_Shape base;
    float side;
} Square;

static void SKRY_THISCALL square_destroy(Calls_Shape *self) { (void)self; }
static float SKRY_THISCALL square_area(Calls_Shape *self, float scale) { return ((Square *)self)->side * ((Square *)self)->side * scale; }
#ifdef _WIN32
static Calls_Span *SKRY_THISCALL square_bounds(Calls_Shape *self, Calls_Span *out) {
    out->lo = 0;
    out->hi = (uint32_t)((Square *)self)->side;
    return out;
}
#else
static Calls_Span SKRY_THISCALL square_bounds(Calls_Shape *self) {
    Calls_Span s = { 0, (uint32_t)((Square *)self)->side };
    return s;
}
#endif

static const Calls_Shape_Vtbl square_vtbl = { .destroy = square_destroy, .area = square_area, .bounds = square_bounds };

int main(void) {
    CHECK(Calls_processId() != 0);
    CHECK(Calls_processId_find() != NULL);

    char text[32];
    Calls_format((uint8_t *)text, "%d-%s", 42, "x");
    CHECK(strcmp(text, "42-x") == 0);

#ifdef _WIN32
    CHECK(Calls_MulDiv(10, 6, 3) == 20);
    CHECK(Calls_VerSetConditionMask(0, 1, 3) == 0x8000000000000003ull);
    CHECK(*Calls_NlsAnsiCodePage() != 0);

    Calls_Kernel kernel;
    Calls_Kernel_load(&kernel, Calls_module("kernel32.dll"));
    CHECK(Calls_Kernel_GetCurrentProcessId(&kernel) == Calls_processId());
    CHECK(Calls_Kernel_GetTickCount(&kernel) != 0);
#endif

    Counter counter = { { &counter_vtbl }, 1, 0 };
    Calls_ICounter *c = &counter.base;
    Calls_ICounter_add(c, 2);
    CHECK(Calls_ICounter_add(c, 3) == 5);
    CHECK(Calls_ICounter_total(c) == 5);
    Calls_Span span = Calls_ICounter_range(c);
    CHECK(span.lo == 1 && span.hi == 5);
    CHECK(Calls_ICounter_span(c)->hi == 5);
    uint8_t *again = NULL;
    CHECK(Calls_ICounter_QueryInterface(c, &Calls_IUnknown_IID, &again) == 0 && again == (uint8_t *)c);
    CHECK(Calls_ICounter_Release(c) == 1);
    static const Skry_Guid other = { 1, 2, 3, { 4 } };
    CHECK(Calls_ICounter_QueryInterface(c, &other, &again) != 0 && again == NULL);

    Square square = { { &square_vtbl }, 3 };
    CHECK(Calls_Shape_area(&square.base, 2) == 18);
    CHECK(Calls_Shape_bounds(&square.base).hi == 3);
    Calls_Corner *tile = (Calls_Corner *)&square;
    CHECK(Calls_Corner_area(tile, 2) == 18 && Calls_Corner_bounds(tile).hi == 3);
    Calls_Tile_area_fn area = Calls_Tile_area_find((Calls_Tile *)tile);
    CHECK(area((Calls_Tile *)tile, 1) == 9);
    Calls_Shape_destroy(&square.base);

#ifdef CALLS_LOADED
    CHECK(Missing_gone_find() == NULL);
    CHECK(Missing_maybe() == NULL);
    CHECK(Missing_nothing_find() == NULL);
#endif

    if (!failed) puts("ok");
    return failed;
}
