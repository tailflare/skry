//! The `skry` command. It only reads the arguments, `skry.run` does the work.

const std = @import("std");
const skry = @import("skry_lang");

fn usage() noreturn {
    std.debug.print(
        \\usage: skry json <out.json> [options] <folder>
        \\       skry skb <out folder> [options] <folder>
        \\       skry hash <out.txt> [options] <folder>
        \\       skry c <out.h> [--prefix p] [--linked[=a.dll,...]] [options] <folder>
        \\       skry zig <out.zig> [--linked[=a.dll,...]] [--type Name=module.Type]... [options] <folder>
        \\       skry zig <out.zig> --skry
        \\       skry zig reflect <out.zig> [--type Name=module.Type]...
        \\       skry cpp <out.hpp> [--linked[=a.dll,...]] [options] <folder>
        \\       skry cpp skry.hpp --skry
        \\       skry rust <out.rs> [--linked[=a.dll,...]] [options] <folder>
        \\       skry rust skry.rs --skry
        \\       skry cs <out.cs> [--linked[=a.dll,...]] [options] <folder>
        \\       skry cs Skry.cs --skry
        \\       skry slang <out.slang> [--reflection r.json]... [options] <folder>
        \\       skry compat <old.skb> <new.skb>
        \\options: -D name, --library Name=folder or Name=file.skb, --depfile out.d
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
        const eq = std.mem.findScalar(u8, given, '=') orelse usage();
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

/// `skry compat`: whether code built with `old` works with `new`. What each uses is beside it or in its `deps`.
fn compat(arena: std.mem.Allocator, io: std.Io, old_path: []const u8, args: anytype) !void {
    const new_path = args.next() orelse usage();
    if (args.next() != null) usage();
    const old = try readSkb(arena, io, old_path);
    const new = try readSkb(arena, io, new_path);
    const changes = try skry.compat.compare(arena, &old, &new);
    if (changes.none()) return std.debug.print("compatible, with nothing changed\n", .{});
    if (changes.breaks.len == 0) {
        std.debug.print("compatible, {s} adds:\n", .{new_path});
        for (changes.added) |x| std.debug.print("  {s}\n", .{x});
        return;
    }
    std.debug.print("not compatible:\n", .{});
    for (changes.breaks) |x| std.debug.print("  {s}\n", .{x});
    if ((try skry.compat.compare(arena, &new, &old)).breaks.len == 0) std.debug.print("{s} is the newer\n", .{old_path});
    std.process.exit(1);
}

fn readSkb(arena: std.mem.Allocator, io: std.Io, path: []const u8) !skry.Unit {
    const name = std.mem.cutSuffix(u8, std.fs.path.basename(path), ".skb") orelse usage();
    var problem: []const u8 = "";
    return skry.skb.readFolder(arena, io, std.Io.Dir.cwd(), std.fs.path.dirname(path) orelse ".", name, &problem) catch |err| {
        std.debug.print("{s}: {s}\n", .{ path, if (problem.len > 0) problem else @errorName(err) });
        std.process.exit(1);
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(arena);
    _ = args.skip();
    const what = args.next() orelse usage();
    const path = args.next() orelse usage();
    if (std.mem.eql(u8, what, "zig") and std.mem.eql(u8, path, "reflect")) return reflect(arena, init.io, &args);
    if (std.mem.eql(u8, what, "compat")) return compat(arena, init.io, path, &args);
    var as: skry.As = if (std.mem.eql(u8, what, "c")) .{ .c = .{} } else if (std.mem.eql(u8, what, "zig")) .{ .zig = .{} } else if (std.mem.eql(u8, what, "cpp")) .{ .cpp = .{} } else if (std.mem.eql(u8, what, "rust")) .{ .rust = .{} } else if (std.mem.eql(u8, what, "cs")) .{ .cs = .{} } else if (std.mem.eql(u8, what, "slang")) .{ .slang = .{} } else if (std.mem.eql(u8, what, "json")) .json else if (std.mem.eql(u8, what, "skb")) .skb else if (std.mem.eql(u8, what, "hash")) .hashes else usage();

    var folder: ?[]const u8 = null;
    var defines: std.ArrayList([]const u8) = .empty;
    var libraries: std.ArrayList(skry.library.Given) = .empty;
    var types: std.ArrayList(@typeInfo(@FieldType(@FieldType(skry.As, "zig"), "types")).pointer.child) = .empty;
    var depfile: ?[]const u8 = null;
    var reflections: std.ArrayList([]const u8) = .empty;
    while (args.next()) |arg| {
        if ((std.mem.eql(u8, arg, "--linked") or std.mem.startsWith(u8, arg, "--linked=")) and as != .json and as != .skb and as != .hashes and as != .slang) {
            var names: std.ArrayList([]const u8) = .empty;
            if (std.mem.cutPrefix(u8, arg, "--linked=")) |given| {
                var each = std.mem.tokenizeScalar(u8, given, ',');
                while (each.next()) |name| try names.append(arena, name);
                if (names.items.len == 0) usage();
            }
            switch (as) {
                .json, .skb, .hashes, .slang => unreachable,
                inline else => |*options| options.linked = if (names.items.len > 0) .{ .only = names.items } else .all,
            }
        } else if (as == .c and std.mem.eql(u8, arg, "--prefix")) {
            as.c.prefix = args.next() orelse usage();
        } else if (as == .zig and std.mem.eql(u8, arg, "--skry")) {
            as.zig.skry = true;
        } else if (as == .zig and std.mem.eql(u8, arg, "--type")) {
            const given = args.next() orelse usage();
            const eq = std.mem.findScalar(u8, given, '=') orelse usage();
            try types.append(arena, .{ .name = given[0..eq], .is = given[eq + 1 ..] });
            as.zig.types = types.items;
        } else if (as == .cpp and std.mem.eql(u8, arg, "--skry")) {
            as.cpp.skry = true;
        } else if (as == .rust and std.mem.eql(u8, arg, "--skry")) {
            as.rust.skry = true;
        } else if (as == .cs and std.mem.eql(u8, arg, "--skry")) {
            as.cs.skry = true;
        } else if (as == .slang and std.mem.eql(u8, arg, "--reflection")) {
            try reflections.append(arena, args.next() orelse usage());
        } else if (std.mem.eql(u8, arg, "-D")) {
            try defines.append(arena, args.next() orelse usage());
        } else if (std.mem.eql(u8, arg, "--depfile")) {
            depfile = args.next() orelse usage();
        } else if (std.mem.eql(u8, arg, "--library")) {
            const given = args.next() orelse usage();
            const eq = std.mem.findScalar(u8, given, '=') orelse usage();
            const at = given[eq + 1 ..];
            try libraries.append(arena, .{ .name = given[0..eq], .from = if (std.mem.endsWith(u8, at, ".skb")) .{ .skb = at } else .{ .folder = at } });
        } else if (folder == null) {
            folder = arg;
        } else usage();
    }
    const skry_only = (as == .zig and as.zig.skry) or (as == .cpp and as.cpp.skry) or (as == .rust and as.rust.skry) or (as == .cs and as.cs.skry);
    if (skry_only != (folder == null)) usage();

    var problems: std.ArrayList(skry.Problem) = .empty;
    skry.run(arena, init.io, .{
        .root = if (folder) |f| .{ .folder = f } else null,
        .libraries = libraries.items,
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
