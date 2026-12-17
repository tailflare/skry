//! Compares values with their copies.

const std = @import("std");
const testing = std.testing;

const skry = @import("skry_lang");
const Unit = skry.Unit;
const Value = @import("Value.zig");
const copy = @import("copy.zig");
const equal = @import("equal.zig").equal;
const platform = @import("native.zig").platform;

const source =
    \\namespace E;
    \\struct Node { value: u8, weight: u32, name: cstring }
    \\enum Kind: u8 { nothing, number, node }
    \\union Either: Kind { nothing, number: u32, node: *Node }
    \\struct Holder { text: string, numbers: []u32, names: []string, either: Either, maybe: ?f32, node: ?*Node, any: *void }
;

const Text = extern struct { ptr: ?[*]const u8, len: usize };
const Node = extern struct { value: u8, weight: u32, name: ?[*:0]const u8 };
const Holder = extern struct {
    text: Text,
    numbers: extern struct { ptr: ?[*]u32, len: usize },
    names: extern struct { ptr: ?[*]Text, len: usize },
    either: extern struct { tag: u8, payload: extern union { number: u32, node: *Node } },
    maybe: extern struct { value: f32, is: bool },
    node: ?*Node,
    any: *anyopaque,
};

test "a value is the same as its copy, till any of it isn't" {
    if (platform == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(skry.CheckDiagnostic) = .empty;
    const u = try skry.check(arena.allocator(), &.{.{ .path = "e.skry", .source = source }}, .{}, &diagnostics);

    var node: Node = undefined;
    @memset(std.mem.asBytes(&node), 0xAA);
    node.value = 1;
    node.weight = 2;
    node.name = "node";
    var numbers = [_]u32{ 1, 2 };
    var names = [_]Text{ .{ .ptr = "a", .len = 1 }, .{ .ptr = "b", .len = 1 } };
    var any: u8 = 0;
    var h: Holder = undefined;
    @memset(std.mem.asBytes(&h), 0xAA);
    h.text = .{ .ptr = "text", .len = 4 };
    h.numbers = .{ .ptr = &numbers, .len = 2 };
    h.names = .{ .ptr = &names, .len = 2 };
    h.either = .{ .tag = 2, .payload = .{ .node = &node } };
    h.maybe = .{ .value = 0.5, .is = true };
    h.node = &node;
    h.any = &any;
    const x: Value = .at(&u, u.variant(platform.?, &.{}).?, u.decl(u.find("E.Holder").?).type.?, &h);
    var copied = try copy.copy(testing.allocator, x, .{});
    defer copied.deinit();
    const y = copied.value;
    const to: *Holder = @ptrCast(@alignCast(y.ptr));
    try testing.expect(try equal(x, y));

    // Padding doesn't count
    @as([*]u8, @ptrCast(to.node.?))[1] = 0x55;
    try testing.expect(try equal(x, y));

    to.node.?.weight = 3;
    try testing.expect(!try equal(x, y));
    to.node.?.weight = 2;
    to.numbers.ptr.?[1] = 3;
    try testing.expect(!try equal(x, y));
    to.numbers.ptr.?[1] = 2;
    to.names.ptr.?[1].ptr = "c";
    try testing.expect(!try equal(x, y));
    to.names.ptr.?[1].ptr = "b";
    to.text.len = 3;
    try testing.expect(!try equal(x, y));
    to.text.len = 4;
    to.maybe.is = false;
    try testing.expect(!try equal(x, y));
    to.maybe = h.maybe;
    to.node = null;
    try testing.expect(!try equal(x, y));
    to.node = &node;
    to.any = &node;
    try testing.expect(!try equal(x, y));
    to.any = &any;
    to.either = .{ .tag = 1, .payload = .{ .number = 4 } };
    try testing.expect(!try equal(x, y));
    h.either = to.either;
    try testing.expect(try equal(x, y));
}
