/* A library's header with the one it uses: each written once, the used one's types shared. */
#include "test_shapes.h"
#include "drawing.h"

int main(void) {
    Drawing_Line line = {.from = {1, 2}, .to = {3, 4}, .fill = Shapes_Fill_solid};
    Shapes_Point *from = &line.from;
    Drawing_Box box = {.span = {1, 2}};
    Shapes_Span span = {.ends = box.span};
    Shapes_Extra_Arrow arrow = {.at = box.corners.first, .size = (uint8_t)span.ends.second};
    if (arrow.size != 2) return 1;
    /* Reflected from the program's own Zig */
    Shapes_Shaded shaded = {.shade = Shapes_Shade_dark};
    if (shaded.shade != 4 || sizeof shaded.shade != 1) return 3;
    /* Drawing's text, by its embed */
    size_t len = 0;
    const uint8_t *bytes = drawing_unit(&len);
    if (len < 100 || bytes[0] != 1) return 2;
    return from->y == 2 && sizeof(Drawing_Index) > sizeof(Skry_Guid) ? 0 : 1;
}
