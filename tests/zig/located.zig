//! Finds located.skry's declarations with its own locators, and checks when they're asked.

const std = @import("std");
const builtin = @import("builtin");
const unit = @import("unit");
const Located = unit.Located;

var failed = false;

fn check(ok: bool, src: std.builtin.SourceLocation) void {
    if (ok) return;
    std.debug.print("failed: line {d}\n", .{src.line});
    failed = true;
}

fn twice(n: i32) callconv(.c) i32 {
    return 2 * n;
}

/// How `sum` gets found, for three arguments. Zig can't define `...` on most targets, so others use fixed ones.
const sum = if (builtin.cpu.arch == .aarch64 and builtin.os.tag.isDarwin()) struct {
    fn f(count: u32, ...) callconv(.c) i32 {
        var ap = @cVaStart();
        defer @cVaEnd(&ap);
        var total: i32 = 0;
        for (0..count) |_| total += @cVaArg(&ap, i32);
        return if (count == 3) total else -1;
    }
}.f else fixed;

fn fixed(count: u32, a: i32, b: i32, c: i32) callconv(.c) i32 {
    return if (count == 3) a + b + c else -1;
}

var data: [4]u32 = .{ 0, 7, 0, 0 };
var manager: Located.Manager = .{ .id = 7 };
var current: ?*Located.Manager = &manager;
var looked: u32 = 0;
var twice_slot: ?*usize = null;

fn bySig(context: ?*anyopaque, name: [*:0]const u8, where: *const Located.Sig, slot: *usize) callconv(.c) usize {
    @as(*u32, @ptrCast(@alignCast(context))).* += 1;
    const pattern = where.pattern.slice();
    if (std.mem.eql(u8, pattern, "twice")) {
        check(std.mem.eql(u8, std.mem.span(name), "Located.twice") and where.offset.get() == null, @src());
        twice_slot = slot;
        slot.* = @intFromPtr(&twice);
        return slot.*;
    }
    if (std.mem.eql(u8, pattern, "counter")) {
        check(where.offset.get() == 4, @src());
        return @intFromPtr(&data) + 4;
    }
    if (std.mem.eql(u8, pattern, "manager")) {
        check(std.mem.eql(u8, std.mem.span(name), "Located.Manager.instance"), @src());
        // Through the pointer each time, like `[Sig(..)]`
        return @intFromPtr(current);
    }
    slot.* = 1;
    return 0;
}

fn byRva(context: ?*anyopaque, name: [*:0]const u8, where: *const Located.Rva, slot: *usize) callconv(.c) usize {
    check(context == null and std.mem.eql(u8, std.mem.span(name), "Located.sum"), @src());
    check(where.at == if (@sizeOf(usize) == 4) 0x10 else 0x20, @src());
    slot.* = @intFromPtr(&sum);
    return slot.*;
}

extern fn Located_Rva_set_locator(context: ?*anyopaque, locate: Located.Rva.Locator) void;

pub fn main() void {
    Located.Sig.setLocator(&looked, bySig);
    // Like a loader would
    Located_Rva_set_locator(null, byRva);

    check(Located.twice(21) == 42, @src());
    check(Located.twice(5) == 10, @src());
    check(looked == 1, @src());
    twice_slot.?.* = 0;
    check(Located.twice(1) == 2, @src());
    check(looked == 2, @src());

    check(Located.counter().* == 7, @src());
    check(Located.counter().* == 7, @src());
    check(looked == 4, @src());

    check(Located.nowhere() == null, @src());
    check(Located.nowhere() == null, @src());
    check(Located.gone_find() == null, @src());
    check(looked == 6, @src());

    check(Located.Manager.instance().?.id == 7 and Located.Manager.instance_find() == &manager, @src());
    check(looked == 8, @src());
    check((Located.Manager.instanceOrFail() catch unreachable).id == 7, @src());
    current = null;
    check(Located.Manager.instance() == null, @src());
    if (Located.Manager.instanceOrFail()) |_| check(false, @src()) else |err| check(err == error.NotFound, @src());
    check(Located.Missing.instance_find() == null and Located.Missing.instance() == null, @src());

    check(Located.sum(3, .{ @as(i32, 1), @as(i32, 2), @as(i32, 3) }) == 6, @src());

    if (failed) std.process.exit(1);
}
