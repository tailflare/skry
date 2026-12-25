//! Checks an `expr` or `attribute` field and turns it into text for a tool.

const std = @import("std");

const Ast = @import("../syntax/Ast.zig");
const lex = @import("../syntax/lex.zig");
const Unit = @import("../Unit.zig");
const attributes = @import("attributes.zig");
const check = @import("check.zig");
const values = @import("values.zig");

const Checker = check.Checker;
const Error = check.Error;

/// Null if it's wrong, after reporting it.
pub fn text(c: *Checker, file: u32, scope: check.Scope, e: *const Ast.Expr, form: Unit.AttributeDecl.Form, of: Unit.DeclId) Error!?[]const u8 {
    // Plain text in quotes goes through as it is
    if (form == .expr and e.kind == .string) return try lex.unescaped(c.a, e.kind.string);
    var w: Writer = .{ .c = c, .file = file, .scope = scope, .of = of };
    const good = switch (form) {
        .value => unreachable,
        .expr => try w.expr(e, 0),
        .attribute => switch (e.kind) {
            .path => |path| try w.attribute(e.at, path, null),
            .call => |x| try w.attribute(e.at, x.callee, x.args),
            else => try w.fail(e.at, "expected an attribute that goes in {s}", .{c.decls.items[@backingInt(of)].name}),
        },
    };
    return if (good) w.out.items else null;
}

const Writer = struct {
    c: *Checker,
    file: u32,
    scope: check.Scope,

    /// The attribute it's for.
    of: Unit.DeclId,

    out: std.ArrayList(u8) = .empty,

    fn fail(w: *Writer, at: u32, comptime fmt: []const u8, args: anytype) Error!bool {
        try w.c.fail(w.file, at, fmt, args);
        return false;
    }

    fn put(w: *Writer, s: []const u8) Error!void {
        try w.out.appendSlice(w.c.a, s);
    }

    /// Adds brackets if it binds looser than `least`: 1 for sums, 2 for products, 3 for the rest.
    fn expr(w: *Writer, e: *const Ast.Expr, least: u8) Error!bool {
        const binds: u8 = if (e.kind == .binary) if (e.kind.binary.op == .add or e.kind.binary.op == .sub) 1 else 2 else 3;
        if (binds < least) {
            try w.put("(");
            const good = try w.expr(e, 0);
            try w.put(")");
            return good;
        }
        switch (e.kind) {
            .number => |n| {
                if (values.parseInt(n) == null) _ = std.fmt.parseFloat(f64, n) catch return w.fail(e.at, "{s} isn't a number", .{n});
                try w.put(n);
            },
            .string => |s| return w.quoted(e.at, try lex.unescaped(w.c.a, s)),
            .path => |path| try w.put(try std.mem.join(w.c.a, ".", path)),
            .negate => |inner| {
                try w.put("-");
                return w.expr(inner, 3);
            },
            .bracket => |inner| {
                try w.put("[");
                if (!try w.expr(inner, 0)) return false;
                try w.put("]");
            },
            .binary => |b| {
                if (!try w.expr(b.lhs, binds)) return false;
                try w.put(switch (b.op) {
                    .add => " + ",
                    .sub => " - ",
                    .mul => " * ",
                    .div => " / ",
                    .mod => " % ",
                });
                return w.expr(b.rhs, binds + 1);
            },
            .call => |x| return w.attribute(e.at, x.callee, x.args),
            .picks, .literal => return w.fail(e.at, "expected names, numbers or text, like game.exe + 0x10", .{}),
        }
        return true;
    }

    /// Uses whichever quotes aren't in the text, as there are no escapes.
    fn quoted(w: *Writer, at: u32, s: []const u8) Error!bool {
        const quote = if (std.mem.findScalar(u8, s, '"') == null) "\"" else if (std.mem.findScalar(u8, s, '\'') == null) "'" else return w.fail(at, "text in an expression can't have both kinds of quote", .{});
        for ([_][]const u8{ quote, s, quote }) |x| try w.put(x);
        return true;
    }

    /// Writes an attribute by its short name, like `Sig("48 8B", Rip)`.
    fn attribute(w: *Writer, at: u32, name: Ast.Path, args: ?[]Ast.Arg) Error!bool {
        const c = w.c;
        const x = try attributes.use(c, w.file, w.scope, .{ .at = at, .name = name, .args = args }, .{ .within = w.of }) orelse return false;
        for (x.args) |arg| if (arg.when != null) return w.fail(at, "values in an expression can't differ by platform, like x86: 4", .{});
        const full = c.decls.items[@backingInt(x.decl)].name;
        const decl = c.decls.items[@backingInt(x.decl)].kind.attribute;
        try w.put(full[if (std.mem.findScalarLast(u8, full, '.')) |dot| dot + 1 else 0..]);
        var count: usize = 0;
        for (x.args) |arg| if (arg.value != .items or arg.value.items.len > 0) {
            count = @max(count, arg.field + 1);
        };
        if (count == 0) return true;
        try w.put("(");
        for (decl.fields[0..count], 0..) |f, i| {
            if (i > 0) try w.put(", ");
            const given: Unit.Value = for (x.args) |arg| {
                if (arg.field == i) break arg.value;
            } else .null;
            if (!try w.value(at, given, f.type.?, decl.form(i))) return false;
        }
        try w.put(")");
        return true;
    }

    fn value(w: *Writer, at: u32, v: Unit.Value, t: Unit.TypeId, form: Unit.AttributeDecl.Form) Error!bool {
        const c = w.c;
        switch (v) {
            .null => try w.put("null"),
            .int => |n| try w.out.print(c.a, "{d}", .{n}),
            .float => |n| try w.out.print(c.a, "{d}", .{n}),
            .bool => |b| try w.put(if (b) "true" else "false"),
            .string => |s| if (form == .value) return w.quoted(at, s) else try w.put(s),
            .member => |m| {
                const held = switch (c.resolved(t)) {
                    .optional => |child| child,
                    else => t,
                };
                try w.put(c.decls.items[@backingInt(c.resolved(held).decl)].kind.@"enum".members[m].name);
            },
            .name => |n| {
                try w.put(c.decls.items[@backingInt(n.decl)].name);
                for (n.fields) |f| for ([_][]const u8{ ".", f }) |x| try w.put(x);
            },
            .items => |items| for (items, 0..) |item, i| {
                if (i > 0) try w.put(", ");
                if (!try w.value(at, item, c.resolved(t).slice.child, form)) return false;
            },
            .case => |k| {
                const held = switch (c.resolved(t)) {
                    .optional => |child| child,
                    else => t,
                };
                const f = c.decls.items[@backingInt(c.resolved(held).decl)].kind.@"union".fields[k.field];
                if (k.value != null) return w.fail(at, "a union member holding a value can't be in an expression", .{});
                try w.put(f.name);
            },
            .fields => unreachable,
        }
        return true;
    }
};
