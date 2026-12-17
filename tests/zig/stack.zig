//! Linked exports with optionals and error unions. Only links if Zig's names match stack_lib.zig's.

const unit = @import("unit");
const Stack = unit.Stack;

pub fn main() u8 {
    var base: u32 = 4;
    if (Stack.quick(1, 2, 4) != 7) return 3;
    if (Stack.wide(1, 2.0, 4) != 7) return 4;
    if (Stack.method(&base, 3) != 7) return 5;
    if (Stack.maybe(.from(@as(u32, 3)), .from(@as(f64, 4.0))) != 7) return 1;
    if (Stack.outcome(.from(@as(u64, 5)), .busy) != 7) return 2;
    return 0;
}
