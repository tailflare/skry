//! A lowered unit as JSON. Ids are indexes, and empty fields are left out.

const std = @import("std");
const Unit = @import("Unit.zig");

const Writer = std.Io.Writer;

pub fn write(u: Unit, w: *Writer) Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    return value(&s, u.variants.len, u);
}

/// Writes part of a unit. `n` is how many variants the unit has.
pub fn value(s: *std.json.Stringify, n: usize, v: anytype) Writer.Error!void {
    const T = @TypeOf(v);
    if (T == Unit.Finder) unreachable;
    if (T == Unit.Variants) {
        if (v.written.len > 0) {
            try s.beginObject();
            try s.objectField("written");
            try s.write(v.written);
            try s.objectField("on");
        }
        try s.beginArray();
        for (0..n) |i| if (v.contains(i)) try s.write(i);
        try s.endArray();
        return if (v.written.len > 0) s.endObject();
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

/// Reads what `write` wrote, into `a`. If it isn't a unit, `problem` says where.
pub fn read(a: std.mem.Allocator, text: []const u8, problem: ?*[]const u8) ReadError!Unit {
    return readValue(a, try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}), problem);
}

/// `read`, of JSON already parsed.
pub fn readValue(a: std.mem.Allocator, root: std.json.Value, problem: ?*[]const u8) ReadError!Unit {
    if (root != .object) return error.BadUnit;
    const variants = root.object.get("variants") orelse return error.BadUnit;
    if (variants != .array) return error.BadUnit;
    var r: Reading = .{ .a = a, .n = variants.array.items.len };
    return r.get(Unit, root) catch |err| {
        if (err == error.BadUnit) if (problem) |x| {
            x.* = try r.where();
        }
        return err;
    };
}

/// Where it's reading, so a failure says where.
const Reading = struct {
    a: std.mem.Allocator,

    /// How many variants the unit has.
    n: usize,

    path: std.ArrayList(Step) = .empty,

    const Step = union(enum) { field: []const u8, index: usize };

    fn where(r: *const Reading) std.mem.Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(r.a);
        for (r.path.items, 0..) |step, i| switch (step) {
            .field => |name| out.writer.print("{s}{s}", .{ if (i > 0) "." else "", name }) catch return error.OutOfMemory,
            .index => |item| out.writer.print("[{d}]", .{item}) catch return error.OutOfMemory,
        };
        out.writer.writeAll(" is missing or isn't what this Skry reads") catch return error.OutOfMemory;
        return out.written();
    }

    /// `get`, a step further. The step stays if it fails.
    fn at(r: *Reading, step: Step, comptime T: type, v: std.json.Value) ReadError!T {
        try r.path.append(r.a, step);
        const out = try r.get(T, v);
        r.path.items.len -= 1;
        return out;
    }

    fn get(r: *Reading, comptime T: type, v: std.json.Value) ReadError!T {
        const a = r.a;
        const n = r.n;
        if (T == Unit.Finder) return error.BadUnit;
        if (T == Unit.Variants) {
            const on, const written = if (v == .object) .{ v.object.get("on") orelse return error.BadUnit, try r.at(.{ .field = "written" }, []const u8, v.object.get("written") orelse return error.BadUnit) } else .{ v, "" };
            const words = try a.alloc(u64, (n + 63) / 64);
            @memset(words, 0);
            for (try list(on)) |i| {
                const on_at = try r.get(usize, i);
                if (on_at >= n) return error.BadUnit;
                words[on_at / 64] |= @as(u64, 1) << @intCast(on_at % 64);
            }
            return .{ .words = words, .written = written };
        }
        if (T == Unit.Platforms or T == Unit.Places) {
            var set: T = .empty;
            const E = if (T == Unit.Platforms) Unit.Platform else Unit.Place;
            next: for (try list(v)) |item| {
                if (item != .string) return error.BadUnit;
                for (std.enums.values(E)) |e| if (std.mem.eql(u8, item.string, if (E == Unit.Platform) e.name() else @tagName(e))) {
                    set.insert(e);
                    continue :next;
                }
                return error.BadUnit;
            }
            return set;
        }
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                if (v != .object) return error.BadUnit;
                var out: T = undefined;
                inline for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
                    @field(out, name) = if (v.object.get(name)) |x| try r.at(.{ .field = name }, F, x) else if (attrs.defaultValue(F)) |d| d else left(F, a, n) catch |err| {
                        try r.path.append(a, .{ .field = name });
                        return err;
                    };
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
                    return @unionInit(T, name, try r.at(.{ .field = name }, F, payload orelse return error.BadUnit));
                }
                return error.BadUnit;
            },
            .@"enum" => |info| {
                if (info.mode == .exhaustive) {
                    if (v != .string) return error.BadUnit;
                    return std.meta.stringToEnum(T, v.string) orelse error.BadUnit;
                }
                return @fromBackingInt(@intCast(try r.get(info.tag_type, v)));
            },
            .optional => |info| return if (v == .null) null else try r.get(info.child, v),
            .pointer => |info| {
                if (info.size == .one) {
                    const out = try a.create(info.child);
                    out.* = try r.get(info.child, v);
                    return out;
                }
                if (info.size != .slice) @compileError("no reading " ++ @typeName(T));
                if (info.child == u8) return if (v == .string) v.string else error.BadUnit;
                const items = try list(v);
                const out = try a.alloc(info.child, items.len);
                for (items, out, 0..) |x, *o, i| o.* = try r.at(.{ .index = i }, info.child, x);
                return out;
            },
            .array => |info| {
                var out: T = undefined;
                const items = try list(v);
                if (items.len != info.len) return error.BadUnit;
                for (items, &out, 0..) |x, *o, i| o.* = try r.at(.{ .index = i }, info.child, x);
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
};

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
pub fn empty(n: usize, v: anytype) bool {
    const T = @TypeOf(v);
    if (T == Unit.Variants) return v.count() == n and v.written.len == 0;
    if (T == Unit.Platforms or T == Unit.Places) return v.eql(.full);
    return switch (@typeInfo(T)) {
        .optional => v == null,
        .pointer => |info| info.size == .slice and info.child != u8 and v.len == 0,
        .bool => !v,
        else => false,
    };
}

const tests = struct {
    test "a unit as JSON" {
        const check = @import("check/check.zig");
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
        const u = try check.check(arena.allocator(), &.{.{ .path = "a.skry", .source = "[Only(windows-x64)] struct Pos { x: f32, y: i64 }" }}, .{}, &diagnostics);
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try write(u, &out.writer);
        const text = out.written();
        // Only spot checks, as the whole thing has the prelude in it
        try std.testing.expect(std.mem.indexOf(u8, text, "\"name\": \"Pos\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "\"written\": \"windows-x64\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "\"size\": 16") != null);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), text, .{});
        try std.testing.expect(parsed.object.get("decls").?.array.items.len > 0);
        try std.testing.expectEqual(8, parsed.object.get("variants").?.array.items.len);
        const back = try read(arena.allocator(), text, null);
        try std.testing.expectEqualStrings("windows-x64", back.decl(back.find("Pos").?).only.written);
        // One from another Skry says what it lacks
        const at = std.mem.indexOf(u8, text, "\"name\": \"Pos\"").?;
        var problem: []const u8 = "";
        try std.testing.expectError(error.BadUnit, read(arena.allocator(), try std.mem.concat(arena.allocator(), u8, &.{ text[0..at], "\"nam\"", text[at + 6 ..] }), &problem));
        try std.testing.expect(std.mem.startsWith(u8, problem, "decls["));
        try std.testing.expect(std.mem.endsWith(u8, problem, "].name is missing or isn't what this Skry reads"));
    }
};

test {
    _ = tests;
}
