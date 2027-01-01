//! Reads and writes values as JSON. Big integers are strings, and bytes are base64.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;

const Unit = @import("skry_lang").Unit;
const Value = @import("Value.zig");
const fill = @import("fill.zig");

pub const Error = fill.Error || error{
    /// Not valid JSON.
    Syntax,

    /// A required field is missing.
    Required,
};

/// Where reading failed, as a path like `depends[1].id` or a line.
pub const Problem = struct {
    path: []const u8 = "",
    line: u64 = 0,
};

/// Reads and writes some values its own way, like ids that mean nothing elsewhere.
pub const Hook = struct {
    context: *anyopaque,

    /// Writes `x` and returns null, or returns what to write instead, which can be `x`.
    write: *const fn (context: *anyopaque, s: *Stringify, x: Value) WriteError!?Value,

    /// Reads `x` and returns true, or returns false to read it as usual.
    read: *const fn (context: *anyopaque, a: Allocator, x: Value, j: std.json.Value) HookError!bool,

    /// Called after each struct is read.
    after: *const fn (context: *anyopaque, x: Value) HookError!void,
};

pub const HookError = Error || error{
    /// What it stands for isn't here. Leaves out the list item or optional struct it's in, if any.
    Gone,
};

/// Reads JSON into a new `t`. Use an arena for `a`.
pub fn read(a: Allocator, u: *const Unit, variant: usize, t: Unit.TypeId, text: []const u8, problem: ?*Problem) Error!Value {
    const x = try fill.make(a, u, variant, t);
    try readInto(a, x, text, problem);
    return x;
}

/// Reads JSON into `x`, which has to be zeroed.
pub fn readInto(a: Allocator, x: Value, text: []const u8, problem: ?*Problem) Error!void {
    var diag: std.json.Diagnostics = .{};
    var scanner: std.json.Scanner = .initCompleteInput(a, text);
    defer scanner.deinit();
    scanner.enableDiagnostics(&diag);
    const tree = std.json.parseFromTokenSourceLeaky(std.json.Value, a, &scanner, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (problem) |p| p.* = .{ .line = diag.getLine() };
            return error.Syntax;
        },
    };
    return readWith(.{ .a = a }, x, tree, problem);
}

/// Like `readInto`, from parsed JSON.
pub fn readValue(a: Allocator, x: Value, j: std.json.Value, problem: ?*Problem) Error!void {
    return readWith(.{ .a = a }, x, j, problem);
}

/// Like `readValue`, ignoring fields its structs don't have. For what a newer version could have written.
pub fn readKnown(a: Allocator, x: Value, j: std.json.Value, problem: ?*Problem) Error!void {
    return readWith(.{ .a = a, .ignores_unknown = true }, x, j, problem);
}

/// Like `readKnown`, with `hook`.
pub fn readHooked(a: Allocator, x: Value, j: std.json.Value, hook: *const Hook, problem: ?*Problem) HookError!void {
    return readAny(.{ .a = a, .ignores_unknown = true, .hook = hook }, x, j, problem);
}

fn readWith(reader: Reader, x: Value, j: std.json.Value, problem: ?*Problem) Error!void {
    return readAny(reader, x, j, problem) catch |err| switch (err) {
        // Only from a hook
        error.Gone => unreachable,
        else => |e| e,
    };
}

fn readAny(reader: Reader, x: Value, j: std.json.Value, problem: ?*Problem) HookError!void {
    var r = reader;
    r.value(x, j) catch |err| {
        if (problem) |p| p.* = .{ .path = r.path.items };
        return err;
    };
}

const Reader = struct {
    a: Allocator,

    /// Whether fields a struct doesn't have are fine.
    ignores_unknown: bool = false,

    hook: ?*const Hook = null,

    /// The path being read, left as it was on failure.
    path: std.ArrayList(u8) = .empty,

    fn value(r: *Reader, x: Value, j: std.json.Value) HookError!void {
        if (r.hook) |h| if (try h.read(h.context, r.a, x, j)) return;
        switch (x.kind()) {
            .void => if (j != .null) return error.WrongKind,
            .bool => try x.setBool(switch (j) {
                .bool => |b| b,
                else => return error.WrongKind,
            }),
            .int => try x.setInt(try integer(j)),
            .float => try x.setFloat(switch (j) {
                .integer => |n| @floatFromInt(n),
                .float => |f| f,
                .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.WrongKind,
                else => return error.WrongKind,
            }),
            .@"enum", .error_set => switch (j) {
                .string => |s| try x.setMember(s),
                else => return error.WrongKind,
            },
            .string, .cstring, .osstring => switch (j) {
                .string => |s| try fill.text(r.a, x, s),
                .null => try fill.fill(r.a, x, .null),
                else => return error.WrongKind,
            },
            .optional => if (j == .null) try x.setNone() else {
                const y = try x.setSome();
                const before = r.path.items.len;
                r.value(y, j) catch |err| {
                    if (err != error.Gone or y.kind() != .@"struct") return err;
                    r.path.shrinkRetainingCapacity(before);
                    try x.setNone();
                };
            },
            .thin => try r.value(try x.inner(), j),
            .array => {
                const arr = x.unit.resolved(x.type).array;
                if (arr.count != null) return error.WrongKind;
                const list = try array(j);
                if (list.len != arr.len) return error.OutOfRange;
                try r.elements(x, list);
            },
            .slice => {
                if (isBytes(x) and j == .string) return r.bytes(x, j.string);
                const list = try array(j);
                const mem = try fill.items(r.a, x, x.unit.resolved(x.type).slice.child, list.len);
                try x.setSlice(@intFromPtr(mem), list.len);
                try x.setSlice(@intFromPtr(mem), try r.items(x, list));
            },
            .pointer => {
                const p = x.unit.resolved(x.type).pointer;
                if (p.many or x.unit.resolved(p.child) == .void) return error.WrongKind;
                if (j == .null) return x.setAddress(0);
                const to = try fill.make(r.a, x.unit, x.variant, p.child);
                try r.value(to, j);
                try x.setAddress(@intFromPtr(to.ptr));
            },
            .@"struct" => {
                if (isBlob(x)) return r.bytes(try x.get("bytes"), switch (j) {
                    .string => |t| t,
                    else => return error.WrongKind,
                });
                const obj = try object(j);
                var used: usize = 0;
                try r.members(x, obj, &used);
                if (r.hook) |h| try h.after(h.context, x);
                if (used != obj.count() and !r.ignores_unknown) {
                    for (obj.keys()) |k| if (try field(x, k) == null) {
                        try r.enter(".{s}", .{k});
                        return error.Missing;
                    }
                }
            },
            .any => if (j == .null) try x.holdNone() else try r.any(x, try object(j)),
            .bitfield => {
                const obj = try object(j);
                for (obj.keys(), obj.values()) |k, v| {
                    try r.enter(".{s}", .{k});
                    const i = (try x.fieldIndex(k)) orelse return error.Missing;
                    try x.setBits(i, switch (v) {
                        .bool => |b| @intFromBool(b),
                        else => try integer(v),
                    });
                    r.leave(k.len + 1);
                }
            },
            .@"union" => {
                const tag = (try x.base()) orelse return error.WrongKind;
                const name, const inside = switch (j) {
                    .string => |s| .{ s, null },
                    .object => |obj| if (obj.count() == 1) .{ obj.keys()[0], obj.values()[0] } else return error.WrongKind,
                    else => return error.WrongKind,
                };
                try r.enter(".{s}", .{name});
                const i = (try x.fieldIndex(name)) orelse return error.Missing;
                try tag.setMember(name);
                if ((try x.fields())[i].type == null) {
                    if (inside != null and inside.? != .null) return error.WrongKind;
                } else try r.value(try x.field(i), inside orelse return error.WrongKind);
                r.leave(name.len + 1);
            },
            .error_union, .function, .@"opaque", .trait => return error.WrongKind,
        }
    }

    /// Reads any struct. A type that isn't here only keeps its name.
    fn any(r: *Reader, x: Value, obj: std.json.ObjectMap) HookError!void {
        const name = switch (obj.get("type") orelse return error.Required) {
            .string => |s| s,
            else => return error.WrongKind,
        };
        const t = x.unit.findStruct(x.variant, name, null) orelse return x.holdNamed(try r.a.dupe(u8, name), 0, 0);
        const v = try fill.make(r.a, t.unit, t.variant, t.type);
        try r.enter(".value", .{});
        try r.value(v, obj.get("value") orelse .{ .object = .empty });
        r.leave(".value".len);
        try x.holdNamed(try r.a.dupe(u8, name), t.unit.decl(v.decl().?).hash, @intFromPtr(v.ptr));
    }

    /// Reads base64 into byte slice `x`.
    fn bytes(r: *Reader, x: Value, text: []const u8) HookError!void {
        const decoder = std.base64.standard.Decoder;
        const n = decoder.calcSizeForSlice(text) catch return error.WrongKind;
        const mem = try r.a.alloc(u8, n);
        decoder.decode(mem, text) catch return error.WrongKind;
        try x.setSlice(@intFromPtr(mem.ptr), n);
    }

    fn members(r: *Reader, x: Value, obj: std.json.ObjectMap, used: *usize) HookError!void {
        if (try x.base()) |b| if (b.kind() == .@"struct") try r.members(b, obj, used);
        for (try x.fields(), 0..) |f, i| {
            if (!f.only.contains(x.variant)) continue;
            const t = f.type orelse continue;
            const v = try x.field(@intCast(i));
            try r.enter(".{s}", .{f.name});
            if (obj.get(f.name)) |j| {
                used.* += 1;
                try r.value(v, j);
            } else if (f.default) |d| {
                try fill.fill(r.a, v, d);
            } else if (x.unit.resolved(t) != .optional and x.unit.resolved(t) != .void) {
                return error.Required;
            }
            r.leave(f.name.len + 1);
        }
    }

    fn elements(r: *Reader, x: Value, list: []const std.json.Value) HookError!void {
        for (list, 0..) |j, i| {
            const before = r.path.items.len;
            try r.enter("[{d}]", .{i});
            try r.value(try x.element(i), j);
            r.path.shrinkRetainingCapacity(before);
        }
    }

    /// Like `elements`, without those that are gone. Returns how many are left.
    fn items(r: *Reader, x: Value, list: []const std.json.Value) HookError!usize {
        var n: usize = 0;
        for (list, 0..) |j, i| {
            const before = r.path.items.len;
            try r.enter("[{d}]", .{i});
            const to = try x.element(n);
            if (r.value(to, j)) {
                n += 1;
            } else |err| {
                if (err != error.Gone) return err;
                @memset(to.ptr[0..@intCast(to.size())], 0);
            }
            r.path.shrinkRetainingCapacity(before);
        }
        return n;
    }

    fn enter(r: *Reader, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try r.path.print(r.a, fmt, args);
    }

    fn leave(r: *Reader, n: usize) void {
        r.path.shrinkRetainingCapacity(r.path.items.len - n);
    }
};

/// The field named `name`, in `x` or its bases.
fn field(x: Value, name: []const u8) Value.Error!?Value {
    if (try x.fieldIndex(name)) |i| return try x.field(i);
    if (try x.base()) |b| if (b.kind() == .@"struct") return field(b, name);
    return null;
}

fn integer(j: std.json.Value) Error!i128 {
    return switch (j) {
        .integer => |n| n,
        .number_string => |s| std.fmt.parseInt(i128, s, 10) catch error.OutOfRange,
        .string => |s| std.fmt.parseInt(i128, s, 10) catch error.WrongKind,
        else => error.WrongKind,
    };
}

fn array(j: std.json.Value) Error![]const std.json.Value {
    return switch (j) {
        .array => |list| list.items,
        else => error.WrongKind,
    };
}

fn object(j: std.json.Value) Error!std.json.ObjectMap {
    return switch (j) {
        .object => |obj| obj,
        else => error.WrongKind,
    };
}

pub const WriteError = std.Io.Writer.Error || Value.Error;

/// Writes `x` as JSON. Empty optionals are left out, unless their default isn't empty.
pub fn write(w: *std.Io.Writer, x: Value, options: Stringify.Options) WriteError!void {
    var s: Stringify = .{ .writer = w, .options = options };
    try put(&s, x, null);
}

/// Like `write`, into `s` with `hook`.
pub fn writeHooked(s: *Stringify, x: Value, hook: *const Hook) WriteError!void {
    return put(s, x, hook);
}

fn put(s: *Stringify, given: Value, hook: ?*const Hook) WriteError!void {
    const x = if (hook) |h| try h.write(h.context, s, given) orelse return else given;
    switch (x.kind()) {
        .void => try s.write(null),
        .bool => try s.write(try x.boolean()),
        .int => try putInt(s, try x.int()),
        .float => try s.write(try x.decimal()),
        .@"enum", .error_set => if (try x.member()) |m| try s.write(m) else try s.write(try x.int()),
        .string, .cstring => if (try x.text()) |t| try s.write(t) else try s.write(null),
        .osstring => if (x.unit.variants[x.variant].platform.os() != .windows) {
            if (try x.text()) |t| try s.write(t) else try s.write(null);
        } else if (try x.text16()) |t| {
            try s.beginWriteRaw();
            try s.writer.writeByte('"');
            var it = std.unicode.Utf16LeIterator.init(t);
            while (it.nextCodepoint() catch null) |c| {
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch unreachable;
                try std.json.Stringify.encodeJsonStringChars(buf[0..n], s.options, s.writer);
            }
            try s.writer.writeByte('"');
            s.endWriteRaw();
        } else try s.write(null),
        .optional => if (try x.some()) |v| try put(s, v, hook) else try s.write(null),
        .thin => try put(s, try x.inner(), hook),
        .array, .slice => {
            if (isBytes(x)) return putBytes(s, x);
            try s.beginArray();
            for (0..@intCast(try x.len())) |i| try put(s, try x.element(i), hook);
            try s.endArray();
        },
        .pointer => if (try x.deref()) |v| {
            if (x.unit.resolved(x.type).pointer.many) return error.WrongKind;
            try put(s, v, hook);
        } else try s.write(null),
        .@"struct" => {
            if (isBlob(x)) return putBytes(s, try x.get("bytes"));
            try s.beginObject();
            try members(s, x, hook);
            try s.endObject();
        },
        .any => if (try x.heldName()) |name| {
            try s.beginObject();
            try s.objectField("type");
            try s.write(name);
            if (try x.held()) |v| {
                try s.objectField("value");
                try put(s, v, hook);
            }
            try s.endObject();
        } else try s.write(null),
        .bitfield => {
            try s.beginObject();
            for (try x.fields(), 0..) |f, i| {
                if (!f.only.contains(x.variant)) continue;
                try s.objectField(f.name);
                const n = try x.bits(@intCast(i));
                if (f.type != null and x.unit.resolved(f.type.?) == .bool) try s.write(n != 0) else try putInt(s, n);
            }
            try s.endObject();
        },
        .@"union" => {
            const tag = (try x.base()) orelse return error.WrongKind;
            const name = (try tag.member()) orelse return error.Missing;
            const i = (try x.fieldIndex(name)) orelse return error.Missing;
            if ((try x.fields())[i].type == null) return s.write(name);
            try s.beginObject();
            try s.objectField(name);
            try put(s, try x.field(i), hook);
            try s.endObject();
        },
        .error_union, .function, .@"opaque", .trait => return error.WrongKind,
    }
}

/// The biggest integer a JavaScript number holds exactly.
const safe: i128 = (1 << 53) - 1;

fn putInt(s: *Stringify, n: i128) WriteError!void {
    if (n >= -safe and n <= safe) return s.write(n);
    var buf: [48]u8 = undefined;
    try s.write(std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
}

/// Whether it's a `[]u8`, written as base64.
fn isBytes(x: Value) bool {
    if (x.kind() != .slice) return false;
    const child = x.unit.resolved(x.unit.resolved(x.type).slice.child);
    return child == .int and child.int.bits == 8 and !child.int.signed;
}

fn isBlob(x: Value) bool {
    const d = x.decl() orelse return false;
    return std.mem.eql(u8, x.unit.decl(d).name, "Skry.Blob");
}

/// Writes a byte slice as base64.
fn putBytes(s: *Stringify, x: Value) WriteError!void {
    const n: usize = @intCast(try x.len());
    const all: []const u8 = if (n == 0) &.{} else @as([*]const u8, @ptrCast((try x.element(0)).ptr))[0..n];
    try s.beginWriteRaw();
    try s.writer.writeByte('"');
    var chunk: [64]u8 = undefined;
    var i: usize = 0;
    // Groups of three, so the pieces join up
    while (i < all.len) : (i += 48) {
        const piece = all[i..@min(i + 48, all.len)];
        try s.writer.writeAll(std.base64.standard.Encoder.encode(&chunk, piece));
    }
    try s.writer.writeByte('"');
    s.endWriteRaw();
}

fn members(s: *Stringify, x: Value, hook: ?*const Hook) WriteError!void {
    if (try x.base()) |b| if (b.kind() == .@"struct") try members(s, b, hook);
    for (try x.fields(), 0..) |f, i| {
        if (!f.only.contains(x.variant)) continue;
        if (f.type == null) continue;
        const v = try x.field(@intCast(i));
        if (v.kind() == .optional and try v.some() == null) {
            if (f.default == null or f.default.? == .null) continue;
        }
        try s.objectField(f.name);
        try put(s, v, hook);
    }
}
