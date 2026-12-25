//! Checks attributes where they're used.

const std = @import("std");

const Ast = @import("../syntax/Ast.zig");
const Unit = @import("../Unit.zig");
const check = @import("check.zig");
const exprs = @import("exprs.zig");
const values = @import("values.zig");
const targets = @import("targets.zig");

const Checker = check.Checker;
const Error = check.Error;
const Scope = check.Scope;

pub const Lowered = struct {
    list: []const Unit.Attribute = &.{},

    /// From its `Only` and what's around it.
    only: Unit.Variants,

    /// An attribute's `On` and `Locates`.
    on: Unit.Places = .full,

    within: []const Unit.DeclId = &.{},
    locates: bool = false,
};

/// Lowers `attrs` for a `place`. A null place is a namespace, for its `Only` alone.
pub fn lower(c: *Checker, file: u32, scope: Scope, attrs: []const Ast.Attribute, place: ?Unit.Place, around: Unit.Variants) Error!Lowered {
    var out: Lowered = .{ .only = around };
    var seen_only = false;
    for (attrs) |a| if (isSkrys(a, "Only")) {
        if (seen_only) try c.fail(file, a.at, "Only is on it twice", .{});
        seen_only = true;
        out.only = try targets.both(c, out.only, try only(c, file, a));
    };
    var list: std.ArrayList(Unit.Attribute) = .empty;
    for (attrs) |a| {
        if (isSkrys(a, "Only")) continue;
        // Done when the namespace is collected
        if (isSkrys(a, "Loads")) {
            if (place != null and place != .namespace) try c.fail(file, a.at, "Loads can only go on a namespace", .{});
            continue;
        }
        if (isSkrys(a, "On") or isSkrys(a, "Locates")) {
            if (place == null) continue;
            if (place != .attribute) {
                try c.fail(file, a.at, "{s} goes on an attribute", .{a.name[0]});
                continue;
            }
            if (isSkrys(a, "On")) try on(c, file, scope, a, &out) else if (a.args != null) try c.fail(file, a.at, "Locates takes nothing", .{}) else out.locates = true;
            continue;
        }
        const where = place orelse continue;
        const lowered = try use(c, file, scope, a, .{ .on = where }) orelse continue;
        for (list.items) |o| if (o.decl == lowered.decl) {
            try c.fail(file, a.at, "{s} is on it twice", .{c.decls.items[@backingInt(o.decl)].name});
            break;
        };
        try list.append(c.a, lowered);
    }
    out.list = list.items;
    return out;
}

fn isSkrys(a: Ast.Attribute, name: []const u8) bool {
    return a.name.len == 1 and std.mem.eql(u8, a.name[0], name);
}

/// On something, or inside another attribute.
pub const Use = union(enum) { on: Unit.Place, within: Unit.DeclId };

/// Lowers one attribute, or gives null if it's wrong.
pub fn use(c: *Checker, file: u32, scope: Scope, a: Ast.Attribute, where: Use) Error!?Unit.Attribute {
    const id = try c.lookupAttribute(file, scope, a.at, a.name) orelse return null;
    try c.lower(id);
    const d = &c.decls.items[@backingInt(id)];
    const decl = d.kind.attribute;
    switch (where) {
        .on => |place| if (!decl.on.contains(place)) {
            try c.fail(file, a.at, "{s} doesn't go on a {s}", .{ d.name, @tagName(place) });
            return null;
        },
        .within => |of| if (std.mem.findScalar(Unit.DeclId, decl.within, of) == null) {
            try c.fail(file, a.at, "{s} doesn't go in {s}", .{ d.name, c.decls.items[@backingInt(of)].name });
            return null;
        },
    }
    var args: std.ArrayList(Unit.Attribute.Arg) = .empty;
    var whole = true;
    var next: u32 = 0;
    // A list takes the rest if only optional fields come after it, which are then given by name
    const last: ?u32 = last: {
        var i = decl.fields.len;
        while (i > 0) : (i -= 1) {
            const t = c.resolved(decl.fields[i - 1].type.?);
            if (t == .slice) break :last @intCast(i - 1);
            if (t != .optional) break;
        }
        break :last null;
    };
    var rest: std.ArrayList(*const Ast.Expr) = .empty;
    var keys: std.ArrayList([]const Ast.Pick) = .empty;
    for (a.args orelse &.{}) |arg| if (arg.key) |key| if (fieldNamed(decl, key) == null) try keys.append(c.a, key);
    var key_at: usize = 0;
    for (a.args orelse &.{}) |arg| {
        var field: u32 = 0;
        var when: ?Unit.Variants = null;
        if (arg.key_value != null) {
            try c.fail(file, arg.at, "expected a field's name, or a platform or tag, like x86: 4", .{});
            continue;
        }
        if (arg.key) |key| {
            if (fieldNamed(decl, key)) |i| field = i else {
                defer key_at += 1;
                when = try targets.nearest(c, try targets.condition(c, file, arg.at, key) orelse continue, keys.items, key_at);
                if (decl.fields.len != 1) {
                    try c.fail(file, arg.at, "only attributes with one field can differ by platform, like x86: 4", .{});
                    continue;
                }
            }
        } else {
            if (next >= decl.fields.len) {
                try c.fail(file, arg.at, "{s} takes {d} arguments", .{ d.name, decl.fields.len });
                continue;
            }
            field = next;
            if (last == next) {
                try rest.append(c.a, arg.value);
                continue;
            }
            next += 1;
        }
        const f = decl.fields[field];
        for (args.items) |o| if (o.field == field and overlap(o.when, when)) {
            try c.fail(file, arg.at, "{s} is given twice for the same platform or tag", .{f.name});
            break;
        };
        const value = try valueOf(c, file, scope, &.{arg.value}, f.type.?, decl.form(field), id);
        if (value == .null and c.resolved(f.type.?) != .optional) whole = false;
        try args.append(c.a, .{ .field = field, .when = when, .value = value });
    }
    if (last) |field| {
        const given = for (args.items) |o| {
            if (o.field == field) break true;
        } else false;
        if (given and rest.items.len > 0) {
            try c.fail(file, rest.items[0].at, "{s} is given twice for the same platform or tag", .{decl.fields[field].name});
        } else if (!given and (rest.items.len > 0 or field > 0)) {
            const value = try valueOf(c, file, scope, rest.items, decl.fields[field].type.?, decl.form(field), id);
            if (value == .null) whole = false;
            try args.append(c.a, .{ .field = field, .value = value });
        }
    }
    // With only some platforms given, it's only on those
    for (decl.fields, 0..) |f, i| {
        const given = for (args.items) |o| {
            if (o.field == i) break true;
        } else false;
        if (given or c.resolved(f.type.?) == .optional) continue;
        if (f.default) |value| {
            try args.append(c.a, .{ .field = @intCast(i), .value = value });
            continue;
        }
        try c.fail(file, a.at, "{s} needs {s}", .{ d.name, f.name });
        whole = false;
    }
    if (!whole) return null;
    return .{ .decl = id, .source = .{ .file = file, .at = a.at }, .args = args.items };
}

/// The value `given` is for a field of type `t`.
fn valueOf(c: *Checker, file: u32, scope: Scope, given: []const *const Ast.Expr, t: Unit.TypeId, form: Unit.AttributeDecl.Form, of: Unit.DeclId) Error!Unit.Value {
    const list = switch (c.resolved(t)) {
        .slice => |s| s,
        else => return itemOf(c, file, scope, given[0], t, form, of),
    };
    if (given.len == 1 and given[0].kind == .literal) {
        if (form == .value) return values.of(c, file, scope, given[0], t);
        const items = try c.a.alloc(Unit.Value, given[0].kind.literal.len);
        for (given[0].kind.literal, items) |arg, *v| v.* = try itemOf(c, file, scope, arg.value, list.child, form, of);
        return .{ .items = items };
    }
    const items = try c.a.alloc(Unit.Value, given.len);
    for (given, items) |e, *v| v.* = try itemOf(c, file, scope, e, list.child, form, of);
    return .{ .items = items };
}

/// One value, or one item of a list.
fn itemOf(c: *Checker, file: u32, scope: Scope, e: *const Ast.Expr, t: Unit.TypeId, form: Unit.AttributeDecl.Form, of: Unit.DeclId) Error!Unit.Value {
    if (form == .value) return values.of(c, file, scope, e, t);
    if (c.resolved(t) == .optional and e.kind == .path and e.kind.path.len == 1 and std.mem.eql(u8, e.kind.path[0], "null")) return .null;
    return .{ .string = try exprs.text(c, file, scope, e, form, of) orelse return .null };
}

fn fieldNamed(decl: Unit.AttributeDecl, key: []const Ast.Pick) ?u32 {
    if (key.len != 1 or key[0].range != .one) return null;
    for (decl.fields, 0..) |f, i| if (std.mem.eql(u8, f.name, key[0].name)) return @intCast(i);
    return null;
}

/// Whether two sets of variants overlap.
fn overlap(x: ?Unit.Variants, y: ?Unit.Variants) bool {
    const a = x orelse return y == null;
    const b = y orelse return false;
    return targets.meet(a, b);
}

/// `Only(windows, V2.. | Kai, !Demo)`. All arguments have to hold.
fn only(c: *Checker, file: u32, a: Ast.Attribute) Error!Unit.Variants {
    const args = a.args orelse &.{};
    if (args.len == 0) {
        try c.fail(file, a.at, "Only needs platforms or tags, like Only(windows, x64)", .{});
        return c.everywhere;
    }
    var out = c.everywhere;
    for (args) |arg| {
        var one: [1]Ast.Pick = undefined;
        const picked = try targets.condition(c, file, arg.at, picksOf(arg, &one) orelse {
            try c.fail(file, arg.at, "Only needs platforms or tags, like Only(windows, x64)", .{});
            continue;
        }) orelse continue;
        out = try targets.both(c, out, picked);
    }
    return out;
}

/// `On(struct, field)`, or `On(At)` for inside another attribute.
fn on(c: *Checker, file: u32, scope: Scope, a: Ast.Attribute, out: *Lowered) Error!void {
    const how = "On names what an attribute goes on, like On(struct, field)";
    out.on = .empty;
    var within: std.ArrayList(Unit.DeclId) = .empty;
    for (a.args orelse &.{}) |arg| {
        if (arg.key != null or arg.key_value != null or arg.value.kind != .path) {
            try c.fail(file, arg.at, how, .{});
            continue;
        }
        const path = arg.value.kind.path;
        if (path.len == 1) if (std.meta.stringToEnum(Unit.Place, path[0])) |place| {
            out.on.insert(place);
            continue;
        };
        const id = try c.lookupAttributeQuietly(file, scope, arg.at, path) orelse {
            try c.fail(file, arg.at, "On can't be {s}, only something like struct or field, or another attribute", .{try std.mem.join(c.a, ".", path)});
            continue;
        };
        try within.append(c.a, id);
    }
    if (out.on.count() == 0 and within.items.len == 0) try c.fail(file, a.at, how, .{});
    out.within = within.items;
}

/// Reads an argument that's just names, like `x64` or `windows | linux`. `one` holds a single name.
fn picksOf(arg: Ast.Arg, one: *[1]Ast.Pick) ?[]const Ast.Pick {
    if (arg.key != null) return null;
    return switch (arg.value.kind) {
        .picks => |ps| ps,
        .path => |path| if (path.len == 1) blk: {
            one.* = .{.{ .name = path[0] }};
            break :blk one;
        } else null,
        else => null,
    };
}

/// Lowers an attribute's declaration.
pub fn declaration(c: *Checker, p: check.Pending, x: Ast.AttributeDecl) Error!Unit.Decl.Kind {
    var fields: std.ArrayList(Unit.Field) = .empty;
    var forms: std.ArrayList(Unit.AttributeDecl.Form) = .empty;
    var plain_only = true;
    for (x.members) |m| {
        const f = switch (m.kind) {
            .field => |f| f,
            else => {
                try c.fail(p.file, m.at, "attributes can only have fields, like bytes: u64", .{});
                continue;
            },
        };
        const written = f.type orelse {
            try c.fail(p.file, m.at, "an attribute's field needs a type", .{});
            continue;
        };
        if (m.attributes.len > 0) try c.fail(p.file, m.at, "an attribute's field can't have attributes", .{});
        const t = try fieldType(c, p, written);
        const plain = switch (c.resolved(t)) {
            .optional => |child| child,
            .slice => |s| s.child,
            else => t,
        };
        if (!try argument(c, plain)) try c.fail(p.file, written.at, "an attribute's field has to be a number, bool, string, enum, name, expr, attribute or tagged union of those, or an optional or list of those", .{});
        const default = if (f.default) |e| try values.of(c, p.file, p.scope, e, t) else null;
        try fields.append(c.a, .{ .name = f.name, .doc = m.doc, .source = .{ .file = p.file, .at = m.at }, .type = t, .default = default, .only = c.everywhere });
        const form = formOf(written);
        if (form != .value) plain_only = false;
        try forms.append(c.a, form);
    }
    return .{ .attribute = .{ .fields = fields.items, .forms = if (plain_only) &.{} else forms.items } };
}

fn formOf(t: *const Ast.Type) Unit.AttributeDecl.Form {
    return switch (t.kind) {
        .name => |n| if (n.path.len != 1 or n.args.len != 0) .value else if (std.mem.eql(u8, n.path[0], "expr")) .expr else if (std.mem.eql(u8, n.path[0], "attribute")) .attribute else .value,
        .optional => |child| formOf(child),
        .slice => |s| formOf(s.child),
        else => .value,
    };
}

/// A field's type. Only here can it be `name`, `expr` or `attribute`.
fn fieldType(c: *Checker, p: check.Pending, t: *const Ast.Type) Error!Unit.TypeId {
    if (t.kind == .name and formOf(t) != .value) return c.intern(.string);
    return switch (t.kind) {
        .name => |n| if (n.path.len == 1 and n.args.len == 0 and std.mem.eql(u8, n.path[0], "name")) c.intern(.name) else c.typeOf(p, t, null),
        .optional => |child| c.intern(.{ .optional = try fieldType(c, p, child) }),
        .slice => |s| c.intern(.{ .slice = .{ .child = try fieldType(c, p, s.child), .constant = s.constant } }),
        else => c.typeOf(p, t, null),
    };
}

fn argument(c: *Checker, t: Unit.TypeId) Error!bool {
    return switch (c.resolved(t)) {
        .bool, .int, .float, .usize, .isize, .string, .cstring, .name => true,
        .decl => |d| {
            try c.lower(d);
            return switch (c.decls.items[@backingInt(d)].kind) {
                .@"enum" => true,
                .@"union" => |un| {
                    if (un.base == null) return false;
                    for (un.fields) |f| if (f.type) |ft| if (!try argument(c, ft)) return false;
                    return true;
                },
                else => false,
            };
        },
        else => false,
    };
}
