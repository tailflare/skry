//! Writes constants and defaults into values. Use an arena, nothing here is freed.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Unit = @import("skry_lang").Unit;
const Value = @import("Value.zig");

pub const Error = Allocator.Error || Value.Error;

/// A zeroed `t`.
pub fn make(a: Allocator, u: *const Unit, variant: usize, t: Unit.TypeId) Allocator.Error!Value {
    const m = u.mem(t, variant);
    return Value.at(u, variant, t, try zeroed(a, m.size, m.alignment));
}

/// `n` zeroed items of `t`, for a slice.
pub fn items(a: Allocator, x: Value, t: Unit.TypeId, n: u64) Allocator.Error![*]u8 {
    const m = x.unit.mem(t, x.variant);
    return zeroed(a, m.size * n, m.alignment);
}

fn zeroed(a: Allocator, size: u64, alignment: u64) Allocator.Error![*]u8 {
    const n: usize = @intCast(@max(size, 1));
    const bytes = a.rawAlloc(n, .fromByteUnits(@intCast(@max(alignment, 1))), @returnAddress()) orelse return error.OutOfMemory;
    @memset(bytes[0..n], 0);
    return bytes;
}

/// Sets `x` to constant `val`.
pub fn fill(a: Allocator, x: Value, val: Unit.Value) Error!void {
    if (x.kind() == .optional) {
        if (val == .null) return x.setNone();
        return fill(a, try x.setSome(), val);
    }
    if (x.kind() == .thin) return fill(a, try x.inner(), val);
    switch (val) {
        .int => |n| switch (x.kind()) {
            .float => try x.setFloat(@floatFromInt(n)),
            // A bitfield set by its backing number
            .bitfield => try (try x.base()).?.setInt(n),
            else => try x.setInt(n),
        },
        .float => |f| try x.setFloat(f),
        .bool => |b| try x.setBool(b),
        .null => switch (x.kind()) {
            .pointer, .cstring, .osstring => try x.setAddress(0),
            .string, .slice => try x.setSlice(0, 0),
            else => return error.WrongKind,
        },
        .member => |i| {
            const d = x.decl() orelse return error.WrongKind;
            switch (x.unit.decl(d).kind) {
                .@"enum", .error_set => |e| try x.setInt(e.members[i].value),
                else => return error.WrongKind,
            }
        },
        .string => |s| try text(a, x, s),
        // Only in an attribute
        .name => return error.WrongKind,
        .fields => |fs| if (x.kind() == .bitfield) {
            const fields = try x.fields();
            for (fs) |f| {
                const i = (try x.fieldIndex(f.name)) orelse return error.Missing;
                try x.setBits(i, switch (f.value) {
                    .bool => |b| @intFromBool(b),
                    .int => |n| n,
                    .member => |m| switch (x.unit.decl(x.unit.resolved(fields[i].type.?).decl).kind) {
                        .@"enum" => |e| e.members[m].value,
                        else => return error.WrongKind,
                    },
                    else => return error.WrongKind,
                });
            }
        } else {
            // Fields left out take their default
            if (x.kind() == .@"struct") for (try x.fields(), 0..) |f, i| {
                const d = f.default orelse continue;
                if (f.only.contains(x.variant)) try fill(a, try x.field(@intCast(i)), d);
            };
            for (fs) |f| try fill(a, try x.get(f.name), f.value);
        },
        .items => |list| switch (x.kind()) {
            .array => for (list, 0..) |item, i| try fill(a, try x.element(i), item),
            .slice => {
                const mem = try items(a, x, x.unit.resolved(x.type).slice.child, list.len);
                try x.setSlice(@intFromPtr(mem), list.len);
                for (list, 0..) |item, i| try fill(a, try x.element(i), item);
            },
            else => return error.WrongKind,
        },
        .case => |k| {
            if (x.kind() != .@"union") return error.WrongKind;
            const f = (try x.fields())[k.field];
            if (try x.base()) |tag| try tag.setMember(f.name);
            if (k.value) |held| try fill(a, try x.field(k.field), held.*);
        },
    }
}

/// Sets a zeroed `x`, what a trait's function gives, to its default.
pub fn result(a: Allocator, x: Value, val: Unit.Value) Error!void {
    // Nothing to give
    if (val == .items) return;
    return fill(a, if (x.kind() == .error_union) try x.payload() else x, val);
}

/// Copies `s` into a string, or parses it into a `Skry.Guid`.
pub fn text(a: Allocator, x: Value, s: []const u8) Error!void {
    switch (x.kind()) {
        .string => try x.setSlice(@intFromPtr((try a.dupe(u8, s)).ptr), s.len),
        .cstring => try x.setAddress(@intFromPtr((try a.dupeSentinel(u8, s, 0)).ptr)),
        .osstring => try x.setAddress(if (x.unit.variants[x.variant].platform.os() == .windows)
            @intFromPtr((std.unicode.utf8ToUtf16LeAllocZ(a, s) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.WrongKind,
            }).ptr)
        else
            @intFromPtr((try a.dupeSentinel(u8, s, 0)).ptr)),
        else => {
            const d = x.decl() orelse return error.WrongKind;
            if (!std.mem.eql(u8, x.unit.decl(d).name, "Skry.Guid")) return error.WrongKind;
            const g = Unit.Guid.parse(s) orelse return error.WrongKind;
            try (try x.get("data1")).setInt(g.data1);
            try (try x.get("data2")).setInt(g.data2);
            try (try x.get("data3")).setInt(g.data3);
            for (g.data4, 0..) |b, i| try (try (try x.get("data4")).element(i)).setInt(b);
        },
    }
}
