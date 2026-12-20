//! Loads a library and the ones it uses, from its folder's `skry.json`.

const std = @import("std");
const check = @import("check/check.zig");

const Allocator = std.mem.Allocator;

/// A library from the tool, as a folder or as files.
pub const Given = struct {
    name: []const u8,
    dir: []const u8 = "",
    files: ?Files = null,

    pub const Files = struct {
        inputs: []const check.Input,

        /// The names of the libraries it uses.
        libraries: []const []const u8 = &.{},
    };
};

/// Every file to check, with used libraries first. `Input.library` indexes `names`.
pub const Loaded = struct {
    inputs: []const check.Input,
    libraries: []const []const u8,

    /// Each library's folder. Empty if it came as files.
    folders: []const []const u8,

    /// Every `skry.json` read, so a build can watch them.
    manifests: []const []const u8 = &.{},

    /// What the output should export its text as.
    embed: ?[]const u8 = null,
};

pub const Error = Allocator.Error || std.Io.Dir.ReadFileAllocError || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error || error{Failed};

/// What's in a `skry.json`.
pub const Manifest = struct {
    name: []const u8,
    version: ?[]const u8 = null,

    /// What the output should export its text as.
    embed: ?[]const u8 = null,
    libraries: std.json.ArrayHashMap(Dependency) = .{},
};

const Dependency = struct {
    path: ?[]const u8 = null,
    url: ?[]const u8 = null,
    hash: ?[]const u8 = null,
};

const Loader = struct {
    a: Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    given: []const Given,
    problem: *[]const u8,
    inputs: std.ArrayList(check.Input) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    folders: std.ArrayList([]const u8) = .empty,
    manifests: std.ArrayList([]const u8) = .empty,
    embed: ?[]const u8 = null,

    /// Folders by library name. Null while loading, to find cycles.
    seen: std.hash_map.String(?[]const u8) = .empty,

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
        try l.manifests.append(l.a, path);
        return std.json.parseFromSliceLeaky(Manifest, l.a, text, .{ .ignore_unknown_fields = true }) catch
            l.fail("{s} isn't a valid skry.json", .{path});
    }

    /// Loads what's in `folder`, after the libraries it uses.
    fn load(l: *Loader, folder: []const u8, library: ?u32) Error![]const u8 {
        const m = try l.manifest(folder);
        if (library == null) if (m.embed) |name| {
            if (!isName(name)) return l.fail("{s} can't be embedded as '{s}', which isn't a C name", .{ m.name, name });
            l.embed = name;
        };
        try l.seen.put(l.a, m.name, null);
        for (m.libraries.map.keys(), m.libraries.map.values()) |name, dep| {
            if (l.seen.get(name)) |at| {
                if (at == null) return l.fail("{s} and {s} use each other", .{ m.name, name });
                continue;
            }
            if (try l.give(m.name, name)) continue;
            const path = dep.path orelse return l.fail("{s} uses {s}, but there's no path to it", .{ m.name, name });
            try l.use(m.name, name, try std.fs.path.resolve(l.a, &.{ folder, path }));
        }
        try l.files(folder, library);
        return m.name;
    }

    /// Loads library `name` from `dir`, for `by`.
    fn use(l: *Loader, by: []const u8, name: []const u8, dir: []const u8) Error!void {
        const index: u32 = @intCast(l.names.items.len);
        try l.names.append(l.a, name);
        try l.folders.append(l.a, dir);
        const found = try l.load(dir, index);
        if (!std.mem.eql(u8, found, name)) return l.fail("{s} uses {s}, but {s} is {s}", .{ by, name, dir, found });
        try l.seen.put(l.a, name, dir);
    }

    /// Loads library `name` for `by`, if the tool gave it.
    fn give(l: *Loader, by: []const u8, name: []const u8) Error!bool {
        const g = for (l.given) |g| {
            if (std.mem.eql(u8, g.name, name)) break g;
        } else return false;
        const f = g.files orelse {
            try l.use(by, name, g.dir);
            return true;
        };
        try l.seen.put(l.a, name, null);
        for (f.libraries) |other| {
            if (l.seen.get(other)) |at| {
                if (at == null) return l.fail("{s} and {s} use each other", .{ name, other });
            } else if (!try l.give(name, other)) return l.fail("{s} uses {s}, but it wasn't given", .{ name, other });
        }
        const index: u32 = @intCast(l.names.items.len);
        try l.names.append(l.a, name);
        try l.folders.append(l.a, "");
        for (f.inputs) |in| try l.inputs.append(l.a, .{ .path = in.path, .source = in.source, .library = index });
        try l.seen.put(l.a, name, "");
        return true;
    }

    /// Every `.skry` under `folder`, sorted. Skips folders that are other libraries.
    fn files(l: *Loader, folder: []const u8, library: ?u32) Error!void {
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
                try l.files(path[0 .. path.len - 1], library);
                continue;
            }
            try l.inputs.append(l.a, .{ .path = path, .source = try l.dir.readFileAlloc(l.io, path, l.a, .limited(64 << 20)), .library = library });
        }
    }

    fn lessThan(_: void, x: []const u8, y: []const u8) bool {
        return std.mem.lessThan(u8, x, y);
    }
};

/// Loads the library in `folder` and what it uses. If it fails, `problem` says why.
pub fn load(a: Allocator, io: std.Io, dir: std.Io.Dir, folder: []const u8, given: []const Given, problem: *[]const u8) Error!Loaded {
    var l: Loader = .{ .a = a, .io = io, .dir = dir, .given = given, .problem = problem };
    _ = try l.load(folder, null);
    return .{ .inputs = l.inputs.items, .libraries = l.names.items, .folders = l.folders.items, .manifests = l.manifests.items, .embed = l.embed };
}

/// Like `load`, with every given library. No `folder` means no files of its own.
pub fn loadAll(a: Allocator, io: std.Io, dir: std.Io.Dir, folder: ?[]const u8, given: []const Given, problem: *[]const u8) Error!Loaded {
    var l: Loader = .{ .a = a, .io = io, .dir = dir, .given = given, .problem = problem };
    for (given) |g| if (!l.seen.contains(g.name)) {
        _ = try l.give(g.name, g.name);
    };
    if (folder) |f| _ = try l.load(f, null);
    return .{ .inputs = l.inputs.items, .libraries = l.names.items, .folders = l.folders.items, .manifests = l.manifests.items, .embed = l.embed };
}

fn isName(text: []const u8) bool {
    for (text, 0..) |ch, i| if (ch != '_' and !std.ascii.isAlphabetic(ch) and (i == 0 or !std.ascii.isDigit(ch))) return false;
    return text.len > 0;
}

/// A library's module name in every language, like `wraith_ui` for `Wraith.Ui`.
pub fn fileName(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const out = try std.ascii.allocLowerString(a, name);
    std.mem.replaceScalar(u8, out, '.', '_');
    return out;
}

/// Reads `folder`'s `skry.json`.
pub fn manifest(a: Allocator, io: std.Io, dir: std.Io.Dir, folder: []const u8, problem: *[]const u8) Error!Manifest {
    var l: Loader = .{ .a = a, .io = io, .dir = dir, .given = &.{}, .problem = problem };
    return l.manifest(folder);
}

test "a library's files follow those it uses, given or found by path, and what's wrong is said" {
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
        .{ "far/skry.json", "{ \"name\": \"Far\", \"libraries\": { \"Base\": { \"url\": \"https://example.com/base.tar.gz\", \"hash\": \"1220\" } } }" },
        .{ "far/far.skry", "namespace Far;" },
        .{ "loop/skry.json", "{ \"name\": \"Loop\", \"libraries\": { \"Loop\": { \"path\": \".\" } } }" },
    }) |f| {
        if (std.fs.path.dirname(f[0])) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
    var problem: []const u8 = "";
    const top = try load(a, io, tmp.dir, "top", &.{}, &problem);
    try std.testing.expectEqual(3, top.inputs.len);
    try std.testing.expectEqualStrings("Base", top.libraries[0]);
    try std.testing.expectEqual(0, top.inputs[0].library.?);
    try std.testing.expectEqual(0, top.inputs[1].library.?);
    try std.testing.expectEqual(null, top.inputs[2].library);

    try std.testing.expectError(error.Failed, load(a, io, tmp.dir, "far", &.{}, &problem));
    try std.testing.expectEqualStrings("Far uses Base, but there's no path to it", problem);
    const far = try load(a, io, tmp.dir, "far", &.{.{ .name = "Base", .dir = "base" }}, &problem);
    try std.testing.expectEqual(3, far.inputs.len);

    try std.testing.expectError(error.Failed, load(a, io, tmp.dir, "loop", &.{}, &problem));
    try std.testing.expectEqualStrings("Loop and Loop use each other", problem);

    // Given as files, and loaded even if nothing uses it
    const held: []const Given = &.{ .{ .name = "Held", .files = .{ .inputs = &.{.{ .path = "held.skry", .source = "namespace Held;" }}, .libraries = &.{"Base"} } }, .{ .name = "Base", .dir = "base" } };
    const all = try loadAll(a, io, tmp.dir, "far", held, &problem);
    try std.testing.expectEqual(4, all.inputs.len);
    try std.testing.expectEqualStrings("Base", all.libraries[0]);
    try std.testing.expectEqualStrings("base", all.folders[0]);
    try std.testing.expectEqualStrings("", all.folders[1]);
    try std.testing.expectEqualStrings("held.skry", all.inputs[2].path);
    try std.testing.expectEqual(1, all.inputs[2].library.?);
    try std.testing.expectEqual(null, all.inputs[3].library);
    try std.testing.expectEqual(3, (try loadAll(a, io, tmp.dir, null, held, &problem)).inputs.len);
    try std.testing.expectEqualStrings("Far", (try manifest(a, io, tmp.dir, "far", &problem)).name);
    try std.testing.expectError(error.Failed, loadAll(a, io, tmp.dir, null, held[0..1], &problem));
    try std.testing.expectEqualStrings("Held uses Base, but it wasn't given", problem);
}
