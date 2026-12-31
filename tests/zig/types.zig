//! Compiles the generated file and tries each kind of type.

const std = @import("std");
const unit = @import("unit");
const Example = unit.Example;

comptime {
    @import("refall.zig").refAll(unit);
}

// A union's constant is its tag and member
comptime {
    std.debug.assert(Example.picked.tag == .int and Example.picked.payload.int == 7);
    std.debug.assert(Example.unset.tag == .none);
}

// A bitfield's constants are declared inside it
comptime {
    std.debug.assert(@as(u16, @bitCast(Example.Flags.busy)) == 0x101B);
    std.debug.assert(Example.Flags.enabled.on and Example.Flags.enabled.level == 0);
    std.debug.assert(@as(u16, @bitCast(Example.Flags.top)) == 0xF000);
    std.debug.assert(@as(u16, @bitCast(Example.Flags.top.with(.{ .on = true }))) == 0xF001);
}

// A big-endian struct's bytes are in a file's order, its values as usual
comptime {
    const h: Example.Header = .{ .count = .of(2) };
    if (h.magic.get() != 0x01020304 or h.order.get() != .first or !h.flags.get().last or h.scale.get() != 1.5 or h.sizes[1].get() != -2 or h.count.get() != 2) @compileError("a default");
    if (@as([4]u8, @bitCast(h.magic.swapped))[0] != 1 or @as(u32, @bitCast(h.scale.swapped)) != 0xC03F) @compileError("its bytes");
    if (Example.header.magic.get() != 5 or Example.header.order.get() != .second or Example.header.wide.get() != 7) @compileError("a constant");
    var half: Example.Half = .{ .little = 1 };
    half.big.set(3);
    if (half.big.swapped != 3 << 24) @compileError("one field");
}

// A 16-bit float is Zig's own
comptime {
    const h = Example.halves;
    if (Example.half != -1.5 or h.one != 1 or h.color[2] != 65504 or h.big.get() != 1.5 or h.maybe.get().? != 0.25) @compileError("a half");
}

// Links to different rows are different types, and say which row
comptime {
    const To = @FieldType(Example.Item, "category");
    const Back = @FieldType(Example.Category, "best");
    if (To == Back or To.skry_args[0] != Example.Category or Back.skry_args[0] != Example.Item or To.skry_args[1] != u8) @compileError("a link");
    if (@sizeOf(To) != 1 or @sizeOf(Example.Item) != 8) @compileError("a link's size");
}

export fn example_use() i32 {
    var flags: Example.Flags = .{ .on = false, .level = 0, .job = 0, .last = false };
    flags.level = 5;
    const tagged: Example.Tagged = .{ .tag = .float, .payload = .{ .float = 1.0 } };
    var builtins = std.mem.zeroes(Example.Builtins);
    builtins.got = .from(7);
    builtins.hp = .from(@as(?u32, 3));
    const got = builtins.got.get() catch return -1;
    builtins.got.@"error" = .busy;
    _ = builtins.got.get() catch |err| if (err != error.busy) return -2;
    const items = Example.primes.slice();
    if (Example.shelf.books.slice()[1].pages != 20) return -7;
    // Text as a Zig slice
    var text = std.mem.zeroes(Example.Text);
    text.s = .from("hi");
    const sentinel: [:0]const u8 = "abc";
    text.s = .from(sentinel);
    const c_text: [*:0]const u8 = "abcd";
    text.s = .from(c_text);
    const missing: ?[]const u8 = null;
    if (unit.skry.String.from(missing).optional() != null) return -3;
    // Errors as Zig errors
    builtins.got = .from(error.denied);
    if (builtins.got.@"error" != .denied) return -4;
    const fine: Example.Fail.Error!void = {};
    if (@backingInt(Example.Fail.from(fine)) != 0) return -5;
    if (text.s.slice().len != 4) return -6;
    // As a Zig union, and back
    switch (tagged.get().?) {
        .float => |f| if (f != 1.0) return -7,
        else => return -7,
    }
    if (Example.Tagged.of(.{ .int = 3 }).payload.int != 3 or Example.Tagged.of(.none).tag != .none) return -8;
    var unknown = tagged;
    @as(*u8, @ptrCast(&unknown.tag)).* = 9;
    if (unknown.get() != null) return -9;
    var words = [_]u16{ 0, 0x0201 };
    const header: *Example.Header = @ptrCast(@alignCast(&words));
    _ = header.items();
    return @as(i32, flags.level) + @as(i32, @intFromFloat(tagged.payload.float)) + @as(i32, @intCast(got)) + @as(i32, @intCast(builtins.hp.get().? + Example.count + items[2]));
}
