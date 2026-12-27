//! Drawing's `.skb` folder, as `skry skb` wrote it, read back as the unit its JSON has.

const std = @import("std");
const skry = @import("skry_lang");
const paths = @import("paths");

test "a library's .skb folder reads back as the unit it was written from" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    var problem: []const u8 = "";
    errdefer std.debug.print("{s}\n", .{problem});
    const read = try skry.skb.readFolder(a, std.testing.allocator, io, cwd, std.fs.path.dirname(paths.skb).?, "Drawing", &problem);
    const whole = try skry.json.read(a, try cwd.readFileAlloc(io, paths.json, a, .unlimited), null);
    try std.testing.expectEqual(whole.decls.len, read.decls.len);
    for (whole.decls, read.decls) |x, y| {
        try std.testing.expectEqualStrings(x.name, y.name);
        try std.testing.expectEqual(x.hash, y.hash);
    }
    var note: []const u8 = "";
    var c: [2]std.Io.Writer.Allocating = .{ .init(a), .init(a) };
    try skry.c.write(a, &whole, .{}, &c[0].writer, &note);
    try skry.c.write(a, &read, .{}, &c[1].writer, &note);
    try std.testing.expectEqualStrings(c[0].written(), c[1].written());
}
