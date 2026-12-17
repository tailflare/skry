//! Checks dyn against Zig's own calls. Anything Zig can't do is in oracle.c.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

const dyn = @import("skry_dyn");
const skry = @import("skry_lang");
const unit = @import("unit");
const Dyn = unit.Dyn;
const cc = unit.skry;

fn mixed(a: i8, b: f64, c: u16, d: f32, e: i64, f: Dyn.Pair, g: Dyn.Small) callconv(.c) f64 {
    return @as(f64, @floatFromInt(a)) + b + @as(f64, @floatFromInt(c)) + d + @as(f64, @floatFromInt(e)) + @as(f64, @floatFromInt(f.a)) + f.b + @as(f64, @floatFromInt(g.x)) + @as(f64, @floatFromInt(g.y));
}

fn many(a: u32, b: f64, c: u64, d: f32, e: i16, f: f64, g: u8, h: f64, i: u32, j: f64, k: i64, l: f64, m: u32, n: f32, o: Dyn.Small, p: Dyn.Floats) callconv(.c) f64 {
    const ints: f64 = @floatFromInt(@as(i64, a) + @as(i64, @intCast(c)) + e + g + i + k + m + o.x + o.y);
    return ints + b * 2 + d * 3 + f * 5 + h * 7 + j * 11 + l * 13 + n * 17 + p.x * 19 + p.y * 23 + p.z * 29;
}

fn pairs(p: Dyn.Pair, q: Dyn.Floats, o: Dyn.Odd) callconv(.c) Dyn.Pair {
    return .{ .a = p.a + o.a + o.b * 2 + o.c * 3, .b = p.b + q.x + q.y * 2 + q.z * 3 };
}

fn big(b: Dyn.Big, n: i32) callconv(.c) Dyn.Big {
    return .{ .a = b.c, .b = b.b +% @as(u64, @bitCast(@as(i64, n))), .c = b.a };
}

fn small(s: Dyn.Small) callconv(.c) Dyn.Small {
    return .{ .x = s.x +% 1, .y = -s.y };
}

fn empties(_: Dyn.Empty, n: u32, b: unit.skry.Opt(Dyn.Empty), m: u8) callconv(.c) unit.skry.Opt(Dyn.Empty) {
    // Zig's fast arm64 builds break `if (x) .from(y) else .none` here
    return .{ .value = .{}, .has = b.get() != null and n == 1 << 20 and m == 200 };
}

fn floats(f: Dyn.Floats) callconv(.c) Dyn.Floats {
    return .{ .x = f.z, .y = f.y * 2, .z = f.x };
}

fn widen(x: i8, y: u16) callconv(.c) i64 {
    return @as(i64, x) * 100000 + y;
}

fn stdcall(a: Dyn.Small, f: f32) callconv(cc.stdcall) f32 {
    return f * 2 + @as(f32, @floatFromInt(a.y));
}

fn fastcall(a: u32, b: u64, c: u8, d: u32) callconv(cc.fastcall) u32 {
    return a + @as(u32, @intCast(b)) * 2 + c * 3 + d * 5;
}

fn thiscallBig(self: *u32, add: u32) callconv(cc.thiscall) Dyn.Big {
    return .{ .a = self.*, .b = add, .c = self.* + add };
}

var nothings: u32 = 0;

fn nothing() callconv(.c) void {
    nothings += 1;
}

var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
var checked: ?skry.Unit = null;

fn unitOf() !*const skry.Unit {
    if (checked == null) {
        var diagnostics: std.ArrayList(skry.CheckDiagnostic) = .empty;
        checked = try skry.check(arena.allocator(), &.{.{ .path = "dyn.skry", .source = @embedFile("dyn.skry") }}, .{}, &diagnostics);
    }
    return &checked.?;
}

fn planOf(name: []const u8, rest: []const []const u8) !dyn.Plan {
    const u = try unitOf();
    var types: [4]skry.Unit.TypeId = undefined;
    for (rest, 0..) |r, i| types[i] = u.decl(u.find(r).?).kind.alias;
    const sig = u.decl(u.find(name).?).kind.function.signature;
    return dyn.Plan.make(arena.allocator(), u, sig, u.variant(dyn.platform.?, &.{}).?, types[0..rest.len]);
}

fn read(comptime T: type, p: *const anyopaque) T {
    return std.mem.bytesToValue(T, @as([*]const u8, @ptrCast(p))[0..@sizeOf(T)]);
}

/// Calls `f` directly, through `dyn.call`, as a closure, and as both. All four should match.
fn check(comptime name: []const u8, comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) !void {
    const F = @TypeOf(f);
    const R = @typeInfo(F).@"fn".return_type.?;
    const Args = @TypeOf(args);
    const plan = try planOf("Dyn." ++ name, &.{});
    var copy = args;
    var ptrs: [args.len]*const anyopaque = undefined;
    inline for (0..args.len) |i| ptrs[i] = @ptrCast(&copy[i]);

    const want: R = @call(.auto, f, args);
    var got: R = undefined;
    dyn.call(&plan, @intFromPtr(&f), &ptrs, &got);
    try testing.expectEqual(want, got);

    const H = struct {
        fn handle(_: ?*anyopaque, in: []const *anyopaque, result: *anyopaque) void {
            var a: Args = undefined;
            inline for (0..a.len) |i| a[i] = read(@TypeOf(a[i]), in[i]);
            const r: R = @call(.auto, f, a);
            @as(*align(1) R, @ptrCast(result)).* = r;
        }
    };
    var stubs: dyn.Stubs = .{};
    defer stubs.deinit(testing.allocator);
    const closure = try dyn.Closure.make(testing.allocator, &stubs, &plan, &H.handle, null);
    defer closure.destroy(testing.allocator, &stubs);
    const native: *const F = @ptrFromInt(closure.code);
    try testing.expectEqual(want, @call(.auto, native, args));

    var again: R = undefined;
    dyn.call(&plan, closure.code, &ptrs, &again);
    try testing.expectEqual(want, again);
}

test "C calls, registers and stack" {
    try check("mixed", mixed, .{ -3, 1.5, 700, 0.25, -1 << 40, .{ .a = -9, .b = 2.5 }, .{ .x = 200, .y = -300 } });
    try check("many", many, .{ 1, 2.5, 3 << 33, 4.5, -5, 6.25, 7, 8.5, 9, 10.75, -11, 12.5, 13, 14.5, .{ .x = 15, .y = -16 }, .{ .x = 0.5, .y = 1.5, .z = 2.5 } });
    try check("widen", widen, .{ -7, 65000 });
    nothings = 0;
    try check("nothing", nothing, .{});
    try testing.expectEqual(4, nothings);
}

test "aggregates in and out" {
    try check("pairs", pairs, .{ .{ .a = 5, .b = 0.5 }, .{ .x = 1, .y = 2, .z = 3 }, .{ .a = 1, .b = 2, .c = 3 } });
    try check("big", big, .{ .{ .a = 1, .b = 2, .c = 3 }, -4 });
    try check("small", small, .{.{ .x = 255, .y = 9 }});
    try check("empties", empties, .{ .{}, 1 << 20, .from(Dyn.Empty{}), 200 });
    try testing.expect(empties(.{}, 1 << 20, .from(Dyn.Empty{}), 200).get() != null);
    try check("empties", empties, .{ .{}, 1 << 20, .none, 200 });
    try check("floats", floats, .{.{ .x = 1.5, .y = 2.5, .z = 3.5 }});
}

test "x86's conventions" {
    try check("stdcall", stdcall, .{ .{ .x = 1, .y = -2 }, 1.25 });
    try check("fastcall", fastcall, .{ 1, 2, 3, 4 });
    // windows-gnu's LLVM passes the result pointer in ECX, unlike MSVC's methods
    if (builtin.cpu.arch == .x86 and builtin.os.tag == .windows and builtin.abi != .msvc) return;
    var count: u32 = 10;
    try check("thiscallBig", thiscallBig, .{ &count, 7 });
}

extern var dyn_system_at: usize;
extern var dyn_thiscall_at: usize;
extern fn dyn_call_system(f: usize) u64;
extern fn dyn_call_thiscall(f: usize, self: *u32) u32;
extern fn dyn_sum(n: u32, ...) callconv(.c) f64;

test "x86's conventions with an 8-aligned struct, against C's" {
    const system = try planOf("Dyn.system", &.{});
    const n: u32 = 3;
    const pair: Dyn.Pair = .{ .a = 4, .b = 5 };
    var got: u64 = undefined;
    dyn.call(&system, dyn_system_at, &.{ &n, &pair }, &got);
    try testing.expectEqual(12, got);
    const S = struct {
        fn handle(_: ?*anyopaque, in: []const *anyopaque, result: *anyopaque) void {
            const p = read(Dyn.Pair, in[1]);
            @as(*align(1) u64, @ptrCast(result)).* = read(u32, in[0]) + @as(u64, @intCast(p.a)) + @as(u64, @intFromFloat(p.b));
        }
    };
    var stubs: dyn.Stubs = .{};
    defer stubs.deinit(testing.allocator);
    const closure = try dyn.Closure.make(testing.allocator, &stubs, &system, &S.handle, null);
    defer closure.destroy(testing.allocator, &stubs);
    try testing.expectEqual(12, dyn_call_system(closure.code));

    const thiscall = try planOf("Dyn.thiscall", &.{});
    var count: u32 = 10;
    const self: *u32 = &count;
    const add: u32 = 1;
    const far: Dyn.Pair = .{ .a = 100, .b = 0 };
    var sum: u32 = undefined;
    dyn.call(&thiscall, dyn_thiscall_at, &.{ @ptrCast(&self), &add, &far }, &sum);
    try testing.expectEqual(111, sum);
    const T = struct {
        fn handle(_: ?*anyopaque, in: []const *anyopaque, result: *anyopaque) void {
            const s = read(*u32, in[0]);
            @as(*align(1) u32, @ptrCast(result)).* = s.* + read(u32, in[1]) + @as(u32, @intCast(read(Dyn.Pair, in[2]).a));
        }
    };
    const method = try dyn.Closure.make(testing.allocator, &stubs, &thiscall, &T.handle, null);
    defer method.destroy(testing.allocator, &stubs);
    try testing.expectEqual(111, dyn_call_thiscall(method.code, &count));
}

test "a variadic call" {
    const plan = try planOf("Dyn.sum", &.{ "Dyn.I32", "Dyn.F64", "Dyn.I32", "Dyn.F64" });
    const n: u32 = 2;
    const values = [_]i32{ -7, 3 };
    const halves = [_]f64{ 2.5, 0.25 };
    var got: f64 = undefined;
    dyn.call(&plan, @intFromPtr(&dyn_sum), &.{ &n, &values[0], &halves[0], &values[1], &halves[1] }, &got);
    try testing.expectEqual(-1.25, got);
}

test "Windows walks the stack through a call and a closure, as exceptions need" {
    if (builtin.os.tag != .windows or builtin.cpu.arch == .x86) return error.SkipZigTest;
    const S = struct {
        extern "kernel32" fn RtlCaptureStackBackTrace(skip: u32, most: u32, out: [*]usize, hash: ?*u32) callconv(.winapi) u16;

        var from: usize = 0;
        var found: bool = false;

        fn handle(_: ?*anyopaque, _: []const *anyopaque, _: *anyopaque) void {
            var all: [62]usize = undefined;
            const n = RtlCaptureStackBackTrace(0, all.len, &all, null);
            found = std.mem.indexOfScalar(usize, all[0..n], from) != null;
        }

        noinline fn go(plan: *const dyn.Plan, target: usize) void {
            from = @returnAddress();
            var none: u8 = 0;
            dyn.call(plan, target, &.{}, &none);
        }
    };
    const plan = try planOf("Dyn.nothing", &.{});
    var stubs: dyn.Stubs = .{};
    defer stubs.deinit(testing.allocator);
    const closure = try dyn.Closure.make(testing.allocator, &stubs, &plan, &S.handle, null);
    defer closure.destroy(testing.allocator, &stubs);
    S.go(&plan, closure.code);
    try testing.expect(S.found);
}
