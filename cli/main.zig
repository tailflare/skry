//! The `skry` command. It only reads the arguments, `skry.run` does the work.

const std = @import("std");
const skry = @import("skry_lang");

fn usage() noreturn {
    std.debug.print(
        \\usage: skry json <out.json> [--no-libraries] [options] <folder | files.skry...>
        \\       skry hash <out.txt> [options] <folder | files.skry...>
        \\       skry c <out.h> [--prefix p] [--linked[=a.dll,...]] [options] <folder | files.skry...>
        \\       skry zig <out.zig> [--linked[=a.dll,...]] [--type Name=module.Type]... [options] <folder | files.skry...>
        \\       skry zig <out.zig> --skry
        \\       skry zig reflect <out.zig> [--type Name=module.Type]...
        \\       skry cpp <out.hpp> [--linked[=a.dll,...]] [options] <folder | files.skry...>
        \\       skry cpp skry.hpp --skry
        \\       skry rust <out.rs> [--linked[=a.dll,...]] [options] <folder | files.skry...>
        \\       skry rust skry.rs --skry
        \\       skry cs <out.cs> [--linked[=a.dll,...]] [options] <folder | files.skry...>
        \\       skry cs Skry.cs --skry
        \\       skry slang <out.slang> [--reflection r.json]... [options] <folder | files.skry...>
        \\options: -D name, --library Name=folder, --imported file.skry, --depfile out.d
        \\
    , .{});
    std.process.exit(2);
}

/// `skry zig reflect`: writes the program that gives a program's own types as Skry.
fn reflect(arena: std.mem.Allocator, io: std.Io, args: anytype) !void {
    const path = args.next() orelse usage();
    var types: std.ArrayList(skry.zig.Options.Given) = .empty;
    while (args.next()) |arg| {
        if (!std.mem.eql(u8, arg, "--type")) usage();
        const given = args.next() orelse usage();
        const eq = std.mem.indexOfScalar(u8, given, '=') orelse usage();
        try types.append(arena, .{ .name = given[0..eq], .is = given[eq + 1 ..] });
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var note: []const u8 = "";
    skry.reflect.write(&out.writer, types.items, &note) catch |err| switch (err) {
        error.Unsupported => {
            std.debug.print("{s}\n", .{note});
            std.process.exit(1);
        },
        else => |e| return e,
    };
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.skip();
    const what = args.next() orelse usage();
    const path = args.next() orelse usage();
    if (std.mem.eql(u8, what, "zig") and std.mem.eql(u8, path, "reflect")) return reflect(arena, init.io, &args);
    var as: skry.As = if (std.mem.eql(u8, what, "c")) .{ .c = .{} } else if (std.mem.eql(u8, what, "zig")) .{ .zig = .{} } else if (std.mem.eql(u8, what, "cpp")) .{ .cpp = .{} } else if (std.mem.eql(u8, what, "rust")) .{ .rust = .{} } else if (std.mem.eql(u8, what, "cs")) .{ .cs = .{} } else if (std.mem.eql(u8, what, "slang")) .{ .slang = .{} } else if (std.mem.eql(u8, what, "json")) .{ .json = .{} } else if (std.mem.eql(u8, what, "hash")) .hashes else usage();

    var inputs: std.ArrayList([]const u8) = .empty;
    var defines: std.ArrayList([]const u8) = .empty;
    var libraries: std.ArrayList(skry.library.Given) = .empty;
    var types: std.ArrayList(@typeInfo(@FieldType(@FieldType(skry.As, "zig"), "types")).pointer.child) = .empty;
    var depfile: ?[]const u8 = null;
    var imported: std.ArrayList([]const u8) = .empty;
    var reflections: std.ArrayList([]const u8) = .empty;
    while (args.next()) |arg| {
        if ((std.mem.eql(u8, arg, "--linked") or std.mem.startsWith(u8, arg, "--linked=")) and as != .json and as != .hashes and as != .slang) {
            var names: std.ArrayList([]const u8) = .empty;
            if (std.mem.cutPrefix(u8, arg, "--linked=")) |given| {
                var each = std.mem.tokenizeScalar(u8, given, ',');
                while (each.next()) |name| try names.append(arena, name);
                if (names.items.len == 0) usage();
            }
            switch (as) {
                .json, .hashes, .slang => unreachable,
                inline else => |*options| options.linked = if (names.items.len > 0) .{ .only = names.items } else .all,
            }
        } else if (as == .c and std.mem.eql(u8, arg, "--prefix")) {
            as.c.prefix = args.next() orelse usage();
        } else if (as == .zig and std.mem.eql(u8, arg, "--skry")) {
            as.zig.skry = true;
        } else if (as == .zig and std.mem.eql(u8, arg, "--type")) {
            const given = args.next() orelse usage();
            const eq = std.mem.indexOfScalar(u8, given, '=') orelse usage();
            try types.append(arena, .{ .name = given[0..eq], .is = given[eq + 1 ..] });
            as.zig.types = types.items;
        } else if (as == .cpp and std.mem.eql(u8, arg, "--skry")) {
            as.cpp.skry = true;
        } else if (as == .rust and std.mem.eql(u8, arg, "--skry")) {
            as.rust.skry = true;
        } else if (as == .cs and std.mem.eql(u8, arg, "--skry")) {
            as.cs.skry = true;
        } else if (as == .json and std.mem.eql(u8, arg, "--no-libraries")) {
            as.json.libraries = false;
        } else if (as == .slang and std.mem.eql(u8, arg, "--reflection")) {
            try reflections.append(arena, args.next() orelse usage());
        } else if (std.mem.eql(u8, arg, "-D")) {
            try defines.append(arena, args.next() orelse usage());
        } else if (std.mem.eql(u8, arg, "--imported")) {
            try imported.append(arena, args.next() orelse usage());
        } else if (std.mem.eql(u8, arg, "--depfile")) {
            depfile = args.next() orelse usage();
        } else if (std.mem.eql(u8, arg, "--library")) {
            const given = args.next() orelse usage();
            const eq = std.mem.indexOfScalar(u8, given, '=') orelse usage();
            try libraries.append(arena, .{ .name = given[0..eq], .dir = given[eq + 1 ..] });
        } else try inputs.append(arena, arg);
    }
    const skry_only = (as == .zig and as.zig.skry) or (as == .cpp and as.cpp.skry) or (as == .rust and as.rust.skry) or (as == .cs and as.cs.skry);
    if (skry_only != (inputs.items.len == 0)) usage();
    // A single input that isn't a `.skry` file is a library's folder
    const folder = inputs.items.len == 1 and !std.mem.endsWith(u8, inputs.items[0], ".skry");

    var problems: std.ArrayList(skry.Problem) = .empty;
    skry.run(arena, init.io, .{
        .files = if (folder) &.{} else inputs.items,
        .library = if (folder) inputs.items[0] else null,
        .libraries = libraries.items,
        .imported = imported.items,
        .defines = defines.items,
        .depfile = depfile,
        .outputs = &.{.{ .path = path, .as = as }},
        .reflections = reflections.items,
    }, &problems) catch |err| switch (err) {
        error.Failed => {
            for (problems.items) |p| if (p.path) |file|
                std.debug.print("{s}:{d}:{d}: {s}\n", .{ file, p.line, p.column, p.message })
            else
                std.debug.print("{s}\n", .{p.message});
            std.process.exit(1);
        },
        else => |e| return e,
    };
}
