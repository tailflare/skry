//! A type's base's functions as its own, for generators. The unit has each once, on the type that declares it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Unit = @import("Unit.zig");

/// `u` with each struct and opaque given its bases' functions that take `this`, but for those it has a name for already.
pub fn inherited(a: Allocator, u: *const Unit) Allocator.Error!*const Unit {
    for (0..u.decls.len) |i| {
        if (u.baseOf(@fromBackingInt(@intCast(i))) != null) break;
    } else return u;
    var g: Giving = .{ .a = a, .u = u };
    try g.decls.appendSlice(a, u.decls);
    try g.types.appendSlice(a, u.types);
    for (u.types, 0..) |t, i| if (t == .pointer and isPlain(t.pointer)) try g.pointers.put(a, t.pointer.child, @fromBackingInt(@intCast(i)));
    for (u.decls, 0..) |d, i| {
        try g.names.put(a, try g.keyOf(d, d.name), {});
        if (!u.isMember(@fromBackingInt(@intCast(i)))) continue;
        try g.add(d.owner.?, @fromBackingInt(@intCast(i)));
    }
    for (0..u.decls.len) |i| try g.give(@fromBackingInt(@intCast(i)));
    const out = try a.create(Unit);
    out.* = u.*;
    out.decls = g.decls.items;
    out.types = g.types.items;
    return out;
}

const Giving = struct {
    a: Allocator,
    u: *const Unit,
    decls: std.ArrayList(Unit.Decl) = .empty,
    types: std.ArrayList(Unit.Type) = .empty,

    /// Plain pointers, by what they point at.
    pointers: std.hash_map.Auto(Unit.TypeId, Unit.TypeId) = .empty,

    names: std.hash_map.String(void) = .empty,
    members: std.hash_map.Auto(Unit.DeclId, std.ArrayList(Unit.DeclId)) = .empty,
    done: std.hash_map.Auto(Unit.DeclId, void) = .empty,

    fn give(g: *Giving, id: Unit.DeclId) Allocator.Error!void {
        const base = g.u.baseOf(id) orelse return;
        if ((try g.done.getOrPut(g.a, id)).found_existing) return;
        try g.give(base);
        const from = g.members.get(base) orelse return;
        const d = g.u.decl(id);
        const pointer = try g.pointerTo(d.type orelse return);
        const prefix = g.u.decl(base).name.len + 1;
        for (from.items) |m| {
            var made = g.decls.items[@backingInt(m)];
            made.name = try std.fmt.allocPrint(g.a, "{s}.{s}", .{ d.name, made.name[prefix..] });
            const got = try g.names.getOrPut(g.a, try g.keyOf(d.*, made.name));
            if (got.found_existing) continue;
            const f = &made.kind.function;
            f.signature.params = try g.taking(f.signature.params, pointer);
            if (f.after) |*after| after.params = try g.taking(after.params, pointer);
            if (f.base == null) f.base = m;
            made.visibility = d.visibility;
            made.only = try g.both(made.only, d.only);
            made.owner = id;
            const copy: Unit.DeclId = @fromBackingInt(@intCast(g.decls.items.len));
            try g.decls.append(g.a, made);
            try g.add(id, copy);
        }
    }

    fn add(g: *Giving, of: Unit.DeclId, id: Unit.DeclId) Allocator.Error!void {
        const got = try g.members.getOrPut(g.a, of);
        if (!got.found_existing) got.value_ptr.* = .empty;
        try got.value_ptr.append(g.a, id);
    }

    /// `params` with `this` as `pointer`.
    fn taking(g: *Giving, params: []const Unit.Param, pointer: Unit.TypeId) Allocator.Error![]const Unit.Param {
        const out = try g.a.dupe(Unit.Param, params);
        out[0].type = pointer;
        return out;
    }

    fn pointerTo(g: *Giving, t: Unit.TypeId) Allocator.Error!Unit.TypeId {
        const got = try g.pointers.getOrPut(g.a, t);
        if (!got.found_existing) {
            got.value_ptr.* = @fromBackingInt(@intCast(g.types.items.len));
            try g.types.append(g.a, .{ .pointer = .{ .child = t } });
        }
        return got.value_ptr.*;
    }

    /// Two files can each have a private one of a name, and two libraries an internal one.
    fn keyOf(g: *Giving, d: Unit.Decl, name: []const u8) Allocator.Error![]const u8 {
        return switch (d.visibility) {
            .public => name,
            .internal => std.fmt.allocPrint(g.a, "L{?d}:{s}", .{ g.u.files[d.source.file].library, name }),
            .private => std.fmt.allocPrint(g.a, "{d}:{s}", .{ d.source.file, name }),
        };
    }

    fn both(g: *Giving, x: Unit.Variants, y: Unit.Variants) Allocator.Error!Unit.Variants {
        if (std.mem.eql(u64, x.words, y.words)) return x;
        const words = try g.a.alloc(u64, x.words.len);
        for (words, x.words, y.words) |*w, a, b| w.* = a & b;
        const written = if (x.written.len == 0 or std.mem.eql(u8, x.written, y.written)) y.written else if (y.written.len == 0) x.written else try std.fmt.allocPrint(g.a, "{s}, {s}", .{ x.written, y.written });
        return .{ .words = words, .written = written };
    }
};

fn isPlain(p: @FieldType(Unit.Type, "pointer")) bool {
    return !p.many and !p.constant and !p.@"volatile";
}

const tests = struct {
    test "a base's functions, on each type that comes from it" {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var problems: std.ArrayList(@import("run.zig").Problem) = .empty;
        const checked = try @import("run.zig").unitOf(a, &.{.{ .path = "t.skry", .source =
            \\opaque Object { [Export("e.dll")] fn name() u32; [Export("e.dll")] static fn count() u32; }
            \\opaque Component: Object { [Export("e.dll")] fn owner() *Object; }
            \\opaque Transform: Component { [Export("e.dll")] fn name() u32; }
            \\struct Box { x: u32, [Export("e.dll")] fn grow(by: u32) void; }
            \\struct Big: Box { y: u32 }
        }}, .{}, &problems);
        // The unit has them once
        for ([_][]const u8{ "Component.name", "Transform.owner", "Big.grow" }) |name| try testing.expectEqual(null, checked.find(name));
        const u = try inherited(a, &checked);
        const owner = u.decl(u.find("Transform.owner").?);
        try testing.expectEqual(u.find("Transform").?, u.typeOf(u.typeOf(owner.kind.function.signature.params[0].type).pointer.child).decl);
        try testing.expectEqual(u.find("Transform").?, owner.owner.?);
        try testing.expectEqual(u.find("Component.owner").?, owner.kind.function.base.?);
        try testing.expectEqual(u.find("Object.name").?, u.decl(u.find("Component.name").?).kind.function.base.?);
        try testing.expect(u.find("Big.grow") != null);
        try testing.expectEqual(null, u.find("Component.count"));
        // Its own comes first
        try testing.expectEqual(null, u.decl(u.find("Transform.name").?).kind.function.base);
    }
};

test {
    _ = tests;
}
