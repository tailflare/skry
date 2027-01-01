//! Finds what changed between two units, and whether old code still works with the new one.

const std = @import("std");
const Unit = @import("Unit.zig");

const Allocator = std.mem.Allocator;

pub const Changes = struct {
    /// What would break, each as a sentence.
    breaks: []const []const u8,

    /// Names that are only in the new one.
    added: []const []const u8,

    /// Whether nothing that matters changed.
    pub fn none(c: Changes) bool {
        return c.breaks.len == 0 and c.added.len == 0;
    }
};

/// Compares two units. The result's in `a`.
pub fn compare(a: Allocator, old: *const Unit, new: *const Unit) Allocator.Error!Changes {
    return compareWith(a, old, new, false);
}

/// Compares what both declare, as two libraries' units each have their own too, and their own target sets.
pub fn compareShared(a: Allocator, old: *const Unit, new: *const Unit) Allocator.Error!Changes {
    return compareWith(a, old, new, true);
}

/// Compares one declaration, at `x` in `old` and `y` in `new`.
pub fn compareDecl(a: Allocator, old: *const Unit, x: usize, new: *const Unit, y: usize) Allocator.Error!Changes {
    var c: Compare = .{ .a = a, .old = old, .new = new };
    try c.decl(&old.decls[x], &new.decls[y]);
    return .{ .breaks = c.breaks.items, .added = c.added.items };
}

fn compareWith(a: Allocator, old: *const Unit, new: *const Unit, shared: bool) Allocator.Error!Changes {
    var c: Compare = .{ .a = a, .old = old, .new = new };
    if (!shared and !c.sameVariants()) {
        try c.broke("the target sets have changed", .{});
        return .{ .breaks = c.breaks.items, .added = &.{} };
    }
    const olds = try names(a, old);
    const news = try names(a, new);
    for (olds.keys(), olds.values()) |key, i| {
        const x = &old.decls[i];
        const y = &new.decls[
            news.get(key) orelse {
                if (x.visibility == .public and !shared) try c.broke("`{s}` is gone", .{x.name});
                continue;
            }
        ];
        try c.decl(x, y);
    }
    if (!shared) for (news.keys(), news.values()) |key, i| if (!olds.contains(key) and new.decls[i].visibility == .public) try c.add("{s}", .{new.decls[i].name});
    return .{ .breaks = c.breaks.items, .added = c.added.items };
}

/// An attribute can have the same name as a type.
const Key = struct { attribute: bool, name: []const u8 };

const Names = std.array_hash_map.Custom(Key, usize, struct {
    pub fn hash(_: @This(), k: Key) u32 {
        return @truncate(std.hash.Wyhash.hash(@intFromBool(k.attribute), k.name));
    }

    pub fn eql(_: @This(), x: Key, y: Key, _: usize) bool {
        return x.attribute == y.attribute and std.mem.eql(u8, x.name, y.name);
    }
}, true);

/// Every declaration by name, apart from generic instances.
fn names(a: Allocator, u: *const Unit) Allocator.Error!Names {
    var out: Names = .empty;
    for (u.decls, 0..) |x, i| if (x.instance == null) try out.put(a, .{ .attribute = x.kind == .attribute, .name = x.name }, i);
    return out;
}

const Compare = struct {
    a: Allocator,
    old: *const Unit,
    new: *const Unit,
    breaks: std.ArrayList([]const u8) = .empty,
    added: std.ArrayList([]const u8) = .empty,

    fn broke(c: *Compare, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try c.breaks.append(c.a, try std.fmt.allocPrint(c.a, fmt, args));
    }

    fn add(c: *Compare, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try c.added.append(c.a, try std.fmt.allocPrint(c.a, fmt, args));
    }

    /// Both need the same variants, as everything's stored per variant.
    fn sameVariants(c: *const Compare) bool {
        if (c.old.variants.len != c.new.variants.len or c.old.targets.len != c.new.targets.len) return false;
        for (c.old.targets, c.new.targets) |x, y| {
            if (!std.mem.eql(u8, x.name, y.name) or x.tags.len != y.tags.len) return false;
            for (x.tags, y.tags) |s, t| if (!std.mem.eql(u8, s.name, t.name)) return false;
        }
        for (c.old.variants, c.new.variants) |x, y| if (x.platform != y.platform or !std.mem.eql(u32, x.tags, y.tags)) return false;
        return true;
    }

    fn decl(c: *Compare, x: *const Unit.Decl, y: *const Unit.Decl) Allocator.Error!void {
        // Built from the same Skry, whatever each unit lowers it to
        if (x.hash != 0 and x.hash == y.hash) return;
        const n = x.name;
        if (x.visibility == .public and y.visibility != .public) return c.broke("`{s}` is {t}", .{ n, y.visibility });
        if (std.meta.activeTag(x.kind) != std.meta.activeTag(y.kind)) return c.broke("`{s}` is {s}, not {s}", .{ n, kindName(y.kind), kindName(x.kind) });
        if (!c.same(x.only, y.only)) try c.broke("`{s}` is on other targets", .{n});
        if (!c.sameGenerics(x.generics, y.generics)) return c.broke("`{s}` takes other parameters", .{n});
        if (!c.sameAttributes(x.attributes, y.attributes)) try c.broke("`{s}` is laid out or called another way", .{n});
        switch (x.kind) {
            .@"struct" => |s| try c.container(n, s, y.kind.@"struct", .grows),
            .bitfield => |s| try c.container(n, s, y.kind.bitfield, .grows_freely),
            .@"union" => |s| try c.container(n, s, y.kind.@"union", .fixed),
            .attribute => |s| try c.container(n, .{ .fields = s.fields }, .{ .fields = y.kind.attribute.fields }, if (s.isLocator()) .fixed else .grows),
            .@"enum" => |e| try c.members(n, e, y.kind.@"enum"),
            .error_set => |e| try c.members(n, e, y.kind.error_set),
            .thin => |t| if (!c.sameType(t.backing, y.kind.thin.backing)) try c.broke("`{s}` is another type", .{n}),
            .alias => |t| if (!c.sameType(t, y.kind.alias)) try c.broke("`{s}` is another type", .{n}),
            .@"opaque" => |o| {
                const theirs = y.kind.@"opaque".base;
                if ((o.base == null) != (theirs == null) or (o.base != null and !c.sameType(o.base.?, theirs.?))) try c.broke("`{s}` has another base", .{n});
            },
            .constant => |k| {
                if (!c.sameType(k.type, y.kind.constant.type)) return c.broke("`{s}` is another type", .{n});
                if (!sameValue(k.value, y.kind.constant.value)) try c.broke("`{s}` has another value", .{n});
            },
            .function => |f| {
                try c.signature("", n, f.signature, y.kind.function.signature);
                if (!c.sameFound(f.found, y.kind.function.found)) try c.broke("`{s}` is found another way", .{n});
            },
            .static => |s| {
                if (!c.sameType(s.type, y.kind.static.type)) try c.broke("`{s}` is another type", .{n});
                if (!c.sameFound(s.found, y.kind.static.found) or s.instance != y.kind.static.instance) try c.broke("`{s}` is found another way", .{n});
            },
            .trait => |t| try c.trait(n, t, y.kind.trait),
            .table => |t| if (!std.mem.eql(u8, c.old.decl(t.loader).name, c.new.decl(y.kind.table.loader).name)) try c.broke("`{s}` is loaded another way", .{n}),
        }
    }

    const Grows = enum {
        fixed,

        /// Can grow at the bottom, if the new field has a default.
        grows,

        /// Can grow at the bottom, as unset bits are zero.
        grows_freely,
    };

    fn container(c: *Compare, n: []const u8, x: Unit.Container, y: Unit.Container, grows: Grows) Allocator.Error!void {
        if (!c.sameOptional(x.base, y.base)) try c.broke("`{s}` has another base", .{n});
        for (x.fields, 0..) |f, i| {
            const at = for (y.fields, 0..) |g, j| {
                if (std.mem.eql(u8, f.name, g.name)) break j;
            } else {
                try c.broke("`{s}.{s}` is gone", .{ n, f.name });
                continue;
            };
            const g = y.fields[at];
            if (at != i) try c.broke("`{s}.{s}` has moved", .{ n, f.name });
            if (!c.sameOptional(f.type, g.type)) try c.broke("`{s}.{s}` is another type", .{ n, f.name });
            if (!c.sameAny(f.any, g.any)) try c.broke("`{s}.{s}` holds structs with another attribute", .{ n, f.name });
            if (f.width != g.width) try c.broke("`{s}.{s}` has another width", .{ n, f.name });
            if (!c.same(f.only, g.only) or !c.sameAttributes(f.attributes, g.attributes)) try c.broke("`{s}.{s}` is placed another way", .{ n, f.name });
        }
        for (y.fields) |g| {
            if (hasNamed(x.fields, g.name)) continue;
            const fits = switch (grows) {
                .fixed => false,
                .grows => g.default != null or (if (g.type) |t| isOptional(c.new, t) else false),
                .grows_freely => true,
            };
            if (fits) try c.add("{s}.{s}", .{ n, g.name }) else try c.broke("`{s}` has a new `{s}`{s}", .{ n, g.name, if (grows == .grows) " with no default" else "" });
        }
    }

    fn sameAny(c: *Compare, x: ?Unit.DeclId, y: ?Unit.DeclId) bool {
        const d = x orelse return y == null;
        return y != null and std.mem.eql(u8, c.old.decl(d).name, c.new.decl(y.?).name);
    }

    fn members(c: *Compare, n: []const u8, x: Unit.Enum, y: Unit.Enum) Allocator.Error!void {
        if (!c.sameType(x.backing, y.backing)) try c.broke("`{s}` is another size", .{n});
        for (x.members) |m| {
            const other = for (y.members) |o| {
                if (std.mem.eql(u8, m.name, o.name)) break o;
            } else {
                try c.broke("`{s}.{s}` is gone", .{ n, m.name });
                continue;
            };
            if (m.value != other.value or !c.same(m.only, other.only)) try c.broke("`{s}.{s}` has another value", .{ n, m.name });
        }
        for (y.members) |m| if (!hasNamed(x.members, m.name)) try c.add("{s}.{s}", .{ n, m.name });
    }

    fn trait(c: *Compare, n: []const u8, x: Unit.Trait, y: Unit.Trait) Allocator.Error!void {
        if (x.dispatch != y.dispatch or !std.meta.eql(x.iid, y.iid)) return c.broke("`{s}` is another kind of trait", .{n});
        const bases = x.bases.len == y.bases.len and for (x.bases, y.bases) |s, t| {
            if (!c.sameType(s, t)) break false;
        } else true;
        if (!bases) try c.broke("`{s}` has other bases", .{n});
        for (x.functions) |f| {
            // Compared through its generic
            if (f.async_of != null) continue;
            const g = for (y.functions) |g| {
                if (std.mem.eql(u8, f.name, g.name)) break g;
            } else {
                try c.broke("`{s}.{s}` is gone", .{ n, f.name });
                continue;
            };
            try c.signature(n, f.name, f.signature, g.signature);
            if (f.static != g.static or (f.async_version == null) != (g.async_version == null) or !c.same(f.only, g.only)) try c.broke("`{s}.{s}` is called another way", .{ n, f.name });
            // Only Skry's own tables are matched by name
            if (x.dispatch != .object and !c.sameSlots(f, g)) try c.broke("`{s}.{s}` has moved", .{ n, f.name });
        }
        for (y.functions) |g| if (g.async_of == null and !hasNamed(x.functions, g.name)) {
            if (x.dispatch == .object) try c.add("{s}.{s}", .{ n, g.name }) else try c.broke("`{s}` has a new `{s}`", .{ n, g.name });
        }
    }

    fn signature(c: *Compare, in: []const u8, n: []const u8, x: Unit.Signature, y: Unit.Signature) Allocator.Error!void {
        const dot = if (in.len > 0) "." else "";
        if (!c.sameParams(x, y)) try c.broke("`{s}{s}{s}` takes other arguments", .{ in, dot, n });
        if (!c.sameType(x.ret, y.ret)) try c.broke("`{s}{s}{s}` gives something else", .{ in, dot, n });
        if (x.convention != y.convention) try c.broke("`{s}{s}{s}` is called another way", .{ in, dot, n });
    }

    fn sameParams(c: *const Compare, x: Unit.Signature, y: Unit.Signature) bool {
        if (x.params.len != y.params.len or x.variadic != y.variadic) return false;
        for (x.params, y.params) |p, q| if (!c.sameType(p.type, q.type)) return false;
        return true;
    }

    fn sameOptional(c: *const Compare, x: ?Unit.TypeId, y: ?Unit.TypeId) bool {
        if (x == null or y == null) return x == null and y == null;
        return c.sameType(x.?, y.?);
    }

    /// Whether two types are spelled the same, without aliases.
    fn sameType(c: *const Compare, x: Unit.TypeId, y: Unit.TypeId) bool {
        const s = c.old.resolved(x);
        const t = c.new.resolved(y);
        if (std.meta.activeTag(s) != std.meta.activeTag(t)) return false;
        return switch (s) {
            .void, .bool, .usize, .isize, .cstring, .osstring, .utf8, .utf16, .string, .name => true,
            .int => |i| std.meta.eql(i, t.int),
            .float => |bits| bits == t.float,
            .pointer => |p| p.many == t.pointer.many and p.constant == t.pointer.constant and p.@"volatile" == t.pointer.@"volatile" and c.sameType(p.child, t.pointer.child),
            .optional => |child| c.sameType(child, t.optional),
            .array => |r| r.len == t.array.len and r.len_param == t.array.len_param and sameText(r.count, t.array.count) and c.sameType(r.child, t.array.child),
            .slice => |l| l.constant == t.slice.constant and c.sameType(l.child, t.slice.child),
            .error_union => |e| c.sameType(e.set, t.error_union.set) and c.sameType(e.payload, t.error_union.payload),
            .function => |f| f.convention == t.function.convention and c.sameParams(f, t.function) and c.sameType(f.ret, t.function.ret),
            .param => |p| p.index == t.param.index,
            .of => |o| std.meta.eql(o, t.of),
            .decl => |d| c.sameDecl(c.old.decl(d), c.new.decl(t.decl)),
        };
    }

    fn sameDecl(c: *const Compare, x: *const Unit.Decl, y: *const Unit.Decl) bool {
        const i = x.instance orelse return y.instance == null and std.mem.eql(u8, x.name, y.name);
        const j = y.instance orelse return false;
        if (!std.mem.eql(u8, c.old.decl(i.of).name, c.new.decl(j.of).name) or i.args.len != j.args.len) return false;
        for (i.args, j.args) |s, t| switch (s) {
            .type => |at| if (t != .type or !c.sameType(at, t.type)) return false,
            .number => |v| if (t != .number or v != t.number) return false,
        };
        return true;
    }

    fn sameGenerics(c: *const Compare, x: []const Unit.Generic, y: []const Unit.Generic) bool {
        if (x.len != y.len) return false;
        for (x, y) |s, t| if (s.function != t.function or !c.sameOptional(s.number, t.number)) return false;
        return true;
    }

    /// Compares Skry's own attributes, in any order. Skips `Deprecated`.
    fn sameAttributes(c: *const Compare, x: []const Unit.Attribute, y: []const Unit.Attribute) bool {
        return c.hasAll(c.old, x, c.new, y) and c.hasAll(c.new, y, c.old, x);
    }

    fn hasAll(c: *const Compare, of: *const Unit, x: []const Unit.Attribute, in: *const Unit, y: []const Unit.Attribute) bool {
        next: for (x) |s| {
            if (!of.isSkry(s.decl) or std.mem.eql(u8, of.decl(s.decl).name, "Skry.Deprecated")) continue;
            for (y) |t| {
                if (!in.isSkry(t.decl) or !std.mem.eql(u8, of.decl(s.decl).name, in.decl(t.decl).name)) continue;
                if (c.sameArgs(s.args, t.args)) continue :next;
            }
            return false;
        }
        return true;
    }

    fn sameArgs(c: *const Compare, x: []const Unit.Attribute.Arg, y: []const Unit.Attribute.Arg) bool {
        if (x.len != y.len) return false;
        for (x, y) |s, t| {
            if (s.field != t.field or (s.when == null) != (t.when == null) or !sameValue(s.value, t.value)) return false;
            if (s.when) |w| if (!c.same(w, t.when.?)) return false;
        }
        return true;
    }

    /// As written, as the hash has it, since each unit numbers its own variants.
    fn same(_: *const Compare, x: Unit.Variants, y: Unit.Variants) bool {
        return std.mem.eql(u8, x.written, y.written);
    }

    fn sameSlots(_: *const Compare, x: Unit.Trait.Method, y: Unit.Trait.Method) bool {
        if (x.slot != y.slot or x.slot_on.len != y.slot_on.len) return false;
        for (x.slot_on, y.slot_on) |s, t| if (s.slot != t.slot or !std.mem.eql(u64, s.when.words, t.when.words)) return false;
        return true;
    }

    fn sameFound(c: *const Compare, x: Unit.Found, y: Unit.Found) bool {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        if (x != .@"export") return true;
        if (x.@"export".names.len != y.@"export".names.len) return false;
        for (x.@"export".names, y.@"export".names) |s, t| {
            if (!std.mem.eql(u8, s.library, t.library) or !std.mem.eql(u8, s.symbol, t.symbol) or (s.when == null) != (t.when == null)) return false;
            if (s.when) |w| if (!c.same(w, t.when.?)) return false;
        }
        return true;
    }
};

fn isOptional(u: *const Unit, t: Unit.TypeId) bool {
    return u.resolved(t) == .optional;
}

fn hasNamed(list: anytype, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x.name, name)) return true;
    return false;
}

fn sameText(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null or y == null) return x == null and y == null;
    return std.mem.eql(u8, x.?, y.?);
}

fn sameValue(x: Unit.Value, y: Unit.Value) bool {
    if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
    switch (x) {
        .null => return true,
        .int => |v| return v == y.int,
        .float => |v| return @as(u64, @bitCast(v)) == @as(u64, @bitCast(y.float)),
        .bool => |v| return v == y.bool,
        .string => |v| return std.mem.eql(u8, v, y.string),
        .member => |v| return v == y.member,
        // Only tools' attributes have this, and those aren't compared
        .name => unreachable,
        .fields => |v| {
            if (v.len != y.fields.len) return false;
            for (v, y.fields) |s, t| if (!std.mem.eql(u8, s.name, t.name) or !sameValue(s.value, t.value)) return false;
            return true;
        },
        .items => |v| {
            if (v.len != y.items.len) return false;
            for (v, y.items) |s, t| if (!sameValue(s, t)) return false;
            return true;
        },
        .case => |v| {
            if (v.field != y.case.field or (v.value == null) != (y.case.value == null)) return false;
            return v.value == null or sameValue(v.value.?.*, y.case.value.?.*);
        },
    }
}

fn kindName(k: Unit.Decl.Kind) []const u8 {
    return switch (k) {
        .@"struct" => "a struct",
        .@"union" => "a union",
        .bitfield => "a bitfield",
        .@"enum" => "an enum",
        .error_set => "an error",
        .thin => "a thin type",
        .alias => "an alias",
        .@"opaque" => "opaque",
        .constant => "a constant",
        .function => "a function",
        .static => "a static",
        .trait => "a trait",
        .attribute => "an attribute",
        .table => "a table",
    };
}

const tests = struct {
    const check = @import("check/check.zig");

    /// Expects these `breaks` and `added`, one per line.
    fn expect(old: []const u8, new: []const u8, breaks: []const u8, added: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var units: [2]Unit = undefined;
        for (&units, [_][]const u8{ old, new }) |*u, source| {
            var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
            u.* = check.check(a, &.{.{ .path = "test.skry", .source = source }}, .{}, &diagnostics) catch |err| {
                for (diagnostics.items) |d| std.debug.print("{s}\n", .{d.message});
                return err;
            };
        }
        const c = try compare(a, &units[0], &units[1]);
        try std.testing.expectEqualStrings(breaks, try std.mem.join(a, "\n", c.breaks));
        try std.testing.expectEqualStrings(added, try std.mem.join(a, "\n", c.added));
    }

    test "comparing what's shared leaves out what only one has" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var units: [2]Unit = undefined;
        for (&units, [_][]const u8{ "struct S { a: u32 }\nstruct Mine { b: u32 }", "struct S { a: u32, c: u32 = 1 }\nstruct Theirs { d: u32 }" }) |*u, source| {
            var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
            u.* = try check.check(a, &.{.{ .path = "test.skry", .source = source }}, .{}, &diagnostics);
        }
        const c = try compareShared(a, &units[0], &units[1]);
        try std.testing.expectEqual(0, c.breaks.len);
        try std.testing.expectEqualStrings("S.c", try std.mem.join(a, "\n", c.added));
        try std.testing.expectEqual(1, (try compareShared(a, &units[1], &units[0])).breaks.len);
    }

    test "two libraries with their own target sets compare what they share" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var units: [2]Unit = undefined;
        const shared = "[Export(windows: \"a.dll!f\", linux: \"a.so!f\")] fn f() u32;\nstruct S { a: u32, [Only(x64)] b: u64 }";
        for (&units, [_][]const u8{ shared, shared ++ "\ntargets Game { One: x64, Two: x64 }\n[Only(Two)] struct Mine { b: u32 }" }) |*u, source| {
            var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
            u.* = try check.check(a, &.{.{ .path = "test.skry", .source = source }}, .{}, &diagnostics);
        }
        try std.testing.expect(units[0].variants.len != units[1].variants.len);
        try std.testing.expectEqual(0, (try compareShared(a, &units[0], &units[1])).breaks.len);
        try std.testing.expectEqual(0, (try compareShared(a, &units[1], &units[0])).breaks.len);
    }

    test "what isn't compared is the same" {
        const old = "type Key = u32;\nstruct S { key: Key, n: u32 = 1 }\ntrait T { fn f(key: Key) Promise<S>; }";
        try expect(old, "/// Said.\nstruct S { key: u32, n: u32 = 2 }\ntype Key = u32;\ntrait T { fn f(k: u32) Promise<S>; }", "", "");
    }

    test "deprecating something isn't a break, nor is taking that back" {
        const plain = "struct S { a: u32 }\nenum E { x }\ntrait T { fn f() void; [Parks] fn g() void; }";
        const marked = "[Deprecated(\"Use R\")]\nstruct S { [Deprecated(\"b\")] a: u32 }\nenum E { [Deprecated(\"y\")] x }\n[Deprecated(\"U\")]\ntrait T { [Deprecated(\"g\")] fn f() void; [Parks, Deprecated(\"f\")] fn g() void; }";
        try expect(plain, marked, "", "");
        try expect(marked, plain, "", "");
    }

    test "additions" {
        try expect(
            "struct S { a: u32 }\nenum E { x }\nerror F { gone }\nbitfield B: u32 { a: bool }\ntrait T { fn f() void; fn g() void; }",
            "struct S { a: u32, b: ?S2, c: u32 = 3 }\nstruct S2 { a: u8 }\nenum E { x, y }\nerror F { gone, lost }\nbitfield B: u32 { a: bool, b: bool }\ntrait T { fn h() void; fn g() void; fn f() void; }",
            "",
            "S.b\nS.c\nE.y\nF.lost\nB.b\nT.h\nS2",
        );
    }

    test "breaks" {
        try expect(
            \\struct S { a: u32, b: u32 }
            \\struct Gone { a: u32 }
            \\private struct Inner { a: u32 }
            \\enum E { x, y }
            \\union U { a: u32 }
            \\const n: u32 = 1;
            \\trait T { fn f(a: u32) void; fn g() u32; fn h() void; fn i() void; [Parks] fn j() void; }
            \\trait Sink { fn put(list: []const S) void; }
        ,
            \\struct S { b: u64, a: u32, c: u32 }
            \\enum E { y, x }
            \\union U { a: u32, b: u32 }
            \\const n: u32 = 2;
            \\trait T { fn f(a: u64) void; fn g() u64; fn i(a: u32) u32; fn j() void; }
            \\enum Sink { a }
        ,
            \\`S.a` has moved
            \\`S.b` has moved
            \\`S.b` is another type
            \\`S` has a new `c` with no default
            \\`Gone` is gone
            \\`E.x` has another value
            \\`E.y` has another value
            \\`U` has a new `b`
            \\`n` has another value
            \\`T.f` takes other arguments
            \\`T.g` gives something else
            \\`T.h` is gone
            \\`T.i` takes other arguments
            \\`T.i` gives something else
            \\`T.j` is called another way
            \\`Sink` is an enum, not a trait
        , "");
    }

    test "how it's laid out, and a table others call by place" {
        try expect(
            "[Align(8)]\nstruct S { a: u32 }\nstruct P { [Offset(4)] a: u32 }\n[Virtual]\ntrait V { fn a() void; }",
            "struct S { a: u32 }\nstruct P { [Offset(8)] a: u32 }\n[Virtual]\ntrait V { fn b() void; fn a() void; }",
            "`S` is laid out or called another way\n`P.a` is placed another way\n`V.a` has moved\n`V` has a new `b`",
            "",
        );
        // Compared where the generic's declared
        try expect("struct G<T> { a: T }\nstruct S { g: G<u32> }", "struct G<T> { a: T, b: ?T }\nstruct S { g: G<u32> }", "", "G.b");
        try expect("struct G<T> { a: T }\nstruct S { g: G<u32> }", "struct G<T> { a: T }\nstruct S { g: G<u64> }", "`S.g` is another type", "");
    }
};

test {
    _ = tests;
}
