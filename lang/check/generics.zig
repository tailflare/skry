//! Generics: one template, then an instance for each set of arguments.

const std = @import("std");

const Ast = @import("../syntax/Ast.zig");
const Unit = @import("../Unit.zig");
const check = @import("check.zig");
const values = @import("values.zig");

const Checker = check.Checker;
const Error = check.Error;
const Pending = check.Pending;
const Scope = check.Scope;

/// What a generic's parameter stands for.
pub const Binding = struct {
    name: []const u8,
    value: union(enum) {
        /// The parameter itself, inside the template.
        param: struct { decl: Unit.DeclId, index: u32, number: bool },

        type: Unit.TypeId,
        number: u64,
    },

    /// Passed by pointer, even if it's written by value.
    lent: bool = false,
};

/// `scope` inside a trait, where a `T` by value goes by pointer.
pub fn lend(c: *Checker, scope: Scope) Error!Scope {
    var out = scope;
    const env = try c.a.dupe(Binding, scope.env);
    for (env) |*b| b.lent = true;
    out.env = env;
    return out;
}

/// How `t` uses a `T` by value, if it does: `T` or `?T`.
pub fn lent(c: *Checker, p: Pending, t: *const Ast.Type) Error!?Unit.Result {
    if (isLent(p.scope, t)) return .value;
    if (t.kind == .optional and isLent(p.scope, t.kind.optional)) return .optional;
    const inner = if (t.kind == .optional) t.kind.optional else t;
    for (p.scope.env) |b| if (b.lent and names(inner, b.name)) switch (inner.kind) {
        .array => try c.fail(p.file, t.at, "{s} goes by pointer, so pass a slice or a pointer instead of an array", .{b.name}),
        .name => if (c.resolved(try c.typeOf(p, inner, null)) == .decl) {
            const d = c.resolved(try c.typeOf(p, inner, null)).decl;
            if (c.decls.items[@backingInt(d)].kind != .trait) try c.fail(p.file, t.at, "{s} goes by pointer, so anything with one in it has to as well", .{b.name});
        },
        else => {},
    };
    return null;
}

fn isLent(scope: Scope, t: *const Ast.Type) bool {
    if (t.kind != .name or t.kind.name.path.len != 1 or t.kind.name.args.len > 0) return false;
    return if (bound(scope, t.kind.name.path[0])) |b| b.lent else false;
}

/// Lowers a trait's generic function.
pub fn function(c: *Checker, p: Pending, f: Ast.Function) Error!struct { Pending, []const Ast.Param, Pending, []const Unit.OfType } {
    const n = f.generics.len;
    const params = try c.a.alloc(Ast.Param, n + f.params.len);
    @memcpy(params[n..], f.params);
    const types = try c.a.alloc(Unit.OfType, n);
    const in = try c.a.alloc(Binding, n + p.scope.env.len);
    const asked = try c.a.alloc(Binding, n + p.scope.env.len);
    for ([_][]Binding{ in, asked }) |env| @memcpy(env[n..], p.scope.env);
    for (f.generics, 0..) |g, i| {
        const can_be: Unit.OfType.CanBe = switch (g.can_be) {
            inline else => |x| @field(Unit.OfType.CanBe, @tagName(x)),
        };
        params[i] = .{ .at = g.at, .name = g.name, .type = if (can_be == .@"fn") try shapeOf(c, g.at) else try skrys(c, g.at, "TypeId") };
        types[i] = .{ .name = g.name, .can_be = can_be };
        const lends = can_be == .any or can_be == .@"struct";
        // Its implementer sees any function as `fn() void`, laid out the same
        const stands_in = switch (can_be) {
            .trait => try c.typeOf(p, try skrys(c, g.at, "Any"), null),
            .@"fn" => try c.intern(.{ .function = .{ .params = &.{}, .ret = try c.intern(.void) } }),
            .any, .@"struct" => try c.typeOf(p, try skrys(c, g.at, "AnyValue"), null),
        };
        in[i] = .{ .name = g.name, .value = .{ .type = stands_in }, .lent = lends };
        asked[i] = .{ .name = g.name, .value = .{ .type = try c.intern(.{ .of = .{ .index = @intCast(i), .can_be = can_be } }) }, .lent = lends };
        for (f.generics[0..i]) |other| if (std.mem.eql(u8, other.name, g.name)) try c.fail(p.file, g.at, "{s} is there twice", .{g.name});
        for (f.params) |x| {
            if (std.mem.eql(u8, x.name, g.name)) try c.fail(p.file, x.at, "{s} is the function's own type parameter", .{g.name});
            if (lends and inFunction(x.type, g.name)) try c.fail(p.file, x.at, "a fn parameter can't use {s}, as only the caller knows what it is", .{g.name});
        }
    }
    var table = p;
    table.scope.env = in;
    var inner = p;
    inner.scope.env = asked;
    return .{ table, params, inner, types };
}

/// `*const Skry.FnShape`, which a `F: fn` passes in place of its `TypeId`.
fn shapeOf(c: *Checker, at: u32) Error!*Ast.Type {
    const t = try c.a.create(Ast.Type);
    t.* = .{ .at = at, .kind = .{ .pointer = .{ .child = try skrys(c, at, "FnShape"), .constant = true } } };
    return t;
}

pub fn skrys(c: *Checker, at: u32, name: []const u8) Error!*Ast.Type {
    const t = try c.a.create(Ast.Type);
    t.* = .{ .at = at, .kind = .{ .name = .{ .path = try c.a.dupe([]const u8, &.{ "Skry", name }) } } };
    return t;
}

/// Whether `t` is a function that uses `name`.
fn inFunction(t: *const Ast.Type, name: []const u8) bool {
    return switch (t.kind) {
        .function => names(t, name),
        .optional => |x| inFunction(x, name),
        else => false,
    };
}

/// Whether `t` uses the type `name`.
fn names(t: *const Ast.Type, name: []const u8) bool {
    return switch (t.kind) {
        .name => |n| (n.path.len == 1 and std.mem.eql(u8, n.path[0], name)) or for (n.args) |x| {
            if (x == .type and names(x.type, name)) break true;
        } else false,
        .pointer => |x| names(x.child, name),
        .optional => |x| names(x, name),
        .slice => |x| names(x.child, name),
        .array => |x| names(x.child, name),
        .error_union => |x| names(x.payload, name),
        .function => |x| names(x.ret, name) or for (x.params) |y| {
            if (names(y.type, name)) break true;
        } else false,
        .container, .enumeration, .any => false,
    };
}

pub fn bound(scope: Scope, name: []const u8) ?Binding {
    for (scope.env) |b| if (std.mem.eql(u8, b.name, name)) return b;
    return null;
}

/// Gets `p` ready for a generic's members to be lowered.
pub fn enter(c: *Checker, p: Pending, params: []const Ast.Generic) Error!Pending {
    if (params.len == 0) return p;
    const id = c.current;
    if (c.decls.items[@backingInt(id)].instance != null) return p;
    const env = try c.a.alloc(Binding, params.len);
    const generics = try c.a.alloc(Unit.Generic, params.len);
    for (params, env, generics, 0..) |g, *b, *out, i| {
        const number = if (g.type) |t| try c.typeOf(p, t, null) else null;
        if (number) |n| if (c.resolved(n) != .int and c.resolved(n) != .usize) try c.fail(p.file, g.at, "a generic's number has to be a whole number, like N: usize", .{});
        out.* = .{ .name = g.name, .number = number, .function = g.can_be == .@"fn" };
        b.* = .{ .name = g.name, .value = .{ .param = .{ .decl = id, .index = @intCast(i), .number = number != null } } };
    }
    c.decls.items[@backingInt(id)].generics = generics;
    var q = p;
    q.scope.env = try std.mem.concat(c.a, Binding, &.{ p.scope.env, env });
    return q;
}

/// A generic's parameter, from its source or, for another library's, its declaration.
const Param = struct { name: []const u8, number: bool, function: bool = false };

fn paramsOf(c: *Checker, id: Unit.DeclId) Error![]const Param {
    const written: []const Ast.Generic = switch (c.pending.items[@backingInt(id)].item) {
        .item => |item| switch (item.kind) {
            .container => |x| x.generics,
            .interface => |x| x.generics,
            else => &.{},
        },
        .imported => {
            const given = c.decls.items[@backingInt(id)].generics;
            const out = try c.a.alloc(Param, given.len);
            for (given, out) |g, *o| o.* = .{ .name = g.name, .number = g.number != null, .function = g.function };
            return out;
        },
        else => &.{},
    };
    const out = try c.a.alloc(Param, written.len);
    for (written, out) |g, *o| o.* = .{ .name = g.name, .number = g.type != null, .function = g.can_be == .@"fn" };
    return out;
}

/// `id` with `args`, like `Map<cstring, u32>`. Made on first use.
pub fn instance(c: *Checker, p: Pending, at: u32, id: Unit.DeclId, args: []const Ast.TypeArg) Error!Unit.TypeId {
    const params = try paramsOf(c, id);
    const name = c.decls.items[@backingInt(id)].name;
    if (params.len == 0) {
        if (args.len > 0) try c.fail(p.file, at, "{s} isn't generic", .{name});
        return c.intern(.{ .decl = id });
    }
    if (args.len != params.len) {
        try c.fail(p.file, at, "{s} takes {d}, like {s}<{s}>", .{ name, params.len, name, params[0].name });
        return c.intern(.void);
    }
    const lowered = try c.a.alloc(Unit.Instance.Arg, args.len);
    for (params, args, lowered) |param, arg, *out| {
        if (!param.number) {
            const t = switch (arg) {
                .type => |t| try c.typeOf(p, t, null),
                .number => |e| {
                    try c.fail(p.file, e.at, "{s} is a type", .{param.name});
                    return c.intern(.void);
                },
            };
            if (param.function and !isFunction(c, t)) {
                try c.fail(p.file, at, "{s} is a function type, like fn(a: u32) u32", .{param.name});
                return c.intern(.void);
            }
            out.* = .{ .type = t };
        } else {
            const e: *const Ast.Expr = switch (arg) {
                .number => |e| e,
                .type => |t| blk: {
                    if (t.kind != .name or t.kind.name.args.len > 0 or (t.kind.name.path.len == 1 and Checker.builtin(t.kind.name.path[0]) != null)) {
                        try c.fail(p.file, t.at, "{s} is a number", .{param.name});
                        return c.intern(.void);
                    }
                    // A constant's name parses as a type
                    const named = try c.a.create(Ast.Expr);
                    named.* = .{ .at = t.at, .kind = .{ .path = t.kind.name.path } };
                    break :blk named;
                },
            };
            const n = try values.int(c, p.file, p.scope, e) orelse return c.intern(.void);
            if (n < 0) {
                try c.fail(p.file, e.at, "{s} can't be negative", .{param.name});
                return c.intern(.void);
            }
            out.* = .{ .number = @intCast(n) };
        }
    }
    return c.intern(.{ .decl = try made(c, id, lowered, p.file, at) });
}

/// Whether `t` is a function type, or stands for one.
fn isFunction(c: *Checker, t: Unit.TypeId) bool {
    return switch (c.resolved(t)) {
        .function => true,
        .of => |x| x.can_be == .@"fn",
        .param => |x| c.decls.items[@backingInt(x.decl)].generics[x.index].function,
        else => false,
    };
}

/// The instance of `id` with `args`, added on first use, where `file` and `at` are.
pub fn made(c: *Checker, id: Unit.DeclId, args: []const Unit.Instance.Arg, file: u32, at: u32) Error!Unit.DeclId {
    const got = try c.instances.getOrPut(c.a, try instanceKey(c, id, args));
    if (got.found_existing) return got.value_ptr.*;
    var open = false;
    for (args) |arg| if (arg == .type) {
        open = open or c.mentionsParam(arg.type);
    }
    var full: std.Io.Writer.Allocating = .init(c.a);
    spellInstance(c, &full.writer, c.decls.items[@backingInt(id)].name, args) catch return error.OutOfMemory;
    const generic = c.pending.items[@backingInt(id)];
    const d = c.decls.items[@backingInt(id)];
    const out: Unit.DeclId = @fromBackingInt(@intCast(c.pending.items.len));
    got.value_ptr.* = out;
    try c.by_name.put(c.a, full.written(), out);
    try c.pending.append(c.a, .{ .item = .{ .substitute = at }, .file = file, .scope = generic.scope });
    try c.decls.append(c.a, .{
        .name = full.written(),
        .source = d.source,
        .only = generic.scope.only,
        .visibility = d.visibility,
        .instance = .{ .of = id, .args = args, .open = open },
        .kind = .{ .@"opaque" = .{} },
    });
    return out;
}

/// What makes two instances the same.
pub fn instanceKey(c: *Checker, id: Unit.DeclId, args: []const Unit.Instance.Arg) Error![]const u8 {
    var key: std.Io.Writer.Allocating = .init(c.a);
    key.writer.print("{d}<", .{@backingInt(id)}) catch return error.OutOfMemory;
    for (args) |arg| switch (arg) {
        .type => |t| key.writer.print("t{d},", .{@backingInt(t)}) catch return error.OutOfMemory,
        .number => |n| key.writer.print("n{d},", .{n}) catch return error.OutOfMemory,
    };
    return key.written();
}

/// An instance's declaration, its template's with the arguments in place.
pub fn substituted(c: *Checker, id: Unit.DeclId, at: u32) Error!Unit.Decl {
    const d = c.decls.items[@backingInt(id)];
    const i = d.instance.?;
    try c.lower(i.of);
    var s: Substitution = .{ .c = c, .of = i.of, .args = i.args, .file = c.pending.items[@backingInt(id)].file, .at = at };
    const template = c.decls.items[@backingInt(i.of)];
    var out = d;
    out.doc = template.doc;
    out.only = template.only;
    out.attributes = try s.value([]const Unit.Attribute, template.attributes);
    out.kind = try s.value(Unit.Decl.Kind, template.kind);
    return out;
}

/// Replaces a template's parameters with an instance's arguments.
const Substitution = struct {
    c: *Checker,
    of: Unit.DeclId,
    args: []const Unit.Instance.Arg,
    file: u32,
    at: u32,

    fn typeOf(s: *Substitution, id: Unit.TypeId) Error!Unit.TypeId {
        const c = s.c;
        if (!c.mentionsParam(id)) return id;
        const t = c.types.items[@backingInt(id)];
        return switch (t) {
            .param => |x| if (x.decl == s.of) s.args[x.index].type else id,
            .pointer => |x| {
                var out = x;
                out.child = try s.typeOf(x.child);
                return c.intern(.{ .pointer = out });
            },
            .optional => |child| {
                const inner = try s.typeOf(child);
                switch (c.resolved(inner)) {
                    .optional => try c.fail(s.file, s.at, "it's already optional", .{}),
                    .void => try c.fail(s.file, s.at, "void can't be optional", .{}),
                    else => {},
                }
                return c.intern(.{ .optional = inner });
            },
            .array => |x| {
                var out = x;
                out.child = try s.typeOf(x.child);
                if (x.len_param) |n| {
                    out.len = s.args[n].number;
                    out.len_param = null;
                }
                return c.intern(.{ .array = out });
            },
            .slice => |x| {
                var out = x;
                out.child = try s.typeOf(x.child);
                return c.intern(.{ .slice = out });
            },
            .error_union => |x| c.intern(.{ .error_union = .{ .set = try s.typeOf(x.set), .payload = try s.typeOf(x.payload) } }),
            .function => |sig| c.intern(.{ .function = try s.signature(sig) }),
            .decl => |d| {
                const i = c.decls.items[@backingInt(d)].instance.?;
                const args = try c.a.alloc(Unit.Instance.Arg, i.args.len);
                for (i.args, args) |arg, *out| out.* = switch (arg) {
                    .type => |x| .{ .type = try s.typeOf(x) },
                    .number => arg,
                };
                return c.intern(.{ .decl = try made(c, i.of, args, s.file, s.at) });
            },
            else => id,
        };
    }

    fn signature(s: *Substitution, sig: Unit.Signature) Error!Unit.Signature {
        const c = s.c;
        var out = sig;
        const params = try c.a.alloc(Unit.Param, sig.params.len);
        for (sig.params, params, 0..) |x, *o, i| {
            o.* = try s.value(Unit.Param, x);
            const result = sig.result != null and i == sig.params.len - 1;
            const passed = if (x.lent or result) switch (c.types.items[@backingInt(o.type)]) {
                .pointer => |ptr| ptr.child,
                .optional => |inner| c.types.items[@backingInt(inner)].pointer.child,
                else => o.type,
            } else o.type;
            if (c.resolved(passed) == .void) try c.fail(s.file, s.at, "{s}", .{if (result) "a generic can't take void" else "a parameter isn't void"});
        }
        out.params = params;
        out.ret = try s.typeOf(sig.ret);
        return out;
    }

    fn value(s: *Substitution, comptime T: type, v: T) Error!T {
        if (T == Unit.TypeId) return s.typeOf(v);
        if (T == Unit.Signature) return s.signature(v);
        if (T == Unit.Variants or T == Unit.DeclId) return v;
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                var out: T = undefined;
                inline for (info.field_names) |name| @field(out, name) = try s.value(@TypeOf(@field(v, name)), @field(v, name));
                return out;
            },
            .@"union" => switch (v) {
                inline else => |payload, tag| return @unionInit(T, @tagName(tag), try s.value(@TypeOf(payload), payload)),
            },
            .optional => return if (v) |x| try s.value(@TypeOf(x), x) else null,
            .pointer => |info| {
                if (info.size == .one) {
                    const out = try s.c.a.create(info.child);
                    out.* = try s.value(info.child, v.*);
                    return out;
                }
                if (info.child == u8) return v;
                const out = try s.c.a.alloc(info.child, v.len);
                for (v, out) |x, *o| o.* = try s.value(info.child, x);
                return out;
            },
            .array => |info| {
                var out: T = undefined;
                for (v, &out) |x, *o| o.* = try s.value(info.child, x);
                return out;
            },
            else => return v,
        }
    }
};

fn spellInstance(c: *Checker, w: *std.Io.Writer, name: []const u8, args: []const Unit.Instance.Arg) std.Io.Writer.Error!void {
    try w.print("{s}<", .{name});
    for (args, 0..) |arg, i| {
        if (i > 0) try w.writeAll(", ");
        switch (arg) {
            .type => |t| try spell(c, w, t),
            .number => |n| try w.print("{d}", .{n}),
        }
    }
    try w.writeByte('>');
}

/// Writes `t` the way it's spelled.
pub fn spell(c: *Checker, w: *std.Io.Writer, t: Unit.TypeId) std.Io.Writer.Error!void {
    return Unit.spellOf(c.types.items, c.decls.items, w, t);
}
