//! What every generator needs to work out from a unit.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Unit = @import("../Unit.zig");
const Scope = @import("Scope.zig");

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
    }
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

/// Whether it's `Skry.AnyStruct`, which each language makes from a struct and gives back as one.
pub fn isAnyStruct(u: *const Unit, d: Unit.DeclId) bool {
    return std.mem.eql(u8, u.decl(d).name, "Skry.AnyStruct");
}

/// Whether a generic function can take `d` as its type. It has to be the same for every tag.
pub fn isNamed(u: *const Unit, d: Unit.DeclId) bool {
    const x = u.decl(d);
    return x.generics.len == 0 and x.instance == null and switch (x.kind) {
        .@"struct", .@"union", .bitfield, .@"enum", .@"opaque" => !isAny(u, d),
        // Zig and C++ have only the float itself
        .thin => |t| u.resolved(t.backing) != .float,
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
        }
    }
    return out;
}

/// Whether `m` has `[Lent]`, so what it gives stays the giver's.
pub fn isLent(u: *const Unit, m: Unit.Trait.Method) bool {
    for (m.attributes) |at| if (std.mem.eql(u8, u.decl(at.decl).name, "Skry.Lent")) return true;
    return false;
}

/// A call on a Skry trait: its function, and the bases to go through, outermost first.
pub const Call = struct {
    method: Unit.Trait.Method,
    through: []const Unit.DeclId,

    /// Whether it's `Skry.Owned`'s, which does nothing on an empty object.
    drops: bool,
};

/// Every call a Skry trait has on variant `v`: its own, then its bases' unless they're hidden.
pub fn objectCalls(a: Allocator, u: *const Unit, d: Unit.DeclId, v: usize) Allocator.Error![]const Call {
    var out: std.ArrayList(Call) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    try objectCallsOf(a, u, d, &.{}, v, &out, &seen);
    return out.items;
}

fn objectCallsOf(a: Allocator, u: *const Unit, of: Unit.DeclId, through: []const Unit.DeclId, v: usize, out: *std.ArrayList(Call), seen: *std.hash_map.String(void)) Allocator.Error!void {
    const t = u.decl(of).kind.trait;
    const drops = std.mem.eql(u8, u.decl(of).name, "Skry.Owned");
    for (t.functions) |m| {
        if (!m.only.contains(v)) continue;
        if ((try seen.getOrPut(a, m.name)).found_existing) continue;
        try out.append(a, .{ .method = m, .through = through, .drops = drops });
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
        }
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

/// The name a locator is given for `d`: an inherited function's is its base's.
pub fn foundAs(u: *const Unit, d: Unit.DeclId) []const u8 {
    const x = u.decl(d);
    return u.decl(if (x.kind == .function) x.kind.function.base orelse d else d).name;
}

/// Whether the field with the length of `arr`, one of `c`'s, is big endian.
pub fn isCountBig(u: *const Unit, c: Unit.Container, arr: Unit.Array) bool {
    return for (c.fields) |f| {
        if (std.mem.eql(u8, f.name, arr.count.?)) break if (f.type) |t| u.bigOf(t) != null else false;
    } else false;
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
        }
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (refs, 0..) |list, i| for (list) |r| {
            const more = rel[i] | rel[@backingInt(r)];
            if (more == rel[i]) continue;
            rel[i] = more;
            changed = true;
        }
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
    }
    return which;
}

/// Everything about a declaration that can change by variant, as bytes to compare.
fn key(a: Allocator, u: *const Unit, x: Unit.Decl, v: usize) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    if (x.layout.len > 0) if (x.layout[v]) |lay| {
        try w.print("{d},{d},{d};", .{ lay.size, lay.alignment, lay.payload });
        for (lay.fields) |pl| try w.print("{d}@{d}:{d},{d},{d};", .{ pl.field, pl.offset, pl.size, pl.alignment, pl.natural });
    }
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
        .located => |i| try attributeKey(w, x.attributes[i], v),
        .slot => |s| try attributeKey(w, x.attributes[s.attribute], v),
        .table, .made, .entry, .given, .field => {},
    }
}

fn attributeKey(w: *std.Io.Writer, at: Unit.Attribute, v: usize) Error!void {
    for (at.args, 0..) |arg, j| if (arg.when == null or arg.when.?.contains(v)) try w.print("{d},", .{j});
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
pub fn typesOf(a: Allocator, x: Unit.Decl, out: *std.ArrayList(Unit.TypeId)) Allocator.Error!void {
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
    }
    return got;
}

/// `val`'s bits, if `t` is an `f16`, for languages without one.
pub fn halfOf(u: *const Unit, t: Unit.TypeId, val: Unit.Value) ?u16 {
    return switch (u.resolved(t)) {
        .float => |bits| if (bits != 16) null else @bitCast(@as(f16, switch (val) {
            .int => |i| @floatFromInt(i),
            .float => |f| @floatCast(f),
            else => return null,
        })),
        .decl => |d| switch (u.decl(d).kind) {
            .thin => |th| halfOf(u, th.backing, val),
            else => null,
        },
        else => null,
    };
}

/// `val`, a `t`, as a big-endian file has it, and its size in bits. Null if variants differ.
pub fn swapped(u: *const Unit, t: Unit.TypeId, val: Unit.Value) ?struct { bits: u16, number: u64 } {
    const bits: u16 = @intCast(u.mem(t, 0).size * 8);
    const n: u128 = switch (u.resolved(t)) {
        .float => |width| blk: {
            const f: f64 = switch (val) {
                .int => |i| @floatFromInt(i),
                else => val.float,
            };
            break :blk switch (width) {
                16 => @as(u16, @bitCast(@as(f16, @floatCast(f)))),
                32 => @as(u32, @bitCast(@as(f32, @floatCast(f)))),
                else => @as(u64, @bitCast(f)),
            };
        },
        .decl => |d| switch (u.decl(d).kind) {
            .thin => |th| return swapped(u, th.backing, val),
            .bitfield => if (val == .fields) bitsOf(u, d, val.fields) orelse return null else @bitCast(val.int),
            .@"enum" => |e| @bitCast(if (val == .member) e.members[val.member].value else val.int),
            else => unreachable,
        },
        else => @bitCast(val.int),
    };
    const whole: u64 = @truncate(n);
    return .{ .bits = bits, .number = @byteSwap(whole) >> @intCast(64 - bits) };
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
    try typesOf(a, x, &refs);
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

// Variants

/// Variants that have the same text.
pub const Group = struct { text: []const u8, variants: std.ArrayList(usize) = .empty };

/// Each different text of the variants', null for one that has none.
pub fn groups(a: Allocator, texts: []const ?[]const u8) Allocator.Error![]const Group {
    var out: std.ArrayList(Group) = .empty;
    for (texts, 0..) |maybe, v| {
        const text = maybe orelse continue;
        const at = for (out.items) |*gr| {
            if (std.mem.eql(u8, gr.text, text)) break gr;
        } else blk: {
            try out.append(a, .{ .text = text });
            break :blk &out.items[out.items.len - 1];
        };
        try at.variants.append(a, v);
    }
    return out.items;
}

/// Writes text in pieces, with `n` spaces before each line that isn't empty.
pub const Indented = struct {
    w: *std.Io.Writer,
    n: usize,

    /// Whether the next piece starts a line.
    fresh: bool = true,

    pub fn write(o: *Indented, text: []const u8) std.Io.Writer.Error!void {
        var rest = text;
        while (rest.len > 0) {
            if (o.fresh and rest[0] != '\n') try o.w.splatByteAll(' ', o.n);
            const end = if (std.mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
            try o.w.writeAll(rest[0..end]);
            o.fresh = rest[end - 1] == '\n';
            rest = rest[end..];
        }
    }
};

/// Makes `g.a` the generator's scratch, for one declaration's text. What lasts goes in `g.all`.
pub fn enterScratch(g: anytype) Allocator {
    const was = g.a;
    g.a = g.scratch.allocator();
    return was;
}

/// Undoes `enterScratch`, and empties the scratch if it was the outermost.
pub fn leaveScratch(g: anytype, was: Allocator) void {
    const outermost = was.ptr != g.a.ptr;
    g.a = was;
    if (outermost) _ = g.scratch.reset(.retain_capacity);
}

/// Writes `d` for every variant with C's or C++'s `g`, in `#if`s where they differ.
pub fn perVariant(g: anytype, d: Unit.DeclId, comptime each: anytype) !void {
    const was = enterScratch(g);
    defer leaveScratch(g, was);
    const saved = g.v;
    defer g.v = saved;
    const texts = try g.a.alloc(?[]const u8, g.u.variants.len);
    for (texts, 0..) |*t, v| t.* = if (g.u.decl(d).only.contains(v)) blk: {
        g.v = v;
        break :blk try each(g, d, v);
    } else null;
    try g.grouped(texts);
    try g.w.writeAll("\n");
}

// Declarations

/// The type a function or static is written in, if it isn't in a table or given by the code.
pub fn ownerOf(u: *const Unit, d: Unit.DeclId) ?Unit.DeclId {
    const x = u.decl(d);
    if (x.kind == .function and (x.kind.function.found == .table or isGiven(x.kind.function.found))) return null;
    return x.owner;
}

/// Whether it takes its type as `this`.
pub fn hasThis(sig: Unit.Signature) bool {
    return sig.params.len > 0 and std.mem.eql(u8, sig.params[0].name, "this");
}

/// Whether Skry trait `d` is `Skry.Owned` or extends it.
pub fn extendsOwned(u: *const Unit, d: Unit.DeclId) bool {
    const x = u.decl(d);
    if (std.mem.eql(u8, x.name, "Skry.Owned")) return true;
    for (x.kind.trait.bases) |b| switch (u.resolved(b)) {
        .decl => |bd| if (extendsOwned(u, bd)) return true,
        else => {},
    };
    return false;
}

/// A promise's result type, or `Done`.
pub const Later = union(enum) { none, done, promise: Unit.TypeId };

pub fn later(u: *const Unit, t: Unit.TypeId) Later {
    const d = switch (u.resolved(t)) {
        .decl => |d| d,
        else => return .none,
    };
    if (std.mem.eql(u8, u.decl(d).name, "Skry.Done")) return .done;
    const inst = u.decl(d).instance orelse return .none;
    if (!std.mem.eql(u8, u.decl(inst.of).name, "Skry.Promise")) return .none;
    return .{ .promise = inst.args[0].type };
}

/// Whether `t` is a type parameter that takes function types.
pub fn isFnParam(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.typeOf(t)) {
        .of => |x| x.can_be == .@"fn",
        .param => |p| u.decl(p.decl).generics[p.index].function,
        else => false,
    };
}

// Text

/// Indents each line of `text` by `n` spaces, apart from empty ones.
pub fn indent(a: Allocator, text: []const u8, n: usize) Allocator.Error![]const u8 {
    return indentFrom(a, text, n, 0);
}

/// As `indent`, but not the first line.
pub fn indentRest(a: Allocator, text: []const u8, n: usize) Allocator.Error![]const u8 {
    return indentFrom(a, text, n, 1);
}

fn indentFrom(a: Allocator, text: []const u8, n: usize, from: usize) Allocator.Error![]const u8 {
    if (n == 0) return text;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var i: usize = 0;
    while (it.next()) |line| : (i += 1) {
        if (i > 0) try out.append(a, '\n');
        if (line.len > 0 and i >= from) try out.appendNTimes(a, ' ', n);
        try out.appendSlice(a, line);
    }
    return out.items;
}

/// Writes `doc` as `///` lines, each after `before`.
pub fn docs(a: Allocator, out: *std.ArrayList(u8), doc: ?[]const u8, before: []const u8) Allocator.Error!void {
    const text = doc orelse return;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| try out.print(a, "{s}///{s}{s}\n", .{ before, if (line.len > 0) " " else "", line });
}

/// `[a, b, c]`, each written by `g`.
pub fn values(g: anytype, child: Unit.TypeId, items: []const Unit.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(g.a, '[');
    for (items, 0..) |item, i| {
        if (i > 0) try out.appendSlice(g.a, ", ");
        try out.appendSlice(g.a, try g.expr(child, item));
    }
    try out.append(g.a, ']');
    return out.items;
}

/// What an integer, enum or bool under 32 bits is passed to a found function as, like `U16`, which each language's `Wide` types
/// end with. Compilers can leave the rest of its register as it was, and some callees read it. Null for anything else.
pub fn wide(u: *const Unit, t: Unit.TypeId) ?[]const u8 {
    return switch (u.resolved(t)) {
        .bool, .utf8 => "U8",
        .utf16 => "U16",
        .int => |i| switch (i.bits) {
            8 => if (i.signed) "I8" else "U8",
            16 => if (i.signed) "I16" else "U16",
            else => null,
        },
        .decl => |d| switch (u.decl(d).kind) {
            .@"enum" => |e| wide(u, e.backing),
            .thin => |th| wide(u, th.backing),
            else => null,
        },
        else => null,
    };
}

pub fn anyWide(u: *const Unit, sig: Unit.Signature) bool {
    return for (sig.params) |p| {
        if (wide(u, p.type) != null) break true;
    } else false;
}

/// Passes `given` on, marking them used in `scope`.
pub fn args(a: Allocator, scope: *Scope, given: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (given, 0..) |n, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, scope.use(n));
    }
    return out.items;
}

// C and C++

/// The `#if` for some variants, like `defined(SKRY_WINDOWS_X64) || ...`.
pub fn platformsDefined(a: Allocator, u: *const Unit, vs: []const usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var seen: Unit.Platforms = .empty;
    for (vs) |v| {
        const p = u.variants[v].platform;
        if (seen.contains(p)) continue;
        seen.insert(p);
        if (out.items.len > 0) try out.appendSlice(a, " || ");
        try out.appendSlice(a, "defined(SKRY_");
        for (p.name()) |ch| try out.append(a, if (ch == '-') '_' else std.ascii.toUpper(ch));
        try out.append(a, ')');
    }
    return out.items;
}

/// Its calling convention in C. Empty for C's own, the default.
pub fn cConvention(c: Unit.Convention) []const u8 {
    return switch (c) {
        .c => "",
        .system => "SKRY_SYSTEM ",
        .stdcall => "SKRY_STDCALL ",
        .thiscall => "SKRY_THISCALL ",
        .fastcall => "SKRY_FASTCALL ",
        .vectorcall => "SKRY_VECTORCALL ",
    };
}

/// A number in C, with the suffix its type needs.
pub fn cInt(a: Allocator, v: i128, int: Unit.Type.Int) Allocator.Error![]const u8 {
    if (int.bits < 64) return std.fmt.allocPrint(a, "{d}", .{v});
    // Too big for `int`, so it needs a suffix
    if (int.signed) {
        if (v == std.math.minInt(i64)) return "(-9223372036854775807LL - 1)";
        return std.fmt.allocPrint(a, "{d}LL", .{v});
    }
    return std.fmt.allocPrint(a, "{d}ULL", .{v});
}

pub const Link = struct { label: []const u8, pragma: []const u8 };

/// Binds the name `ours` to `theirs`, for clang and for cl.exe.
pub fn link(a: Allocator, u: *const Unit, ours: []const u8, theirs: []const u8, sig: ?Unit.Signature, v: usize) Allocator.Error!Link {
    const p = u.variants[v].platform;
    // Fastcall and vectorcall symbols have no leading underscore
    var before: []const u8 = if (p == .windows_x86) "_" else "";
    var after: []const u8 = "";
    if (sig) |s| switch (p) {
        .windows_x86 => switch (s.convention) {
            .c, .thiscall => {},
            .stdcall, .system => after = try std.fmt.allocPrint(a, "@{d}", .{argBytes(u, s, v, 4)}),
            .fastcall => {
                before = "@";
                after = try std.fmt.allocPrint(a, "@{d}", .{argBytes(u, s, v, 4)});
            },
            .vectorcall => {
                before = "";
                after = try std.fmt.allocPrint(a, "@@{d}", .{argBytes(u, s, v, 4)});
            },
        },
        .windows_x64 => if (s.convention == .vectorcall) {
            after = try std.fmt.allocPrint(a, "@@{d}", .{argBytes(u, s, v, 8)});
        },
        else => {},
    };
    const raw = p == .windows_x86 and !std.mem.eql(u8, before, "_");
    // Clang decorates 64-bit vectorcall names itself
    const labelled = if (p == .windows_x64) "" else after;
    const label = if (raw)
        try std.fmt.allocPrint(a, "SKRY_LINK_RAW(\"{s}{s}{s}\")", .{ before, theirs, labelled })
    else
        try std.fmt.allocPrint(a, "SKRY_LINK(\"{s}{s}\")", .{ theirs, labelled });
    if (p.os() != .windows) return .{ .label = label, .pragma = "" };
    return .{ .label = label, .pragma = try std.fmt.allocPrint(a, "#ifdef SKRY_LINK_MSVC\n#  pragma comment(linker, \"/alternatename:{s}{s}{s}={s}{s}{s}\")\n#endif\n", .{ before, ours, after, before, theirs, after }) };
}

const tests = struct {
    test Indented {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var o: Indented = .{ .w = &out.writer, .n = 2 };
        for ([_][]const u8{ "a", "b\n", "\nc {\n", "", "}\n" }) |text| try o.write(text);
        try std.testing.expectEqualStrings("  ab\n\n  c {\n  }\n", out.written());
    }
};

test {
    _ = tests;
}
