//! What every generator needs to work out from a unit.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Unit = @import("../Unit.zig");

pub const Error = Allocator.Error || std.Io.Writer.Error;

pub const fileName = @import("../library.zig").fileName;

/// `u` for languages whose main version of a `[Parks]` function is the async one: `read` is async, and `readSync` waits.
pub fn asyncFirst(a: Allocator, u: *const Unit) Allocator.Error!*const Unit {
    const decls = try a.dupe(Unit.Decl, u.decls);
    for (decls) |*d| if (d.kind == .trait) {
        const functions = d.kind.trait.functions;
        const named = try a.dupe(Unit.Trait.Method, functions);
        for (named) |*m| {
            if (m.async_version != null) m.name = try std.fmt.allocPrint(a, "{s}Sync", .{m.name});
            if (m.async_of) |of| m.name = functions[of].name;
        }
        d.kind.trait.functions = named;
    };
    const out = try a.create(Unit);
    out.* = u.*;
    out.decls = decls;
    return out;
}

/// Whether it's `Skry.Promise` or `Skry.Done`, which does nothing for whoever ignores it.
pub fn isAwaited(u: *const Unit, d: Unit.DeclId) bool {
    const x = u.decl(d);
    const name = if (x.instance) |i| u.decl(i.of).name else x.name;
    return std.mem.eql(u8, name, "Skry.Promise") or std.mem.eql(u8, name, "Skry.Done");
}

/// The function type `t` is, looking through aliases.
pub fn fnOf(u: *const Unit, t: Unit.TypeId) ?Unit.TypeId {
    var at = t;
    while (true) switch (u.typeOf(at)) {
        .function => return at,
        .decl => |d| switch (u.decl(d).kind) {
            .alias => |x| at = x,
            else => return null,
        },
        else => return null,
    };
}

/// Whether a generator writes it. Generics' templates aren't written.
pub fn written(u: *const Unit, d: Unit.Decl) bool {
    if (d.generics.len > 0) return false;
    if (d.instance) |i| if (i.open) return false;
    return !made(u, d);
}

/// Whether it's only for the tool that makes it, like a function with code or a static with no type.
pub fn made(u: *const Unit, d: Unit.Decl) bool {
    return switch (d.kind) {
        .function => |f| f.found == .made or isGiven(f.found),
        .static => |s| s.found == .made or u.typeOf(s.type) == .void,
        else => false,
    };
}

/// Whether it's Skry's own, or an instance of one.
pub fn skrys(u: *const Unit, d: Unit.Decl) bool {
    if (d.instance) |i| return skrys(u, u.decl(i.of).*);
    return std.mem.startsWith(u8, d.name, "Skry.") and d.kind != .attribute;
}

/// Whether its hash gets written. Only plain Skry traits have one.
pub fn hashed(u: *const Unit, d: Unit.DeclId) bool {
    const x = u.decl(d);
    return x.kind == .trait and x.kind.trait.dispatch == .object and x.generics.len == 0 and x.instance == null;
}

/// Whether it's `Skry.Any` or `Skry.AnyValue`, a generic function's type in a table.
pub fn isAny(u: *const Unit, d: Unit.DeclId) bool {
    return std.mem.eql(u8, u.decl(d).name, "Skry.Any") or std.mem.eql(u8, u.decl(d).name, "Skry.AnyValue");
}

/// Whether a generic function can take `d` as its type. It has to be the same for every tag.
pub fn isNamed(u: *const Unit, d: Unit.DeclId) bool {
    const x = u.decl(d);
    return x.generics.len == 0 and x.instance == null and switch (x.kind) {
        .@"struct", .@"union", .bitfield, .@"enum", .thin, .@"opaque" => !isAny(u, d),
        else => false,
    };
}

/// Whether it's a generic trait with one table for every instance, or an instance of one.
pub fn isOpenTrait(u: *const Unit, d: Unit.DeclId) bool {
    const x = u.decl(d);
    const of = if (x.instance) |i| u.decl(i.of) else x;
    return of.generics.len > 0 and of.kind == .trait and of.kind.trait.dispatch == .object;
}

/// Whether `t` uses a generic's parameter.
pub fn usesParam(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.typeOf(t)) {
        .param, .of => true,
        .pointer => |p| usesParam(u, p.child),
        .optional => |c| usesParam(u, c),
        .array => |a| a.len_param != null or usesParam(u, a.child),
        .slice => |sl| usesParam(u, sl.child),
        .error_union => |eu| usesParam(u, eu.set) or usesParam(u, eu.payload),
        .function => |f| for (f.params) |p| {
            if (usesParam(u, p.type)) break true;
        } else usesParam(u, f.ret),
        .decl => |d| if (u.decl(d).instance) |i| i.open else false,
        else => false,
    };
}

/// What a lent parameter or a `result` points at.
pub fn behind(u: *const Unit, t: Unit.TypeId) Unit.TypeId {
    return switch (u.typeOf(t)) {
        .optional => |c| behind(u, c),
        .pointer => |p| p.child,
        else => unreachable,
    };
}

/// The error set `sig` returns, if any.
pub fn failing(u: *const Unit, sig: Unit.Signature) ?Unit.TypeId {
    return switch (u.typeOf(sig.ret)) {
        .error_union => |eu| eu.set,
        else => null,
    };
}

/// The member of a tagged union's tag named as its field `field`.
pub fn tagOf(u: *const Unit, un: Unit.Container, field: u32) ?Unit.Value {
    const e = u.decl(u.resolved(un.base orelse return null).decl).kind.@"enum";
    for (e.members, 0..) |m, i| if (std.mem.eql(u8, m.name, un.fields[field].name)) return .{ .member = @intCast(i) };
    return null;
}

pub fn lastName(n: []const u8) []const u8 {
    return n[if (std.mem.lastIndexOfScalar(u8, n, '.')) |dot| dot + 1 else 0..];
}

/// A whole number in C and C++, with a suffix if it needs one.
pub fn cNumber(a: Allocator, v: i128) Allocator.Error![]const u8 {
    if (v == std.math.minInt(i64)) return "(-9223372036854775807LL - 1)";
    return std.fmt.allocPrint(a, "{d}{s}", .{ v, if (v > std.math.maxInt(i64)) "ULL" else "" });
}

/// Its full name with `_` for `.`.
pub fn symbol(a: Allocator, n: []const u8) Allocator.Error![]const u8 {
    const out = try a.dupe(u8, n);
    std.mem.replaceScalar(u8, out, '.', '_');
    return out;
}

/// Its export on variant `v`.
pub fn exportOn(e: Unit.Export, v: usize) ?Unit.Export.Name {
    var rest: ?Unit.Export.Name = null;
    for (e.names) |n| {
        const when = n.when orelse {
            rest = n;
            continue;
        };
        if (when.contains(v)) return n;
    }
    return rest;
}

/// Which libraries get linked. The rest are loaded on first call.
pub const Linked = union(enum) {
    none,
    all,

    /// Only these, like `kernel32.dll`.
    only: []const []const u8,

    /// Whether it's linked. Its library has to be linked on every variant.
    pub fn has(l: Linked, u: *const Unit, found: Unit.Found) bool {
        if (found != .@"export") return false;
        const linked = switch (l) {
            .none => return false,
            .all => return true,
            .only => |of| of,
        };
        for (0..u.variants.len) |v| {
            const at = exportOn(found.@"export", v) orelse continue;
            for (linked) |n| {
                if (std.ascii.eqlIgnoreCase(n, at.library)) break;
            } else return false;
        }
        return true;
    }
};

/// A COM or Virtual trait's base, if any.
pub fn baseTrait(u: *const Unit, d: Unit.DeclId) ?Unit.DeclId {
    const t = u.decl(d).kind.trait;
    if (t.bases.len == 0) return null;
    return u.resolved(t.bases[0]).decl;
}

/// A COM or Virtual trait's slots on variant `v`, bases' first. Null is a gap.
pub fn slots(a: Allocator, u: *const Unit, d: Unit.DeclId, v: usize) Allocator.Error![]?Unit.Trait.Method {
    const out = try a.alloc(?Unit.Trait.Method, u.decl(d).kind.trait.slotsOn(v));
    @memset(out, null);
    var at: ?Unit.DeclId = d;
    while (at) |tr| : (at = baseTrait(u, tr)) {
        for (u.decl(tr).kind.trait.functions) |m| if (m.only.contains(v)) {
            out[m.slotOn(v)] = m;
        };
    }
    return out;
}

/// Whether `m` has `[Lent]`, so what it gives stays the giver's.
pub fn isLent(u: *const Unit, m: Unit.Trait.Method) bool {
    for (m.attributes) |at| if (std.mem.eql(u8, u.decl(at.decl).name, "Skry.Lent")) return true;
    return false;
}

/// A call on a Skry trait: its function, and the bases to go through, outermost first.
pub const Call = struct { method: Unit.Trait.Method, through: []const Unit.DeclId };

/// Every call a Skry trait has on variant `v`: its own, then its bases' unless they're hidden.
pub fn objectCalls(a: Allocator, u: *const Unit, d: Unit.DeclId, v: usize) Allocator.Error![]const Call {
    var out: std.ArrayList(Call) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    try objectCallsOf(a, u, d, &.{}, v, &out, &seen);
    return out.items;
}

fn objectCallsOf(a: Allocator, u: *const Unit, of: Unit.DeclId, through: []const Unit.DeclId, v: usize, out: *std.ArrayList(Call), seen: *std.hash_map.String(void)) Allocator.Error!void {
    const t = u.decl(of).kind.trait;
    for (t.functions) |m| {
        if (!m.only.contains(v)) continue;
        if ((try seen.getOrPut(a, m.name)).found_existing) continue;
        try out.append(a, .{ .method = m, .through = through });
    }
    for (t.bases) |b| {
        const bd = u.resolved(b).decl;
        if (u.decl(bd).kind.trait.slots == 0) continue;
        try objectCallsOf(a, u, bd, try std.mem.concat(a, Unit.DeclId, &.{ through, &.{bd} }), v, out, seen);
    }
}

/// An attribute's values on variant `v`, null for any left out. Null if it isn't on `v`.
pub fn attributeArgs(a: Allocator, u: *const Unit, at: Unit.Attribute, v: usize) Allocator.Error!?[]const ?Unit.Value {
    const fields = u.decl(at.decl).kind.attribute.fields;
    const out = try a.alloc(?Unit.Value, fields.len);
    for (out, 0..) |*value, i| {
        var rest: ?Unit.Value = null;
        var keyed: ?Unit.Value = null;
        for (at.args) |arg| if (arg.field == i) {
            if (arg.when) |when| {
                if (when.contains(v)) keyed = arg.value;
            } else rest = arg.value;
        };
        value.* = keyed orelse rest;
        // Only optional fields can be left out
        if (value.* == null and at.args.len > 0 and fields.len == 1) return null;
    }
    return out;
}

/// What a counted array field like `[count]T` is, if it's one.
pub fn counted(u: *const Unit, f: Unit.Field) ?Unit.Array {
    const t = f.type orelse return null;
    return switch (u.typeOf(t)) {
        .array => |arr| if (arr.count != null) arr else null,
        else => null,
    };
}

/// `t` as part of a name, like `pcu8` for `*const u8`.
pub fn mangle(a: Allocator, u: *const Unit, out: *std.ArrayList(u8), t: Unit.TypeId, named: anytype) (Error || error{Unsupported})!void {
    switch (u.typeOf(t)) {
        .void => try out.appendSlice(a, "void"),
        .bool => try out.appendSlice(a, "bool"),
        .int => |i| try out.print(a, "{c}{d}", .{ @as(u8, if (i.signed) 'i' else 'u'), i.bits }),
        .float => |b| try out.print(a, "f{d}", .{b}),
        .usize => try out.appendSlice(a, "usize"),
        .isize => try out.appendSlice(a, "isize"),
        .cstring => try out.appendSlice(a, "cstr"),
        .osstring => try out.appendSlice(a, "osstr"),
        .utf8 => try out.appendSlice(a, "utf8"),
        .utf16 => try out.appendSlice(a, "utf16"),
        .string => try out.appendSlice(a, "str"),
        .pointer => |p| {
            try out.append(a, if (p.many) 'm' else 'p');
            if (p.constant) try out.append(a, 'c');
            if (p.@"volatile") try out.append(a, 'v');
            try mangle(a, u, out, p.child, named);
        },
        .optional => |c| {
            try out.append(a, 'o');
            try mangle(a, u, out, c, named);
        },
        .array => |arr| {
            try out.print(a, "a{d}", .{arr.len});
            try mangle(a, u, out, arr.child, named);
        },
        .slice => |sl| {
            try out.appendSlice(a, if (sl.constant) "sc" else "s");
            try mangle(a, u, out, sl.child, named);
        },
        .error_union => |eu| {
            try out.append(a, 'r');
            try mangle(a, u, out, eu.set, named);
            try out.append(a, '_');
            try mangle(a, u, out, eu.payload, named);
        },
        .function => |f| {
            try out.print(a, "fn{d}", .{f.params.len});
            if (f.convention != .c) try out.print(a, "{t}", .{f.convention});
            for (f.params) |p| try mangle(a, u, out, p.type, named);
            try mangle(a, u, out, f.ret, named);
        },
        .decl => |d| try out.appendSlice(a, try named.name(d)),
        .of => |x| try out.print(a, "_{d}", .{x.index}),
        .param => |p| try out.print(a, "_{s}", .{u.decl(p.decl).generics[p.index].name}),
        .name => return error.Unsupported,
    }
}

/// How many bytes the arguments take, for stdcall, fastcall and vectorcall names.
pub fn argBytes(u: *const Unit, sig: Unit.Signature, v: usize, unit: u64) u64 {
    var n: u64 = 0;
    for (sig.params) |p| n += std.mem.alignForward(u64, u.mem(p.type, v).size, unit);
    return n;
}

// Target sets

/// Every declaration's full name, for quick lookups.
pub fn names(a: Allocator, u: *const Unit) Error!std.hash_map.String(void) {
    var all: std.hash_map.String(void) = .empty;
    for (u.decls) |x| try all.put(a, x.name, {});
    return all;
}

/// Which target sets each declaration depends on, one bit each. Null past 64 sets.
pub fn relevance(a: Allocator, u: *const Unit) Error!?[]u64 {
    const rel = try a.alloc(u64, u.decls.len);
    @memset(rel, 0);
    if (u.targets.len == 0) return rel;
    if (u.targets.len > 64) return null;
    const nv = u.variants.len;
    const keys = try a.alloc([]const u8, nv);
    const refs = try a.alloc([]const Unit.DeclId, u.decls.len);
    for (u.decls, 0..) |x, i| {
        var list: std.ArrayList(Unit.DeclId) = .empty;
        try refsOf(a, u, x, &list);
        refs[i] = list.items;
        for (keys, 0..) |*k, v| k.* = if (x.only.contains(v)) try key(a, u, x, v) else "";
        for (0..nv) |p| for (p + 1..nv) |q| {
            if (!x.only.contains(p) or !x.only.contains(q)) continue;
            const set = onlyApart(u, p, q) orelse continue;
            if (!std.mem.eql(u8, keys[p], keys[q])) rel[i] |= @as(u64, 1) << @intCast(set);
        };
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (refs, 0..) |list, i| for (list) |r| {
            const more = rel[i] | rel[@backingInt(r)];
            if (more == rel[i]) continue;
            rel[i] = more;
            changed = true;
        };
    }
    return rel;
}

/// The target set two variants differ by, if that's all that differs.
fn onlyApart(u: *const Unit, p: usize, q: usize) ?usize {
    const a = u.variants[p];
    const b = u.variants[q];
    if (a.platform != b.platform) return null;
    var which: ?usize = null;
    for (a.tags, b.tags, 0..) |x, y, set| if (x != y) {
        if (which != null) return null;
        which = set;
    };
    return which;
}

/// Everything about a declaration that can change by variant, as bytes to compare.
fn key(a: Allocator, u: *const Unit, x: Unit.Decl, v: usize) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    if (x.layout.len > 0) if (x.layout[v]) |lay| {
        try w.print("{d},{d},{d};", .{ lay.size, lay.alignment, lay.payload });
        for (lay.fields) |pl| try w.print("{d}@{d}:{d},{d},{d};", .{ pl.field, pl.offset, pl.size, pl.alignment, pl.natural });
    };
    switch (x.kind) {
        .@"enum", .error_set => |e| for (e.members) |m| try w.writeByte(if (m.only.contains(v)) '1' else '0'),
        .trait => |t| {
            for (t.functions) |m| if (m.only.contains(v)) try w.print("{d},", .{m.slotOn(v)}) else try w.writeByte('-');
            try w.print("{d}", .{t.slotsOn(v)});
        },
        .table => |t| for (t.functions) |f| try w.writeByte(if (u.decl(f).only.contains(v)) '1' else '0'),
        .function => |f| if (f.found == .field) {
            const at = u.decl(f.found.field.place).*;
            try foundKey(w, at, at.kind.static.found, v);
        } else try foundKey(w, x, f.found, v),
        .static => |s| try foundKey(w, x, s.found, v),
        else => {},
    }
    return out.written();
}

fn foundKey(w: *std.Io.Writer, x: Unit.Decl, found: Unit.Found, v: usize) Error!void {
    switch (found) {
        .@"export" => |e| if (exportOn(e, v)) |n| try w.print("{s}!{s}", .{ n.library, n.symbol }),
        .located => |i| for (x.attributes[i].args, 0..) |arg, j| {
            if (arg.when == null or arg.when.?.contains(v)) try w.print("{d},", .{j});
        },
        .table, .made, .entry, .given, .field => {},
    }
}

/// Whether whatever's built with it gives it, instead of it being found.
pub fn isGiven(found: Unit.Found) bool {
    return found == .entry or found == .given;
}

/// Whether the field with this `place` can be found on `v`.
pub fn hasPlace(a: Allocator, u: *const Unit, place: Unit.DeclId, v: usize) Error!bool {
    const x = u.decl(place);
    return try attributeArgs(a, u, x.attributes[x.kind.static.found.located], v) != null;
}

/// The declarations it uses.
pub fn refsOf(a: Allocator, u: *const Unit, x: Unit.Decl, out: *std.ArrayList(Unit.DeclId)) Allocator.Error!void {
    switch (x.kind) {
        .@"struct", .@"union", .bitfield => |c| {
            if (c.base) |b| try typeRefs(a, u, b, out);
            for (c.fields) |f| if (f.type) |t| try typeRefs(a, u, t, out);
        },
        .thin => |t| try typeRefs(a, u, t.backing, out),
        .alias => |t| try typeRefs(a, u, t, out),
        .constant => |k| try typeRefs(a, u, k.type, out),
        .function => |f| {
            try signatureRefs(a, u, f.signature, out);
            if (f.found == .field) try out.append(a, f.found.field.place);
        },
        .static => |s| try typeRefs(a, u, s.type, out),
        .trait => |t| {
            for (t.bases) |b| try typeRefs(a, u, b, out);
            for (t.functions) |m| try signatureRefs(a, u, m.signature, out);
        },
        .table => |t| {
            try out.append(a, t.loader);
            try out.appendSlice(a, t.functions);
        },
        .attribute => |at| for (at.fields) |f| if (f.type) |t| try typeRefs(a, u, t, out),
        .@"enum", .error_set, .@"opaque" => {},
    }
}

/// The types `x` itself uses, not the ones inside those.
pub fn typesOf(a: Allocator, u: *const Unit, x: Unit.Decl, out: *std.ArrayList(Unit.TypeId)) Allocator.Error!void {
    _ = u;
    switch (x.kind) {
        .@"struct", .@"union", .bitfield => |c| {
            if (c.base) |b| try out.append(a, b);
            for (c.fields) |f| if (f.type) |t| try out.append(a, t);
        },
        .thin => |t| try out.append(a, t.backing),
        .alias => |t| try out.append(a, t),
        .constant => |k| try out.append(a, k.type),
        .function => |f| try signatureTypes(a, f.signature, out),
        .static => |s| try out.append(a, s.type),
        .trait => |t| {
            try out.appendSlice(a, t.bases);
            for (t.functions) |m| try signatureTypes(a, m.signature, out);
        },
        .attribute => |at| for (at.fields) |f| if (f.type) |t| try out.append(a, t),
        .table, .@"enum", .error_set, .@"opaque" => {},
    }
}

fn signatureTypes(a: Allocator, sig: Unit.Signature, out: *std.ArrayList(Unit.TypeId)) Allocator.Error!void {
    for (sig.params) |p| try out.append(a, p.type);
    try out.append(a, sig.ret);
}

fn signatureRefs(a: Allocator, u: *const Unit, sig: Unit.Signature, out: *std.ArrayList(Unit.DeclId)) Allocator.Error!void {
    for (sig.params) |p| try typeRefs(a, u, p.type, out);
    try typeRefs(a, u, sig.ret, out);
}

fn typeRefs(a: Allocator, u: *const Unit, t: Unit.TypeId, out: *std.ArrayList(Unit.DeclId)) Allocator.Error!void {
    switch (u.typeOf(t)) {
        .pointer => |p| try typeRefs(a, u, p.child, out),
        .optional => |c| try typeRefs(a, u, c, out),
        .array => |arr| try typeRefs(a, u, arr.child, out),
        .slice => |sl| try typeRefs(a, u, sl.child, out),
        .error_union => |eu| {
            try typeRefs(a, u, eu.set, out);
            try typeRefs(a, u, eu.payload, out);
        },
        .function => |f| try signatureRefs(a, u, f, out),
        .decl => |d| try out.append(a, d),
        else => {},
    }
}

/// The fields set in a bitfield's constant.
pub const Fields = @FieldType(Unit.Value, "fields");

/// A bitfield constant as a number on variant `v`, or null if it isn't there.
pub fn bitsOn(u: *const Unit, d: Unit.DeclId, fields: Fields, v: usize) ?u128 {
    const c = u.decl(d).kind.bitfield;
    const lay = if (v < u.decl(d).layout.len) u.decl(d).layout[v] orelse return null else return null;
    var n: u128 = 0;
    for (fields) |f| {
        const i = for (c.fields, 0..) |x, i| {
            if (std.mem.eql(u8, x.name, f.name)) break i;
        } else continue;
        const p = for (lay.fields) |p| {
            if (p.field == i) break p;
        } else continue;
        const raw: u128 = switch (f.value) {
            .bool => |b| @intFromBool(b),
            .int => |x| @bitCast(x),
            .member => |m| @bitCast(switch (u.decl(u.resolved(c.fields[i].type.?).decl).kind) {
                .@"enum" => |e| e.members[m].value,
                else => 0,
            }),
            else => 0,
        };
        const mask: u128 = if (p.size >= 128) ~@as(u128, 0) else (@as(u128, 1) << @intCast(p.size)) - 1;
        n |= (raw & mask) << @intCast(p.offset);
    }
    return n;
}

/// A bitfield constant as a number, or null if variants differ.
pub fn bitsOf(u: *const Unit, d: Unit.DeclId, fields: Fields) ?u128 {
    var got: ?u128 = null;
    for (0..u.variants.len) |v| if (bitsOn(u, d, fields, v)) |n| {
        if (got != null and got.? != n) return null;
        got = n;
    };
    return got;
}

/// `n` as bitfield `d`'s bits. Negatives wrap to its size.
pub fn bitsNumber(u: *const Unit, d: Unit.DeclId, n: i128) u128 {
    const width: u8 = for (u.decl(d).layout) |l| {
        if (l) |x| break @intCast(x.size * 8);
    } else 128;
    const raw: u128 = @bitCast(n);
    return if (width >= 128) raw else raw & ((@as(u128, 1) << @intCast(width)) - 1);
}

/// Every fn type in `x`'s types.
pub fn fnsOf(a: Allocator, u: *const Unit, x: Unit.Decl, out: *std.ArrayList(Unit.TypeId)) Allocator.Error!void {
    var refs: std.ArrayList(Unit.TypeId) = .empty;
    try typesOf(a, u, x, &refs);
    while (refs.pop()) |t| switch (u.typeOf(t)) {
        .pointer => |p| try refs.append(a, p.child),
        .optional => |c| try refs.append(a, c),
        .array => |arr| try refs.append(a, arr.child),
        .slice => |sl| try refs.append(a, sl.child),
        .error_union => |eu| try refs.appendSlice(a, &.{ eu.set, eu.payload }),
        .function => |f| {
            if (std.mem.indexOfScalar(Unit.TypeId, out.items, t) == null) try out.append(a, t);
            for (f.params) |p| try refs.append(a, p.type);
            try refs.append(a, f.ret);
        },
        .decl => |y| if (u.decl(y).kind == .alias) try refs.append(a, u.decl(y).kind.alias),
        else => {},
    };
}
