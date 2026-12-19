//! Deep copies against Zig's own extern structs of the same layout.

const std = @import("std");
const testing = std.testing;

const skry = @import("skry_lang");
const Unit = skry.Unit;
const Value = @import("Value.zig");
const copy = @import("copy.zig");
const platform = @import("native.zig").platform;

const source =
    \\namespace C;
    \\struct Node { value: u32, next: ?*Node, name: cstring }
    \\enum Kind: u8 { leaf, node }
    \\union Either: Kind { leaf: u32, node: *Node }
    \\struct Holder {
    \\    head: *Node, text: string, numbers: []u32, raw: [*]u8, any: *void, either: Either,
    \\    maybe: ?*Node, nodes: [2]*Node,
    \\}
    \\struct Counted { n: u32, items: [n]*Node }
;

const Node = extern struct { value: u32, next: ?*Node, name: ?[*:0]const u8 };
const Either = extern struct { tag: u8, payload: extern union { leaf: u32, node: *Node } };
const Holder = extern struct {
    head: *Node,
    text: extern struct { ptr: ?[*]const u8, len: usize },
    numbers: extern struct { ptr: ?[*]u32, len: usize },
    raw: [*]u8,
    any: *anyopaque,
    either: Either,
    maybe: ?*Node,
    nodes: [2]*Node,
};

const Checked = struct {
    arena: std.heap.ArenaAllocator,
    unit: Unit,

    fn value(c: *Checked, name: []const u8, ptr: *anyopaque) Value {
        return .at(&c.unit, c.unit.variant(platform.?, &.{}).?, c.unit.decl(c.unit.find(name).?).type.?, ptr);
    }
};

fn checked() !Checked {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var diagnostics: std.ArrayList(skry.CheckDiagnostic) = .empty;
    const unit = skry.check(arena.allocator(), &.{.{ .path = "c.skry", .source = source }}, .{}, &diagnostics) catch |err| {
        for (diagnostics.items) |d| std.debug.print("{d}: {s}\n", .{ d.at, d.message });
        return err;
    };
    return .{ .arena = arena, .unit = unit };
}

test "a copy follows pointers, strings and slices, once each, and keeps what has no length" {
    if (platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.arena.deinit();
    var a: Node = .{ .value = 1, .next = null, .name = "a" };
    var b: Node = .{ .value = 2, .next = &a, .name = "b" };
    a.next = &b;
    var numbers = [_]u32{ 10, 20, 30 };
    var raw = [_]u8{ 1, 2 };
    var h: Holder = .{
        .head = &a,
        .text = .{ .ptr = "text", .len = 4 },
        .numbers = .{ .ptr = &numbers, .len = numbers.len },
        .raw = &raw,
        .any = &raw,
        .either = .{ .tag = 1, .payload = .{ .node = &b } },
        .maybe = null,
        .nodes = .{ &b, &a },
    };
    var got = try copy.copy(testing.allocator, c.value("C.Holder", &h), .{});
    defer got.deinit();
    const h2: *Holder = @ptrCast(@alignCast(got.value.ptr));

    // The cycle's copied once
    try testing.expect(h2.head != &a);
    try testing.expectEqual(1, h2.head.value);
    try testing.expectEqual(2, h2.head.next.?.value);
    try testing.expectEqual(h2.head, h2.head.next.?.next.?);
    try testing.expectEqual(h2.head.next.?, h2.either.payload.node);
    try testing.expectEqual(h2.head.next.?, h2.nodes[0]);
    try testing.expectEqual(h2.head, h2.nodes[1]);
    try testing.expectEqual(null, h2.maybe);

    // Strings and slices get their own copies
    try testing.expect(h2.head.name.? != a.name.?);
    try testing.expectEqualStrings("b", std.mem.span(h2.head.next.?.name.?));
    try testing.expect(h2.text.ptr.? != h.text.ptr.?);
    try testing.expectEqualStrings("text", h2.text.ptr.?[0..h2.text.len]);
    numbers[0] = 99;
    try testing.expectEqualSlices(u32, &.{ 10, 20, 30 }, h2.numbers.ptr.?[0..h2.numbers.len]);

    // No length, so the address stays
    try testing.expectEqual(h.raw, h2.raw);
    try testing.expectEqual(h.any, h2.any);
}

test "copyIn copies into an arena used again, with one scratch" {
    if (platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.arena.deinit();
    var scratch: copy.Scratch = .{};
    defer scratch.deinit(testing.allocator);
    var into: std.heap.ArenaAllocator = .init(testing.allocator);
    defer into.deinit();
    var a: Node = .{ .value = 7, .next = null, .name = "a" };
    var b: Node = .{ .value = 8, .next = &a, .name = "b" };
    for (0..3) |_| {
        _ = into.reset(.retain_capacity);
        const got = try copy.copyIn(testing.allocator, into.allocator(), c.value("C.Node", &b), .{}, &scratch);
        const b2: *Node = @ptrCast(@alignCast(got.ptr));
        try testing.expect(b2 != &b and b2.next.? != &a);
        try testing.expectEqual(7, b2.next.?.value);
        try testing.expectEqualStrings("a", std.mem.span(b2.next.?.name.?));
    }
}

test "a counted array is copied with what it holds" {
    if (platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.arena.deinit();
    var a: Node = .{ .value = 5, .next = null, .name = null };
    const Counted = extern struct { n: u32, items: [2]*Node };
    var x: Counted = .{ .n = 2, .items = .{ &a, &a } };
    var got = try copy.copy(testing.allocator, c.value("C.Counted", &x), .{});
    defer got.deinit();
    const x2: *Counted = @ptrCast(@alignCast(got.value.ptr));
    try testing.expect(x2.items[0] != &a);
    try testing.expectEqual(5, x2.items[1].value);
    try testing.expectEqual(x2.items[0], x2.items[1]);
}

test "what can't be read fails the copy" {
    if (platform == null) return error.SkipZigTest;
    var c = try checked();
    defer c.arena.deinit();
    var a: Node = .{ .value = 1, .next = null, .name = null };
    var b: Node = .{ .value = 2, .next = &a, .name = null };
    const Only = struct {
        fn check(ctx: ?*anyopaque, address: u64, _: u64) bool {
            return address == @intFromPtr(ctx);
        }
    };
    var got = copy.copy(testing.allocator, c.value("C.Node", &b), .{ .readable = .{ .ctx = &b, .check = &Only.check } });
    if (got) |*g| g.deinit() else |_| {}
    try testing.expectError(error.Unreadable, got);
}
