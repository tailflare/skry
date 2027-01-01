/* Implements objects.skry's traits in C and calls them through the generated header. */

#include <stdio.h>
#include <string.h>

#include "objects.h"

static int failed;

#define CHECK(c) \
    do { \
        if (!(c)) { \
            fprintf(stderr, "failed: %s, line %d\n", #c, __LINE__); \
            failed = 1; \
        } \
    } while (0)

typedef struct Box {
    float side;
} Box;

static const char *box_name(void *self) { (void)self; return "box"; }
static float box_area(void *self) { return ((Box *)self)->side * ((Box *)self)->side; }
static void box_scale(void *self, float by) { ((Box *)self)->side *= by; }
static float box_volume(void *self, float depth) { return box_area(self) * depth; }
static float box_solid_area(void *self) { return 6 * box_area(self); }

static const Objects_Solid_Table box_table = {
    .base_Objects_Named = { .name = box_name },
    .base_Objects_Shape = { .area = box_area, .scale = box_scale },
    .volume = box_volume,
    .area = box_solid_area,
};

static Box shared_box = { 1 };

static uint32_t api_version(void) { return 3; }
static Objects_Shape api_shape(void *self) {
    (void)self;
    Objects_Solid solid = { &shared_box, &box_table };
    return Objects_Solid_as_Objects_Shape(solid);
}
static Objects_Shape api_find(void *self, const char *name) {
    if (!strcmp(name, "box")) return api_shape(self);
    Objects_Shape none = { 0 };
    return none;
}

static const Objects_Api_Table api_table = { .version = api_version, .shape = api_shape, .find = api_find };

static int exported_api;
OBJECTS_API(&exported_api, &api_table)

static float turned(float at, uint8_t turns) { return at + turns; }
OBJECTS_TURNED(turned)

/* A bus that holds one handler at a time. */
typedef struct Bus {
    Skry_Fn_1u32bool handler;
} Bus;

static void bus_subscribe(void *self, Skry_Fn_1u32bool handler) {
    Skry_Fn_1u32bool_drop(((Bus *)self)->handler);
    ((Bus *)self)->handler = handler;
}

static uint32_t bus_emit(void *self, uint32_t code) { return Skry_Fn_1u32bool_call(((Bus *)self)->handler, code) ? 1 : 0; }

/* Leaves out all it can. */
static uint32_t quiet_needed(void *self) { (void)self; return 1; }
static const Objects_Quiet_Table quiet_table = {
    .needed = quiet_needed, .nothing = Objects_Quiet_nothing_default, .checked = Objects_Quiet_checked_default, .count = Objects_Quiet_count_default,
    .share = Objects_Quiet_share_default, .ready = Objects_Quiet_ready_default, .suit = Objects_Quiet_suit_default, .tried = Objects_Quiet_tried_default,
    .maybe = Objects_Quiet_maybe_default, .some = Objects_Quiet_some_default, .made = Objects_Quiet_made_default, .stream = Objects_Quiet_stream_default,
    .at = Objects_Quiet_at_default, .taken = Objects_Quiet_taken_default,
};
static const Objects_Level_Table level_table = { Objects_Level_level_default };

static int streams_dropped;
static size_t stream_read(void *self, Skry_Slice_u8 into) {
    (void)self;
    memset(into.ptr, 'v', into.len);
    return into.len;
}
static void stream_drop(void *self) { (void)self; streams_dropped++; }
static const Objects_Stream_Table stream_table = { .base_Skry_Owned = { .drop = stream_drop }, .read = stream_read };
static Objects_Stream bus_open(void *self) {
    Objects_Stream s = { self, &stream_table };
    return s;
}

static const Objects_Bus_Table bus_table = { .subscribe = bus_subscribe, .emit = bus_emit, .open = bus_open };

/* Counts down, for a generic trait's instance. */
typedef struct Countdown {
    uint32_t at;
    int dropped;
} Countdown;

static bool countdown_next(void *self, uint32_t *out) {
    Countdown *c = self;
    if (c->at == 0) return false;
    *out = --c->at;
    return true;
}
static uint32_t countdown_left(void *self) { return ((Countdown *)self)->at; }
static uint32_t countdown_each(void *self, Skry_Fn_1pcu32bool visit) {
    uint32_t seen = 0, n = 0;
    while (countdown_next(self, &n)) {
        seen++;
        if (!Skry_Fn_1pcu32bool_call(visit, &n)) break;
    }
    return seen;
}
static uint32_t countdown_each_for(void *self, Skry_TypeId k, Skry_Fn_1pcu32bool visit) { (void)k; return visit.table ? countdown_each(self, visit) : 100; }
static bool visit_seven(void *self, const uint32_t *code) { (void)self; return *code == 7; }
static const Skry_Fn_1pcu32bool_Table seven_table = { .drop = NULL, .call = visit_seven };
static void countdown_drop(void *self) { ((Countdown *)self)->dropped = 1; }
static const Objects_Source_u32_Table countdown_table = { .base_Skry_Owned = { .drop = countdown_drop }, .next = countdown_next, .left = countdown_left, .each = countdown_each, .eachFor = countdown_each_for };
static Objects_Source_u32 feed_numbers(void *self) {
    Objects_Source_u32 s = { self, &countdown_table };
    return s;
}
static Objects_Source_Objects_Pair feed_pairs(void *self) {
    (void)self;
    Objects_Source_Objects_Pair none = { 0 };
    return none;
}
static const Objects_Feed_Table feed_table = { .numbers = feed_numbers, .pairs = feed_pairs };

/* Holds one object of any trait, found by its type's id. */
typedef struct Keeps {
    Skry_TypeId of;
    Skry_Any it;
} Keeps;

static bool keeps_put(void *self, Skry_TypeId of, Skry_Any it, uint32_t at) {
    ((Keeps *)self)->of = of;
    ((Keeps *)self)->it = it;
    return at == 4;
}
static Skry_Any keeps_get(void *self, Skry_TypeId of) {
    Skry_Any none = { 0 };
    return of.hash == ((Keeps *)self)->of.hash ? ((Keeps *)self)->it : none;
}
static Skry_Result_Objects_Gone_Skry_Any keeps_find(void *self, Skry_TypeId of, uint32_t at) {
    Skry_Result_Objects_Gone_Skry_Any r = { { 0 }, 0 };
    (void)at;
    r.value = keeps_get(self, of);
    if (!r.value.table) r.error = Objects_Gone_Missing;
    return r;
}
static const Objects_Shelf_Table keeps_table = { keeps_put, keeps_get, keeps_find };

/* Gives back what it's given of any type, by its name */
static Objects_Cells_Skry_AnyValue shop_cells(void *self, Skry_TypeId T) {
    (void)self; (void)T;
    Objects_Cells_Skry_AnyValue none = { 0 };
    return none;
}
static void shop_same(void *self, Skry_TypeId T, const Skry_AnyValue *value, const Skry_AnyValue *again, Skry_AnyValue *out) {
    (void)self;
    size_t size = T.hash == Objects_Cell_skry_type.hash ? sizeof(Objects_Cell) : sizeof(Objects_Suit);
    memcpy(out, again ? again : value, size);
}
static Skry_String shop_called(void *self, Skry_TypeId T, const Skry_AnyValue *value) { (void)self; (void)value; return T.name; }
static Objects_Both_Skry_AnyValue_Skry_AnyValue shop_pairs(void *self, Skry_TypeId K, Skry_TypeId V) {
    Objects_Both_Skry_AnyValue_Skry_AnyValue none = { 0 };
    (void)self; (void)K; (void)V;
    return none;
}
static void shop_both(void *self, Skry_TypeId K, Skry_TypeId V, const Skry_AnyValue *key, const Skry_AnyValue *value, const Skry_AnyValue *again, Skry_AnyValue *out) {
    (void)value;
    if (V.hash == Objects_Suit_skry_type.hash) shop_same(self, K, key, again, out);
}
static const Objects_Store_Table shop_table = { shop_cells, shop_same, shop_called, shop_pairs, shop_both };

/* Sees every function as `void (void)`, and calls it as its shape says. */
typedef uint64_t (*SumCall)(void *self, uint32_t a, double b, Objects_Pair pair);
static uint64_t hooked_gave;
static Skry_Result_Objects_Gone_Objects_Detour_fn0void hooked_add(void *self, const Skry_FnShape *F, void (*at)(void), Skry_Fn_0void detour) {
    Skry_Result_Objects_Gone_Objects_Detour_fn0void got = { .value = { .original = NULL }, .error = Objects_Gone_Missing };
    const Skry_ValueShape *p = F->params.ptr;
    (void)self;
    if (F->convention != Skry_Convention_c || F->params.len != 3 || p[0].kind != Skry_ValueKind_int || p[0].size != 4 || p[1].kind != Skry_ValueKind_float || p[2].kind != Skry_ValueKind_aggregate || p[2].size != sizeof(Objects_Pair) || F->result.size != 8) return got;
    Objects_Pair pair = { 0 };
    pair.value = 3;
    hooked_gave = ((SumCall)(void (*)(void))detour.table->call)(detour.self, 2, 0.5, pair);
    if (!at) return got;
    got.value.original = at;
    got.value.on = true;
    got.error = 0;
    return got;
}
static Objects_Gone hooked_fill(void *self, const Skry_FnShape *F, void (*at)(void), Objects_Detour_fn0void *into) {
    (void)self;
    (void)F;
    if (!at) return Objects_Gone_Missing;
    into->original = at;
    into->on = true;
    return 0;
}
static uint32_t hooked_shaped(void *self, const Skry_FnShape *F) { (void)self; return (uint32_t)F->params.len; }
static const Objects_Detours_Table hooked_table = { hooked_add, hooked_fill, hooked_shaped };

static uint64_t sum(uint32_t a, double b, Objects_Pair pair) { return a + (uint64_t)(b * 10) + pair.value; }
static uint64_t adds(void *self, uint32_t a, double b, Objects_Pair pair) { return *(uint64_t *)self + sum(a, b, pair); }
static const Skry_Fn_0void_Table adds_table = { NULL, (void (*)(void *))(void (*)(void))adds };

/* Handlers: one counting codes, owned, and one that's borrowed. */
typedef struct Counting {
    uint32_t seen;
    int dropped;
} Counting;

static bool counting_call(void *self, uint32_t code) { return (((Counting *)self)->seen += code) > 10; }
static void counting_drop(void *self) { ((Counting *)self)->dropped++; }
static const Skry_Fn_1u32bool_Table counting_owned = { .drop = counting_drop, .call = counting_call };
static const Skry_Fn_1u32bool_Table counting_borrowed = { .drop = NULL, .call = counting_call };

static bool is_seven(uint32_t code) { return code == 7; }

static uint32_t root_add(void *self, uint32_t by) { return *(uint32_t *)self += by; }
static Objects_Made root_make(void *self, Objects_State state) { (void)self; return state.made; }
static const Objects_Root_Table root_table = { root_add, root_make, Objects_Root_last_default };
static uint32_t made_start(void *self, Objects_Root root) { (void)self; return Objects_Root_add(root, 2); }
static uint32_t made_again(void *self, Objects_State state) { (void)self; return Objects_Root_add(state.root, state.seed); }
static Objects_Root made_other(void *self, Objects_Part part) { Objects_Root none = { NULL, NULL }; (void)self; (void)part; return none; }
static const Objects_Made_Table made_table = { { made_start, made_again }, made_other };

int main(void) {
    Box box = { 2 };
    Objects_Solid solid = { &box, &box_table };
    CHECK(strcmp(Objects_Solid_name(solid), "box") == 0);
    CHECK(Objects_Solid_area(solid) == 24);
    Objects_Solid_scale(solid, 1.5f);
    CHECK(Objects_Solid_volume(solid, 2) == 18);

    Objects_Shape shape = Objects_Solid_as_Objects_Shape(solid);
    CHECK(Objects_Shape_area(shape) == 9);
    Objects_Marker marker = Objects_Solid_as_Objects_Marker(solid);
    CHECK(marker.self == &box);

    Objects_Api api = { NULL, &api_table };
    CHECK(Objects_Api_version(api) == 3);
    CHECK(Objects_Shape_area(Objects_Api_shape(api)) == 1);
    CHECK(Objects_Api_find(api, "box").table != NULL);
    CHECK(Objects_Api_find(api, "nothing").table == NULL);
    CHECK(Objects_turned(2, 3) == 5);
    CHECK(objects_api().self == &exported_api && objects_api().table == &api_table);

    Objects_Holder holder = { shape, { 0 } };
    CHECK(holder.maybe.table == NULL && Objects_Shape_area(holder.shape) == 9);

    Bus bus_state = { { 0 } };
    Objects_Bus bus = { &bus_state, &bus_table };
    Counting first = { 0, 0 };
    Skry_Fn_1u32bool handler = { &first, &counting_owned };
    Objects_Bus_subscribe(bus, handler);
    CHECK(Objects_Bus_emit(bus, 4) == 0);
    CHECK(Objects_Bus_emit(bus, 8) == 1);
    Counting second = { 0, 0 };
    Skry_Fn_1u32bool borrowed = { &second, &counting_borrowed };
    Objects_Bus_subscribe(bus, borrowed);
    CHECK(first.dropped == 1 && first.seen == 12);
    Objects_Bus_subscribe(bus, (Skry_Fn_1u32bool){ 0 });
    CHECK(second.dropped == 0);

    Objects_Stream stream = Objects_Bus_open(bus);
    uint8_t buffer[3];
    Skry_Slice_u8 into = { buffer, sizeof buffer };
    CHECK(Objects_Stream_read(stream, into) == 3 && buffer[2] == 'v');
    Objects_Stream_drop(stream);
    CHECK(streams_dropped == 1);

    /* Dropping nothing does nothing */
    Objects_Stream_drop((Objects_Stream){ 0 });
    Skry_Owned_drop((Skry_Owned){ 0 });

    /* Traits that take each other */
    uint32_t total = 1;
    Objects_Root root = { &total, &root_table };
    Objects_State state;
    state.root = root;
    state.made.self = NULL;
    state.made.table = &made_table;
    state.seed = 4;
    Objects_Made made = Objects_Root_make(root, state);
    CHECK(Objects_Made_start(made, root) == 3 && Objects_Made_again(made, state) == 7);
    CHECK(Objects_Made_other(made, Objects_Made_as_Objects_Part(made)).table == NULL);

    Countdown countdown = { 3, 0 };
    Objects_Feed feed = { &countdown, &feed_table };
    Objects_Source_u32 source = Objects_Feed_numbers(feed);
    uint32_t n = 0;
    CHECK(Objects_Source_u32_next(source, &n) && n == 2 && Objects_Source_u32_left(source) == 2);
    Skry_Fn_1pcu32bool sevens = { NULL, &seven_table };
    CHECK(Objects_Source_u32_each(source, sevens) == 1 && Objects_Source_u32_left(source) == 1);
    Objects_Source_u32_drop(source);
    CHECK(countdown.dropped && Objects_Feed_pairs(feed).table == NULL);

    Objects_Events events = { handler, is_seven, { 0 }, { { buffer, 3 }, Objects_Stream_as_Skry_Owned(stream) } };
    CHECK(events.raw(7) && !(*events.raw)(8));
    CHECK(events.maybe.table == NULL && events.data.bytes.len == 3);
    Skry_Owned_drop(events.data.owner);
    CHECK(streams_dropped == 2);

    // Counted arrays come right after the struct
    uint64_t memory[16] = { 0 };
    Objects_List *list = (Objects_List *)memory;
    list->count = 2;
    Objects_List_items(list)[1].value = 9;
    // Aligned to the items, which is 4 on x86 Linux
    size_t items = (4 + SKRY_ALIGNOF(Objects_Pair) - 1) / SKRY_ALIGNOF(Objects_Pair) * SKRY_ALIGNOF(Objects_Pair);
    uint64_t value;
    memcpy(&value, (char *)memory + items + sizeof(Objects_Pair) + offsetof(Objects_Pair, value), sizeof value);
    CHECK(sizeof(Objects_List) == 4 && value == 9);
    Objects_Table *table = (Objects_Table *)memory;
    CHECK(sizeof(Objects_Table) == 8 && (char *)Objects_Table_pairs(table) == (char *)memory + 0x40);

    /* What's left out gives its default */
    Objects_Quiet quiet = { NULL, &quiet_table };
    Objects_Level level = { NULL, &level_table };
    Objects_Quiet_nothing(quiet, 1);
    CHECK(Objects_Quiet_needed(quiet) == 1 && Objects_Quiet_checked(quiet, 1) == 0 && Objects_Quiet_count(quiet) == 7 && Objects_Quiet_share(quiet) == -0.5f);
    CHECK(Objects_Quiet_ready(quiet) && Objects_Quiet_suit(quiet) == Objects_Suit_hearts && !Objects_Quiet_maybe(quiet).has && Objects_Quiet_some(quiet).value == 3);
    CHECK(Objects_Quiet_tried(quiet, 1).value == 4 && Objects_Quiet_tried(quiet, 1).error == 0 && !Objects_Quiet_made(quiet).table && !Objects_Quiet_stream(quiet).table);
    CHECK(!Objects_Quiet_at(quiet) && Objects_Level_level(level) == 2 && Objects_Quiet_taken(quiet, Objects_Cell_skry_type, 1));

    /* Generic functions, by the trait given */
    Keeps keeps = { { { 0 }, 0 }, { 0 } };
    Objects_Shelf shelf = { &keeps, &keeps_table };
    Box one = { 2 };
    Objects_Solid one_solid = { &one, &box_table };
    CHECK(Objects_Shelf_put(shelf, Objects_Solid_skry_type, Objects_Solid_to_any(one_solid), 4) && !memcmp(keeps.of.name.ptr, "Objects.Solid", 13));
    Skry_Any found = Objects_Shelf_get(shelf, Objects_Solid_skry_type);
    CHECK(Objects_Solid_volume(Objects_Solid_from_any(found), 3) == 12 && !Objects_Shelf_get(shelf, Objects_Bus_skry_type).table);
    CHECK(Objects_Shelf_find(shelf, Objects_Bus_skry_type, 4).error == Objects_Gone_Missing);

    /* Values of any type, by a pointer */
    Objects_Store shop = { NULL, &shop_table };
    Objects_Cell cell = { .wide = 9, .narrow = 4 }, other = { .wide = 10, .narrow = 5 }, back = { 0 };
    Objects_Store_same(shop, Objects_Cell_skry_type, (const Skry_AnyValue *)&cell, NULL, (Skry_AnyValue *)&back);
    CHECK(back.wide == 9 && back.narrow == 4);
    Objects_Store_same(shop, Objects_Cell_skry_type, (const Skry_AnyValue *)&cell, (const Skry_AnyValue *)&other, (Skry_AnyValue *)&back);
    CHECK(back.wide == 10 && Objects_Store_called(shop, Objects_Suit_skry_type, NULL).len == 12);
    Objects_Suit suit = Objects_Suit_hearts;
    Objects_Store_both(shop, Objects_Cell_skry_type, Objects_Suit_skry_type, (const Skry_AnyValue *)&cell, (const Skry_AnyValue *)&suit, NULL, (Skry_AnyValue *)&back);
    CHECK(back.wide == 9 && !Objects_Store_pairs(shop, Objects_Cell_skry_type, Objects_Suit_skry_type).table);

    /* Generic functions over function types, passed the type's shape */
    Objects_Detours hooks = { NULL, &hooked_table };
    uint64_t base = 100;
    Skry_Fn_0void detour = { &base, &adds_table };
    Skry_Result_Objects_Gone_Objects_Detour_fn0void hooked = Objects_Detours_add(hooks, &Objects_Sum_shape, (void (*)(void))sum, detour);
    CHECK(hooked.error == 0 && hooked.value.original == (void (*)(void))sum && hooked.value.on && hooked_gave == 110);
    CHECK(Objects_Detours_add(hooks, &Objects_Sum_shape, NULL, detour).error == Objects_Gone_Missing);
    Objects_Detour_fn0void filled = { .original = NULL };
    CHECK(Objects_Detours_fill(hooks, &Objects_Sum_shape, (void (*)(void))sum, &filled) == 0 && filled.original == (void (*)(void))sum && filled.on);
    CHECK(Objects_Detours_fill(hooks, &Objects_Sum_shape, NULL, &filled) == Objects_Gone_Missing);
    CHECK(Objects_Detours_shaped(hooks, &Objects_Sum_shape) == 3 && Objects_Detours_shaped(hooks, &Objects_Handler_shape) == 1);
    Objects_TwoBone bends = { .bend = 2 };
    Objects_Chain chain;
    memset(&chain, 0, sizeof chain);
    CHECK(!SKRY_AS(Objects_TwoBone, chain.solver));
    chain.solver = SKRY_ANY(Objects_TwoBone, &bends);
    CHECK(SKRY_AS(Objects_TwoBone, chain.solver)->bend == 2 && !SKRY_AS(Objects_Ccd, chain.solver));
    CHECK(strcmp(Objects_Jobs_skry_hash, "a7aed566a15dd5a2") == 0);

    if (!failed) puts("ok");
    return failed;
}
