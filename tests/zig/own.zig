//! A program's own types for `Shapes.Point`, `Shapes.Shade` and `Shapes.Tint`.

pub const Point = extern struct {
    x: i32 = 0,
    y: i32 = 0,

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
};

pub const Shade = enum(u8) { light = 1, dark = 4 };

pub const Tint = extern struct { level: u8 = 3, mix: [2]f32 = .{ 0.5, 1 }, shade: Shade = .dark };
