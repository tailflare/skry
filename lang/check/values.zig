//! Constant values.

const std = @import("std");

const Ast = @import("../syntax/Ast.zig");
const lex = @import("../syntax/lex.zig");
const Unit = @import("../Unit.zig");
const check = @import("check.zig");
const generics = @import("generics.zig");

const Checker = check.Checker;
const Error = check.Error;
const Scope = check.Scope;

/// `e` as a whole number, or null if it isn't one.
pub fn int(c: *Checker, file: u32, scope: Scope, e: *const Ast.Expr) Error!?i128 {
    switch (e.kind) {
        .number => |text| return parseInt(text) orelse {
            try c.fail(file, e.at, "{s} isn't a whole number", .{text});
            return null;
        },
        .negate => |inner| return -(try int(c, file, scope, inner) orelse return null),
        .binary => |b| {
            const l = try int(c, file, scope, b.lhs) orelse return null;
            const r = try int(c, file, scope, b.rhs) orelse return null;
            if ((b.op == .div or b.op == .mod) and r == 0) {
                try c.fail(file, b.rhs.at, "this divides by zero", .{});
                return null;
            }
            return switch (b.op) {
                .add => l + r,
                .sub => l - r,
                .mul => l * r,
                .div => @divTrunc(l, r),
                .mod => @rem(l, r),
            };
        },
        .path => |path| {
            if (path.len == 1) if (generics.bound(scope, path[0])) |b| switch (b.value) {
                .number => |n| return n,
                .param => {
                    try c.fail(file, e.at, "{s} only has a value in an instance", .{path[0]});
                    return null;
                },
                .type => {
                    try c.fail(file, e.at, "{s} is a type", .{path[0]});
                    return null;
                },
            };
            const id = try c.lookup(file, scope, e.at, path) orelse return null;
            try c.lower(id);
            switch (c.decls.items[@backingInt(id)].kind) {
                .constant => |k| if (k.value == .int) return k.value.int,
                else => {},
            }
            try c.fail(file, e.at, "{s} isn't a whole number constant", .{c.decls.items[@backingInt(id)].name});
            return null;
        },
        else => {
            try c.fail(file, e.at, "expected a whole number", .{});
            return null;
        },
    }
}

/// `e` as a value of type `t`.
pub fn of(c: *Checker, file: u32, scope: Scope, e: *const Ast.Expr, t: Unit.TypeId) Error!Unit.Value {
    const bad: Unit.Value = .null;
    // A big-endian number's is written as any other
    const little = try c.littleOf(t);
    if (little != t) return of(c, file, scope, e, little);
    if (c.resolved(t) == .name) return named(c, file, scope, e);
    if (e.kind == .path and !isName(c, t)) if (try constantNamed(c, file, scope, e, t)) |v| return v;
    switch (c.resolved(t)) {
        .int, .usize, .isize => return .{ .int = try int(c, file, scope, e) orelse return bad },
        .float => return switch (e.kind) {
            .number => |text| .{ .float = std.fmt.parseFloat(f64, text) catch return fail(c, file, e, "{s} isn't a number", .{text}) },
            .negate => |inner| switch (try of(c, file, scope, inner, t)) {
                .float => |f| .{ .float = -f },
                else => bad,
            },
            else => fail(c, file, e, "expected a number", .{}),
        },
        .bool => {
            if (isWord(e, "true")) return .{ .bool = true };
            if (isWord(e, "false")) return .{ .bool = false };
            return fail(c, file, e, "expected true or false", .{});
        },
        .cstring, .osstring => {
            if (isWord(e, "null")) return .null;
            if (e.kind != .string) return fail(c, file, e, "expected text in quotes, or null", .{});
            return .{ .string = try lex.unescaped(c.a, e.kind.string) };
        },
        .string => {
            if (e.kind != .string) return fail(c, file, e, "expected text in quotes", .{});
            return .{ .string = try lex.unescaped(c.a, e.kind.string) };
        },
        .pointer => {
            if (isWord(e, "null")) return .null;
            // An address, like a handle's sentinel
            return .{ .int = try int(c, file, scope, e) orelse return bad };
        },
        .optional => |child| {
            if (isWord(e, "null")) return .null;
            return of(c, file, scope, e, child);
        },
        .array => |arr| {
            if (e.kind != .literal) return fail(c, file, e, "expected items in braces, like {{ 1, 2 }}", .{});
            const list = e.kind.literal;
            if (list.len > arr.len) return fail(c, file, e, "{d} items don't fit {d}", .{ list.len, arr.len });
            const items = try c.a.alloc(Unit.Value, list.len);
            for (list, items) |arg, *v| v.* = try of(c, file, scope, arg.value, arr.child);
            return .{ .items = items };
        },
        .slice => |sl| {
            if (isWord(e, "null")) return .null;
            if (e.kind == .string) return .{ .string = try lex.unescaped(c.a, e.kind.string) };
            if (e.kind != .literal) return fail(c, file, e, "expected items in braces, like {{ 1, 2 }}", .{});
            const items = try c.a.alloc(Unit.Value, e.kind.literal.len);
            for (e.kind.literal, items) |arg, *v| v.* = try of(c, file, scope, arg.value, sl.child);
            return .{ .items = items };
        },
        .decl => |id| return declValue(c, file, scope, e, id),
        .name => unreachable,
        // Already reported
        .void => return if (c.diagnostics.items.len > 0) bad else fail(c, file, e, "this type has no constants", .{}),
        .utf8, .utf16, .function, .error_union, .param, .of => return fail(c, file, e, "this type has no constants", .{}),
    }
}

fn isName(c: *Checker, t: Unit.TypeId) bool {
    return switch (c.resolved(t)) {
        .name => true,
        .optional => |child| c.resolved(child) == .name,
        else => false,
    };
}

/// A declaration or field. `checkNames` checks the field later.
fn named(c: *Checker, file: u32, scope: Scope, e: *const Ast.Expr) Error!Unit.Value {
    if (e.kind != .path) return fail(c, file, e, "expected a name, like Transform or Transform.world", .{});
    const path = e.kind.path;
    var n = path.len;
    while (n > 0) : (n -= 1) {
        const id = try quietly(c, file, scope, e.at, path[0..n]) orelse continue;
        const out: Unit.Named = .{ .decl = id, .fields = path[n..] };
        if (out.fields.len > 0) try c.names.append(c.a, .{ .file = file, .at = e.at, .name = out });
        return .{ .name = out };
    }
    // Reports why it's missing
    _ = try c.lookup(file, scope, e.at, path);
    return .null;
}

/// What `path` is, or null without reporting it.
pub fn quietly(c: *Checker, file: u32, scope: Scope, at: u32, path: Ast.Path) Error!?Unit.DeclId {
    var probe: std.ArrayList(check.Diagnostic) = .empty;
    const saved = c.diagnostics;
    c.diagnostics = &probe;
    defer c.diagnostics = saved;
    return c.lookup(file, scope, at, path);
}

/// Checks that fields named in attributes exist.
pub fn checkNames(c: *Checker) Error!void {
    next: for (c.names.items) |x| {
        var in = x.name.decl;
        for (x.name.fields, 0..) |f, i| {
            const t = while (true) {
                const d = c.decls.items[@backingInt(in)];
                const held: Unit.Container = switch (d.kind) {
                    .@"struct", .@"union", .bitfield => |s| s,
                    .thin => |th| switch (c.resolved(th.backing)) {
                        .decl => |b| {
                            in = b;
                            continue;
                        },
                        else => .{ .fields = &.{} },
                    },
                    else => .{ .fields = &.{} },
                };
                break for (held.fields) |g| {
                    if (std.mem.eql(u8, g.name, f)) break g.type;
                } else {
                    if (d.kind == .@"struct") if (held.base) |b| {
                        in = c.resolved(b).decl;
                        continue;
                    };
                    try c.fail(x.file, x.at, "{s} has no field {s}", .{ d.name, f });
                    continue :next;
                };
            };
            if (i + 1 == x.name.fields.len) break;
            in = switch (if (t) |u| c.resolved(u) else .void) {
                .decl => |d| d,
                else => {
                    try c.fail(x.file, x.at, "{s} has no fields, so it can't have {s}", .{ f, x.name.fields[i + 1] });
                    continue :next;
                },
            };
        }
    }
}

fn declValue(c: *Checker, file: u32, scope: Scope, e: *const Ast.Expr, id: Unit.DeclId) Error!Unit.Value {
    try c.lower(id);
    switch (c.decls.items[@backingInt(id)].kind) {
        .@"enum" => |en| {
            const name = switch (e.kind) {
                .path => |path| path[path.len - 1],
                else => return fail(c, file, e, "expected one of its members, by name", .{}),
            };
            for (en.members, 0..) |m, i| if (std.mem.eql(u8, m.name, name)) return .{ .member = @intCast(i) };
            return fail(c, file, e, "{s} isn't one of {s}'s", .{ name, c.decls.items[@backingInt(id)].name });
        },
        .thin => |th| return of(c, file, scope, e, th.backing),
        .@"struct", .bitfield => |s| {
            // Bitfields can be numbers too, for masks
            if (c.decls.items[@backingInt(id)].kind == .bitfield and e.kind != .literal) return of(c, file, scope, e, s.base.?);
            if (e.kind == .string and std.mem.eql(u8, c.decls.items[@backingInt(id)].name, "Skry.Guid")) return guid(c, file, e);
            if (e.kind != .literal) return fail(c, file, e, "expected its fields in braces, like {{ x: 1 }}", .{});
            const out = try c.a.alloc(@typeInfo(@FieldType(Unit.Value, "fields")).pointer.child, e.kind.literal.len);
            for (e.kind.literal, out) |arg, *o| {
                const key = arg.key orelse return fail(c, file, arg.value, "name each field, like x: 1", .{});
                const field = for (s.fields) |f| {
                    if (std.mem.eql(u8, f.name, key[0].name)) break f;
                } else return fail(c, file, arg.value, "it has no field {s}", .{key[0].name});
                o.* = .{ .name = field.name, .value = try of(c, file, scope, arg.value, field.type orelse return fail(c, file, arg.value, "{s} holds nothing", .{field.name})) };
            }
            return .{ .fields = out };
        },
        .@"union" => |un| return unionValue(c, file, scope, e, c.decls.items[@backingInt(id)].name, un),
        else => return fail(c, file, e, "{s} has no constants", .{c.decls.items[@backingInt(id)].name}),
    }
}

/// A member with nothing by name, like `none`, or one in braces, like `{ n: 1 }`.
fn unionValue(c: *Checker, file: u32, scope: Scope, e: *const Ast.Expr, name: []const u8, un: Unit.Container) Error!Unit.Value {
    const key, const given: ?*const Ast.Expr = switch (e.kind) {
        .path => |path| .{ path[path.len - 1], null },
        .literal => |list| blk: {
            if (list.len != 1) return fail(c, file, e, "a union holds one member, like {{ n: 1 }}", .{});
            const k = list[0].key orelse return fail(c, file, list[0].value, "name the member, like n: 1", .{});
            break :blk .{ k[0].name, list[0].value };
        },
        else => return fail(c, file, e, "expected a member by name, or one in braces, like {{ n: 1 }}", .{}),
    };
    const i = for (un.fields, 0..) |f, i| {
        if (std.mem.eql(u8, f.name, key)) break i;
    } else return fail(c, file, e, "{s} isn't one of {s}'s", .{ key, name });
    const f = un.fields[i];
    const t = f.type orelse {
        if (given) |g| return fail(c, file, g, "{s} holds nothing, so it's named alone", .{key});
        return .{ .case = .{ .field = @intCast(i) } };
    };
    const g = given orelse return fail(c, file, e, "{s} holds a value, so it's in braces, like {{ {s}: ... }}", .{ key, key });
    const held = try c.a.create(Unit.Value);
    held.* = try of(c, file, scope, g, t);
    return .{ .case = .{ .field = @intCast(i), .value = held } };
}

/// The value of the constant `e` names, if it's a `t`.
fn constantNamed(c: *Checker, file: u32, scope: Scope, e: *const Ast.Expr, t: Unit.TypeId) Error!?Unit.Value {
    const path = e.kind.path;
    if (path.len == 1 and (isWord(e, "null") or isWord(e, "true") or isWord(e, "false"))) return null;
    // An enum's or union's member's own name isn't looked up
    switch (c.resolved(t)) {
        .decl => |d| if ((c.decls.items[@backingInt(d)].kind == .@"enum" or c.decls.items[@backingInt(d)].kind == .@"union") and path.len == 1) return null,
        else => {},
    }
    const id = try quietly(c, file, scope, e.at, path) orelse return null;
    try c.lower(id);
    return switch (c.decls.items[@backingInt(id)].kind) {
        .constant => |k| if (k.type == t) k.value else try fail(c, file, e, "{s} is another type", .{c.decls.items[@backingInt(id)].name}),
        else => null,
    };
}

/// Parses a `Skry.Guid`.
fn guid(c: *Checker, file: u32, e: *const Ast.Expr) Error!Unit.Value {
    const g = Unit.Guid.parse(e.kind.string) orelse return fail(c, file, e, "a GUID should look like \"00000000-0000-0000-C000-000000000046\"", .{});
    const bytes = try c.a.alloc(Unit.Value, 8);
    for (bytes, g.data4) |*v, b| v.* = .{ .int = b };
    const fields = try c.a.dupe(@typeInfo(@FieldType(Unit.Value, "fields")).pointer.child, &.{
        .{ .name = "data1", .value = .{ .int = g.data1 } },
        .{ .name = "data2", .value = .{ .int = g.data2 } },
        .{ .name = "data3", .value = .{ .int = g.data3 } },
        .{ .name = "data4", .value = .{ .items = bytes } },
    });
    return .{ .fields = fields };
}

fn isWord(e: *const Ast.Expr, word: []const u8) bool {
    return e.kind == .path and e.kind.path.len == 1 and std.mem.eql(u8, e.kind.path[0], word);
}

fn fail(c: *Checker, file: u32, e: *const Ast.Expr, comptime fmt: []const u8, args: anytype) Error!Unit.Value {
    try c.fail(file, e.at, fmt, args);
    return .null;
}

/// `0x10`, `0FFh`, `1_000` or `12`.
pub fn parseInt(text: []const u8) ?i128 {
    if (text.len > 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X'))
        return std.fmt.parseInt(i128, text[2..], 16) catch null;
    if (text.len > 2 and text[0] == '0' and (text[1] == 'b' or text[1] == 'B'))
        return std.fmt.parseInt(i128, text[2..], 2) catch null;
    if (text.len > 1 and (text[text.len - 1] == 'h' or text[text.len - 1] == 'H'))
        return std.fmt.parseInt(i128, text[0 .. text.len - 1], 16) catch null;
    return std.fmt.parseInt(i128, text, 10) catch null;
}

const tests = struct {
    test parseInt {
        try std.testing.expectEqual(0x10, parseInt("0x10"));
        try std.testing.expectEqual(0xFF, parseInt("0FFh"));
        try std.testing.expectEqual(5, parseInt("0b101"));
        try std.testing.expectEqual(1000, parseInt("1_000"));
        try std.testing.expectEqual(null, parseInt("8B"));
    }
};

test {
    _ = tests;
}
