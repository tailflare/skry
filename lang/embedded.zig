//! Packs a unit's text into a binary, so a loader can tell what it was built with.

const std = @import("std");
const Unit = @import("Unit.zig");
const check = @import("check/check.zig");

const Allocator = std.mem.Allocator;
const flate = std.compress.flate;

/// Goes up when generated code changes how it's called.
pub const abi = 1;

/// The export. Gives what `pack` made and its length.
pub const Find = *const fn (len: *usize) callconv(.c) [*]const u8;

/// The ABI, the hash, then the size before compression.
const head_len = 4 + 8 + 4;

pub const Head = struct {
    abi: u32,

    /// A hash of everything. The same hash means the same unit.
    hash: u64,
};

pub fn head(bytes: []const u8) error{Malformed}!Head {
    if (bytes.len < head_len) return error.Malformed;
    return .{ .abi = std.mem.readInt(u32, bytes[0..4], .little), .hash = std.mem.readInt(u64, bytes[4..12], .little) };
}

/// Packs every file and `define`. File paths aren't included.
pub fn pack(a: Allocator, u: *const Unit) Allocator.Error![]const u8 {
    const sources = try a.alloc([]const u8, u.files.len);
    for (u.files, sources) |f, *s| s.* = f.source;
    // Skry's own stays last
    std.mem.sort([]const u8, sources[0 .. sources.len - 1], {}, lessThan);
    const defines = try a.dupe([]const u8, u.defined);
    std.mem.sort([]const u8, defines, {}, lessThan);

    var text: std.Io.Writer.Allocating = .init(a);
    for ([_][]const []const u8{ defines, sources }) |list| {
        text.writer.writeInt(u32, @intCast(list.len), .little) catch return error.OutOfMemory;
        for (list) |x| {
            text.writer.writeInt(u32, @intCast(x.len), .little) catch return error.OutOfMemory;
            text.writer.writeAll(x) catch return error.OutOfMemory;
        }
    }
    const raw = text.written();
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});

    var out: std.Io.Writer.Allocating = try .initCapacity(a, head_len + raw.len / 2 + 64);
    out.writer.writeInt(u32, abi, .little) catch return error.OutOfMemory;
    out.writer.writeAll(digest[0..8]) catch return error.OutOfMemory;
    out.writer.writeInt(u32, @intCast(raw.len), .little) catch return error.OutOfMemory;
    const window = try a.alloc(u8, flate.max_window_len);
    var c = flate.Compress.init(&out.writer, window, .raw, .best) catch return error.OutOfMemory;
    c.writer.writeAll(raw) catch return error.OutOfMemory;
    c.finish() catch return error.OutOfMemory;
    return out.written();
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// The files `pack` was given.
pub const Text = struct {
    inputs: []const check.Input,
    options: check.Options,
};

/// Unpacks `bytes` into `a`.
pub fn read(a: Allocator, bytes: []const u8) error{ OutOfMemory, Malformed }!Text {
    _ = try head(bytes);
    const raw = try a.alloc(u8, std.mem.readInt(u32, bytes[12..16], .little));
    var in: std.Io.Reader = .fixed(bytes[head_len..]);
    var d: flate.Decompress = .init(&in, .raw, try a.alloc(u8, flate.max_window_len));
    d.reader.readSliceAll(raw) catch return error.Malformed;

    var r: std.Io.Reader = .fixed(raw);
    const defines = try readList(a, &r);
    const sources = try readList(a, &r);
    if (sources.len == 0) return error.Malformed;
    const inputs = try a.alloc(check.Input, sources.len - 1);
    for (inputs, sources[0..inputs.len]) |*i, s| i.* = .{ .path = "", .source = s };
    return .{ .inputs = inputs, .options = .{ .defines = defines, .prelude = .{ .path = check.prelude.path, .source = sources[inputs.len] } } };
}

fn readList(a: Allocator, r: *std.Io.Reader) error{ OutOfMemory, Malformed }![]const []const u8 {
    const n = r.takeInt(u32, .little) catch return error.Malformed;
    if (n > r.bufferedLen() / 4) return error.Malformed;
    const out = try a.alloc([]const u8, n);
    for (out) |*x| x.* = r.take(r.takeInt(u32, .little) catch return error.Malformed) catch return error.Malformed;
    return out;
}

test "a unit's text comes back, the same wherever its files are" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one: check.Input = .{ .path = "a/one.skry", .source = "namespace A;\nstruct S { b: B.T }" };
    const two: check.Input = .{ .path = "b/two.skry", .source = "namespace B;\nstruct T { n: u32 }" };
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    const u = try check.check(a, &.{ one, two }, .{}, &diagnostics);
    const bytes = try pack(a, &u);
    const moved = try check.check(a, &.{ .{ .path = "x.skry", .source = two.source, .library = 0 }, .{ .path = "y.skry", .source = one.source } }, .{ .libraries = &.{"B"} }, &diagnostics);
    try std.testing.expectEqualSlices(u8, bytes, try pack(a, &moved));
    try std.testing.expectEqual(abi, (try head(bytes)).abi);

    const text = try read(a, bytes);
    try std.testing.expectEqual(2, text.inputs.len);
    const again = try check.check(a, text.inputs, text.options, &diagnostics);
    try std.testing.expectEqual(u.decl(u.find("A.S").?).hash, again.decl(again.find("A.S").?).hash);

    const other = try check.check(a, &.{.{ .path = "a/one.skry", .source = "struct S { n: u32 }" }}, .{}, &diagnostics);
    try std.testing.expect((try head(bytes)).hash != (try head(try pack(a, &other))).hash);
    try std.testing.expectError(error.Malformed, read(a, bytes[0..10]));
    try std.testing.expectError(error.Malformed, read(a, bytes[0 .. bytes.len / 2]));
}
