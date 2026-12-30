//! State that belongs to a task, not a thread. Fiber-local on Windows, per thread elsewhere.

const std = @import("std");
const builtin = @import("builtin");

const windows = builtin.os.tag == .windows;

/// The allocator for tasks' values. Set it before first use.
pub var gpa: std.mem.Allocator = std.heap.smp_allocator;

const Index = usize;
const out_of_indexes: Index = std.math.maxInt(Index);
const unset: Index = out_of_indexes - 1;

const Data = if (windows) ?*anyopaque else *anyopaque;
const callback_conv: std.builtin.CallingConvention = if (windows) .winapi else .c;
const Callback = *const fn (data: Data) callconv(callback_conv) void;

const os = if (windows) struct {
    extern "kernel32" fn FlsAlloc(callback: ?Callback) callconv(.winapi) u32;
    extern "kernel32" fn FlsFree(index: u32) callconv(.winapi) i32;
    extern "kernel32" fn FlsGetValue(index: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FlsSetValue(index: u32, data: ?*anyopaque) callconv(.winapi) i32;

    fn alloc(callback: Callback) Index {
        const index = FlsAlloc(callback);
        return if (index == 0xFFFFFFFF) out_of_indexes else index;
    }

    fn free(index: Index) void {
        _ = FlsFree(@intCast(index));
    }

    fn getValue(index: Index) ?*anyopaque {
        return FlsGetValue(@intCast(index));
    }

    fn setValue(index: Index, data: ?*anyopaque) void {
        _ = FlsSetValue(@intCast(index), data);
    }
} else struct {
    fn alloc(callback: Callback) Index {
        var key: std.c.pthread_key_t = undefined;
        if (std.c.pthread_key_create(&key, callback) != .SUCCESS) return out_of_indexes;
        return key;
    }

    /// Unlike FlsFree, leaks the values.
    fn free(index: Index) void {
        _ = std.c.pthread_key_delete(@intCast(index));
    }

    fn getValue(index: Index) ?*anyopaque {
        return std.c.pthread_getspecific(@intCast(index));
    }

    fn setValue(index: Index, data: ?*anyopaque) void {
        _ = std.c.pthread_setspecific(@intCast(index), data);
    }
};

/// This binary's one slot, as a process only has a few. It starts a list of the task's values.
var slot: std.atomic.Value(Index) = .init(unset);

/// The slot's index, made on first use. Null if there are none left.
fn indexOf() ?Index {
    const now = slot.load(.acquire);
    if (now != unset) return if (now == out_of_indexes) null else now;
    const index = os.alloc(freeAll);
    if (slot.cmpxchgStrong(unset, index, .acq_rel, .acquire)) |won| {
        if (index != out_of_indexes) os.free(index);
        return if (won == out_of_indexes) null else won;
    }
    return if (index == out_of_indexes) null else index;
}

/// One of a task's values.
const Value = struct {
    next: ?*Value,

    /// Which `TaskLocal` it's for.
    of: *const anyopaque,

    end: *const fn (v: *Value) void,
    free: *const fn (v: *Value) void,
};

/// Ends them all before freeing any, as they can use each other.
fn freeAll(data: Data) callconv(callback_conv) void {
    const first: ?*Value = @ptrCast(@alignCast(data));
    var it = first;
    while (it) |v| : (it = v.next) v.end(v);
    it = first;
    while (it) |v| {
        it = v.next;
        v.free(v);
    }
}

/// A `T` per task. Made with `.{}` on first use, and `deinit`ed when the task ends.
pub fn TaskLocal(comptime T: type) type {
    return struct {
        const Self = @This();

        const Held = struct {
            value: Value,
            is: T = .{},

            fn end(v: *Value) void {
                const h: *Held = @fieldParentPtr("value", v);
                if (@hasDecl(T, "deinit")) h.is.deinit();
                h.is = .{};
            }

            fn free(v: *Value) void {
                gpa.destroy(@as(*Held, @fieldParentPtr("value", v)));
            }
        };

        /// Gives each one its own address.
        _: u8 = 0,

        /// This task's, or null if it doesn't have one yet.
        pub fn there(self: *Self) ?*T {
            const index = slot.load(.acquire);
            if (index == unset or index == out_of_indexes) return null;
            var it: ?*Value = @ptrCast(@alignCast(os.getValue(index)));
            while (it) |v| : (it = v.next) if (v.of == @as(*const anyopaque, self)) return &@as(*Held, @fieldParentPtr("value", v)).is;
            return null;
        }

        /// This task's. Null if memory's out.
        pub fn get(self: *Self) ?*T {
            if (self.there()) |x| return x;
            const index = indexOf() orelse return null;
            const first: ?*Value = @ptrCast(@alignCast(os.getValue(index)));
            const h = gpa.create(Held) catch return null;
            h.* = .{ .value = .{ .next = first, .of = self, .end = Held.end, .free = Held.free } };
            os.setValue(index, &h.value);
            return &h.is;
        }
    };
}

/// Frees the slot and every task's values. Only once none of the binary's code runs.
pub fn releaseAll() void {
    const index = slot.swap(unset, .acq_rel);
    if (index != unset and index != out_of_indexes) os.free(index);
}

const tests = struct {
    const testing = std.testing;

    const Counter = struct {
        n: u32 = 0,
    };

    var counters: TaskLocal(Counter) = .{};

    fn bumpTwice(out: *u32) void {
        counters.get().?.n += 1;
        counters.get().?.n += 1;
        out.* = counters.get().?.n;
    }

    test "each thread has its own, made on first use" {
        counters.get().?.n = 10;
        var none: TaskLocal(Counter) = .{};
        try testing.expectEqual(null, none.there());
        try testing.expectEqual(counters.get(), counters.there());
        var theirs: u32 = 0;
        const t = try std.Thread.spawn(.{}, bumpTwice, .{&theirs});
        t.join();
        try testing.expectEqual(2, theirs);
        try testing.expectEqual(10, counters.get().?.n);
    }

    test "they share a slot, each with its own value, all freed with it" {
        const Noted = struct {
            n: u32 = 7,

            var freed: u32 = 0;

            pub fn deinit(_: *@This()) void {
                freed += 1;
            }
        };
        var a: TaskLocal(Noted) = .{};
        var b: TaskLocal(Noted) = .{};
        a.get().?.n = 1;
        const index = slot.load(.acquire);
        try testing.expectEqual(7, b.get().?.n);
        b.get().?.n = 2;
        try testing.expectEqual(1, a.get().?.n);
        try testing.expectEqual(2, b.get().?.n);
        try testing.expectEqual(index, slot.load(.acquire));
        releaseAll();
        if (windows) try testing.expectEqual(2, Noted.freed);
    }

    const Fiber = struct {
        extern "kernel32" fn CreateFiber(stack: usize, start: *const fn (?*anyopaque) callconv(.winapi) void, param: ?*anyopaque) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn DeleteFiber(fiber: *anyopaque) callconv(.winapi) void;
        extern "kernel32" fn SwitchToFiber(fiber: *anyopaque) callconv(.winapi) void;
        extern "kernel32" fn ConvertThreadToFiber(param: ?*anyopaque) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn ConvertFiberToThread() callconv(.winapi) i32;

        var home: ?*anyopaque = null;
        var seen: [2]u32 = .{ 0, 0 };

        fn run(_: ?*anyopaque) callconv(.winapi) void {
            counters.get().?.n += 5;
            seen[0] = counters.get().?.n;
            SwitchToFiber(home.?);
            seen[1] = counters.get().?.n;
            SwitchToFiber(home.?);
        }
    };

    test "a fiber has its own, apart from its thread's" {
        if (!windows) return error.SkipZigTest;
        counters.get().?.n = 100;
        Fiber.home = Fiber.ConvertThreadToFiber(null);
        defer _ = Fiber.ConvertFiberToThread();
        const f = Fiber.CreateFiber(64 << 10, Fiber.run, null).?;
        defer Fiber.DeleteFiber(f);
        Fiber.SwitchToFiber(f);
        try testing.expectEqual(5, Fiber.seen[0]);
        // Still there for the thread, between the fiber's turns
        try testing.expectEqual(100, counters.get().?.n);
        Fiber.SwitchToFiber(f);
        try testing.expectEqual(5, Fiber.seen[1]);
    }

    test "releasing frees the slot, and the next use makes another" {
        var mine: TaskLocal(Counter) = .{};
        mine.get().?.n = 3;
        releaseAll();
        try testing.expectEqual(unset, slot.load(.acquire));
        try testing.expectEqual(0, mine.get().?.n);
        releaseAll();
    }
};

test {
    _ = tests;
}
