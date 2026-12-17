//! Calls fn values and traits through their tables, like compiled code does.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

const skry = @import("skry_lang");
const Unit = skry.Unit;
const dyn = @import("root.zig");
const Wrapper = dyn.Wrapper;

const source =
    \\namespace W;
    \\struct Span { lo: u32, hi: u32 }
    \\type Area = fn(scale: f32, n: i32) f64;
    \\trait Shape { fn area(scale: f32) f32; static fn version() u32; }
    \\trait Solid: Shape { fn volume(n: u32) u64; }
    \\trait Maker { fn swap(from: Shape) Shape; }
    \\[Virtual, Thiscall] trait Entity { fn tick(dt: f32) void; [Slot(3)] fn span(n: u32) Span; }
;

const Span = extern struct { lo: u32, hi: u32 };
const thiscall: std.builtin.CallingConvention = if (builtin.cpu.arch == .x86) .{ .x86_thiscall = .{} } else .c;

const Checked = struct {
    arena: std.heap.ArenaAllocator,
    unit: Unit,
    variant: usize,
    stubs: dyn.Stubs = .{},

    fn deinit(c: *Checked) void {
        c.stubs.deinit(testing.allocator);
        c.arena.deinit();
    }
};

fn checked() !Checked {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var diagnostics: std.ArrayList(skry.CheckDiagnostic) = .empty;
    const unit = skry.check(arena.allocator(), &.{.{ .path = "w.skry", .source = source }}, .{}, &diagnostics) catch |err| {
        for (diagnostics.items) |d| std.debug.print("{d}: {s}\n", .{ d.at, d.message });
        return err;
    };
    return .{ .arena = arena, .unit = unit, .variant = unit.variant(dyn.platform.?, &.{}).? };
}

/// What was called and dropped last.
const Seen = struct {
    slot: u32 = 99,
    dropped: bool = false,
    float: f32 = 0,
    int: u32 = 0,
};

fn arg(comptime T: type, args: []const *anyopaque, i: usize) T {
    return @as(*const T, @ptrCast(@alignCast(args[i]))).*;
}

fn out(comptime T: type, result: *anyopaque, v: T) void {
    @as(*T, @ptrCast(@alignCast(result))).* = v;
}

test "a fn value calls its handler, and its holder drops it" {
    if (dyn.platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.deinit();
    const H = struct {
        fn handle(data: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
            const seen: *Seen = @ptrCast(@alignCast(data));
            seen.slot = slot;
            out(f64, result, arg(f32, args, 0) * @as(f64, @floatFromInt(arg(i32, args, 1))));
        }
        fn dropped(data: ?*anyopaque) void {
            @as(*Seen, @ptrCast(@alignCast(data))).dropped = true;
        }
    };
    var seen: Seen = .{};
    const sig = c.unit.typeOf(c.unit.decl(c.unit.find("W.Area").?).kind.alias).function;
    const w = try Wrapper.fnValue(testing.allocator, &c.stubs, &c.unit, c.variant, sig, &H.handle, &seen, &H.dropped);
    defer w.destroy(testing.allocator, &c.stubs);
    const self, const table_at = w.pair();
    const Table = extern struct {
        drop: *const fn (?*anyopaque) callconv(.c) void,
        call: *const fn (?*anyopaque, f32, i32) callconv(.c) f64,
    };
    const table: *const Table = @ptrFromInt(table_at);
    try testing.expectEqual(-7.5, table.call(@ptrFromInt(self), 2.5, -3));
    try testing.expectEqual(0, seen.slot);
    table.drop(@ptrFromInt(self));
    try testing.expect(seen.dropped);
}

test "a Skry trait's table nests its base's, static functions taking no data" {
    if (dyn.platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.deinit();
    const H = struct {
        fn handle(data: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
            const seen: *Seen = @ptrCast(@alignCast(data));
            seen.slot = slot;
            switch (slot) {
                0 => out(f32, result, arg(f32, args, 0) * 2),
                1 => out(u32, result, 7),
                2 => out(u64, result, @as(u64, arg(u32, args, 0)) << 33),
                else => unreachable,
            }
        }
    };
    var seen: Seen = .{};
    const w = try Wrapper.trait(testing.allocator, &c.stubs, &c.unit, c.variant, c.unit.find("W.Solid").?, &H.handle, &seen);
    defer w.destroy(testing.allocator, &c.stubs);
    const self_at, const table_at = w.pair();
    const self: ?*anyopaque = @ptrFromInt(self_at);
    const Table = extern struct {
        area: *const fn (?*anyopaque, f32) callconv(.c) f32,
        version: *const fn () callconv(.c) u32,
        volume: *const fn (?*anyopaque, u32) callconv(.c) u64,
    };
    const table: *const Table = @ptrFromInt(table_at);
    try testing.expectEqual(3, table.area(self, 1.5));
    try testing.expectEqual(0, seen.slot);
    try testing.expectEqual(7, table.version());
    try testing.expectEqual(1, seen.slot);
    try testing.expectEqual(5 << 33, table.volume(self, 5));
    try testing.expectEqual(2, seen.slot);
}

test "a Skry trait's object passes and comes back by value" {
    if (dyn.platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.deinit();
    const Object = extern struct { self: usize, table: usize };
    const H = struct {
        fn handle(_: ?*anyopaque, _: u32, args: []const *anyopaque, result: *anyopaque) void {
            const from = arg(Object, args, 0);
            out(Object, result, .{ .self = from.table, .table = from.self });
        }
    };
    const w = try Wrapper.trait(testing.allocator, &c.stubs, &c.unit, c.variant, c.unit.find("W.Maker").?, &H.handle, null);
    defer w.destroy(testing.allocator, &c.stubs);
    const self_at, const table_at = w.pair();
    const Table = extern struct { swap: *const fn (?*anyopaque, Object) callconv(.c) Object };
    const table: *const Table = @ptrFromInt(table_at);
    try testing.expectEqual(Object{ .self = 2, .table = 1 }, table.swap(@ptrFromInt(self_at), .{ .self = 1, .table = 2 }));
}

test "a Virtual object's table, gaps and all, structs coming back as MSVC's do" {
    if (dyn.platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.deinit();
    const H = struct {
        fn handle(data: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
            const seen: *Seen = @ptrCast(@alignCast(data));
            seen.slot = slot;
            switch (slot) {
                0 => seen.float = arg(f32, args, 0),
                3 => out(Span, result, .{ .lo = arg(u32, args, 0), .hi = arg(u32, args, 0) + 10 }),
                else => unreachable,
            }
        }
    };
    var seen: Seen = .{};
    const w = try Wrapper.trait(testing.allocator, &c.stubs, &c.unit, c.variant, c.unit.find("W.Entity").?, &H.handle, &seen);
    defer w.destroy(testing.allocator, &c.stubs);
    const this: *anyopaque = @ptrFromInt(w.object());
    const windows = builtin.os.tag == .windows;
    // Zig's x86 thiscall returns structs wrong: https://codeberg.org/ziglang/zig/issues/38003
    const pointer = windows or builtin.cpu.arch == .x86;
    const Table = extern struct {
        tick: *const fn (*anyopaque, f32) callconv(thiscall) void,
        gap1: usize,
        gap2: usize,
        span: if (pointer) *const fn (*anyopaque, *Span, u32) callconv(thiscall) *Span else *const fn (*anyopaque, u32) callconv(thiscall) Span,
    };
    const table = @as(*const *const Table, @ptrCast(@alignCast(this))).*;
    try testing.expectEqual(0, table.gap1);
    table.tick(this, 0.5);
    try testing.expectEqual(0.5, seen.float);
    if (pointer) {
        var s: Span = undefined;
        try testing.expectEqual(&s, table.span(this, &s, 4));
        try testing.expectEqual(Span{ .lo = 4, .hi = 14 }, s);
    } else try testing.expectEqual(Span{ .lo = 4, .hi = 14 }, table.span(this, 4));
    try testing.expectEqual(3, seen.slot);
}

test "a shared table serves many objects, each handler call getting its object's data first" {
    if (dyn.platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.deinit();
    const H = struct {
        fn handle(_: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
            const seen: *Seen = arg(*Seen, args, 0);
            seen.slot = slot;
            switch (slot) {
                0 => seen.dropped = true,
                1 => out(f64, result, arg(f32, args, 1) * @as(f64, @floatFromInt(arg(i32, args, 2)))),
                else => unreachable,
            }
        }
        fn shape(_: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
            switch (slot) {
                0 => out(f32, result, arg(*Seen, args, 0).float * arg(f32, args, 1)),
                1 => out(u32, result, 7),
                else => unreachable,
            }
        }
    };
    const sig = c.unit.typeOf(c.unit.decl(c.unit.find("W.Area").?).kind.alias).function;
    const w = try Wrapper.sharedFn(testing.allocator, &c.stubs, &c.unit, c.variant, sig, &H.handle, null);
    defer w.destroy(testing.allocator, &c.stubs);
    const Table = extern struct {
        drop: *const fn (?*anyopaque) callconv(.c) void,
        call: *const fn (?*anyopaque, f32, i32) callconv(.c) f64,
    };
    const table: *const Table = @ptrFromInt(w.tableAddress());
    var one: Seen = .{};
    var two: Seen = .{};
    try testing.expectEqual(-7.5, table.call(&one, 2.5, -3));
    try testing.expectEqual(1, one.slot);
    table.drop(&two);
    try testing.expect(two.dropped and !one.dropped);

    const s = try Wrapper.sharedTrait(testing.allocator, &c.stubs, &c.unit, c.variant, c.unit.find("W.Shape").?, &H.shape, null);
    defer s.destroy(testing.allocator, &c.stubs);
    const Shape = extern struct {
        area: *const fn (?*anyopaque, f32) callconv(.c) f32,
        version: *const fn () callconv(.c) u32,
    };
    const shape: *const Shape = @ptrFromInt(s.tableAddress());
    one.float = 3;
    two.float = 5;
    try testing.expectEqual(6, shape.area(&one, 2));
    try testing.expectEqual(10, shape.area(&two, 2));
    try testing.expectEqual(7, shape.version());
}
