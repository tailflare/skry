/* skry_rt from C, through its generated header: its one export linked, the rest its traits, a
   locator among them written here. */

#include <string.h>

#include "skryrt.h"

typedef struct { int32_t x; float y; } Point;

static const char source[] =
    "namespace T;\n"
    "[Locates, On(fn)] attribute At { n: u32 }\n"
    "struct Point { x: i32, y: f32 }\n"
    "const origin: Point = { x: 3, y: -1.5 };\n"
    "[At(2)] fn add(a: i32, b: i32) i32;\n";

static int32_t add(int32_t a, int32_t b) { return a + b; }

/* Finds `add` by its `At`'s number. */
static size_t locate(void *self, SkryRt_Unit unit, Skry_String decl, uint32_t attribute) {
    (void)self;
    SkryRt_Value v;
    uint64_t n = 0;
    if (SkryRt_Unit_argument(unit, decl, attribute, (Skry_String)SKRY_TEXT("n"), &v) != SkryRt_Status_ok) return 0;
    if (SkryRt_Unit_uint(unit, v, &n) != SkryRt_Status_ok) return 0;
    return n == 2 ? (size_t)&add : 0;
}

static const SkryRt_Locator_Table finder = { locate };

int main(void) {
    SkryRt_Runtime rt = SkryRt_runtime();
    if (!rt.table) return 1;
    SkryRt_Source sources[] = {{ .path = SKRY_TEXT("t.skry"), .text = { source, sizeof(source) - 1 } }};
    Skry_Slice_cSkryRt_Source files = SKRY_ITEMS(sources);
    Skry_Slice_cSkryRt_Library libraries = { 0, 0 };
    Skry_Slice_cstr tags = { 0, 0 };
    Skry_String problems = { 0, 0 };
    SkryRt_Unit unit = SkryRt_Runtime_load(rt, files, libraries, tags, &problems);
    if (!unit.table) return 2;

    SkryRt_Type point;
    if (SkryRt_Unit_type_named(unit, (Skry_String)SKRY_TEXT("T.Point"), &point) != SkryRt_Status_ok) return 3;
    if (SkryRt_Unit_size_of(unit, point) != sizeof(Point)) return 4;

    Point p = { 7, 2.5f };
    SkryRt_Value v = { .type = point, .address = (size_t)&p };
    SkryRt_Value field;
    int64_t n = 0;
    if (SkryRt_Unit_field(unit, v, (Skry_String)SKRY_TEXT("x"), &field) != SkryRt_Status_ok) return 5;
    if (SkryRt_Unit_int(unit, field, &n) != SkryRt_Status_ok || n != 7) return 6;
    if (SkryRt_Unit_set_int(unit, field, 9) != SkryRt_Status_ok || p.x != 9) return 7;

    SkryRt_Value origin;
    double y = 0;
    if (SkryRt_Unit_constant(unit, (Skry_String)SKRY_TEXT("T.origin"), &origin) != SkryRt_Status_ok) return 8;
    if (SkryRt_Unit_field(unit, origin, (Skry_String)SKRY_TEXT("y"), &field) != SkryRt_Status_ok) return 9;
    if (SkryRt_Unit_float(unit, field, &y) != SkryRt_Status_ok || y != -1.5) return 10;

    SkryRt_Locator locator = { NULL, &finder };
    if (SkryRt_Runtime_set_locator(rt, (Skry_String)SKRY_TEXT("At"), locator) != SkryRt_Status_ok) return 11;
    SkryRt_Function f;
    int32_t a = 40, b = 2, sum = 0;
    void *args[] = { &a, &b };
    if (SkryRt_Unit_function(unit, (Skry_String)SKRY_TEXT("T.add"), &f) != SkryRt_Status_ok) return 12;
    if (SkryRt_Function_call(f, args, &sum) != SkryRt_Status_ok || sum != 42) return 13;

    SkryRt_Runtime_drop(rt);
    return 0;
}
