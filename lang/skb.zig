//! A library's unit as `.skb`: `SKB`, a version, then its JSON compressed.

const std = @import("std");
const Unit = @import("Unit.zig");
const json = @import("json.zig");
const check = @import("check/check.zig");
const imports = @import("check/imports.zig");

const Keys = imports.Keys;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const flate = std.compress.flate;

/// What a `.skb` starts with, then its version as a little-endian `u32`.
pub const magic = "SKB";

/// The version written. 0 is the unit's JSON, compressed with zlib.
pub const version: u32 = 0;

/// Writes `u` as a `.skb`, using `a` while it compresses.
pub fn write(a: Allocator, u: Unit, w: *Writer) (Writer.Error || Allocator.Error)!void {
    try w.writeAll(magic);
    try w.writeInt(u32, version, .little);
    var out: Writer.Allocating = try .initCapacity(a, 1 << 16);
    defer out.deinit();
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var z = try flate.Compress.init(&out.writer, window, .zlib, .default);
    try writeJson(u, &z.writer);
    try z.finish();
    try w.writeAll(out.written());
}

fn writeJson(u: Unit, w: *Writer) Writer.Error!void {
    var s: std.json.Stringify = .{ .writer = w };
    const n = u.variants.len;
    try s.beginObject();
    inline for (@typeInfo(Unit).@"struct".field_names) |name| {
        const field = @field(u, name);
        if (!json.empty(n, field)) {
            try s.objectField(name);
            if (comptime std.mem.eql(u8, name, "files")) {
                try s.beginArray();
                for (field) |f| if (f.library) |l| try json.value(&s, n, .{ .path = f.path, .library = l }) else try json.value(&s, n, f);
                try s.endArray();
            } else if (comptime std.mem.eql(u8, name, "decls")) {
                try s.beginArray();
                for (field, 0..) |d, i| if (isTheirs(&u, i))
                    try json.value(&s, n, .{ .name = d.name, .source = d.source, .hash = d.hash })
                else
                    try json.value(&s, n, d);
                try s.endArray();
            } else try json.value(&s, n, field);
        }
    }
    try s.endObject();
}

/// Whether it's another library's, written only by name. A generic's instance is whole, as it's made where it's used.
fn isTheirs(u: *const Unit, i: usize) bool {
    const id: Unit.DeclId = @fromBackingInt(@intCast(i));
    return u.decl(id).instance == null and u.libraryOf(id) != null;
}

/// A library's `.skb`, by its name.
pub const Library = struct { name: []const u8, text: []const u8 };

pub const Error = json.ReadError || check.Error || error{Failed};

/// Reads `text`, a library's `.skb`, with what it uses from `libraries`, into `a`, an arena. What's only for reading is `temp`'s and freed.
pub fn read(a: Allocator, temp: Allocator, text: []const u8, libraries: []const Library, problem: *[]const u8) Error!Unit {
    var arena: std.heap.ArenaAllocator = .init(temp);
    defer arena.deinit();
    var r: Reader = .{ .a = arena.allocator(), .libraries = libraries, .problem = problem };
    const u = r.unitOf(text) catch |err| return failed(a, err, problem);
    var copy: Copy = .{ .a = a, .temp = arena.allocator() };
    return copy.value(Unit, u);
}

/// Reads every one of `libraries`, as `read` does. If it fails, `problem` says why.
pub fn readAll(a: Allocator, temp: Allocator, libraries: []const Library, problem: *[]const u8) Error![]const *const Unit {
    var arena: std.heap.ArenaAllocator = .init(temp);
    defer arena.deinit();
    var r: Reader = .{ .a = arena.allocator(), .libraries = libraries, .problem = problem };
    const all = try arena.allocator().alloc(*const Unit, libraries.len);
    for (libraries, all) |l, *u| u.* = r.library(l.name) catch |err| return failed(a, err, problem);
    var copy: Copy = .{ .a = a, .temp = arena.allocator() };
    return copy.value([]const *const Unit, all);
}

/// `err`, with `problem` copied from the reader's memory.
fn failed(a: Allocator, err: Error, problem: *[]const u8) Error {
    if (err != error.OutOfMemory) problem.* = try a.dupe(u8, problem.*);
    return err;
}

/// Copies a unit into `a`, equal texts once.
const Copy = struct {
    a: Allocator,
    temp: Allocator,
    texts: std.StringHashMapUnmanaged([]const u8) = .empty,

    fn value(c: *Copy, comptime T: type, v: T) Allocator.Error!T {
        if (T == Unit.Finder) return v;
        switch (@typeInfo(T)) {
            .@"struct" => |info| {
                var out: T = undefined;
                inline for (info.field_names) |name| @field(out, name) = try c.value(@TypeOf(@field(v, name)), @field(v, name));
                return out;
            },
            .@"union" => switch (v) {
                inline else => |payload, tag| return @unionInit(T, @tagName(tag), try c.value(@TypeOf(payload), payload)),
            },
            .optional => |info| return if (v) |x| try c.value(info.child, x) else null,
            .array => |info| {
                var out: T = undefined;
                for (v, &out) |x, *o| o.* = try c.value(info.child, x);
                return out;
            },
            .pointer => |info| {
                if (info.size == .one) {
                    const out = try c.a.create(info.child);
                    out.* = try c.value(info.child, v.*);
                    return out;
                }
                if (info.child == u8) return c.text(v);
                const out = try c.a.alloc(info.child, v.len);
                for (v, out) |x, *o| o.* = try c.value(info.child, x);
                return out;
            },
            else => return v,
        }
    }

    fn text(c: *Copy, v: []const u8) Allocator.Error![]const u8 {
        const got = try c.texts.getOrPut(c.temp, v);
        if (!got.found_existing) got.value_ptr.* = try c.a.dupe(u8, v);
        return got.value_ptr.*;
    }
};

pub const FolderError = Error || std.Io.Dir.OpenError || std.Io.Dir.ReadFileAllocError || std.Io.Dir.Iterator.Error;

/// Reads `<folder>/<name>.skb` with every `.skb` beside it and in its `deps`, as `skry skb` writes them and `read` does.
pub fn readFolder(a: Allocator, temp: Allocator, io: std.Io, dir: std.Io.Dir, folder: []const u8, name: []const u8, problem: *[]const u8) FolderError!Unit {
    var arena: std.heap.ArenaAllocator = .init(temp);
    defer arena.deinit();
    const t = arena.allocator();
    var libraries: std.ArrayList(Library) = .empty;
    var text: ?[]const u8 = null;
    for ([_][]const u8{ folder, try std.fs.path.join(t, &.{ folder, "deps" }) }, 0..) |path, i| {
        var d = dir.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => if (i > 0) continue else return err,
            else => |e| return e,
        };
        defer d.close(io);
        var it = d.iterate();
        while (try it.next(io)) |e| {
            const library = std.mem.cutSuffix(u8, e.name, ".skb") orelse continue;
            if (e.kind != .file) continue;
            const data = try d.readFileAlloc(io, e.name, t, .unlimited);
            if (i == 0 and std.mem.eql(u8, library, name)) text = data else try libraries.append(t, .{ .name = try t.dupe(u8, library), .text = data });
        }
    }
    return read(a, temp, text orelse return error.FileNotFound, libraries.items, problem);
}

const Reader = struct {
    a: Allocator,
    libraries: []const Library,
    problem: *[]const u8,

    /// Each library read, by name.
    read: std.StringHashMapUnmanaged(*const Unit) = .empty,

    fn fail(r: *Reader, comptime fmt: []const u8, args: anytype) Error {
        r.problem.* = try std.fmt.allocPrint(r.a, fmt, args);
        return error.Failed;
    }

    /// A `.skb`'s JSON, from after its header.
    fn decoded(r: *Reader, bytes: []const u8) Error![]const u8 {
        if (bytes.len < magic.len + 4 or !std.mem.startsWith(u8, bytes, magic)) return r.fail("not a .skb", .{});
        const was = std.mem.readInt(u32, bytes[magic.len..][0..4], .little);
        if (was != version) return r.fail("a .skb of version {d}, not {d}", .{ was, version });
        var in: std.Io.Reader = .fixed(bytes[magic.len + 4 ..]);
        const window = try r.a.alloc(u8, flate.max_window_len);
        var z: flate.Decompress = .init(&in, .zlib, window);
        return z.reader.allocRemaining(r.a, .unlimited) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.fail("a .skb that can't be decompressed", .{}),
        };
    }

    fn library(r: *Reader, name: []const u8) Error!*const Unit {
        if (r.read.get(name)) |u| return u;
        const u = try r.a.create(Unit);
        u.* = if (std.mem.eql(u8, name, Unit.skry_library)) prelude: {
            var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
            break :prelude try check.skryUnit(r.a, &diagnostics);
        } else for (r.libraries) |l| {
            if (std.mem.eql(u8, l.name, name)) break try r.unitOf(l.text);
        } else return r.fail("no .skb for {s}", .{name});
        try r.read.put(r.a, name, u);
        return u;
    }

    /// Reads a `.skb` and fills in what's other libraries'.
    fn unitOf(r: *Reader, bytes: []const u8) Error!Unit {
        const text = try r.decoded(bytes);
        const root = try std.json.parseFromSliceLeaky(std.json.Value, r.a, text, .{});
        if (root != .object) return error.BadUnit;
        const files = (root.object.get("files") orelse return error.BadUnit).array.items;
        for (files) |*f| if (f.* == .object and f.object.get("source") == null) try f.object.put(r.a, "source", .{ .string = "" });
        const decls = (root.object.get("decls") orelse return error.BadUnit).array.items;
        var theirs: std.ArrayList(u32) = .empty;
        // Each is an opaque till it's filled in
        for (decls, 0..) |*d, i| if (d.* == .object and d.object.get("kind") == null) {
            try theirs.append(r.a, @intCast(i));
            var kind: std.json.ObjectMap = .empty;
            try kind.put(r.a, "opaque", .{ .object = .empty });
            try d.object.put(r.a, "kind", .{ .object = kind });
        }
        var u = try json.readValue(r.a, root, r.problem);
        var into: Into = try .init(r.a, &u);
        var links: std.StringHashMapUnmanaged(*Link) = .empty;
        const target: Target = .{ .a = r.a, .into = &into };
        const filled = try r.a.dupe(Unit.Decl, u.decls);
        for (theirs.items) |i| {
            const stub = u.decls[i];
            const at = try r.linkOf(&links, &into, target, stub.source.file);
            const found = at.decls.get(into.keys.decls[i]) orelse return r.fail("{s} isn't in {s}", .{ stub.name, at.name });
            const d = at.copy.from.decls[found];
            if (d.hash != stub.hash) return r.fail("{s} isn't as it was built with, in {s}", .{ stub.name, at.name });
            filled[i] = try at.copy.value(Unit.Decl, d);
        }
        const sources = try r.a.dupe(Unit.File, u.files);
        for (sources, 0..) |*f, i| if (f.library != null) {
            const at = try r.linkOf(&links, &into, target, @intCast(i));
            const found = at.files.get(into.keys.files[i]) orelse return r.fail("{s} isn't in {s}", .{ f.path, at.name });
            f.source = at.copy.from.files[found].source;
        }
        u.decls = filled;
        u.files = sources;
        u.types = into.types.items;
        return u;
    }

    /// The link from the library `file` of `into` is in.
    fn linkOf(r: *Reader, links: *std.StringHashMapUnmanaged(*Link), into: *Into, target: Target, file: u32) Error!*Link {
        const u = into.unit;
        const name = u.libraries[u.files[file].library orelse return error.BadUnit].name;
        const got = try links.getOrPut(r.a, name);
        if (!got.found_existing) {
            const from = try r.library(name);
            const keys: Keys = try .of(r.a, from, name);
            got.value_ptr.* = try r.a.create(Link);
            got.value_ptr.*.* = .{
                .name = name,
                .copy = try .init(r.a, from, keys, target, try imports.variantMap(r.a, from, u.targets, u.variants)),
                .decls = try Keys.index(keys.decls, r.a),
                .files = try Keys.index(keys.files, r.a),
            };
        }
        return got.value_ptr.*;
    }
};

/// The unit being filled in: its types, interned as the checker does, and where each declaration and file is.
const Into = struct {
    unit: *const Unit,
    types: std.ArrayList(Unit.Type),
    interned: std.StringHashMapUnmanaged(Unit.TypeId) = .empty,

    keys: Keys,

    /// By their keys.
    decls: std.StringHashMapUnmanaged(u32),
    files: std.StringHashMapUnmanaged(u32),

    fn init(a: Allocator, u: *const Unit) Error!Into {
        const keys: Keys = try .of(a, u, "");
        var into: Into = .{ .unit = u, .types = .fromOwnedSlice(try a.dupe(Unit.Type, u.types)), .keys = keys, .decls = try Keys.index(keys.decls, a), .files = try Keys.index(keys.files, a) };
        for (u.types, 0..) |t, i| {
            const got = try into.interned.getOrPut(a, try typeKey(a, t));
            if (!got.found_existing) got.value_ptr.* = @fromBackingInt(@intCast(i));
        }
        return into;
    }

    fn intern(into: *Into, a: Allocator, t: Unit.Type) Error!Unit.TypeId {
        const got = try into.interned.getOrPut(a, try typeKey(a, t));
        if (!got.found_existing) {
            got.value_ptr.* = @fromBackingInt(@intCast(into.types.items.len));
            try into.types.append(a, t);
        }
        return got.value_ptr.*;
    }
};

fn typeKey(a: Allocator, t: Unit.Type) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(a);
    check.Checker.keyOf(&out.writer, t) catch return error.OutOfMemory;
    return out.written();
}

/// Where a declaration or file of the unit being filled in went, by its key.
const Target = struct {
    pub const Failure = Error;

    a: Allocator,
    into: *Into,

    pub fn intern(t: Target, ty: Unit.Type) Error!Unit.TypeId {
        return t.into.intern(t.a, ty);
    }

    pub fn decl(t: Target, key: []const u8) Error!Unit.DeclId {
        return @fromBackingInt(t.into.decls.get(key) orelse return error.BadUnit);
    }

    pub fn file(t: Target, key: []const u8) Error!u32 {
        return t.into.files.get(key) orelse error.BadUnit;
    }
};

/// One library's declarations, copied into the unit being filled in.
const Link = struct {
    name: []const u8,
    copy: imports.Copy(Target),

    /// Its own, by their keys.
    decls: std.StringHashMapUnmanaged(u32),
    files: std.StringHashMapUnmanaged(u32),
};

const tests = struct {
    const testing = std.testing;

    /// Checks `own` as library `name`, using `theirs`, which is library `A`.
    fn checked(a: Allocator, name: []const u8, own: []const u8, theirs: ?[]const u8) !Unit {
        var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
        errdefer for (diagnostics.items) |d| std.debug.print("{d}: {s}\n", .{ d.file, d.message });
        var libraries: std.ArrayList(check.Library) = .empty;
        if (theirs) |t| {
            const u = try a.create(Unit);
            u.* = try checked(a, "A", t, null);
            try libraries.append(a, .{ .name = "A", .unit = u });
        }
        return check.check(a, &.{.{ .path = "own.skry", .source = own }}, .{ .name = name, .libraries = libraries.items }, &diagnostics);
    }

    fn skbOf(a: Allocator, u: Unit) ![]const u8 {
        var out: Writer.Allocating = .init(a);
        try write(a, u, &out.writer);
        return out.written();
    }

    fn zigOf(a: Allocator, u: *const Unit) ![]const u8 {
        var out: Writer.Allocating = .init(a);
        var note: []const u8 = "";
        try @import("gen/zig.zig").write(a, u, .{}, &out.writer, &note);
        return out.written();
    }

    const library_a =
        \\namespace A;
        \\targets Versions { Old, New }
        \\struct Ring<T, N: usize> { items: [N]T, at: u32 }
        \\struct Pos { x: f32, [Only(New)] y: f32 }
        \\[Export("a.dll")] fn move(p: *Pos) void;
    ;

    const library_b =
        \\namespace B;
        \\targets Modes { Quiet, Loud }
        \\struct Mover { at: A.Pos, recent: A.Ring<A.Pos, 4>, [Only(Loud)] volume: u8 }
        \\[Export("b.dll")] fn go(m: *Mover) void;
    ;

    test "a library's .skb read back with those it uses, laid out as it was checked" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const lib = try checked(a, "A", library_a, null);
        const whole = try checked(a, "B", library_b, library_a);
        var problem: []const u8 = "";
        errdefer std.debug.print("{s}\n", .{problem});
        const u = try read(a, testing.allocator, try skbOf(a, whole), &.{.{ .name = "A", .text = try skbOf(a, lib) }}, &problem);
        try testing.expectEqual(whole.decls.len, u.decls.len);
        for (whole.decls, u.decls) |x, y| {
            try testing.expectEqualStrings(x.name, y.name);
            try testing.expectEqual(x.hash, y.hash);
            try testing.expectEqual(x.layout.len, y.layout.len);
            for (x.layout, y.layout) |p, q| try testing.expectEqual(if (p) |l| l.size else null, if (q) |l| l.size else null);
        }
        try testing.expectEqualStrings(try zigOf(a, &whole), try zigOf(a, &u));
    }

    test "a library read from its .skb gives its own hashes to those using it" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const lib = try checked(a, "A", library_a, null);
        var problem: []const u8 = "";
        errdefer std.debug.print("{s}\n", .{problem});
        const back = try a.create(Unit);
        back.* = try read(a, testing.allocator, try skbOf(a, lib), &.{}, &problem);
        var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
        const user = try check.check(a, &.{.{ .path = "own.skry", .source = library_b }}, .{ .name = "B", .libraries = &.{.{ .name = "A", .unit = back }} }, &diagnostics);
        try testing.expectEqual(lib.decl(lib.find("A.Pos").?).hash, user.decl(user.find("A.Pos").?).hash);
    }

    test "a .skb says what it is and its version" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const text = try skbOf(a, try checked(a, "A", library_a, null));
        try testing.expectEqualStrings("SKB", text[0..3]);
        var problem: []const u8 = "";
        const later = try a.dupe(u8, text);
        later[3] = 1;
        try testing.expectError(error.Failed, read(a, testing.allocator, later, &.{}, &problem));
        try testing.expectEqualStrings("a .skb of version 1, not 0", problem);
        try testing.expectError(error.Failed, read(a, testing.allocator, "{}", &.{}, &problem));
        try testing.expectEqualStrings("not a .skb", problem);
    }

    test "a library's .skb isn't read with another version of one it uses" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const changed = try std.mem.replaceOwned(u8, a, library_a, "x: f32", "x: f64");
        const whole = try checked(a, "B", library_b, library_a);
        const other = try checked(a, "A", changed, null);
        var problem: []const u8 = "";
        try testing.expectError(error.Failed, read(a, testing.allocator, try skbOf(a, whole), &.{.{ .name = "A", .text = try skbOf(a, other) }}, &problem));
        try testing.expectEqualStrings("A.Pos isn't as it was built with, in A", problem);
        try testing.expectError(error.Failed, read(a, testing.allocator, try skbOf(a, whole), &.{}, &problem));
        try testing.expectEqualStrings("no .skb for A", problem);
    }

    test "only the unit is left once a .skb is read, with each text in it once" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const lib: Library = .{ .name = "A", .text = try skbOf(a, try checked(a, "A", library_a, null)) };
        const user: Library = .{ .name = "B", .text = try skbOf(a, try checked(a, "B", library_b, library_a)) };
        var read_into: std.heap.ArenaAllocator = .init(testing.allocator);
        defer read_into.deinit();
        var problem: []const u8 = "";
        const all = try readAll(read_into.allocator(), testing.allocator, &.{ user, lib }, &problem);
        const text = all[1].decl(all[1].find("A.Pos").?).name;
        try testing.expectEqualStrings("A.Pos", text);
        try testing.expectEqual(text.ptr, all[0].decl(all[0].find("A.Pos").?).name.ptr);
        // A copy of only the units is about as big
        var again: std.heap.ArenaAllocator = .init(testing.allocator);
        defer again.deinit();
        var copy: Copy = .{ .a = again.allocator(), .temp = a };
        _ = try copy.value([]const *const Unit, all);
        try testing.expect(read_into.queryCapacity() < again.queryCapacity() * 3 / 2);
    }
};

test {
    _ = tests;
}
