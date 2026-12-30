//! Keeps names unique in one scope of a generator's output, and tracks which get used.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Scope = @This();

a: Allocator,
parent: ?*Scope,

/// Each name and whether it's used. Reserved ones count as used.
names: std.array_hash_map.String(bool) = .empty,

pub fn root(a: Allocator) Scope {
    return .{ .a = a, .parent = null };
}

/// A scope inside this one, which can use a shorter-lived allocator.
pub fn child(s: *Scope, a: Allocator) Allocator.Error!*Scope {
    const c = try a.create(Scope);
    c.* = .{ .a = a, .parent = s };
    return c;
}

/// Takes a name the output already has.
pub fn reserve(s: *Scope, name: []const u8) Allocator.Error!void {
    try s.names.put(s.a, name, true);
}

/// Declares `name`, adding `_` if it's taken.
pub fn declare(s: *Scope, name: []const u8) Allocator.Error![]const u8 {
    var out = name;
    while (s.has(out)) out = try std.fmt.allocPrint(s.a, "{s}_", .{out});
    try s.names.put(s.a, out, false);
    return out;
}

/// Marks `name` as used, and gives it back.
pub fn use(s: *Scope, name: []const u8) []const u8 {
    var at: ?*Scope = s;
    while (at) |x| : (at = x.parent) if (x.names.getPtr(name)) |used| {
        used.* = true;
        break;
    };
    return name;
}

pub fn has(s: *const Scope, name: []const u8) bool {
    var at: ?*const Scope = s;
    while (at) |x| : (at = x.parent) if (x.names.contains(name)) return true;
    return false;
}

/// Declared names that nothing used.
pub fn unused(s: *const Scope, a: Allocator) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (s.names.keys(), s.names.values()) |n, used| if (!used) try out.append(a, n);
    return out.items;
}

const tests = struct {
    test "a name taken outside takes a `_`, and use is seen where it's declared" {
        var r: Scope = .root(std.testing.allocator);
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        r.a = arena.allocator();
        try r.reserve("format");
        const f = try r.child(r.a);
        try std.testing.expectEqualStrings("format_", try f.declare("format"));
        try std.testing.expectEqualStrings("n", try f.declare("n"));
        const inner = try f.child(r.a);
        _ = inner.use("n");
        try std.testing.expectEqual(1, (try f.unused(r.a)).len);
        try std.testing.expectEqualStrings("format_", (try f.unused(r.a))[0]);
    }
};

test {
    _ = tests;
}
