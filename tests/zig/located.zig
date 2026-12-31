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

/// `narrow`, whose callers have to pass whole registers.
fn narrow(a: u32, b: i32, c: u32, d: u32, e: u32, f: i32) callconv(.c) i32 {
    return if (a == 0xFFFE and b == -2 and c == 200 and d == 1 and e == 255 and f == -3) 1 else 0;
}

/// Leaves every register and stack slot `narrow` is passed in full.
noinline fn dirty(a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) callconv(.c) usize {
    return a ^ b ^ c ^ d ^ e ^ f;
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

/// `Manager.range`, as each platform's C++ makes it.
const range = if (builtin.os.tag == .windows) struct {
    fn f(m: *Located.Manager, out: *Located.Range, by: u32) callconv(unit.skry.thiscall) *Located.Range {
        out.* = .{ .lo = m.id, .hi = m.id + by };
        return out;
    }
}.f else struct {
    fn f(m: *Located.Manager, by: u32) callconv(unit.skry.thiscall) Located.Range {
        return .{ .lo = m.id, .hi = m.id + by };
    }
}.f;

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
    if (std.mem.eql(u8, pattern, "range")) {
        check(std.mem.eql(u8, std.mem.span(name), "Located.Manager.range"), @src());
        slot.* = @intFromPtr(&range);
        return slot.*;
    }
    if (std.mem.eql(u8, pattern, "narrow")) {
        slot.* = @intFromPtr(&narrow);
        return slot.*;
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

/// What's at the start of a `Widget`, as a game would have it.
const Widget = extern struct { before: [2]u32 = @splat(0), scale: f32 = 1.5, shown: bool = true, bits: u8 = 0b1010, parent: ?*Widget = null };

fn byProp(_: ?*anyopaque, name: [*:0]const u8, where: *const Located.Prop, slot: *usize) callconv(.c) usize {
    const places = struct {
        pub const scale: unit.Skry.FieldPlace = .{ .offset = @offsetOf(Widget, "scale"), .mask = 0 };
        pub const shown: unit.Skry.FieldPlace = .{ .offset = @offsetOf(Widget, "shown"), .mask = 0 };
        pub const bit: unit.Skry.FieldPlace = .{ .offset = @offsetOf(Widget, "bits"), .mask = 0b100 };
        pub const inner: unit.Skry.FieldPlace = .{ .offset = @offsetOf(Widget, "bits"), .mask = 0 };
        pub const parent: unit.Skry.FieldPlace = .{ .offset = @offsetOf(Widget, "parent"), .mask = 0 };
    };
    inline for (@typeInfo(places).@"struct".decl_names) |n| if (std.mem.eql(u8, where.name.slice(), n)) {
        if (comptime std.mem.eql(u8, n, "scale")) check(std.mem.eql(u8, std.mem.span(name), "Located.Thing.scale_place"), @src());
        slot.* = @intFromPtr(&@field(places, n));
        return slot.*;
    };
    slot.* = 1;
    return 0;
}

/// Finds `child` as 1, for whichever opaque it's asked.
const Finders = struct {
    asked: []const u8 = "",

    pub fn of(f: *Finders, T: unit.Skry.TypeId) Located.Finder(unit.Skry.AnyValue) {
        f.asked = T.name.slice();
        return .from(f);
    }

    pub fn find(_: *Finders, by: anytype, id: u32) ?*unit.Skry.AnyValue {
        defer by.drop();
        return by.call(.{id});
    }
};

var found_child: Widget = .{};

fn childOf(id: u32) ?*Located.Thing {
    return if (id == 1) @ptrCast(&found_child) else null;
}

extern fn Located_Rva_set_locator(context: ?*anyopaque, locate: Located.Rva.Locator) void;

pub fn main() void {
    Located.Sig.setLocator(&looked, bySig);
    // Like a loader would
    Located_Rva_set_locator(null, byRva);

    check(Located.twice(21) == 42, @src());
    // A big-endian file, its count too
    const file align(4) = [_]u8{ 0x3F, 0xC0, 0, 0, 0, 2, 1, 0, 0, 7 };
    const records: *const Located.Records = @ptrCast(&file);
    check(records.scale.get() == 1.5 and records.items().len == 2 and records.items()[0].get() == 256 and records.items()[1].get() == 7, @src());
    check(std.mem.eql(u8, std.mem.asBytes(&Located.written)[0..6], file[0..6]), @src());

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

    check(std.meta.eql(manager.range(3), .{ .lo = 7, .hi = 10 }), @src());
    // Its base's function, already found
    const before = looked;
    var lead: Located.Lead = .{ .base = .{ .id = 2 }, .rank = 1 };
    check(std.meta.eql(lead.range(3), .{ .lo = 2, .hi = 5 }) and looked == before, @src());

    check(Located.sum(3, .{ @as(i32, 1), @as(i32, 2), @as(i32, 3) }) == 6, @src());

    var full: usize = std.math.maxInt(usize);
    for (0..2) |_| {
        std.mem.doNotOptimizeAway(dirty(full, full, full, full, full, full));
        check(Located.narrow(0xFFFE, -2, .High, true, 255, -3) == 1, @src());
        full = ~full;
    }

    Located.Prop.setLocator(null, byProp);
    var parent: Widget = .{};
    var child: Widget = .{};
    const widget: *Located.Widget = @ptrCast(&child);
    check(widget.scale() == 1.5 and widget.shown() and !widget.solid(), @src());
    widget.scale_set(4);
    widget.shown_set(false);
    widget.solid_set(true);
    check(child.scale == 4 and !child.shown and child.bits == 0b1110 and widget.solid(), @src());
    widget.solid_set(false);
    check(child.bits == 0b1010, @src());
    widget.parent_set(@ptrCast(&parent));
    check(child.parent == &parent and widget.parent().?.scale() == 1.5, @src());
    check(@intFromPtr(widget.inner()) == @intFromPtr(&child.bits), @src());
    check(widget.lost() == null and Located.Widget.lost_place() == null, @src());

    var finders: Finders = .{};
    const things = Located.Finders.from(&finders).of(Located.Thing);
    check(std.mem.eql(u8, finders.asked, "Located.Thing"), @src());
    check(things.find(.from(childOf), 1).?.scale() == 1.5 and things.find(.from(childOf), 2) == null, @src());

    if (failed) std.process.exit(1);
}
