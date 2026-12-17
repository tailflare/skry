//! The `stack` library that stack.zig links.

const unit = @import("unit");
const skry = unit.skry;
const Stack = unit.Stack;

export fn maybe(count: skry.Opt(u32), scale: skry.Opt(f64)) callconv(skry.system) u32 {
    return (count.get() orelse 0) + @as(u32, @intFromFloat(scale.get() orelse 0));
}

export fn outcome(got: skry.Result(Stack.Fail, u64), done: Stack.Fail) callconv(skry.system) u32 {
    return @as(u32, @intCast(got.value)) + @backingInt(got.@"error") + @backingInt(done);
}

export fn quick(a: u32, b: u8, c: u32) callconv(skry.fastcall) u32 {
    return a + b + c;
}

export fn wide(a: u32, b: f64, c: u8) callconv(skry.vectorcall) u32 {
    return a + @as(u32, @intFromFloat(b)) + c;
}

export fn method(self: *u32, add: u32) callconv(skry.thiscall) u32 {
    return self.* + add;
}
