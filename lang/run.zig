//! What the `skry` command does, for other tools to use: checks files and writes outputs.

const std = @import("std");
const Unit = @import("Unit.zig");
const check = @import("check/check.zig");
const lex = @import("syntax/lex.zig");
const json = @import("json.zig");
const skb = @import("skb.zig");
const c = @import("gen/c.zig");
const zig = @import("gen/zig.zig");
const cpp = @import("gen/cpp.zig");
const rust = @import("gen/rust.zig");
const cs = @import("gen/cs.zig");
const slang = @import("gen/slang.zig");
const library = @import("library.zig");
const inherited = @import("inherit.zig").inherited;

const Allocator = std.mem.Allocator;

/// What to make, and from which files.
pub const Run = struct {
    /// The library to load, with everything it uses. Null for outputs of Skry's own types alone.
    root: ?library.Root = null,

    /// The libraries the tool gives, by name, for those a `skry.json` lists without a path.
    libraries: []const library.Given = &.{},

    /// The `define`s to check with.
    defines: []const []const u8 = &.{},

    outputs: []const Output = &.{},

    /// `slangc -reflection-json` files to check against the unit.
    reflections: []const []const u8 = &.{},

    /// Where to write a Makefile of the files read, for builds.
    depfile: ?[]const u8 = null,

    /// The folder paths are relative to. Null is the current one.
    dir: ?std.Io.Dir = null,
};

pub const Output = struct { path: []const u8, as: As };

/// What to write.
pub const As = union(enum) {
    json,

    /// A folder with the library's `.skb`, and in `deps` the `.skb` of each library it uses.
    skb,

    /// Every declaration's and trait function's hash and name, one per line.
    hashes,

    c: c.Options,
    zig: zig.Options,
    cpp: cpp.Options,
    rust: rust.Options,
    cs: cs.Options,
    slang: slang.Options,
};

/// A problem, and where it is if it's in a file.
pub const Problem = struct {
    path: ?[]const u8 = null,
    line: u32 = 0,
    column: u32 = 0,
    message: []const u8,
};

pub const Error = Allocator.Error || std.Io.Writer.Error || std.Io.Dir.WriteFileError || std.Io.Dir.CreateFileAtomicError || std.Io.File.Atomic.ReplaceError || std.Io.Dir.CreateDirPathError || library.Error;

/// Reads the files, checks them and writes each output. If it fails, `problems` says why.
pub fn run(a: Allocator, io: std.Io, r: Run, problems: *std.ArrayList(Problem)) Error!void {
    const dir = r.dir orelse std.Io.Dir.cwd();
    const loaded = try load(a, io, r, problems);
    if (r.depfile) |path| {
        var out: std.Io.Writer.Allocating = .init(a);
        const target = if (r.outputs.len == 0) "skry" else if (r.outputs[0].as == .skb) try skbPath(a, r.outputs[0].path, loaded.root().name) else r.outputs[0].path;
        try out.writer.print("{s}:", .{target});
        for (loaded.libraries) |l| for (l.inputs) |in| try depPath(&out.writer, in.path);
        for (loaded.read) |m| try depPath(&out.writer, m);
        try out.writer.writeByte('\n');
        try dir.writeFile(io, .{ .sub_path = path, .data = out.written() });
    }
    const all = try units(a, loaded, r.defines, problems);
    const unit = all[all.len - 1];
    for (r.outputs) |o| switch (o.as) {
        .json, .skb, .hashes => {},
        else => {
            try generable(a, unit, problems);
            break;
        },
    };
    for (r.outputs) |o| {
        if (o.as == .skb) {
            try skbFolder(a, io, r, loaded, all, o.path, problems);
            continue;
        }
        try writeTo(a, io, dir, o.path, unit, o.as, problems);
    }
    for (r.reflections) |path| {
        var note: []const u8 = "none of the unit's buffers are in it";
        const found = slang.check(a, unit, try dir.readFileAlloc(io, path, a, .limited(64 << 20)), &note) catch |err| switch (err) {
            error.Unsupported => 0,
            else => |e| return e,
        };
        if (found > 0) continue;
        try problems.append(a, .{ .message = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, note }) });
        return error.Failed;
    }
}

/// Like `run`, but gives the text of `as` instead of writing it.
pub fn text(a: Allocator, io: std.Io, r: Run, as: As, problems: *std.ArrayList(Problem)) Error![]const u8 {
    const all = try units(a, try load(a, io, r, problems), r.defines, problems);
    const unit = all[all.len - 1];
    if (as != .json and as != .skb and as != .hashes) try generable(a, unit, problems);
    return made(a, unit, as, problems);
}

/// Each library's unit, the root's last. With no root, Skry's types alone.
pub fn units(a: Allocator, loaded: library.Loaded, defines: []const []const u8, problems: *std.ArrayList(Problem)) Error![]const *const Unit {
    if (loaded.libraries.len == 0) {
        const alone = try a.create(Unit);
        alone.* = try unitOf(a, &.{}, .{ .defines = defines }, problems);
        return a.dupe(*const Unit, &.{alone});
    }
    const done = try a.alloc(?*const Unit, loaded.libraries.len);
    @memset(done, null);
    const out = try a.alloc(*const Unit, loaded.libraries.len);
    for (out, 0..) |*u, i| u.* = try unitAt(a, loaded, done, i, defines, problems);
    return out;
}

/// Library `i`'s unit, after those it uses. One checked already can come before them.
fn unitAt(a: Allocator, loaded: library.Loaded, done: []?*const Unit, i: usize, defines: []const []const u8, problems: *std.ArrayList(Problem)) Error!*const Unit {
    if (done[i]) |u| return u;
    const l = loaded.libraries[i];
    const given = l.unit orelse {
        const used = try a.alloc(check.Library, l.uses.len);
        for (l.uses, used) |x, *to| to.* = .{ .name = loaded.libraries[x].name, .unit = try unitAt(a, loaded, done, x, defines, problems) };
        const u = try a.create(Unit);
        u.* = try unitOf(a, l.inputs, .{ .defines = defines, .libraries = used, .name = l.name }, problems);
        done[i] = u;
        return u;
    };
    // Where something it uses isn't here, it stays as it is
    done[i] = given;
    var used: std.ArrayList(check.Library) = .empty;
    for (given.libraries) |n| {
        if (std.mem.eql(u8, n.name, Unit.skry_library)) continue;
        const at = for (loaded.libraries, 0..) |x, xi| {
            if (std.mem.eql(u8, x.name, n.name)) break xi;
        } else return given;
        try used.append(a, .{ .name = n.name, .unit = try unitAt(a, loaded, done, at, defines, problems) });
    }
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    done[i] = try check.rebuilt(a, l.name, given, used.items, &diagnostics) orelse {
        for (diagnostics.items) |d| try problems.append(a, .{ .message = if (d.file == check.no_file) d.message else try std.fmt.allocPrint(a, "{s}: {s}", .{ l.name, d.message }) });
        return error.Failed;
    };
    return done[i].?;
}

/// Writes an output as it's made, replacing the file once it's whole.
fn writeTo(a: Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8, unit: *const Unit, as: As, problems: *std.ArrayList(Problem)) Error!void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    var buffer: [64 << 10]u8 = undefined;
    var w = file.file.writer(io, &buffer);
    write(a, unit, as, &w.interface, problems) catch |err| return if (err == error.WriteFailed) w.err.? else err;
    w.interface.flush() catch return w.err.?;
    try file.replace(io);
}

fn made(a: Allocator, unit: *const Unit, as: As, problems: *std.ArrayList(Problem)) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try write(a, unit, as, &out.writer, problems);
    return out.written();
}

/// Writes `<folder>/<name>.skb`, and in `deps` those of what it uses.
fn skbFolder(a: Allocator, io: std.Io, r: Run, loaded: library.Loaded, all: []const *const Unit, folder: []const u8, problems: *std.ArrayList(Problem)) Error!void {
    const dir = r.dir orelse std.Io.Dir.cwd();
    if (r.root == null) {
        try problems.append(a, .{ .message = "a .skb is a library's, and there's none" });
        return error.Failed;
    }
    const deps = try std.fs.path.join(a, &.{ folder, "deps" });
    try dir.createDirPath(io, deps);
    for (loaded.libraries, all, 0..) |l, u, i| {
        const data = if (l.skb.len > 0 and u == l.unit.?) l.skb else data: {
            const folders = try a.alloc([]const u8, u.libraries.len);
            for (u.libraries, folders) |used, *f| f.* = for (loaded.libraries) |x| {
                if (std.mem.eql(u8, x.name, used.name)) break x.folder;
            } else "";
            break :data try made(a, &try fromFolders(a, u, l.folder, folders), .skb, problems);
        };
        const to = if (i == all.len - 1) folder else deps;
        try dir.writeFile(io, .{ .sub_path = try skbPath(a, to, l.name), .data = data });
    }
}

/// `u` with paths from each library's folder, so a `.skb` is the same anywhere.
fn fromFolders(a: Allocator, u: *const Unit, own: []const u8, folders: []const []const u8) Allocator.Error!Unit {
    var out = u.*;
    const files = try a.dupe(Unit.File, u.files);
    for (files) |*f| {
        const folder = if (f.library) |l| folders[l] else own;
        const rest = std.mem.cutPrefix(u8, f.path, folder) orelse continue;
        if (folder.len > 0 and rest.len > 1 and std.fs.path.isSep(rest[0])) f.path = rest[1..];
    }
    out.files = files;
    return out;
}

fn skbPath(a: Allocator, folder: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ folder, try std.fmt.allocPrint(a, "{s}.skb", .{name}) });
}

/// Finds `r`'s library and what it uses.
fn load(a: Allocator, io: std.Io, r: Run, problems: *std.ArrayList(Problem)) Error!library.Loaded {
    const root = r.root orelse return .{ .libraries = &.{} };
    var problem: []const u8 = "";
    return library.load(a, a, io, r.dir orelse std.Io.Dir.cwd(), root, r.libraries, &problem) catch |err| switch (err) {
        error.Failed => {
            try problems.append(a, .{ .message = problem });
            return error.Failed;
        },
        else => |e| return e,
    };
}

/// Reports anything a language's output can't have.
fn generable(a: Allocator, unit: *const Unit, problems: *std.ArrayList(Problem)) Error!void {
    const before = problems.items.len;
    for (unit.namespaces) |n| for (n.code) |x| try problems.append(a, try problemAt(a, unit, x.source, "this {s} code can't run in generated files", .{x.language}));
    var names: std.hash_map.String(Unit.Source) = .empty;
    for (unit.decls) |d| {
        switch (d.kind) {
            .function => |f| if (f.code) |x| try problems.append(a, try problemAt(a, unit, d.source, "{s}'s {s} code can't run in generated files", .{ d.name, x.language })),
            .static => |s| if (s.found == .made) try problems.append(a, try problemAt(a, unit, d.source, "{s} has no type, so it can't be generated", .{d.name})),
            else => {},
        }
        // An instance is reported through its generic
        if (d.instance != null or d.kind == .attribute) continue;
        const got = try names.getOrPut(a, d.name);
        if (got.found_existing) {
            try problems.append(a, try problemAt(a, unit, d.source, "{s} is in {s} too, and names can only be used once", .{ d.name, unit.files[got.value_ptr.file].path }));
        } else got.value_ptr.* = d.source;
    }
    if (problems.items.len > before) return error.Failed;
}

fn problemAt(a: Allocator, unit: *const Unit, source: Unit.Source, comptime fmt: []const u8, args: anytype) Allocator.Error!Problem {
    const file = unit.files[source.file];
    const at = lex.location(file.source, source.at);
    return .{ .path = file.path, .line = at.line, .column = at.column, .message = try std.fmt.allocPrint(a, fmt, args) };
}

/// A path for a depfile, with its spaces escaped.
fn depPath(w: *std.Io.Writer, path: []const u8) std.Io.Writer.Error!void {
    try w.writeAll(" \\\n  ");
    for (path) |ch| {
        if (ch == ' ') try w.writeByte('\\');
        try w.writeByte(ch);
    }
}

/// Checks `inputs` as a unit, for sources that aren't on disk.
pub fn unitOf(a: Allocator, inputs: []const check.Input, options: check.Options, problems: *std.ArrayList(Problem)) Error!Unit {
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    return check.check(a, inputs, options, &diagnostics) catch |err| switch (err) {
        error.CheckFailed => {
            for (diagnostics.items) |d| {
                if (d.file == check.no_file) {
                    try problems.append(a, .{ .message = d.message });
                    continue;
                }
                if (d.file >= inputs.len) {
                    try problems.append(a, .{ .message = d.message });
                    continue;
                }
                const file = inputs[d.file];
                const at = lex.location(file.source, d.at);
                try problems.append(a, .{ .path = file.path, .line = at.line, .column = at.column, .message = d.message });
            }
            return error.Failed;
        },
        else => |e| return e,
    };
}

/// Writes one output of `unit` to `w`.
pub fn write(a: Allocator, unit: *const Unit, as: As, w: *std.Io.Writer, problems: *std.ArrayList(Problem)) Error!void {
    switch (as) {
        .json => {
            try json.write(unit.*, w);
            try w.writeByte('\n');
        },
        .skb => {
            try skb.write(a, unit.*, w);
        },
        .hashes => for (unit.decls, 0..) |d, i| {
            if (unit.isSkry(@fromBackingInt(@intCast(i)))) continue;
            try w.print("{x:0>16} {s}\n", .{ d.hash, d.name });
            if (d.kind == .trait) for (d.kind.trait.functions) |m| try w.print("{x:0>16} {s}.{s}\n", .{ m.hash, d.name, m.name });
        },
        inline .c, .zig, .cpp, .rust, .cs, .slang => |options, gen| {
            var note: []const u8 = "";
            @field(@This(), @tagName(gen)).write(a, try inherited(a, unit), options, w, &note) catch |err| switch (err) {
                error.Unsupported => {
                    try problems.append(a, .{ .message = note });
                    return error.Failed;
                },
                else => |e| return e,
            };
        },
    }
}

const tests = struct {
    test "code's wrong where nothing runs it, and so are two of a name" {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const files = [_]check.Input{
            .{ .path = "a.skry", .source = "namespace A;\ncode js { }\nfn f() void lua { }\nstatic s: i32 = 1;\nprivate struct S { x: u8 }" },
            .{ .path = "b.skry", .source = "namespace A;\nprivate struct S { x: u8 }" },
        };
        var problems: std.ArrayList(Problem) = .empty;
        const unit = try unitOf(a, &files, .{}, &problems);
        try std.testing.expectError(error.Failed, generable(a, &unit, &problems));
        const wants = [_][]const u8{ "this js code can't run", "A.f's lua code can't run", "A.s has no type", "A.S is in a.skry too" };
        try std.testing.expectEqual(wants.len, problems.items.len);
        for (wants, problems.items) |want, p| try std.testing.expectStringStartsWith(p.message, want);
        try std.testing.expectEqual(2, problems.items[0].line);

        problems.clearRetainingCapacity();
        const plain = try unitOf(a, files[1..], .{}, &problems);
        try generable(a, &plain, &problems);
    }

    test "a library built with an older one is written as it'd be with the newer beside it" {
        const io = std.testing.io;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        for ([_][2][]const u8{
            .{ "old/base.skry", "namespace B;\nstruct Options { a: u32 }" },
            .{ "new/base.skry", "namespace B;\nstruct Options { a: u32, b: u32 = 1 }" },
            .{ "broken/base.skry", "namespace B;\nstruct Options { a: u64 }" },
            .{ "p/p.skry", "namespace P;\nstruct Holds { o: B.Options }" },
            .{ "t/t.skry", "namespace T;\nstruct S { h: P.Holds }" },
        }) |f| {
            try tmp.dir.createDirPath(io, std.fs.path.dirname(f[0]).?);
            try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        }
        var problems: std.ArrayList(Problem) = .empty;
        errdefer for (problems.items) |p| std.debug.print("{s}\n", .{p.message});
        try run(a, io, .{
            .root = .{ .given = "P" },
            .libraries = &.{ .{ .name = "B", .from = .{ .folder = "old" }, .uses = &.{} }, .{ .name = "P", .from = .{ .folder = "p" }, .uses = &.{"B"} } },
            .outputs = &.{.{ .path = "built", .as = .skb }},
            .dir = tmp.dir,
        }, &problems);

        const p: library.Given = .{ .name = "P", .from = .{ .skb = "built/P.skb" } };
        // It comes before what it uses, or after
        for ([_][2][]const u8{ .{ "P", "B" }, .{ "B", "P" } }) |uses| {
            try run(a, io, .{
                .root = .{ .given = "T" },
                .libraries = &.{ p, .{ .name = "B", .from = .{ .folder = "new" }, .uses = &.{} }, .{ .name = "T", .from = .{ .folder = "t" }, .uses = &uses } },
                .outputs = &.{.{ .path = "out", .as = .skb }},
                .dir = tmp.dir,
            }, &problems);
            var why: []const u8 = "";
            errdefer std.debug.print("{s}\n", .{why});
            const t = try skb.readFolder(a, std.testing.allocator, io, tmp.dir, "out", "T", &why);
            const its = try skb.readFolder(a, std.testing.allocator, io, tmp.dir, "out/deps", "P", &why);
            try std.testing.expectEqual(t.decl(t.find("P.Holds").?).hash, its.decl(its.find("P.Holds").?).hash);
            // And so is its generated code
            const hashes = try text(a, io, .{ .root = .{ .given = "P" }, .libraries = &.{ p, .{ .name = "B", .from = .{ .folder = "new" }, .uses = &.{} } }, .dir = tmp.dir }, .hashes, &problems);
            try std.testing.expect(std.mem.find(u8, hashes, try std.fmt.allocPrint(a, "{x:0>16} P.Holds\n", .{t.decl(t.find("P.Holds").?).hash})) != null);
        }

        // One that breaks it still says so
        var wrong: std.ArrayList(Problem) = .empty;
        try std.testing.expectError(error.Failed, run(a, io, .{
            .root = .{ .given = "T" },
            .libraries = &.{ p, .{ .name = "B", .from = .{ .folder = "broken" }, .uses = &.{} }, .{ .name = "T", .from = .{ .folder = "t" }, .uses = &.{ "P", "B" } } },
            .outputs = &.{.{ .path = "out", .as = .skb }},
            .dir = tmp.dir,
        }, &wrong));
        try std.testing.expectEqualStrings("P was built with another B: `B.Options.a` is another type", wrong.items[0].message);
    }
};

test {
    _ = tests;
}
