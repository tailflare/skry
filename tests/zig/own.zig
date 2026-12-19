//! A program's own types for `Shapes.Point` and `Shapes.Shade`.

pub const Point = extern struct {
    x: i32 = 0,
    y: i32 = 0,

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
};

pub const Shade = enum(u8) { light = 1, dark = 4 };
