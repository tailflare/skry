//! What the `skry` command does, for other tools to use: checks files and writes outputs.

const std = @import("std");
const Unit = @import("Unit.zig");
const check = @import("check/check.zig");
const lex = @import("syntax/lex.zig");
const json = @import("json.zig");
const c = @import("gen/c.zig");
const zig = @import("gen/zig.zig");
const cpp = @import("gen/cpp.zig");
const rust = @import("gen/rust.zig");
const cs = @import("gen/cs.zig");
const slang = @import("gen/slang.zig");
const library = @import("library.zig");

const Allocator = std.mem.Allocator;

/// What to make, and from which files.
pub const Run = struct {
    /// The unit's own files. Leave empty if `library` is set.
    files: []const []const u8 = &.{},

    /// A library's folder, to load with everything it uses.
    library: ?[]const u8 = null,

    /// Files of the unit's own that give what its extern declarations are, like `skry zig reflect`'s.
    imported: []const []const u8 = &.{},

    /// Where to find libraries, by name. Wins over the paths in `skry.json`.
    libraries: []const library.Given = &.{},

    /// Use all of `libraries`, whatever `skry.json` lists.
    uses_all: bool = false,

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
    json: json.Options,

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

pub const Error = Allocator.Error || std.Io.Writer.Error || std.Io.Dir.WriteFileError || library.Error;

/// Reads the files, checks them and writes each output. If it fails, `problems` says why.
pub fn run(a: Allocator, io: std.Io, r: Run, problems: *std.ArrayList(Problem)) Error!void {
    const dir = r.dir orelse std.Io.Dir.cwd();
    const loaded = try load(a, io, r, problems);
    if (r.depfile) |path| {
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.print("{s}:", .{if (r.outputs.len > 0) r.outputs[0].path else "skry"});
        for (loaded.inputs) |in| try depPath(&out.writer, in.path);
        for (loaded.manifests) |m| try depPath(&out.writer, m);
        try out.writer.writeByte('\n');
        try dir.writeFile(io, .{ .sub_path = path, .data = out.written() });
    }
    const unit = try unitOf(a, loaded.inputs, .{ .defines = r.defines, .libraries = loaded.libraries }, problems);
    for (r.outputs) |o| switch (o.as) {
        .json, .hashes => {},
        else => {
            try generable(a, &unit, problems);
            break;
        },
    };
    for (r.outputs) |o| {
        const data = try made(a, &unit, o.as, loaded.embed, problems);
        try dir.writeFile(io, .{ .sub_path = o.path, .data = data });
    }
    for (r.reflections) |path| {
        var note: []const u8 = "none of the unit's buffers are in it";
        const found = slang.check(a, &unit, try dir.readFileAlloc(io, path, a, .limited(64 << 20)), &note) catch |err| switch (err) {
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
    const loaded = try load(a, io, r, problems);
    const unit = try unitOf(a, loaded.inputs, .{ .defines = r.defines, .libraries = loaded.libraries }, problems);
    if (as != .json and as != .hashes) try generable(a, &unit, problems);
    return made(a, &unit, as, loaded.embed, problems);
}

/// Makes the text of `as`. `embed` is what the library's `skry.json` says.
fn made(a: Allocator, unit: *const Unit, as: As, embed: ?[]const u8, problems: *std.ArrayList(Problem)) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var with = as;
    switch (with) {
        .json, .hashes, .slang => {},
        inline else => |*options| if (options.embed == null) {
            options.embed = embed;
        },
    }
    try write(a, unit, with, &out.writer, problems);
    return out.written();
}

/// Loads `r`'s files, with what's imported.
fn load(a: Allocator, io: std.Io, r: Run, problems: *std.ArrayList(Problem)) Error!library.Loaded {
    var loaded = try loadUnit(a, io, r, problems);
    if (r.imported.len == 0) return loaded;
    const dir = r.dir orelse std.Io.Dir.cwd();
    const inputs = try a.alloc(check.Input, loaded.inputs.len + r.imported.len);
    @memcpy(inputs[0..loaded.inputs.len], loaded.inputs);
    for (r.imported, inputs[loaded.inputs.len..]) |path, *in| in.* = .{ .path = path, .source = try dir.readFileAlloc(io, path, a, .limited(64 << 20)), .imported = true };
    loaded.inputs = inputs;
    return loaded;
}

fn loadUnit(a: Allocator, io: std.Io, r: Run, problems: *std.ArrayList(Problem)) Error!library.Loaded {
    const dir = r.dir orelse std.Io.Dir.cwd();
    if (r.library) |folder| {
        var problem: []const u8 = "";
        return (if (r.uses_all) library.loadAll(a, io, dir, folder, r.libraries, &problem) else library.load(a, io, dir, folder, r.libraries, &problem)) catch |err| switch (err) {
            error.Failed => {
                try problems.append(a, .{ .message = problem });
                return error.Failed;
            },
            else => |e| return e,
        };
    }
    const inputs = try a.alloc(check.Input, r.files.len);
    for (r.files, inputs) |path, *in| in.* = .{ .path = path, .source = try dir.readFileAlloc(io, path, a, .limited(64 << 20)) };
    return .{ .inputs = inputs, .libraries = &.{}, .folders = &.{} };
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
                const file = if (d.file < inputs.len) inputs[d.file] else options.prelude;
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
        .json => |options| {
            try json.write(unit.*, w, options);
            try w.writeByte('\n');
        },
        .hashes => for (unit.decls, 0..) |d, i| {
            if (unit.isSkry(@fromBackingInt(@intCast(i)))) continue;
            try w.print("{x:0>16} {s}\n", .{ d.hash, d.name });
            if (d.kind == .trait) for (d.kind.trait.functions) |m| try w.print("{x:0>16} {s}.{s}\n", .{ m.hash, d.name, m.name });
        },
        inline .c, .zig, .cpp, .rust, .cs, .slang => |options, gen| {
            var note: []const u8 = "";
            @field(@This(), @tagName(gen)).write(a, unit, options, w, &note) catch |err| switch (err) {
                error.Unsupported => {
                    try problems.append(a, .{ .message = note });
                    return error.Failed;
                },
                else => |e| return e,
            };
        },
    }
}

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
