//! Reuses freed blocks, so things like promises don't allocate once warm.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const SpinLock = @import("promise.zig").SpinLock;

const Pool = @This();

/// Blocks are powers of two, from `smallest` to `spare_limit`.
const smallest = 64;

const alignment: Alignment = .@"16";

/// How much can be spare at once. Anything more goes back to `gpa`.
const spare_limit = 4 << 20;

const sizes = std.math.log2_int(usize, spare_limit / smallest) + 1;

const Spare = struct { next: ?*Spare };

gpa: Allocator,
lock: SpinLock = .{},
spares: [sizes]?*Spare = @splat(null),
spare_bytes: usize = 0,

/// Blocks that aren't freed yet. They can outlive whoever made the pool.
out: usize = 0,

closed: bool = false,

pub fn create(gpa: Allocator) Allocator.Error!*Pool {
    const p = try gpa.create(Pool);
    p.* = .{ .gpa = gpa };
    return p;
}

/// Frees what's spare. The pool itself goes with its last block.
pub fn close(p: *Pool) void {
    p.lock.lock();
    p.closed = true;
    const spares = p.spares;
    p.spares = @splat(null);
    const last = p.out == 0;
    p.lock.unlock();
    for (spares, 0..) |first, i| {
        var at = first;
        while (at) |s| {
            at = s.next;
            p.gpa.rawFree(bytesOf(s, sizeAt(i)), alignment, @returnAddress());
        }
    }
    if (last) p.gpa.destroy(p);
}

pub fn allocator(p: *Pool) Allocator {
    return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

fn sizeAt(i: usize) usize {
    return @as(usize, smallest) << @intCast(i);
}

/// Which size `len` uses, or null if it goes straight to `gpa`.
fn sizeFor(len: usize, a: Alignment) ?usize {
    if (len > spare_limit or a.compare(.gt, alignment)) return null;
    return std.math.log2_int_ceil(usize, @max(len, smallest)) - std.math.log2_int(usize, smallest);
}

fn bytesOf(memory: anytype, size: usize) []u8 {
    return @as([*]u8, @ptrCast(memory))[0..size];
}

fn alloc(ctx: *anyopaque, len: usize, a: Alignment, from: usize) ?[*]u8 {
    const p: *Pool = @ptrCast(@alignCast(ctx));
    const i = sizeFor(len, a);
    {
        p.lock.lock();
        defer p.lock.unlock();
        p.out += 1;
        if (i) |n| if (p.spares[n]) |s| {
            p.spares[n] = s.next;
            p.spare_bytes -= sizeAt(n);
            return @ptrCast(s);
        };
    }
    const made = if (i) |n| p.gpa.rawAlloc(sizeAt(n), alignment, from) else p.gpa.rawAlloc(len, a, from);
    if (made == null) p.back();
    return made;
}

fn resize(ctx: *anyopaque, memory: []u8, a: Alignment, len: usize, from: usize) bool {
    const p: *Pool = @ptrCast(@alignCast(ctx));
    const was = sizeFor(memory.len, a);
    if (was != sizeFor(len, a)) return false;
    return was != null or p.gpa.rawResize(memory, a, len, from);
}

fn remap(ctx: *anyopaque, memory: []u8, a: Alignment, len: usize, from: usize) ?[*]u8 {
    const p: *Pool = @ptrCast(@alignCast(ctx));
    const was = sizeFor(memory.len, a);
    if (was != sizeFor(len, a)) return null;
    return if (was != null) memory.ptr else p.gpa.rawRemap(memory, a, len, from);
}

fn free(ctx: *anyopaque, memory: []u8, a: Alignment, from: usize) void {
    const p: *Pool = @ptrCast(@alignCast(ctx));
    if (sizeFor(memory.len, a)) |n| {
        if (p.keep(memory.ptr, n)) return;
        p.gpa.rawFree(bytesOf(memory.ptr, sizeAt(n)), alignment, from);
    } else p.gpa.rawFree(memory, a, from);
    p.back();
}

/// False if there's no room to save it.
fn keep(p: *Pool, memory: [*]u8, n: usize) bool {
    p.lock.lock();
    defer p.lock.unlock();
    if (p.closed or p.spare_bytes + sizeAt(n) > spare_limit) return false;
    const s: *Spare = @ptrCast(@alignCast(memory));
    s.* = .{ .next = p.spares[n] };
    p.spares[n] = s;
    p.spare_bytes += sizeAt(n);
    p.out -= 1;
    return true;
}

/// A block came back. Frees the pool if it was the last.
fn back(p: *Pool) void {
    p.lock.lock();
    p.out -= 1;
    const last = p.closed and p.out == 0;
    p.lock.unlock();
    if (last) p.gpa.destroy(p);
}

const tests = struct {
    const testing = std.testing;

    test "a freed block is the next as big, and one can outlast the pool" {
        var counting: std.testing.FailingAllocator = .init(testing.allocator, .{});
        const p: *Pool = try .create(counting.allocator());
        const a = p.allocator();
        const first = try a.alloc(u8, 100);
        const at = first.ptr;
        a.free(first);
        const made = counting.alloc_index;
        for (65..129) |len| {
            const again = try a.alloc(u8, len);
            try testing.expectEqual(at, again.ptr);
            a.free(again);
        }
        try testing.expectEqual(made, counting.alloc_index);

        // Was too big or too aligned to pool, and has outgrown its size
        const big = try a.alloc(u8, spare_limit + 1);
        const page = try a.alignedAlloc(u8, .@"64", 10);
        var grown = try a.alloc(u8, 10);
        grown[9] = 7;
        grown = try a.realloc(grown, 5000);
        try testing.expectEqual(7, grown[9]);
        a.free(big);
        a.free(page);

        p.close();
        @memset(grown, 1);
        a.free(grown);
    }

    test "past the limit, blocks go back" {
        const p: *Pool = try .create(testing.allocator);
        const a = p.allocator();
        var held: [5][]u8 = undefined;
        for (&held) |*h| h.* = try a.alloc(u8, 1 << 20);
        for (held) |h| a.free(h);
        try testing.expectEqual(spare_limit, p.spare_bytes);
        p.close();
    }
};

test {
    _ = tests;
}
