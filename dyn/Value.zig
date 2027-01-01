//! A typed view of a value in Skry's C layout. It owns nothing.

const std = @import("std");

const Unit = @import("skry_lang").Unit;
const TypeId = Unit.TypeId;

const Value = @This();

unit: *const Unit,
variant: usize,
type: TypeId,
ptr: [*]u8,

/// A counted array's length, from its sibling field.
count: ?u64 = null,

/// Whether it's in a `Skry.Big`. `type` is what that holds.
big: bool = false,

pub const Error = error{
    /// The type can't do that, like a field of an int.
    WrongKind,

    /// The number doesn't fit, or the index is past the end.
    OutOfRange,

    /// Not there on this variant.
    Missing,
};

/// What kind of value it is, through aliases.
pub const Kind = enum {
    void,
    bool,
    int,
    float,
    pointer,
    cstring,
    osstring,
    string,
    optional,
    array,
    slice,
    error_union,

    /// A data pointer, and a table with `drop` and `call`.
    function,

    @"struct",

    /// A `Skry.AnyStruct`. `held` is the struct in it.
    any,

    @"union",
    bitfield,
    @"enum",
    error_set,
    thin,
    @"opaque",
    trait,
};

pub fn at(u: *const Unit, variant: usize, t: TypeId, ptr: *anyopaque) Value {
    const inside = u.bigOf(t);
    return .{ .unit = u, .variant = variant, .type = inside orelse t, .ptr = @ptrCast(ptr), .big = inside != null };
}

fn of(x: Value, t: TypeId, offset: u64) Value {
    var out = at(x.unit, x.variant, t, x.ptr + @as(usize, @intCast(offset)));
    out.big = out.big or x.big;
    return out;
}

pub fn kind(x: Value) Kind {
    return switch (x.unit.resolved(x.type)) {
        .void => .void,
        .bool => .bool,
        .int, .usize, .isize, .utf8, .utf16 => .int,
        .float => .float,
        .pointer => .pointer,
        .cstring => .cstring,
        .osstring => .osstring,
        .string => .string,
        .optional => .optional,
        .array => .array,
        .slice => .slice,
        .error_union => .error_union,
        .function => .function,
        // These only show up in templates and attributes, which have no layout
        .param, .of, .name => .@"opaque",
        .decl => |d| switch (x.unit.decl(d).kind) {
            .@"struct" => if (std.mem.eql(u8, x.unit.decl(d).name, "Skry.AnyStruct")) .any else .@"struct",
            .@"union" => .@"union",
            .bitfield => .bitfield,
            .@"enum" => .@"enum",
            .error_set => .error_set,
            .thin => .thin,
            .trait => .trait,
            else => .@"opaque",
        },
    };
}

/// Size in bytes.
pub fn size(x: Value) u64 {
    if (x.kind() == .@"opaque") {
        const d = x.decl() orelse return 0;
        const l = x.unit.decl(d).layout;
        return if (x.variant < l.len) if (l[x.variant]) |y| y.size else 0 else 0;
    }
    return x.unit.mem(x.type, x.variant).size;
}

/// The declaration of its type, if it has one.
pub fn decl(x: Value) ?Unit.DeclId {
    var t = x.type;
    while (true) switch (x.unit.typeOf(t)) {
        .decl => |d| switch (x.unit.decl(d).kind) {
            .alias => |a| t = a,
            else => return d,
        },
        else => return null,
    };
}

/// Pointer size on its variant.
pub fn wordSize(x: Value) u8 {
    return x.unit.variants[x.variant].platform.pointerSize();
}

fn read(p: [*]const u8, n: usize) u128 {
    var v: u128 = 0;
    for (0..n) |i| v |= @as(u128, p[i]) << @intCast(8 * i);
    return v;
}

fn write(p: [*]u8, n: usize, v: u128) void {
    for (0..n) |i| p[i] = @truncate(v >> @intCast(8 * i));
}

/// Its `n` bytes as a number.
fn number(x: Value, n: usize) u128 {
    const v = read(x.ptr, n);
    return if (x.big) @byteSwap(v) >> @intCast(128 - 8 * n) else v;
}

fn setNumber(x: Value, n: usize, v: u128) void {
    write(x.ptr, n, if (x.big) @byteSwap(v) >> @intCast(128 - 8 * n) else v);
}

/// The pointer-sized word at `offset`.
pub fn word(x: Value, offset: u64) u64 {
    return @intCast(read(x.ptr + @as(usize, @intCast(offset)), x.wordSize()));
}

pub fn setWord(x: Value, offset: u64, v: u64) void {
    write(x.ptr + @as(usize, @intCast(offset)), x.wordSize(), v);
}

// Numbers

const IntShape = struct { bits: u16, signed: bool };

/// An int's bits and sign, through enums, error sets and thin types.
fn intShape(x: Value, t: TypeId) ?IntShape {
    return switch (x.unit.resolved(t)) {
        .int => |i| .{ .bits = i.bits, .signed = i.signed },
        .usize => .{ .bits = @as(u16, x.wordSize()) * 8, .signed = false },
        .isize => .{ .bits = @as(u16, x.wordSize()) * 8, .signed = true },
        .utf8 => .{ .bits = 8, .signed = false },
        .utf16 => .{ .bits = 16, .signed = false },
        .decl => |d| switch (x.unit.decl(d).kind) {
            .@"enum", .error_set => |e| x.intShape(e.backing),
            .thin => |th| x.intShape(th.backing),
            else => null,
        },
        else => null,
    };
}

fn extend(raw: u128, s: IntShape) i128 {
    if (s.bits == 128) return @bitCast(raw);
    if (s.signed and (raw >> @intCast(s.bits - 1)) & 1 != 0) return @bitCast(raw | (~@as(u128, 0) << @intCast(s.bits)));
    return @intCast(raw);
}

fn fits(n: i128, s: IntShape) bool {
    if (s.bits == 128) return s.signed or n >= 0;
    if (s.signed) {
        const half = @as(i128, 1) << @intCast(s.bits - 1);
        return n >= -half and n < half;
    }
    return n >= 0 and n < @as(i128, 1) << @intCast(s.bits);
}

/// Reads an int, enum or error set.
pub fn int(x: Value) Error!i128 {
    const s = x.intShape(x.type) orelse return error.WrongKind;
    return extend(x.number(s.bits / 8), s);
}

pub fn setInt(x: Value, n: i128) Error!void {
    const s = x.intShape(x.type) orelse return error.WrongKind;
    if (!fits(n, s)) return error.OutOfRange;
    x.setNumber(s.bits / 8, @bitCast(n));
}

pub fn float(x: Value) Error!f64 {
    return switch (x.unit.resolved(x.type)) {
        .float => |width| switch (width) {
            16 => @floatCast(@as(f16, @bitCast(@as(u16, @intCast(x.number(2)))))),
            32 => @floatCast(@as(f32, @bitCast(@as(u32, @intCast(x.number(4)))))),
            64 => @bitCast(@as(u64, @intCast(x.number(8)))),
            else => error.WrongKind,
        },
        else => error.WrongKind,
    };
}

/// Like `float`, but keeps the short form, so a 32-bit 0.1 stays 0.1.
pub fn decimal(x: Value) Error!f64 {
    const f = try x.float();
    if (!std.math.isFinite(f)) return f;
    var buf: [std.fmt.float.bufferSize(.scientific, f64)]u8 = undefined;
    const written = switch (x.unit.resolved(x.type).float) {
        16 => std.fmt.float.render(&buf, @as(f16, @floatCast(f)), .{ .mode = .scientific }),
        32 => std.fmt.float.render(&buf, @as(f32, @floatCast(f)), .{ .mode = .scientific }),
        else => return f,
    } catch return f;
    return std.fmt.parseFloat(f64, written) catch f;
}

pub fn setFloat(x: Value, f: f64) Error!void {
    switch (x.unit.resolved(x.type)) {
        .float => |width| switch (width) {
            16 => x.setNumber(2, @as(u16, @bitCast(@as(f16, @floatCast(f))))),
            32 => x.setNumber(4, @as(u32, @bitCast(@as(f32, @floatCast(f))))),
            64 => x.setNumber(8, @as(u64, @bitCast(f))),
            else => return error.WrongKind,
        },
        else => return error.WrongKind,
    }
}

pub fn boolean(x: Value) Error!bool {
    if (x.kind() != .bool) return error.WrongKind;
    return x.ptr[0] != 0;
}

pub fn setBool(x: Value, b: bool) Error!void {
    if (x.kind() != .bool) return error.WrongKind;
    x.ptr[0] = @intFromBool(b);
}

/// The name of the enum or error it holds, or null if it's unknown.
pub fn member(x: Value) Error!?[]const u8 {
    const e = x.enumOf() orelse return error.WrongKind;
    const n = try x.int();
    for (e.members) |m| if (m.only.contains(x.variant) and m.value == n) return m.name;
    return null;
}

pub fn setMember(x: Value, name: []const u8) Error!void {
    const e = x.enumOf() orelse return error.WrongKind;
    for (e.members) |m| if (m.only.contains(x.variant) and std.mem.eql(u8, m.name, name)) return x.setInt(m.value);
    return error.Missing;
}

fn enumOf(x: Value) ?Unit.Enum {
    const d = x.decl() orelse return null;
    return switch (x.unit.decl(d).kind) {
        .@"enum", .error_set => |e| e,
        else => null,
    };
}

// Structs, unions and bitfields

fn container(x: Value) Error!Unit.Container {
    const d = x.decl() orelse return error.WrongKind;
    return switch (x.unit.decl(d).kind) {
        .@"struct", .@"union", .bitfield => |c| c,
        else => error.WrongKind,
    };
}

fn layout(x: Value) Error!Unit.Layout {
    const d = x.decl() orelse return error.WrongKind;
    const l = x.unit.decl(d).layout;
    if (x.variant >= l.len) return error.Missing;
    return l[x.variant] orelse error.Missing;
}

/// All fields, even ones not on this variant.
pub fn fields(x: Value) Error![]const Unit.Field {
    return (try x.container()).fields;
}

/// The index of the field named `name`, on this variant.
pub fn fieldIndex(x: Value, name: []const u8) Error!?u32 {
    const c = try x.container();
    for (c.fields, 0..) |f, i| if (f.only.contains(x.variant) and std.mem.eql(u8, f.name, name)) return @intCast(i);
    return null;
}

fn placed(x: Value, i: u32) Error!Unit.Placed {
    for ((try x.layout()).fields) |p| if (p.field == i) return p;
    return error.Missing;
}

/// Field `i` of a struct or union. Use `bits` for a bitfield.
pub fn field(x: Value, i: u32) Error!Value {
    if (x.kind() == .bitfield) return error.WrongKind;
    const c = try x.container();
    const p = try x.placed(i);
    const f = c.fields[i];
    var out = x.of(f.type orelse return error.Missing, p.offset);
    if (x.unit.resolved(f.type.?) == .array) if (x.unit.resolved(f.type.?).array.count) |sibling| {
        const at_ = (try x.fieldIndex(sibling)) orelse return error.Missing;
        const n = try (try x.field(at_)).int();
        out.count = std.math.cast(u64, n) orelse return error.OutOfRange;
    }
    return out;
}

/// The field named `name`.
pub fn get(x: Value, name: []const u8) Error!Value {
    return x.field((try x.fieldIndex(name)) orelse return error.Missing);
}

/// A struct's base, a union's tag or a bitfield's backing int.
pub fn base(x: Value) Error!?Value {
    const b = (try x.container()).base orelse return null;
    return x.of(b, 0);
}

/// Field `i` of a bitfield, sign extended if it needs to be.
pub fn bits(x: Value, i: u32) Error!i128 {
    if (x.kind() != .bitfield) return error.WrongKind;
    const c = try x.container();
    const p = try x.placed(i);
    const whole = x.number(@intCast((try x.layout()).size));
    const raw = (whole >> @intCast(p.offset)) & mask(p.size);
    const signed = if (c.fields[i].type) |t| if (x.intShape(t)) |s| s.signed else false else false;
    return extend(raw, .{ .bits = @intCast(p.size), .signed = signed });
}

pub fn setBits(x: Value, i: u32, n: i128) Error!void {
    if (x.kind() != .bitfield) return error.WrongKind;
    const c = try x.container();
    const p = try x.placed(i);
    const signed = if (c.fields[i].type) |t| if (x.intShape(t)) |s| s.signed else false else false;
    if (!fits(n, .{ .bits = @intCast(p.size), .signed = signed })) return error.OutOfRange;
    const n_bytes: usize = @intCast((try x.layout()).size);
    const whole = x.number(n_bytes);
    const m = mask(p.size) << @intCast(p.offset);
    x.setNumber(n_bytes, (whole & ~m) | ((@as(u128, @bitCast(n)) << @intCast(p.offset)) & m));
}

fn mask(width: u64) u128 {
    return if (width >= 128) ~@as(u128, 0) else (@as(u128, 1) << @intCast(width)) - 1;
}

/// What a thin type wraps.
pub fn inner(x: Value) Error!Value {
    const d = x.decl() orelse return error.WrongKind;
    return switch (x.unit.decl(d).kind) {
        .thin => |th| x.of(th.backing, 0),
        else => error.WrongKind,
    };
}

// Any struct

/// The name of the type an `any` holds, known or not. Null for none.
pub fn heldName(x: Value) Error!?[]const u8 {
    if (x.kind() != .any) return error.WrongKind;
    const name = (try (try (try x.get("type")).get("name")).text()) orelse return null;
    return if (name.len > 0) name else null;
}

/// The struct an `any` holds. Null for none, or for a type that isn't here.
pub fn held(x: Value) Error!?Value {
    const name = try x.heldName() orelse return null;
    const a = (try x.get("value")).word(0);
    if (a == 0) return null;
    const hash = (try (try x.get("type")).get("hash")).number(8);
    const t = x.unit.findStruct(x.variant, name, @intCast(hash)) orelse return null;
    return at(t.unit, t.variant, t.type, @ptrFromInt(@as(usize, @intCast(a))));
}

/// Makes an `any` hold `v`. Both it and its unit have to last as long as `x`.
pub fn hold(x: Value, v: Value) Error!void {
    if (x.kind() != .any) return error.WrongKind;
    const d = v.unit.decl(v.decl() orelse return error.WrongKind);
    if (d.kind != .@"struct") return error.WrongKind;
    try x.holdNamed(d.name, d.hash, @intFromPtr(v.ptr));
}

/// Makes an `any` hold what's at `address_`, a struct named `name`. `name` has to last as long as `x`.
pub fn holdNamed(x: Value, name: []const u8, hash: u64, address_: u64) Error!void {
    if (x.kind() != .any) return error.WrongKind;
    const t = try x.get("type");
    try (try t.get("name")).setSlice(@intFromPtr(name.ptr), name.len);
    try (try t.get("hash")).setInt(hash);
    (try x.get("value")).setWord(0, address_);
}

/// Empties an `any`.
pub fn holdNone(x: Value) Error!void {
    if (x.kind() != .any) return error.WrongKind;
    @memset(x.ptr[0..@intCast(x.size())], 0);
}

// Pointers, arrays and slices

/// The address it holds, 0 for null.
pub fn address(x: Value) Error!u64 {
    return switch (x.kind()) {
        .pointer, .cstring, .osstring => x.word(0),
        else => error.WrongKind,
    };
}

pub fn setAddress(x: Value, a: u64) Error!void {
    switch (x.kind()) {
        .pointer, .cstring, .osstring => {
            if (x.wordSize() == 4 and a > std.math.maxInt(u32)) return error.OutOfRange;
            x.setWord(0, a);
        },
        else => return error.WrongKind,
    }
}

/// What it points at. Null for a null or `void` pointer.
pub fn deref(x: Value) Error!?Value {
    const p = switch (x.unit.resolved(x.type)) {
        .pointer => |p| p,
        else => return error.WrongKind,
    };
    const a = x.word(0);
    if (a == 0 or x.unit.resolved(p.child) == .void) return null;
    return at(x.unit, x.variant, p.child, @ptrFromInt(@as(usize, @intCast(a))));
}

/// Item count. Bytes, for a string.
pub fn len(x: Value) Error!u64 {
    return switch (x.unit.resolved(x.type)) {
        .array => |arr| x.count orelse arr.len,
        .slice, .string => x.word(x.wordSize()),
        else => error.WrongKind,
    };
}

/// Item `i`. Many-pointers aren't bounds checked.
pub fn element(x: Value, i: u64) Error!Value {
    const child, const start: usize = switch (x.unit.resolved(x.type)) {
        .array => |arr| .{ arr.child, @intFromPtr(x.ptr) },
        .slice => |sl| .{ sl.child, @intCast(x.word(0)) },
        .pointer => |p| if (p.many) .{ p.child, @intCast(x.word(0)) } else return error.WrongKind,
        else => return error.WrongKind,
    };
    if (x.kind() != .pointer and i >= try x.len()) return error.OutOfRange;
    if (start == 0) return error.Missing;
    const stride = x.unit.mem(child, x.variant).size;
    return at(x.unit, x.variant, child, @ptrFromInt(start + @as(usize, @intCast(i * stride))));
}

/// Sets a slice's or string's address and count.
pub fn setSlice(x: Value, a: u64, n: u64) Error!void {
    switch (x.kind()) {
        .slice, .string => {
            x.setWord(0, a);
            x.setWord(x.wordSize(), n);
        },
        else => return error.WrongKind,
    }
}

/// The text as bytes, or null if there's none.
pub fn text(x: Value) Error!?[]const u8 {
    const windows = x.unit.variants[x.variant].platform.os() == .windows;
    switch (x.kind()) {
        .string => {
            const a = x.word(0);
            if (a == 0) return null;
            return @as([*]const u8, @ptrFromInt(@as(usize, @intCast(a))))[0..@intCast(x.word(x.wordSize()))];
        },
        .cstring => {},
        .osstring => if (windows) return error.WrongKind,
        else => return error.WrongKind,
    }
    const a = x.word(0);
    if (a == 0) return null;
    return std.mem.span(@as([*:0]const u8, @ptrFromInt(@as(usize, @intCast(a)))));
}

/// A Windows osstring as UTF-16, or null if there's none.
pub fn text16(x: Value) Error!?[]const u16 {
    if (x.kind() != .osstring or x.unit.variants[x.variant].platform.os() != .windows) return error.WrongKind;
    const a = x.word(0);
    if (a == 0) return null;
    return std.mem.span(@as([*:0]const u16, @ptrFromInt(@as(usize, @intCast(a)))));
}

// Optionals and error unions

/// The value inside an optional, or null.
pub fn some(x: Value) Error!?Value {
    const child = switch (x.unit.resolved(x.type)) {
        .optional => |c| c,
        else => return error.WrongKind,
    };
    const inside = x.of(child, 0);
    if (x.unit.nullable(child)) return if (inside.isNull()) null else inside;
    return if (x.ptr[@intCast(x.unit.mem(child, x.variant).size)] != 0) inside else null;
}

/// Whether a nullable type's value is null.
fn isNull(x: Value) bool {
    return switch (x.kind()) {
        .function, .trait => x.word(x.wordSize()) == 0,
        else => x.word(0) == 0,
    };
}

/// Sets an optional to none.
pub fn setNone(x: Value) Error!void {
    if (x.kind() != .optional) return error.WrongKind;
    @memset(x.ptr[0..@intCast(x.size())], 0);
}

/// Marks an optional as set, and gives its value to fill in.
pub fn setSome(x: Value) Error!Value {
    const child = switch (x.unit.resolved(x.type)) {
        .optional => |c| c,
        else => return error.WrongKind,
    };
    if (!x.unit.nullable(child)) x.ptr[@intCast(x.unit.mem(child, x.variant).size)] = 1;
    return x.of(child, 0);
}

/// An error union's payload.
pub fn payload(x: Value) Error!Value {
    const eu = switch (x.unit.resolved(x.type)) {
        .error_union => |eu| eu,
        else => return error.WrongKind,
    };
    return x.of(eu.payload, 0);
}

/// An error union's error, 0 for none.
pub fn failure(x: Value) Error!Value {
    const eu = switch (x.unit.resolved(x.type)) {
        .error_union => |eu| eu,
        else => return error.WrongKind,
    };
    if (x.unit.typeOf(eu.payload) == .void) return x.of(eu.set, 0);
    const em = x.unit.mem(eu.set, x.variant);
    return x.of(eu.set, std.mem.alignForward(u64, x.unit.mem(eu.payload, x.variant).size, em.alignment));
}

// Fn values and trait objects

/// A data pointer and a table.
pub const Pair = struct { self: u64, table: u64 };

pub fn pair(x: Value) Error!Pair {
    if (!x.isPair()) return error.WrongKind;
    return .{ .self = x.word(0), .table = x.word(x.wordSize()) };
}

pub fn setPair(x: Value, p: Pair) Error!void {
    if (!x.isPair()) return error.WrongKind;
    x.setWord(0, p.self);
    x.setWord(x.wordSize(), p.table);
}

fn isPair(x: Value) bool {
    return switch (x.kind()) {
        .function => true,
        .trait => x.unit.decl(x.decl().?).kind.trait.dispatch == .object,
        else => false,
    };
}

/// Its real size, with any counted array past its end.
pub fn extent(x: Value) Error!u64 {
    var n = x.size();
    if (x.kind() != .@"struct") return n;
    const c = try x.container();
    for (c.fields, 0..) |f, i| {
        if (!f.only.contains(x.variant)) continue;
        const t = f.type orelse continue;
        if (x.unit.resolved(t) != .array or x.unit.resolved(t).array.count == null) continue;
        const items = try x.field(@intCast(i));
        const stride = x.unit.mem(x.unit.resolved(t).array.child, x.variant).size;
        n = @max(n, @intFromPtr(items.ptr) - @intFromPtr(x.ptr) + items.count.? * stride);
    }
    return n;
}

test {
    _ = @import("tests_values.zig");
}
