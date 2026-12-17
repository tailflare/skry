//! A program's own type for `Shapes.Point`.

pub const Point = extern struct {
    x: i32 = 0,
    y: i32 = 0,

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
};
