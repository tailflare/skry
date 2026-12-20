//! Checks a library's Zig together with the one it uses. One type is the program's own.

const std = @import("std");
const shapes = @import("test_shapes");
const drawing = @import("drawing");
const given = @import("given");

comptime {
    @import("refall.zig").refAll(shapes);
    @import("refall.zig").refAll(drawing);
    std.debug.assert(@FieldType(drawing.Drawing.Line, "from") == shapes.Shapes.Point);
    std.debug.assert(@FieldType(drawing.Drawing.Index, "names") == @FieldType(shapes.Shapes.Names, "all"));
    std.debug.assert(drawing.Skry.Guid == shapes.Skry.Guid);
    std.debug.assert(shapes.Shapes.Point == given.Point);
    // Reflected from the program's own, which it is
    std.debug.assert(shapes.Shapes.Shade == given.Shade);
    std.debug.assert(@FieldType(shapes.Shapes.Shaded, "shade") == given.Shade);
    // A generic's instances are the same type in every library
    std.debug.assert(@FieldType(drawing.Drawing.Box, "span") == @FieldType(shapes.Shapes.Span, "ends"));
    std.debug.assert(@FieldType(drawing.Drawing.Box, "corners") == shapes.Shapes.Pair(shapes.Shapes.Point));
    // Drawing's own, in Shapes' namespace
    std.debug.assert(@FieldType(drawing.Shapes.Extra.Arrow, "at") == shapes.Shapes.Point);
}

// Drawing's text, through its `embed`
extern fn drawing_unit(len: *usize) callconv(.c) [*]const u8;

pub fn main() !void {
    const line: drawing.Drawing.Line = .{ .from = .{ .x = 1, .y = 2 }, .fill = .solid };
    if (line.from.add(.{ .x = 1 }).x != 2) return error.Wrong;
    if (line.from.y != 2 or line.to.x != 0) return error.Wrong;
    var len: usize = 0;
    const bytes = drawing_unit(&len);
    if (len < 100 or bytes[0] != 1) return error.Wrong;
}
