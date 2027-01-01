//! Compares two values by type. Padding and addresses don't count.

const std = @import("std");

const Unit = @import("skry_lang").Unit;
const Value = @import("Value.zig");
const copy = @import("copy.zig");

/// Both have to be the same type, and pointers can't loop.
pub fn equal(x: Value, y: Value) Value.Error!bool {
    const u = x.unit;
    switch (x.kind()) {
        .pointer => {
            const p = u.resolved(x.type).pointer;
            if (x.word(0) == y.word(0)) return true;
            if (p.many or !copy.follows(u, p.child)) return false;
            return equal(try x.deref() orelse return false, try y.deref() orelse return false);
        },
        .osstring => if (u.variants[x.variant].platform.os() == .windows) {
            const a = try x.text16() orelse return try y.text16() == null;
            return std.mem.eql(u16, a, try y.text16() orelse return false);
        } else return sameText(x, y),
        .string, .cstring => return sameText(x, y),
        .slice => {
            const n = try x.len();
            if (n != try y.len()) return false;
            return x.word(0) == y.word(0) or try items(x, y, n);
        },
        .array => return items(x, y, try x.len()),
        .optional => return equal(try x.some() orelse return try y.some() == null, try y.some() orelse return false),
        .@"struct" => {
            if (try x.base()) |b| if (!try equal(b, (try y.base()).?)) return false;
            for (try x.fields(), 0..) |f, i| {
                if (!f.only.contains(x.variant) or f.type == null) continue;
                if (!try equal(try x.field(@intCast(i)), try y.field(@intCast(i)))) return false;
            }
            return true;
        },
        .any => {
            const name = try x.heldName() orelse return try y.heldName() == null;
            if (!std.mem.eql(u8, name, try y.heldName() orelse return false)) return false;
            const a = try x.held() orelse return try y.held() == null;
            return equal(a, try y.held() orelse return false);
        },
        .@"union" => {
            // Only a tagged union knows which member it has
            const tag = (try x.base()) orelse return bytes(x, y);
            if (!try equal(tag, (try y.base()).?)) return false;
            const i = (try x.fieldIndex((try tag.member()) orelse return true)) orelse return true;
            if ((try x.fields())[i].type == null) return true;
            return equal(try x.field(i), try y.field(i));
        },
        .thin => return equal(try x.inner(), try y.inner()),
        .error_union => {
            if (!try equal(try x.failure(), try y.failure())) return false;
            return try (try x.failure()).int() != 0 or try equal(try x.payload(), try y.payload());
        },
        else => return bytes(x, y),
    }
}

fn sameText(x: Value, y: Value) Value.Error!bool {
    const a = try x.text() orelse return try y.text() == null;
    return std.mem.eql(u8, a, try y.text() orelse return false);
}

fn items(x: Value, y: Value, n: u64) Value.Error!bool {
    for (0..@as(usize, @intCast(n))) |i| if (!try equal(try x.element(i), try y.element(i))) return false;
    return true;
}

fn bytes(x: Value, y: Value) bool {
    const n: usize = @intCast(x.size());
    return n == y.size() and std.mem.eql(u8, x.ptr[0..n], y.ptr[0..n]);
}

test {
    _ = @import("tests_equal.zig");
}
