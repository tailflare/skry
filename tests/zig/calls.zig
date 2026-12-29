//! Calls everything in calls.skry through the generated file. Only compiles outside Windows.

const std = @import("std");
const builtin = @import("builtin");
const unit = @import("unit");
const missing = @import("missing");
const Calls = unit.Calls;
const Guid = unit.Skry.Guid;

var failed = false;

fn check(ok: bool, src: std.builtin.SourceLocation) void {
    if (ok) return;
    std.debug.print("failed: line {d}\n", .{src.line});
    failed = true;
}

/// A COM object in Zig: its table, then its own fields.
const Counter = extern struct {
    base: Calls.ICounter,
    refs: u32,
    sum: u32,

    pub fn QueryInterface(self: *Counter, iid: *const Guid, out: *?*u8) i32 {
        if (!std.meta.eql(iid.*, Calls.ICounter.IID) and !std.meta.eql(iid.*, Calls.IUnknown.IID)) {
            out.* = null;
            return @bitCast(@as(u32, 0x80004002));
        }
        self.refs += 1;
        out.* = @ptrCast(self);
        return 0;
    }

    pub fn AddRef(self: *Counter) u32 {
        self.refs += 1;
        return self.refs;
    }

    pub fn Release(self: *Counter) u32 {
        self.refs -= 1;
        return self.refs;
    }

    pub fn add(self: *Counter, n: u32) u32 {
        self.sum += n;
        return self.sum;
    }

    pub fn total(self: *Counter) u32 {
        return self.sum;
    }

    pub fn range(self: *Counter) Calls.Span {
        return .{ .lo = self.refs, .hi = self.sum };
    }

    pub fn span(self: *Counter) ?*Calls.Span {
        return if (self.sum == 0) null else @ptrCast(&self.refs);
    }
};

/// A C++ class's table. Thiscall on 32-bit Windows.
const Square = extern struct {
    base: Calls.Shape,
    side: f32,

    pub fn destroy(self: *Square) void {
        self.side = 0;
    }

    pub fn area(self: *Square, scale: f32) f32 {
        return self.side * self.side * scale;
    }

    pub fn bounds(self: *Square) Calls.Span {
        return .{ .lo = 0, .hi = @intFromFloat(self.side) };
    }
};

extern fn skry_oracle_counter(at: *anyopaque) *Calls.ICounter;
extern fn skry_oracle_square(at: *anyopaque, side: f32) *Calls.Shape;

/// Calls C++ built for MSVC's ABI.
fn againstMsvc() void {
    var counter_at: [4]usize align(16) = undefined;
    const c = skry_oracle_counter(&counter_at);
    check(c.span() == null, @src());
    _ = c.add(2);
    check(c.add(3) == 5 and c.total() == 5, @src());
    check(std.meta.eql(c.range(), .{ .lo = 1, .hi = 5 }), @src());
    check(c.span().?.hi == 5, @src());
    var square_at: [4]usize align(16) = undefined;
    const s = skry_oracle_square(&square_at, 3);
    check(s.area(2) == 18, @src());
    check(std.meta.eql(s.bounds(), .{ .lo = 0, .hi = 3 }), @src());
    const t: *Calls.Tile = @ptrCast(s);
    check(t.side == 3 and t.area(2) == 18 and std.meta.eql(t.bounds(), .{ .lo = 0, .hi = 3 }), @src());
}

pub fn main() void {
    check(Calls.processId() != 0, @src());
    const find: Calls.processId_fn = Calls.processId_find().?;
    check(find() == Calls.processId(), @src());

    var text: [32]u8 = undefined;
    _ = Calls.format(&text, "%d-%s", .{ @as(c_int, 42), @as([*:0]const u8, "x") });
    check(std.mem.eql(u8, std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&text)), 0), "42-x"), @src());

    if (builtin.os.tag == .windows) {
        check(Calls.MulDiv(10, 6, 3) == 20, @src());
        check(Calls.VerSetConditionMask(0, 1, 3) == 0x8000000000000003, @src());
        check(Calls.NlsAnsiCodePage().* != 0, @src());

        const kernel: Calls.Kernel = .load(Calls.module("kernel32.dll"));
        check(kernel.GetCurrentProcessId() == Calls.processId(), @src());
        check(kernel.GetTickCount() != 0, @src());
        check(kernel.has(.GetTickCount), @src());
        const none: Calls.Kernel = .load(null);
        check(!none.has(.GetTickCount), @src());
        againstMsvc();
    }

    var counter: Counter = .{ .base = .{ .vtbl = &Calls.ICounter.Impl(Counter).vtable }, .refs = 1, .sum = 0 };
    const c = &counter.base;
    _ = c.add(2);
    check(c.add(3) == 5, @src());
    check(c.total() == 5, @src());
    check(std.meta.eql(c.range(), .{ .lo = 1, .hi = 5 }), @src());
    check(c.span().?.hi == 5, @src());
    if (builtin.os.tag == .windows) {
        // The slot takes the result's pointer and gives it back
        var span: Calls.Span = undefined;
        check(c.vtbl.range(c, &span) == &span and span.hi == 5, @src());
    }
    var again: ?*u8 = null;
    check(c.QueryInterface(&Calls.IUnknown.IID, &again) == 0 and again == @as(?*u8, @ptrCast(c)), @src());
    check(c.asIUnknown().Release() == 1, @src());
    const other: Guid = .{ .data1 = 1, .data2 = 2, .data3 = 3, .data4 = .{ 4, 0, 0, 0, 0, 0, 0, 0 } };
    check(c.QueryInterface(&other, &again) != 0 and again == null, @src());

    var square: Square = .{ .base = .{ .vtbl = &Calls.Shape.Impl(Square).vtable }, .side = 3 };
    check(square.base.area(2) == 18, @src());
    check(square.base.bounds().hi == 3, @src());
    const tile: *Calls.Corner = @ptrCast(&square);
    check(tile.area(2) == 18 and tile.bounds().hi == 3, @src());
    const area: Calls.Corner.area_fn = tile.area_find();
    check(area(tile, 1) == 9, @src());
    square.base.destroy();
    check(square.side == 0, @src());

    check(missing.Missing.gone_find() == null, @src());
    check(missing.Missing.maybe() == null, @src());
    check(missing.Missing.nothing_find() == null, @src());

    if (failed) std.process.exit(1);
}
