//! Fields that hold any struct, with the structs in another unit.

const std = @import("std");
const testing = std.testing;

const skry = @import("skry_lang");
const Unit = skry.Unit;
const Value = @import("Value.zig");
const copy = @import("copy.zig");
const equal = @import("equal.zig").equal;
const fill = @import("fill.zig");
const json = @import("json.zig");
const platform = @import("native.zig").platform;

const Both = struct {
    arena: std.heap.ArenaAllocator,
    chains: Unit,
    solvers: Unit,

    fn init(b: *Both) !void {
        b.arena = .init(testing.allocator);
        errdefer b.arena.deinit();
        b.chains = try check(b.arena.allocator(), "[On(struct)] attribute Solver {}\nstruct Chain { bones: u32 = 3, solver: any Solver }");
        b.solvers = try check(b.arena.allocator(), "struct Near { name: string, by: f32 = 0.5 }");
        b.chains.finder = .{ .ctx = b, .find = find };
    }

    fn check(a: std.mem.Allocator, source: []const u8) !Unit {
        var diagnostics: std.ArrayList(skry.CheckDiagnostic) = .empty;
        return skry.check(a, &.{.{ .path = "a.skry", .source = source }}, .{}, &diagnostics) catch |err| {
            for (diagnostics.items) |d| std.debug.print("{d}: {s}\n", .{ d.at, d.message });
            return err;
        };
    }

    fn find(ctx: ?*anyopaque, from: *const Unit, variant: usize, name: []const u8, hash: ?u64) ?Unit.Struct {
        const b: *Both = @ptrCast(@alignCast(ctx.?));
        std.debug.assert(from == &b.chains);
        return b.solvers.findStruct(variant, name, hash);
    }

    fn read(b: *Both, text: []const u8) !Value {
        const t = b.chains.decl(b.chains.find("Chain").?).type.?;
        return json.read(b.arena.allocator(), &b.chains, b.chains.variant(platform.?, &.{}).?, t, text, null);
    }

    fn expect(b: *Both, text: []const u8, x: Value) !void {
        var out: std.Io.Writer.Allocating = .init(b.arena.allocator());
        try json.write(&out.writer, x, .{});
        try testing.expectEqualStrings(text, out.written());
    }
};

test "any struct is read, written, compared and copied as its type in another unit" {
    if (platform == null) return error.SkipZigTest;
    var b: Both = undefined;
    try b.init();
    defer b.arena.deinit();
    const text =
        \\{"bones":3,"solver":{"type":"Near","value":{"name":"left","by":0.5}}}
    ;
    const x = try b.read("{\"solver\":{\"type\":\"Near\",\"value\":{\"name\":\"left\"}}}");
    try b.expect(text, x);
    const solver = try x.get("solver");
    try testing.expectEqual(.any, solver.kind());
    const held = (try solver.held()).?;
    try testing.expectEqual(&b.solvers, held.unit);

    var made = try copy.copy(testing.allocator, x, .{});
    defer made.deinit();
    try testing.expect(try equal(x, made.value));
    try (try held.get("by")).setFloat(2);
    try testing.expect(!try equal(x, made.value));
    try b.expect(text, made.value);
    try testing.expect(!copy.plain(x.unit, x.type));
}

test "an any with none, or with a type that isn't here" {
    if (platform == null) return error.SkipZigTest;
    var b: Both = undefined;
    try b.init();
    defer b.arena.deinit();
    const none = try b.read("{}");
    try testing.expectEqual(null, try (try none.get("solver")).heldName());
    try b.expect("{\"bones\":3,\"solver\":null}", none);
    const gone = try b.read("{\"solver\":{\"type\":\"Far\",\"value\":{\"x\":1}}}");
    try testing.expectEqual(null, try (try gone.get("solver")).held());
    try b.expect("{\"bones\":3,\"solver\":{\"type\":\"Far\"}}", gone);
    try testing.expect(!try equal(none, gone));
    var made = try copy.copy(testing.allocator, gone, .{});
    defer made.deinit();
    try testing.expect(try equal(gone, made.value));

    // Another version of a struct can't be read as this one
    const near = try fill.make(b.arena.allocator(), &b.solvers, none.variant, b.solvers.decl(b.solvers.find("Near").?).type.?);
    const solver = try none.get("solver");
    try solver.hold(near);
    try testing.expect(try solver.held() != null);
    try solver.holdNamed("Near", 1, @intFromPtr(near.ptr));
    try testing.expectEqual(null, try solver.held());
}
