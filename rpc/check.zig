//! What can be sent: only `async` functions with values and `fn`s of values. No pointers, objects or untagged types.

const std = @import("std");
const Unit = @import("skry_lang").Unit;

/// Why trait `d` can't be used remotely, or null if it can.
pub fn check(u: *const Unit, d: Unit.DeclId) ?[]const u8 {
    const x = u.decl(d);
    const t = switch (x.kind) {
        .trait => |t| t,
        else => return "it isn't a trait",
    };
    if (t.dispatch != .object) return "it isn't a Skry trait";
    if (x.generics.len > 0) return "it's generic";
    for (t.bases) |b| if (check(u, u.resolved(b).decl)) |why| return why;
    for (t.functions) |m| {
        if (m.static) return "a function is static";
        if (resultOf(u, m.signature.ret) == null) return "a function isn't async";
        if (m.signature.variadic) return "a function is variadic";
        for (m.signature.params) |p| switch (u.resolved(p.type)) {
            .function => |f| {
                if (u.resolved(f.ret) != .void) return "a fn parameter gives something back";
                for (f.params) |fp| if (!value(u, fp.type)) return "a fn parameter takes what can't cross";
            },
            else => if (!value(u, p.type)) return "a parameter is what can't cross",
        };
        const r = resultOf(u, m.signature.ret).?;
        if (r.value) |v| {
            const at = switch (u.resolved(v)) {
                .error_union => |eu| eu.payload,
                else => v,
            };
            if (u.resolved(at) != .void and !value(u, at)) return "a function gives what can't cross";
        }
    }
    return null;
}

/// A function's promise and the value in it. The value's null for `Done`.
pub const Result = struct { promise: Unit.DeclId, value: ?Unit.TypeId };

pub fn resultOf(u: *const Unit, ret: Unit.TypeId) ?Result {
    const d = switch (u.resolved(ret)) {
        .decl => |d| d,
        else => return null,
    };
    const x = u.decl(d);
    if (std.mem.eql(u8, x.name, "Skry.Done")) return .{ .promise = d, .value = null };
    const i = x.instance orelse return null;
    if (!std.mem.eql(u8, u.decl(i.of).name, "Skry.Promise")) return null;
    return .{ .promise = d, .value = i.args[0].type };
}

/// Whether a `t` can be sent as JSON.
fn value(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.resolved(t)) {
        .bool, .int, .float, .usize, .isize, .utf8, .utf16, .string => true,
        .optional => |c| value(u, c),
        .array => |a| a.count == null and value(u, a.child),
        .slice => |s| value(u, s.child),
        .decl => |d| switch (u.decl(d).kind) {
            .@"enum", .error_set, .bitfield => true,
            .thin => |th| value(u, th.backing),
            // Only a Blob's bytes are sent, not its owner
            .@"struct" => |c| std.mem.eql(u8, u.decl(d).name, "Skry.Blob") or fields(u, c),
            .@"union" => |c| c.base != null and fields(u, c),
            else => false,
        },
        else => false,
    };
}

fn fields(u: *const Unit, c: Unit.Container) bool {
    if (c.base) |b| if (u.resolved(b) == .decl and u.decl(u.resolved(b).decl).kind == .@"struct" and !value(u, b)) return false;
    for (c.fields) |f| if (f.type) |t| if (!value(u, t)) return false;
    return true;
}

const tests = struct {
    test "what crosses" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const lang = @import("skry_lang");
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        const u = try lang.check(arena.allocator(), &.{.{ .path = "r.skry", .source =
            \\struct Item { name: string, tags: []string, count: ?u32 }
            \\error Lost { gone }
            \\trait Good { async fn find(name: string, changed: fn(count: u32) void) Lost!Item; async fn put(item: Item) void; }
            \\trait Sync { fn find(name: string) Item; }
            \\trait Pointing { async fn find(at: *u8) void; }
            \\trait Holding { async fn find() Good; }
        }}, .{}, &diagnostics);
        try std.testing.expectEqual(null, check(&u, u.find("Good").?));
        try std.testing.expectEqualStrings("a function isn't async", check(&u, u.find("Sync").?).?);
        try std.testing.expectEqualStrings("a parameter is what can't cross", check(&u, u.find("Pointing").?).?);
        try std.testing.expectEqualStrings("a function gives what can't cross", check(&u, u.find("Holding").?).?);
    }
};

test {
    _ = tests;
}
