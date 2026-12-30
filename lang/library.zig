//! Finds a library and those it uses, as folders or checked units.

const std = @import("std");
const check = @import("check/check.zig");
const Unit = @import("Unit.zig");
const skb = @import("skb.zig");

const Allocator = std.mem.Allocator;

/// A library from the tool, by name.
pub const Given = struct {
    name: []const u8,
    from: From,

    /// What a folder uses, instead of its `skry.json`.
    uses: ?[]const []const u8 = null,
};

/// Where a library is.
pub const From = union(enum) {
    /// A folder with its `.skry`. Empty for one with no files.
    folder: []const u8,

    /// A `.skb` file, with the `.skb` of those it uses beside it or in its `deps`.
    skb: []const u8,

    /// Its unit, checked already.
    unit: *const Unit,
};

/// The library whose unit it is.
pub const Root = union(enum) {
    /// A folder with a `skry.json`.
    folder: []const u8,

    /// One of the given, by name.
    given: []const u8,
};

/// A library found, to check or checked already.
pub const Library = struct {
    name: []const u8,

    /// Its folder, if it has one.
    folder: []const u8 = "",

    /// Its files, to check, if it has a folder.
    inputs: []const check.Input = &.{},

    /// Those it uses, as indexes in `Loaded.libraries`. For a unit, only the given ones.
    uses: []const u32 = &.{},

    /// Its unit, if it's checked already.
    unit: ?*const Unit = null,

    /// Its `.skb`'s text, if it came as one.
    skb: []const u8 = "",
};

/// Every library, each after those it uses, the root last.
pub const Loaded = struct {
    libraries: []const Library,

    /// Every `skry.json` and `.skb` read, so a build can watch them.
    read: []const []const u8 = &.{},

    pub fn root(l: Loaded) Library {
        return l.libraries[l.libraries.len - 1];
    }
};

pub const Error = Allocator.Error || std.Io.Dir.ReadFileAllocError || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error || skb.FolderError || error{Failed};

/// What's in a `skry.json`.
pub const Manifest = struct {
    name: []const u8,
    libraries: std.json.ArrayHashMap(Dependency) = .{},
};

/// Where a library it uses is: a folder or a `.skb`. Without a path, the tool gives it.
const Dependency = struct {
    path: ?[]const u8 = null,
};

const Loader = struct {
    a: Allocator,
    temp: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    given: []const Given,
    problem: *[]const u8,
    libraries: std.ArrayList(Library) = .empty,
    read: std.ArrayList([]const u8) = .empty,

    /// Each library's index by name. Null while loading, to find cycles.
    seen: std.hash_map.String(?u32) = .empty,

    fn fail(l: *Loader, comptime fmt: []const u8, args: anytype) Error {
        l.problem.* = try std.fmt.allocPrint(l.a, fmt, args);
        return error.Failed;
    }

    fn manifest(l: *Loader, folder: []const u8) Error!Manifest {
        const path = try std.fs.path.join(l.a, &.{ folder, "skry.json" });
        const text = l.dir.readFileAlloc(l.io, path, l.a, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => return l.fail("{s} has no skry.json", .{folder}),
            else => |e| return e,
        };
        try l.read.append(l.a, path);
        return std.json.parseFromSliceLeaky(Manifest, l.a, text, .{ .ignore_unknown_fields = true }) catch
            l.fail("{s} isn't a valid skry.json", .{path});
    }

    fn givenNamed(l: *Loader, name: []const u8) ?Given {
        for (l.given) |g| if (std.mem.eql(u8, g.name, name)) return g;
        return null;
    }

    /// Loads library `name` after those it uses, and gives its index.
    fn load(l: *Loader, name: []const u8, from: From, given_uses: ?[]const []const u8) Error!u32 {
        if (l.seen.get(name)) |at| return at orelse l.fail("{s} uses itself, through what it uses", .{name});
        try l.seen.put(l.a, name, null);
        var lib: Library = .{ .name = name };
        switch (from) {
            .unit => |u| lib.unit = u,
            .skb => |path| {
                try l.read.append(l.a, path);
                const folder = std.fs.path.dirname(path) orelse ".";
                if (!std.mem.eql(u8, std.fs.path.stem(path), name)) return l.fail("{s} should be {s}.skb", .{ path, name });
                const u = try l.a.create(Unit);
                u.* = skb.readFolder(l.a, l.temp, l.io, l.dir, folder, name, l.problem) catch |err| switch (err) {
                    error.Failed => return l.fail("{s}: {s}", .{ path, l.problem.* }),
                    else => |e| return e,
                };
                lib.unit = u;
                lib.skb = try l.dir.readFileAlloc(l.io, path, l.a, .unlimited);
            },
            .folder => |folder| {
                var uses: std.ArrayList(u32) = .empty;
                if (given_uses) |names| {
                    for (names) |used| {
                        const g = l.givenNamed(used) orelse return l.fail("{s} uses {s}, but there's no path to it", .{ name, used });
                        try uses.append(l.a, try l.load(used, g.from, g.uses));
                    }
                } else {
                    const m = try l.manifest(folder);
                    if (!std.mem.eql(u8, m.name, name)) return l.fail("{s} is {s}, not {s}", .{ folder, m.name, name });
                    for (m.libraries.map.keys(), m.libraries.map.values()) |used, dep| {
                        if (dep.path) |p| {
                            const path = try std.fs.path.resolve(l.a, &.{ folder, p });
                            try uses.append(l.a, try l.load(used, if (std.mem.endsWith(u8, path, ".skb")) .{ .skb = path } else .{ .folder = path }, null));
                            continue;
                        }
                        const g = l.givenNamed(used) orelse return l.fail("{s} uses {s}, but there's no path to it", .{ name, used });
                        try uses.append(l.a, try l.load(used, g.from, g.uses));
                    }
                }
                lib.folder = folder;
                lib.uses = uses.items;
                var inputs: std.ArrayList(check.Input) = .empty;
                if (folder.len > 0) try l.files(folder, &inputs);
                lib.inputs = inputs.items;
            },
        }
        // What it uses can be another version of that
        if (lib.unit) |u| {
            var uses: std.ArrayList(u32) = .empty;
            for (u.libraries) |used| if (l.givenNamed(used.name)) |g| try uses.append(l.a, try l.load(used.name, g.from, g.uses));
            lib.uses = uses.items;
        }
        const index: u32 = @intCast(l.libraries.items.len);
        try l.libraries.append(l.a, lib);
        try l.seen.put(l.a, name, index);
        return index;
    }

    /// Every `.skry` under `folder`, sorted. Skips folders that are other libraries.
    fn files(l: *Loader, folder: []const u8, out: *std.ArrayList(check.Input)) Error!void {
        var d = try l.dir.openDir(l.io, folder, .{ .iterate = true });
        defer d.close(l.io);
        var found: std.ArrayList([]const u8) = .empty;
        var it = d.iterate();
        while (try it.next(l.io)) |e| {
            const path = try std.fs.path.join(l.a, &.{ folder, e.name });
            switch (e.kind) {
                .file => if (std.mem.endsWith(u8, e.name, ".skry")) try found.append(l.a, path),
                .directory => {
                    const inner = d.openDir(l.io, e.name, .{}) catch continue;
                    defer inner.close(l.io);
                    const plain = if (inner.access(l.io, "skry.json", .{})) |_| false else |_| true;
                    if (plain) try found.append(l.a, try std.fmt.allocPrint(l.a, "{s}/", .{path}));
                },
                else => {},
            }
        }
        std.mem.sort([]const u8, found.items, {}, lessThan);
        for (found.items) |path| {
            if (std.mem.endsWith(u8, path, "/")) {
                try l.files(path[0 .. path.len - 1], out);
                continue;
            }
            try out.append(l.a, .{ .path = path, .source = try l.dir.readFileAlloc(l.io, path, l.a, .limited(64 << 20)) });
        }
    }

    fn lessThan(_: void, x: []const u8, y: []const u8) bool {
        return std.mem.lessThan(u8, x, y);
    }
};

/// Finds `root` and what it uses, in `a`, an arena. What's only for reading is `temp`'s and freed. If it fails, `problem` says why.
pub fn load(a: Allocator, temp: Allocator, io: std.Io, dir: std.Io.Dir, root: Root, given: []const Given, problem: *[]const u8) Error!Loaded {
    var l: Loader = .{ .a = a, .temp = temp, .io = io, .dir = dir, .given = given, .problem = problem };
    switch (root) {
        .folder => |folder| _ = try l.load((try l.manifest(folder)).name, .{ .folder = folder }, null),
        .given => |name| {
            const g = l.givenNamed(name) orelse return l.fail("{s} wasn't given", .{name});
            _ = try l.load(name, g.from, g.uses);
        },
    }
    return .{ .libraries = l.libraries.items, .read = l.read.items };
}

/// A library's module name in every language, like `wraith_ui` for `Wraith.Ui`.
pub fn fileName(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const out = try std.ascii.allocLowerString(a, name);
    std.mem.replaceScalar(u8, out, '.', '_');
    return out;
}

/// Reads `folder`'s `skry.json`.
pub fn manifest(a: Allocator, io: std.Io, dir: std.Io.Dir, folder: []const u8, problem: *[]const u8) Error!Manifest {
    var l: Loader = .{ .a = a, .temp = a, .io = io, .dir = dir, .given = &.{}, .problem = problem };
    return l.manifest(folder);
}

const tests = struct {
    test "a library follows those it uses, given or found by path, and what's wrong is said" {
        const io = std.testing.io;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        for ([_][2][]const u8{
            .{ "base/skry.json", "{ \"name\": \"Base\" }" },
            .{ "base/base.skry", "namespace Base;" },
            .{ "base/inner/more.skry", "namespace Base.More;" },
            .{ "top/skry.json", "{ \"name\": \"Top\", \"libraries\": { \"Base\": { \"path\": \"../base\" } } }" },
            .{ "top/top.skry", "namespace Top;" },
            .{ "far/skry.json", "{ \"name\": \"Far\", \"libraries\": { \"Base\": {} } }" },
            .{ "far/far.skry", "namespace Far;" },
            .{ "loop/skry.json", "{ \"name\": \"Loop\", \"libraries\": { \"Loop\": { \"path\": \".\" } } }" },
        }) |f| {
            if (std.fs.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
            try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        }
        var problem: []const u8 = "";
        const top = try load(a, std.testing.allocator, io, tmp.dir, .{ .folder = "top" }, &.{}, &problem);
        try std.testing.expectEqual(2, top.libraries.len);
        try std.testing.expectEqualStrings("Top", top.root().name);
        try std.testing.expectEqualStrings("Base", top.libraries[0].name);
        try std.testing.expectEqual(2, top.libraries[0].inputs.len);
        try std.testing.expectEqualSlices(u32, &.{0}, top.root().uses);

        try std.testing.expectError(error.Failed, load(a, std.testing.allocator, io, tmp.dir, .{ .folder = "far" }, &.{}, &problem));
        try std.testing.expectEqualStrings("Far uses Base, but there's no path to it", problem);
        const far = try load(a, std.testing.allocator, io, tmp.dir, .{ .folder = "far" }, &.{.{ .name = "Base", .from = .{ .folder = "base" } }}, &problem);
        try std.testing.expectEqual(2, far.libraries.len);

        try std.testing.expectError(error.Failed, load(a, std.testing.allocator, io, tmp.dir, .{ .folder = "loop" }, &.{}, &problem));
        try std.testing.expectEqualStrings("Loop uses itself, through what it uses", problem);

        // Given as a unit, or as a folder
        var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
        const base = try a.create(Unit);
        base.* = try check.check(a, &.{.{ .path = "base.skry", .source = "namespace Base;" }}, .{ .name = "Base" }, &diagnostics);
        const held: []const Given = &.{
            .{ .name = "Base", .from = .{ .unit = base } },
            .{ .name = "Far", .from = .{ .folder = "far" } },
            .{ .name = "Empty", .from = .{ .folder = "" }, .uses = &.{ "Base", "Far" } },
        };
        const plain = try load(a, std.testing.allocator, io, tmp.dir, .{ .given = "Far" }, held, &problem);
        try std.testing.expectEqualStrings("Far", plain.root().name);
        try std.testing.expectEqual(base, plain.libraries[0].unit.?);
        // What a folder uses can be given instead of its skry.json, and one can have no files
        const empty = try load(a, std.testing.allocator, io, tmp.dir, .{ .given = "Empty" }, held, &problem);
        try std.testing.expectEqual(3, empty.libraries.len);
        try std.testing.expectEqual(0, empty.root().inputs.len);
        try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, empty.root().uses);
        try std.testing.expectEqualStrings("Far", (try manifest(a, io, tmp.dir, "far", &problem)).name);
        // One checked already is its own root, to generate from
        const given = try load(a, std.testing.allocator, io, tmp.dir, .{ .given = "Base" }, held, &problem);
        try std.testing.expectEqual(base, given.root().unit.?);
        try std.testing.expectError(error.Failed, load(a, std.testing.allocator, io, tmp.dir, .{ .given = "Top" }, held, &problem));
        try std.testing.expectEqualStrings("Top wasn't given", problem);
    }
};

test {
    _ = tests;
}
