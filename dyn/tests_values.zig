//! Values read and written by their type, against Zig's own extern structs of the same layout.

const std = @import("std");
const testing = std.testing;

const skry = @import("skry_lang");
const Unit = skry.Unit;
const Value = @import("Value.zig");
const platform = @import("native.zig").platform;

const source =
    \\namespace V;
    \\enum Color: u8 { red = 1, green = 2 }
    \\bitfield Flags: u16 { on: bool, level: u8: 4, delta: i8: 3 }
    \\error Fail: u16 { missing = 1, denied }
    \\type Id: u32;
    \\struct Base { tag: u32 }
    \\struct Inner: Base { x: i16, y: f32 }
    \\union Tagged: Color { red: u32, green: f64 }
    \\type Call = fn(x: i32) i32;
    \\struct S {
    \\    a: u8, b: i32, c: ?u16, d: [3]i16, e: string, f: Color, g: Flags, h: ?*u32, i: []u8,
    \\    j: Inner, k: f64, n: cstring, r: Fail!u32, id: Id, t: Tagged, call: Call, w: ?Call,
    \\}
    \\struct Counted { n: u32, items: [n]u16 }
    \\enum Wide: u16 { one = 0x0102 }
    \\[BigEndian] struct File { n: u32, scale: f32 = 1.5, wide: Wide = one, flags: Flags, id: Id, each: [2]i16, items: [n]u16 }
;

const Inner = extern struct { tag: u32, x: i16, y: f32 };
const Tagged = extern struct { tag: u8, payload: extern union { red: u32, green: f64 } };
const Pair = extern struct { self: ?*anyopaque, table: ?*const anyopaque };

const S = extern struct {
    a: u8,
    b: i32,
    c: extern struct { v: u16, has: u8 },
    d: [3]i16,
    e: extern struct { ptr: ?[*]const u8, len: usize },
    f: u8,
    g: u16,
    h: ?*u32,
    i: extern struct { ptr: ?[*]u8, len: usize },
    j: Inner,
    k: f64,
    n: ?[*:0]const u8,
    r: extern struct { v: u32, e: u16 },
    id: u32,
    t: Tagged,
    call: Pair,
    w: Pair,
};

const Checked = struct {
    arena: std.heap.ArenaAllocator,
    unit: Unit,
    variant: usize,

    fn value(c: *Checked, name: []const u8, ptr: *anyopaque) Value {
        return .at(&c.unit, c.variant, c.unit.decl(c.unit.find(name).?).type.?, ptr);
    }
};

fn checked() !Checked {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var diagnostics: std.ArrayList(skry.CheckDiagnostic) = .empty;
    const unit = skry.check(arena.allocator(), &.{.{ .path = "v.skry", .source = source }}, .{}, &diagnostics) catch |err| {
        for (diagnostics.items) |d| std.debug.print("{d}: {s}\n", .{ d.at, d.message });
        return err;
    };
    return .{ .arena = arena, .unit = unit, .variant = unit.variant(platform.?, &.{}).? };
}

test "a struct's fields are where Zig puts them" {
    if (platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.arena.deinit();
    var s: S = std.mem.zeroes(S);
    const v = c.value("V.S", &s);
    try testing.expectEqual(Value.Kind.@"struct", v.kind());
    try testing.expectEqual(@sizeOf(S), v.size());
    inline for (@typeInfo(S).@"struct".field_names) |name| {
        const got = try v.get(name);
        try testing.expectEqual(@intFromPtr(&@field(s, name)), @intFromPtr(got.ptr));
    }
}

test "numbers, enums and thin types" {
    if (platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.arena.deinit();
    var s: S = std.mem.zeroes(S);
    s.a = 200;
    s.b = -7;
    s.k = 2.5;
    s.f = 2;
    s.id = 42;
    const v = c.value("V.S", &s);
    try testing.expectEqual(200, try (try v.get("a")).int());
    try testing.expectEqual(-7, try (try v.get("b")).int());
    try testing.expectEqual(2.5, try (try v.get("k")).float());
    try testing.expectEqualStrings("green", (try (try v.get("f")).member()).?);
    try testing.expectEqual(42, try (try (try v.get("id")).inner()).int());

    try (try v.get("b")).setInt(-123456);
    try testing.expectEqual(-123456, s.b);
    try testing.expectError(error.OutOfRange, (try v.get("a")).setInt(256));
    try testing.expectError(error.OutOfRange, (try v.get("a")).setInt(-1));
    try (try v.get("f")).setMember("red");
    try testing.expectEqual(1, s.f);
    try testing.expectError(error.Missing, (try v.get("f")).setMember("blue"));
    try (try v.get("k")).setFloat(-0.25);
    try testing.expectEqual(-0.25, s.k);
    try testing.expectError(error.WrongKind, (try v.get("k")).int());
    try testing.expectError(error.WrongKind, (try v.get("a")).get("x"));
}

test "bitfields, bases and tagged unions" {
    if (platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.arena.deinit();
    var s: S = std.mem.zeroes(S);
    // on: bit 0, level: bits 1-4, delta: bits 5-7, signed
    s.g = 1 | (9 << 1) | (0b110 << 5);
    s.j = .{ .tag = 3, .x = -2, .y = 1.5 };
    s.t = .{ .tag = 2, .payload = .{ .green = 4.5 } };
    const v = c.value("V.S", &s);
    const g = try v.get("g");
    try testing.expectEqual(1, try g.bits((try g.fieldIndex("on")).?));
    try testing.expectEqual(9, try g.bits((try g.fieldIndex("level")).?));
    try testing.expectEqual(-2, try g.bits((try g.fieldIndex("delta")).?));
    try g.setBits((try g.fieldIndex("delta")).?, 3);
    try g.setBits((try g.fieldIndex("level")).?, 15);
    try testing.expectEqual(1 | (15 << 1) | (3 << 5), s.g);
    try testing.expectError(error.OutOfRange, g.setBits((try g.fieldIndex("delta")).?, 4));

    const j = try v.get("j");
    try testing.expectEqual(3, try (try (try j.base()).?.get("tag")).int());
    try testing.expectEqual(-2, try (try j.get("x")).int());
    try testing.expectEqual(1.5, try (try j.get("y")).float());

    const t = try v.get("t");
    try testing.expectEqualStrings("green", (try (try t.base()).?.member()).?);
    try testing.expectEqual(4.5, try (try t.get("green")).float());
}

test "optionals, error unions, arrays, slices and strings" {
    if (platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.arena.deinit();
    var n: u32 = 77;
    var bytes = [_]u8{ 5, 6, 7 };
    var s: S = std.mem.zeroes(S);
    s.c = .{ .v = 9, .has = 1 };
    s.d = .{ -1, 2, -3 };
    s.e = .{ .ptr = "hello", .len = 5 };
    s.h = &n;
    s.i = .{ .ptr = &bytes, .len = bytes.len };
    s.n = "there";
    s.r = .{ .v = 0, .e = 2 };
    const v = c.value("V.S", &s);

    try testing.expectEqual(9, try (try (try v.get("c")).some()).?.int());
    try (try v.get("c")).setNone();
    try testing.expectEqual(0, s.c.has);
    try testing.expectEqual(null, try (try v.get("c")).some());
    try (try (try v.get("c")).setSome()).setInt(11);
    try testing.expectEqual(11, s.c.v);
    try testing.expectEqual(1, s.c.has);

    const h = (try (try v.get("h")).some()).?;
    try testing.expectEqual(77, try (try h.deref()).?.int());
    try (try h.deref()).?.setInt(78);
    try testing.expectEqual(78, n);
    try (try v.get("h")).setNone();
    try testing.expectEqual(null, s.h);

    const d = try v.get("d");
    try testing.expectEqual(3, try d.len());
    try testing.expectEqual(-3, try (try d.element(2)).int());
    try testing.expectError(error.OutOfRange, d.element(3));

    const i = try v.get("i");
    try testing.expectEqual(3, try i.len());
    try testing.expectEqual(7, try (try i.element(2)).int());
    try i.setSlice(@intFromPtr(&bytes), 2);
    try testing.expectEqual(2, s.i.len);
    // An empty one can be anywhere
    try i.setSlice(0, 0);
    try testing.expectError(error.OutOfRange, i.element(0));
    try i.setSlice(0, 1);
    try testing.expectError(error.Missing, i.element(0));

    try testing.expectEqualStrings("hello", (try (try v.get("e")).text()).?);
    try testing.expectEqualStrings("there", (try (try v.get("n")).text()).?);
    try (try v.get("n")).setAddress(0);
    try testing.expectEqual(null, try (try v.get("n")).text());

    const r = try v.get("r");
    try testing.expectEqualStrings("denied", (try (try r.failure()).member()).?);
    try (try r.failure()).setInt(0);
    try (try r.payload()).setInt(5);
    try testing.expectEqual(5, s.r.v);
    try testing.expectEqual(0, s.r.e);
}

test "fn values and counted arrays" {
    if (platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.arena.deinit();
    var s: S = std.mem.zeroes(S);
    var data: u8 = 0;
    const v = c.value("V.S", &s);
    try testing.expectEqual(Value.Kind.function, (try v.get("call")).kind());
    try (try v.get("call")).setPair(.{ .self = @intFromPtr(&data), .table = 0x1000 });
    try testing.expectEqual(@as(?*anyopaque, &data), s.call.self);
    try testing.expectEqual(null, try (try v.get("w")).some());
    try testing.expectError(error.WrongKind, (try v.get("w")).setPair(.{ .self = 0, .table = 0x2000 }));
    try (try (try v.get("w")).setSome()).setPair(.{ .self = 0, .table = 0x2000 });
    try testing.expect(try (try v.get("w")).some() != null);

    var buf: [8]u16 align(4) = .{ 0, 0, 10, 20, 30, 0, 0, 0 };
    @as(*u32, @ptrCast(&buf)).* = 3;
    const counted = c.value("V.Counted", &buf);
    const items = try counted.get("items");
    try testing.expectEqual(3, try items.len());
    try testing.expectEqual(30, try (try items.element(2)).int());
    try testing.expectError(error.OutOfRange, items.element(3));
}

test "a big-endian file's values" {
    var c = try checked();
    defer c.arena.deinit();
    var bytes align(4) = [_]u8{ 0, 0, 0, 2, 0x3F, 0xC0, 0, 0, 1, 2, 0, 3, 0, 0, 0, 9, 0xFF, 0xFE, 0, 5, 0, 1, 1, 0 };
    const x = c.value("V.File", &bytes);
    try testing.expectEqual(2, try (try x.get("n")).int());
    try testing.expectEqual(1.5, try (try x.get("scale")).float());
    try testing.expectEqualStrings("one", (try (try x.get("wide")).member()).?);
    const flags = try x.get("flags");
    try testing.expectEqual(1, try flags.bits(0));
    try testing.expectEqual(1, try flags.bits(1));
    try testing.expectEqual(9, try (try (try x.get("id")).inner()).int());
    try testing.expectEqual(-2, try (try (try x.get("each")).element(0)).int());
    const items = try x.get("items");
    try testing.expectEqual(2, try items.len());
    try testing.expectEqual(256, try (try items.element(1)).int());
    // Written the same way
    try (try items.element(1)).setInt(3);
    try flags.setBits(1, 5);
    try (try x.get("scale")).setFloat(2);
    try testing.expectEqualSlices(u8, &.{ 0, 3 }, bytes[22..24]);
    try testing.expectEqualSlices(u8, &.{ 0, 11 }, bytes[10..12]);
    try testing.expectEqualSlices(u8, &.{ 0x40, 0, 0, 0 }, bytes[4..8]);
}
