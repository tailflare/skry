//! A lowered unit as JSON. Ids are indexes, and empty fields are left out.

const std = @import("std");
const Unit = @import("Unit.zig");

const Writer = std.Io.Writer;

pub const Options = struct {
    /// Other libraries' declarations in full. Without, each is only its name, where it is and its generic's parameters,
    /// and their files have no source, for a reader that finds them elsewhere. That can't be read back.
    libraries: bool = true,
};

pub fn write(u: Unit, w: *Writer, options: Options) Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    const n = u.variants.len;
    if (options.libraries) return value(&s, n, u);
    try s.beginObject();
    inline for (@typeInfo(Unit).@"struct".field_names) |name| {
        const field = @field(u, name);
        if (!empty(n, field)) {
            try s.objectField(name);
            if (comptime std.mem.eql(u8, name, "files")) {
                try s.beginArray();
                for (field) |f| if (f.library) |l| try value(&s, n, .{ .path = f.path, .library = l }) else try value(&s, n, f);
                try s.endArray();
            } else if (comptime std.mem.eql(u8, name, "decls")) {
                try s.beginArray();
                // A generic's instance stays whole, as it's made where it's used
                for (field, 0..) |d, i| if (d.instance == null and u.libraryOf(@fromBackingInt(@intCast(i))) != null)
                    try value(&s, n, .{ .name = d.name, .source = d.source, .generics = d.generics })
                else
                    try value(&s, n, d);
                try s.endArray();
            } else try value(&s, n, field);
        }
    }
    try s.endObject();
}

/// `n` is how many variants the unit has.
fn value(s: *std.json.Stringify, n: usize, v: anytype) Writer.Error!void {
    const T = @TypeOf(v);
    if (T == Unit.Variants) {
        try s.beginArray();
        for (0..n) |i| if (v.contains(i)) try s.write(i);
        return s.endArray();
    }
    if (T == Unit.Platforms or T == Unit.Places) {
        try s.beginArray();
        var it = v.iterator();
        while (it.next()) |e| try s.write(if (T == Unit.Platforms) e.name() else @tagName(e));
        return s.endArray();
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            try s.beginObject();
            inline for (info.field_names) |name| {
                const field = @field(v, name);
                if (!empty(n, field)) {
                    try s.objectField(name);
                    try value(s, n, field);
                }
            }
            try s.endObject();
        },
        .@"union" => switch (v) {
            inline else => |payload, tag| {
                if (@TypeOf(payload) == void) return s.write(@tagName(tag));
                try s.beginObject();
                try s.objectField(@tagName(tag));
                try value(s, n, payload);
                try s.endObject();
            },
        },
        .@"enum" => |info| if (info.mode == .exhaustive) try s.write(@tagName(v)) else try s.write(@backingInt(v)),
        .optional => if (v) |x| try value(s, n, x) else try s.write(null),
        .pointer => |info| if (info.size == .one) try value(s, n, v.*) else if (info.child == u8) try s.write(v) else {
            try s.beginArray();
            for (v) |x| try value(s, n, x);
            try s.endArray();
        },
        // A fixed number of bytes, like a GUID's, is written as numbers
        .array => {
            try s.beginArray();
            for (v) |x| try value(s, n, x);
            try s.endArray();
        },
        // Above 53 bits a number's written as text
        .int => if (v > (1 << 53) or v < -(1 << 53)) try s.print("\"{d}\"", .{v}) else try s.write(v),
        else => try s.write(v),
    }
}

pub const ReadError = std.json.ParseError(std.json.Scanner) || error{ BadUnit, Overflow, InvalidCharacter };

/// Reads what `write` wrote, into `a`.
pub fn read(a: std.mem.Allocator, text: []const u8) ReadError!Unit {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    if (root != .object) return error.BadUnit;
    const variants = root.object.get("variants") orelse return error.BadUnit;
    if (variants != .array) return error.BadUnit;
    return get(Unit, a, variants.array.items.len, root);
}

fn get(comptime T: type, a: std.mem.Allocator, n: usize, v: std.json.Value) ReadError!T {
    if (T == Unit.Variants) {
        const words = try a.alloc(u64, (n + 63) / 64);
        @memset(words, 0);
        for (try list(v)) |i| {
            const at = try get(usize, a, n, i);
            if (at >= n) return error.BadUnit;
            words[at / 64] |= @as(u64, 1) << @intCast(at % 64);
        }
        return .{ .words = words };
    }
    if (T == Unit.Platforms or T == Unit.Places) {
        var set: T = .empty;
        const E = if (T == Unit.Platforms) Unit.Platform else Unit.Place;
        next: for (try list(v)) |item| {
            if (item != .string) return error.BadUnit;
            for (std.enums.values(E)) |e| if (std.mem.eql(u8, item.string, if (E == Unit.Platform) e.name() else @tagName(e))) {
                set.insert(e);
                continue :next;
            };
            return error.BadUnit;
        }
        return set;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            if (v != .object) return error.BadUnit;
            var out: T = undefined;
            inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                @field(out, name) = if (v.object.get(name)) |x| try get(F, a, n, x) else if (attrs.defaultValue(F)) |d| d else try left(F, a, n);
            }
            return out;
        },
        .@"union" => |info| {
            const tag, const payload: ?std.json.Value = switch (v) {
                .string => |s| .{ s, null },
                .object => |o| if (o.count() == 1) .{ o.keys()[0], o.values()[0] } else return error.BadUnit,
                else => return error.BadUnit,
            };
            inline for (info.field_names, info.field_types) |name, F| if (std.mem.eql(u8, name, tag)) {
                if (F == void) return @unionInit(T, name, {});
                return @unionInit(T, name, try get(F, a, n, payload orelse return error.BadUnit));
            };
            return error.BadUnit;
        },
        .@"enum" => |info| {
            if (info.mode == .exhaustive) {
                if (v != .string) return error.BadUnit;
                return std.meta.stringToEnum(T, v.string) orelse error.BadUnit;
            }
            return @fromBackingInt(@intCast(try get(info.tag_type, a, n, v)));
        },
        .optional => |info| return if (v == .null) null else try get(info.child, a, n, v),
        .pointer => |info| {
            if (info.size == .one) {
                const out = try a.create(info.child);
                out.* = try get(info.child, a, n, v);
                return out;
            }
            if (info.size != .slice) @compileError("no reading " ++ @typeName(T));
            if (info.child == u8) return if (v == .string) v.string else error.BadUnit;
            const items = try list(v);
            const out = try a.alloc(info.child, items.len);
            for (items, out) |x, *o| o.* = try get(info.child, a, n, x);
            return out;
        },
        .array => |info| {
            var out: T = undefined;
            const items = try list(v);
            if (items.len != info.len) return error.BadUnit;
            for (items, &out) |x, *o| o.* = try get(info.child, a, n, x);
            return out;
        },
        .int => return switch (v) {
            .integer => |i| std.math.cast(T, i) orelse error.Overflow,
            .number_string, .string => |s| try std.fmt.parseInt(T, s, 10),
            else => error.BadUnit,
        },
        .float => return switch (v) {
            .float => |f| @floatCast(f),
            .integer => |i| @floatFromInt(i),
            .number_string, .string => |s| try std.fmt.parseFloat(T, s),
            else => error.BadUnit,
        },
        .bool => return if (v == .bool) v.bool else error.BadUnit,
        else => @compileError("no reading " ++ @typeName(T)),
    }
}

fn list(v: std.json.Value) ReadError![]const std.json.Value {
    return if (v == .array) v.array.items else error.BadUnit;
}

/// The value for a field that was left out.
fn left(comptime T: type, a: std.mem.Allocator, n: usize) ReadError!T {
    if (T == Unit.Variants) {
        const words = try a.alloc(u64, (n + 63) / 64);
        @memset(words, ~@as(u64, 0));
        if (n % 64 != 0) words[words.len - 1] = (@as(u64, 1) << @intCast(n % 64)) - 1;
        return .{ .words = words };
    }
    if (T == Unit.Platforms or T == Unit.Places) return .full;
    return switch (@typeInfo(T)) {
        .optional => null,
        .pointer => |info| if (info.size == .slice and info.child != u8) &.{} else error.BadUnit,
        .bool => false,
        else => error.BadUnit,
    };
}

/// Whether to leave it out.
fn empty(n: usize, v: anytype) bool {
    const T = @TypeOf(v);
    if (T == Unit.Variants) return v.count() == n;
    if (T == Unit.Platforms or T == Unit.Places) return v.eql(.full);
    return switch (@typeInfo(T)) {
        .optional => v == null,
        .pointer => |info| info.size == .slice and info.child != u8 and v.len == 0,
        .bool => !v,
        else => false,
    };
}

test "a unit as JSON" {
    const check = @import("check/check.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    const u = try check.check(arena.allocator(), &.{.{ .path = "a.skry", .source = "[Only(windows-x64)] struct Pos { x: f32, y: i64 }" }}, .{}, &diagnostics);
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try write(u, &out.writer, .{});
    const text = out.written();
    // Only spot checks, as the whole thing has the prelude in it
    try std.testing.expect(std.mem.indexOf(u8, text, "\"name\": \"Pos\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"only\": [\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"size\": 16") != null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
    try std.testing.expect(parsed.object.get("decls").?.array.items.len > 0);
    try std.testing.expectEqual(8, parsed.object.get("variants").?.array.items.len);
}

test "a unit as JSON without other libraries' declarations" {
    const check = @import("check/check.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    const u = try check.check(a, &.{.{ .path = "a.skry", .source = "struct Pos { x: f32, next: ?*Pos }" }}, .{}, &diagnostics);
    var out: std.Io.Writer.Allocating = .init(a);
    try write(u, &out.writer, .{ .libraries = false });
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    const files = parsed.object.get("files").?.array.items;
    const decls = parsed.object.get("decls").?.array.items;
    var ours: usize = 0;
    for (decls) |d| {
        const file = files[@intCast(d.object.get("source").?.object.get("file").?.integer)].object;
        const theirs = file.get("library") != null and d.object.get("instance") == null;
        try std.testing.expectEqual(!theirs, d.object.get("kind") != null);
        if (std.mem.eql(u8, d.object.get("name").?.string, "Pos")) ours += @intFromBool(!theirs);
    }
    try std.testing.expectEqual(1, ours);
    for (files) |f| try std.testing.expectEqual(f.object.get("library") == null, f.object.get("source") != null);
}
