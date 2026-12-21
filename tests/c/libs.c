/* A library's header with the one it uses: each written once, the used one's types shared. */
#include "shapes.h"
#include "drawing.h"

int main(void) {
    Drawing_Line line = {.from = {1, 2}, .to = {3, 4}, .fill = Shapes_Fill_solid};
    Shapes_Point *from = &line.from;
    Drawing_Box box = {.span = {1, 2}};
    Shapes_Span span = {.ends = box.span};
    Drawing_Extra_Arrow arrow = {.at = box.corners.first, .size = (uint8_t)span.ends.second};
    if (arrow.size != 2) return 1;
    /* Reflected from the program's own Zig */
    Shapes_Shaded shaded = {.shade = Shapes_Shade_dark};
    if (shaded.shade != 4 || sizeof shaded.shade != 1) return 3;
    return from->y == 2 && sizeof(Drawing_Index) > sizeof(Skry_Guid) ? 0 : 1;
}
