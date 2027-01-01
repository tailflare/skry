//! Calls functions and reads values by a unit's types, at run time.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

pub const Plan = @import("Plan.zig");
pub const Stubs = @import("Stubs.zig");
pub const Value = @import("Value.zig");

/// Deep copies.
pub const copy = @import("copy.zig");

/// Compares values.
pub const equal = @import("equal.zig").equal;

/// Writes constants and defaults.
pub const fill = @import("fill.zig");

/// Reads and writes JSON.
pub const json = @import("json.zig");

/// Fn values and traits made at run time.
pub const Wrapper = @import("Wrapper.zig");

const native = @import("native.zig");

/// The platform this runs on, if calls work here.
pub const platform = native.platform;

const Calling = struct {
    call: native.Call,
    plan: *const Plan,
    args: []const *const anyopaque,
    result: *anyopaque,
};

/// Calls `target`. `args` points at each argument.
pub fn call(plan: *const Plan, target: usize, args: []const *const anyopaque, result: *anyopaque) void {
    std.debug.assert(plan.platform == platform.? and args.len == plan.args.len);
    var c: Calling = .{
        .call = .{ .target = target, .fill = &fillStack, .size = plan.stack + plan.copies },
        .plan = plan,
        .args = args,
        .result = result,
    };
    c.call.x87 = @intFromBool(plan.ret == .value and plan.ret.value[0].to == .x87);
    native.skry_dyn_call(&c.call);
    switch (plan.ret) {
        .void, .sret => {},
        .value => |moves| for (moves) |m| {
            const to: [*]u8 = @ptrCast(result);
            switch (m.to) {
                .int => |i| @memcpy(to[m.offset..][0..m.size], std.mem.asBytes(&c.call.ret_int[i])[0..m.size]),
                .float => |i| @memcpy(to[m.offset..][0..m.size], std.mem.asBytes(&c.call.ret_float[i])[0..m.size]),
                .x87 => {
                    const f: f64 = @bitCast(c.call.ret_float[0]);
                    if (m.size == 4) {
                        to[0..4].* = @bitCast(@as(f32, @floatCast(f)));
                    } else {
                        to[0..8].* = @bitCast(f);
                    }
                },
                .stack => unreachable,
            }
        },
    }
}

fn fillStack(c: *native.Call, stack: [*]u8) callconv(.c) void {
    const s: *Calling = @fieldParentPtr("call", c);
    const p = s.plan;
    @memset(stack[0..p.stack], 0);
    for (p.args, s.args) |arg, from| switch (arg) {
        .value => |moves| for (moves) |m| put(c, stack, m, @as([*]const u8, @ptrCast(from)) + m.offset),
        .ref => |r| {
            const held = stack + p.stack + r.copy;
            @memcpy(held[0..r.size], @as([*]const u8, @ptrCast(from))[0..r.size]);
            putWord(c, stack, r.to, @intFromPtr(held));
        },
    };
    if (p.ret == .sret) putWord(c, stack, p.ret.sret, @intFromPtr(s.result));
}

/// Puts `m.size` bytes where `m` says, extended to `m.width`.
fn put(c: *native.Call, stack: [*]u8, m: Plan.Move, from: [*]const u8) void {
    var bytes: [8]u8 = @splat(0);
    if (m.size <= 8) {
        @memcpy(bytes[0..m.size], from[0..m.size]);
        if (m.signed and m.size < 8 and from[m.size - 1] & 0x80 != 0) @memset(bytes[m.size..], 0xff);
    }
    switch (m.to) {
        .int => |i| c.int[i] = std.mem.readInt(usize, bytes[0..@sizeOf(usize)], .little),
        .float => |i| if (native.floats > 0) {
            c.float[i] = std.mem.readInt(u64, &bytes, .little);
        } else unreachable,
        .stack => |at| if (m.size <= 8) {
            @memcpy(stack[at..][0..m.width], bytes[0..m.width]);
        } else {
            @memcpy(stack[at..][0..m.size], from[0..m.size]);
        },
        .x87 => unreachable,
    }
}

fn putWord(c: *native.Call, stack: [*]u8, to: Plan.Loc, value: usize) void {
    switch (to) {
        .int => |i| c.int[i] = value,
        .stack => |at| @memcpy(stack[at..][0..@sizeOf(usize)], std.mem.asBytes(&value)),
        .float, .x87 => unreachable,
    }
}

/// Gets a pointer to each argument, and where to write the result.
pub const Handler = *const fn (data: ?*anyopaque, args: []const *anyopaque, result: *anyopaque) void;

/// A native function that calls a handler.
pub const Closure = struct {
    /// Bytes its entry reserves. The stub's context points here.
    scratch: usize,

    plan: *const Plan,
    handler: Handler,
    data: ?*anyopaque,

    /// The function's address.
    code: usize,

    pub fn make(a: Allocator, stubs: *Stubs, plan: *const Plan, handler: Handler, data: ?*anyopaque) error{OutOfMemory}!*Closure {
        std.debug.assert(plan.platform == platform.?);
        const c = try a.create(Closure);
        errdefer a.destroy(c);
        var scratch = plan.args.len * @sizeOf(usize) + plan.ret_size + 16;
        for (plan.args) |arg| if (arg == .value) {
            scratch = std.mem.alignForward(usize, scratch, 16) + argSize(arg.value);
        }
        c.* = .{ .scratch = std.mem.alignForward(usize, scratch, 16), .plan = plan, .handler = handler, .data = data, .code = 0 };
        c.code = try stubs.make(a, @intFromPtr(&c.scratch), @intFromPtr(&native.skry_dyn_entry));
        return c;
    }

    /// Only once nothing can call it.
    pub fn destroy(c: *Closure, a: Allocator, stubs: *Stubs) void {
        stubs.release(a, c.code);
        a.destroy(c);
    }
};

fn argSize(moves: []const Plan.Move) usize {
    var n: usize = 0;
    for (moves) |m| n = @max(n, m.offset + m.size);
    return n;
}

fn dispatch(f: *native.Frame) callconv(.c) void {
    const c: *Closure = @fieldParentPtr("scratch", @as(*usize, @ptrFromInt(f.ctx)));
    const p = c.plan;
    f.ret_int = @splat(0);
    f.x87 = 0;
    f.pop = p.pop;
    const ptrs: [*]*anyopaque = @ptrCast(@alignCast(f.scratch));
    var at: usize = p.args.len * @sizeOf(usize);
    var result: *anyopaque = undefined;
    if (p.ret == .sret) {
        const where = word(f, p.ret.sret);
        result = @ptrFromInt(where);
        f.ret_int[0] = where;
    } else {
        at = std.mem.alignForward(usize, at, 16);
        result = f.scratch + at;
        at += p.ret_size;
    }
    for (p.args, 0..) |arg, i| switch (arg) {
        .value => |moves| {
            at = std.mem.alignForward(usize, at, 16);
            const to = f.scratch + at;
            at += argSize(moves);
            for (moves) |m| {
                const from: [*]const u8 = switch (m.to) {
                    .int => |r| std.mem.asBytes(&f.int[r]),
                    .float => |r| if (native.floats > 0) std.mem.asBytes(&f.float[r]) else unreachable,
                    .stack => |s| f.stack + s,
                    .x87 => unreachable,
                };
                @memcpy(to[m.offset..][0..m.size], from[0..m.size]);
            }
            ptrs[i] = to;
        },
        .ref => |r| ptrs[i] = @ptrFromInt(word(f, r.to)),
    };
    c.handler(c.data, ptrs[0..p.args.len], result);
    if (p.ret == .value) for (p.ret.value) |m| {
        const from = @as([*]const u8, @ptrCast(result)) + m.offset;
        switch (m.to) {
            .int => |r| @memcpy(std.mem.asBytes(&f.ret_int[r])[0..m.size], from[0..m.size]),
            .float => |r| @memcpy(std.mem.asBytes(&f.ret_float[r])[0..m.size], from[0..m.size]),
            .x87 => {
                @memcpy(std.mem.asBytes(&f.ret_float[0])[0..m.size], from[0..m.size]);
                f.x87 = if (m.size == 4) 1 else 2;
            },
            .stack => unreachable,
        }
    }
}

fn word(f: *const native.Frame, at: Plan.Loc) usize {
    return switch (at) {
        .int => |i| f.int[i],
        .stack => |s| std.mem.readInt(usize, (f.stack + s)[0..@sizeOf(usize)], .little),
        .float, .x87 => unreachable,
    };
}

comptime {
    if (platform != null) @export(&dispatch, .{ .name = "skry_dyn_dispatch", .visibility = .hidden });
}

test {
    _ = Plan;
    _ = Value;
    _ = copy;
    _ = json;
    _ = Wrapper;
    _ = @import("tests.zig");
    _ = @import("tests_json.zig");
    _ = @import("tests_any.zig");
}
