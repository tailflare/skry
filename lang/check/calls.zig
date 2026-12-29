//! How functions are called and found.

const std = @import("std");

const Ast = @import("../syntax/Ast.zig");
const Unit = @import("../Unit.zig");
const check = @import("check.zig");

const Checker = check.Checker;
const Error = check.Error;

/// The calling convention in `attrs`, if any.
pub fn convention(c: *Checker, attrs: []const Unit.Attribute) Error!?Unit.Convention {
    const map = std.StaticStringMap(Unit.Convention).initComptime([_]struct { []const u8, Unit.Convention }{
        .{ "Skry.Cdecl", .c },           .{ "Skry.System", .system },
        .{ "Skry.Stdcall", .stdcall },   .{ "Skry.Thiscall", .thiscall },
        .{ "Skry.Fastcall", .fastcall }, .{ "Skry.Vectorcall", .vectorcall },
    });
    var out: ?Unit.Convention = null;
    for (attrs) |a| {
        const conv = map.get(c.decls.items[@backingInt(a.decl)].name) orelse continue;
        if (out != null) try c.fail(a.source.file, a.source.at, "it has two conventions", .{});
        out = conv;
    }
    return out;
}

/// Whether `d` has an attribute saying where it is.
pub fn isFound(c: *const Checker, d: Unit.Decl) bool {
    return for (d.attributes) |a| {
        const attr = c.decls.items[@backingInt(a.decl)];
        if (attr.kind.attribute.locates or std.mem.eql(u8, attr.name, "Skry.Export") or std.mem.eql(u8, attr.name, "Skry.EntryPoint") or std.mem.eql(u8, attr.name, "Skry.Slot")) break true;
    } else false;
}

/// Works out how a function or static is found.
pub fn found(c: *Checker, d: Unit.Decl, in: ?Unit.DeclId, made: bool) Error!?Unit.Found {
    var out: ?Unit.Found = if (in) |t| .{ .table = t } else null;
    for (d.attributes, 0..) |a, i| {
        const attr = c.decls.items[@backingInt(a.decl)];
        const this: Unit.Found = if (std.mem.eql(u8, attr.name, "Skry.Slot"))
            .{ .slot = .{ .attribute = @intCast(i) } }
        else if (std.mem.eql(u8, attr.name, "Skry.Export"))
            .{ .@"export" = try exported(c, d, a) orelse continue }
        else if (std.mem.eql(u8, attr.name, "Skry.EntryPoint"))
            .{ .entry = a.args[0].value.string }
        else if (attr.kind.attribute.locates)
            .{ .located = @intCast(i) }
        else
            continue;
        if (out != null) {
            try c.fail(a.source.file, a.source.at, "{s} is found two ways", .{d.name});
            continue;
        }
        out = this;
    }
    if (out == null and made) return .made;
    if (out == null) try c.fail(d.source.file, d.source.at, "{s} needs to say where it is, like Export(\"example.dll\")", .{d.name});
    return out;
}

/// Whether the current declaration is a C++ member function: `Thiscall`, or in its object's table and not `Cdecl`.
pub fn isMember(c: *Checker, how: Unit.Found) bool {
    const declared = c.declAttributes();
    return switch (how) {
        .slot => c.attributeNamed(declared, "Skry.Cdecl") == null,
        .located, .@"export" => c.attributeNamed(declared, "Skry.Thiscall") != null,
        else => false,
    };
}

/// `sig` with its result through a pointer after `this`.
pub fn afterSelf(c: *Checker, sig: Unit.Signature) Error!Unit.Signature {
    const through = try c.pointerTo(sig.ret, false);
    var name: []const u8 = "result";
    while (for (sig.params) |x| {
        if (std.mem.eql(u8, x.name, name)) break true;
    } else false) name = try std.fmt.allocPrint(c.a, "{s}_", .{name});
    const params = try std.mem.concat(c.a, Unit.Param, &.{ sig.params[0..1], &.{.{ .name = name, .type = through }}, sig.params[1..] });
    var out = sig;
    out.params = params;
    out.ret = through;
    return out;
}

/// `example.dll` or `example.dll!symbol`, for all platforms or one label each.
fn exported(c: *Checker, d: Unit.Decl, a: Unit.Attribute) Error!?Unit.Export {
    // Several names each need a label
    if (a.args.len > 1) for (a.args) |arg| if (arg.when == null) {
        try c.fail(a.source.file, a.source.at, "name each library's platform, like Export(windows: \"a.dll\", linux: \"liba.so\")", .{});
        return null;
    };
    const names = try c.a.alloc(Unit.Export.Name, a.args.len);
    const short = d.name[if (std.mem.lastIndexOfScalar(u8, d.name, '.')) |dot| dot + 1 else 0..];
    for (a.args, names) |arg, *n| {
        const text = arg.value.string;
        const bang = std.mem.indexOfScalar(u8, text, '!');
        n.* = .{
            .when = arg.when,
            .library = if (bang) |b| text[0..b] else text,
            .symbol = if (bang) |b| text[b + 1 ..] else short,
        };
        if (n.library.len == 0 or n.symbol.len == 0) {
            try c.fail(a.source.file, a.source.at, "an export needs a library, and can have a symbol, like \"example.dll!Run\"", .{});
            return null;
        }
    }
    return .{ .names = names };
}

/// Lowers a `[Loads(loader)]` namespace.
pub fn table(c: *Checker, p: check.Pending, a: Ast.Attribute) Error!Unit.Decl.Kind {
    const id = c.current;
    var functions: std.ArrayList(Unit.DeclId) = .empty;
    for (c.pending.items, 0..) |o, i| if (o.scope.table == id and o.item == .item and o.item.item.kind == .function)
        try functions.append(c.a, @fromBackingInt(@intCast(i)));
    const args = a.args orelse &.{};
    const path = if (args.len == 1 and args[0].key == null and args[0].value.kind == .path) args[0].value.kind.path else {
        try c.fail(p.file, a.at, "Loads needs a loader, like Loads(vkGetDeviceProcAddr)", .{});
        return .{ .table = .{ .loader = id, .functions = functions.items } };
    };
    const loader = try c.lookup(p.file, p.scope, args[0].at, path) orelse return .{ .table = .{ .loader = id, .functions = functions.items } };
    try c.lower(loader);
    const ok = switch (c.decls.items[@backingInt(loader)].kind) {
        .function => |f| f.found != .table and f.signature.params.len > 0 and
            c.resolved(f.signature.params[f.signature.params.len - 1].type) == .cstring and
            switch (c.resolved(f.signature.ret)) {
                .pointer, .optional => true,
                else => false,
            },
        else => false,
    };
    if (!ok) try c.fail(p.file, args[0].at, "a loader has to be a function outside the table that returns a pointer and takes a cstring name last", .{});
    return .{ .table = .{ .loader = loader, .functions = functions.items } };
}
