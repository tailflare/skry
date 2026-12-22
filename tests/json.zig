//! Every test unit written as JSON and read back gives the same JSON, C header and Zig file.

const std = @import("std");
const skry = @import("skry_lang");

const Case = struct { files: []const []const u8, options: skry.c.Options = .{}, defines: []const []const u8 = &.{} };

const cases = [_]Case{
    .{ .files = &.{"tests/units/types/types.skry"} },
    .{ .files = &.{"tests/units/shaders/shaders.skry"} },
    .{ .files = &.{"tests/units/types/types.skry"}, .options = .{ .prefix = "ex_" } },
    .{ .files = &.{"tests/units/calls/calls.skry"} },
    .{ .files = &.{"tests/units/calls/calls.skry"}, .options = .{ .linked = .all } },
    .{ .files = &.{"tests/units/missing/missing.skry"} },
    .{ .files = &.{"tests/units/located/located.skry"} },
    .{ .files = &.{"tests/units/objects/objects.skry"} },
    .{ .files = &.{"tests/units/targets/targets.skry"} },
    .{ .files = &.{"tests/units/stack/stack.skry"}, .options = .{ .linked = .all } },
    .{ .files = &.{"tests/units/clash/clash.skry"} },
    .{ .files = &.{"tests/units/code/code.skry"} },
};

test "a unit through JSON and back writes the same JSON and C" {
    const io = std.testing.io;
    for (cases) |case| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var inputs: std.ArrayList(skry.CheckInput) = .empty;
        for (case.files) |path| try inputs.append(a, .{
            .path = path,
            .source = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20)),
        });
        var problems: std.ArrayList(skry.Problem) = .empty;
        const unit = try skry.unitOf(a, inputs.items, .{ .defines = case.defines }, &problems);

        const json = try textOf(a, unit, .json);
        const back = try skry.json.read(a, json, null);
        try std.testing.expectEqualStrings(json, try textOf(a, back, .json));
        const as: skry.As = .{ .c = case.options };
        try std.testing.expectEqualStrings(try textOf(a, unit, as), try textOf(a, back, as));
        // Only units the Zig generator can write
        const zig = textOf(a, unit, .{ .zig = .{} }) catch |err| switch (err) {
            error.Failed => continue,
            else => |e| return e,
        };
        try std.testing.expectEqualStrings(zig, try textOf(a, back, .{ .zig = .{} }));
    }
}

test "a tool's code, and what's only made by it, is in no language's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "tests/units/code/code.skry";
    const source = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, .limited(16 << 20));
    var problems: std.ArrayList(skry.Problem) = .empty;
    const unit = try skry.unitOf(a, &.{.{ .path = path, .source = source }}, .{}, &problems);
    for ([_]skry.As{ .{ .c = .{} }, .{ .cpp = .{} }, .{ .cs = .{} }, .{ .rust = .{} }, .{ .zig = .{} } }) |as| {
        const text = try textOf(a, unit, as);
        for ([_][]const u8{ "twice", "spot", "tempo" }) |name| try std.testing.expectEqual(null, std.mem.find(u8, text, name));
        try std.testing.expect(std.mem.find(u8, text, "GetCurrentProcessId") != null);
    }
}

test "exports of the libraries named are linked, the rest loaded" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = "tests/units/calls/calls.skry";
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20));
    var problems: std.ArrayList(skry.Problem) = .empty;
    const unit = try skry.unitOf(a, &.{.{ .path = path, .source = source }}, .{}, &problems);
    const zig = try textOf(a, unit, .{ .zig = .{ .linked = .{ .only = &.{"KERNEL32.dll"} } } });
    try std.testing.expect(std.mem.indexOf(u8, zig, "@extern(MulDiv_fn, .{ .name = \"MulDiv\"") != null);
    // It's only from kernel32 on Windows
    try std.testing.expect(std.mem.indexOf(u8, zig, ".name = \"getpid\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, zig, ".name = \"NlsAnsiCodePage\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, zig, "skry.osString(\"user32.dll\"), \"wsprintfA\"") != null);
}

fn textOf(a: std.mem.Allocator, unit: skry.Unit, as: skry.As) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var problems: std.ArrayList(skry.Problem) = .empty;
    try skry.write(a, &unit, as, &out.writer, &problems);
    return out.written();
}
