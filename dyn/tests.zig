//! Plans for every platform. Real calls are tested in tests/dyn.

const std = @import("std");
const testing = std.testing;

const skry = @import("skry_lang");
const Unit = skry.Unit;
const Plan = @import("Plan.zig");

const source =
    \\namespace T;
    \\struct Pair { a: i32, b: f64 }
    \\struct Floats { x: f32, y: f32, z: f32 }
    \\struct Big { a: u64, b: u64, c: u64 }
    \\struct Small { x: u8, y: i16 }
    \\[Export("t.dll")] fn pair(p: Pair) Pair;
    \\[Export("t.dll")] fn floats(f: Floats) Floats;
    \\[Export("t.dll")] fn big(b: Big) Big;
    \\[Export("t.dll")] fn small(s: Small, n: i8) Small;
    \\[Stdcall, Export("t.dll")] fn std(a: u32, d: f64) f32;
    \\[Fastcall, Export("t.dll")] fn fast(a: u32, b: u64, c: u8) u32;
    \\[Thiscall, Export("t.dll")] fn method(self: *u8, a: u32) Big;
    \\[Export("t.dll")] fn print(format: cstring, ...) i32;
    \\struct Span { lo: u32, hi: u32 }
    \\[Virtual, System] trait Thing { fn span(n: u32) Span; fn count() u32; }
    \\[Virtual, Thiscall] trait Shape { fn span(n: u32) Span; }
    \\struct Body { table: usize, [Slot(3)] fn span(n: u32) Span; [Slot(4)] fn count(n: u32) u32; }
;

const Checked = struct {
    arena: std.heap.ArenaAllocator,
    unit: Unit,

    fn plan(c: *Checked, name: []const u8, platform: Unit.Platform, rest: []const []const u8) !Plan {
        const d = c.unit.decl(c.unit.find(name).?);
        var types: [4]Unit.TypeId = undefined;
        for (rest, 0..) |r, i| types[i] = c.unit.decl(c.unit.find(r).?).kind.alias;
        return Plan.make(c.arena.allocator(), &c.unit, d.kind.function.signature, c.unit.variant(platform, &.{}).?, types[0..rest.len]);
    }

    /// Plans trait `name`'s function `index` as a method.
    fn method(c: *Checked, name: []const u8, index: usize, platform: Unit.Platform) !Plan {
        const t = c.unit.decl(c.unit.find(name).?).kind.trait;
        return Plan.method(c.arena.allocator(), &c.unit, t.functions[index].signature, c.unit.variant(platform, &.{}).?);
    }
};

fn checked() !Checked {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var diagnostics: std.ArrayList(skry.CheckDiagnostic) = .empty;
    const unit = skry.check(arena.allocator(), &.{.{ .path = "t.skry", .source = source ++ "type F64 = f64; type I32 = i32;" }}, .{}, &diagnostics) catch |err| {
        for (diagnostics.items) |d| std.debug.print("{d}: {s}\n", .{ d.at, d.message });
        return err;
    };
    return .{ .arena = arena, .unit = unit };
}

fn expectMoves(want: []const Plan.Move, got: Plan.Arg) !void {
    try testing.expectEqualSlices(Plan.Move, want, got.value);
}

test "System V x64 splits a pair across an int and a float register, and returns a big one through RDI" {
    var c = try checked();
    defer c.arena.deinit();
    const p = try c.plan("T.pair", .linux_x64, &.{});
    try expectMoves(&.{
        .{ .offset = 0, .size = 8, .to = .{ .int = 0 }, .width = 8 },
        .{ .offset = 8, .size = 8, .to = .{ .float = 0 }, .width = 8 },
    }, p.args[0]);
    try testing.expectEqual(Plan.Loc{ .float = 0 }, p.ret.value[1].to);
    const b = try c.plan("T.big", .macos_x64, &.{});
    try testing.expectEqual(Plan.Loc{ .int = 0 }, b.ret.sret);
    try testing.expectEqual(24, b.args[0].value[0].size);
    try testing.expectEqual(Plan.Loc{ .stack = 0 }, b.args[0].value[0].to);
}

test "Windows x64 passes 16 bytes as a pointer to a copy and returns them through RCX" {
    var c = try checked();
    defer c.arena.deinit();
    const p = try c.plan("T.pair", .windows_x64, &.{});
    try testing.expectEqual(Plan.Loc{ .int = 0 }, p.ret.sret);
    try testing.expectEqual(Plan.Loc{ .int = 1 }, p.args[0].ref.to);
    const s = try c.plan("T.small", .windows_x64, &.{});
    try expectMoves(&.{.{ .offset = 0, .size = 4, .to = .{ .int = 0 }, .width = 8 }}, s.args[0]);
    try expectMoves(&.{.{ .offset = 0, .size = 1, .to = .{ .int = 1 }, .width = 8, .signed = true }}, s.args[1]);
}

test "Windows x64 puts a variadic float in both registers" {
    var c = try checked();
    defer c.arena.deinit();
    const p = try c.plan("T.print", .windows_x64, &.{"T.F64"});
    try testing.expectEqual(2, p.args[1].value.len);
    try testing.expectEqual(Plan.Loc{ .float = 1 }, p.args[1].value[0].to);
    try testing.expectEqual(Plan.Loc{ .int = 1 }, p.args[1].value[1].to);
}

test "arm64 passes three floats in three float registers, and macOS variadics on the stack" {
    var c = try checked();
    defer c.arena.deinit();
    const p = try c.plan("T.floats", .linux_arm64, &.{});
    try testing.expectEqual(3, p.args[0].value.len);
    try testing.expectEqual(Plan.Loc{ .float = 2 }, p.args[0].value[2].to);
    try testing.expectEqual(3, p.ret.value.len);
    try testing.expectEqual(Plan.Loc{ .int = 8 }, (try c.plan("T.big", .windows_arm64, &.{})).ret.sret);
    const v = try c.plan("T.print", .macos_arm64, &.{ "T.I32", "T.F64" });
    try testing.expectEqual(Plan.Loc{ .stack = 0 }, v.args[1].value[0].to);
    try testing.expectEqual(Plan.Loc{ .stack = 8 }, v.args[2].value[0].to);
    const l = try c.plan("T.print", .linux_arm64, &.{ "T.I32", "T.F64" });
    try testing.expectEqual(Plan.Loc{ .float = 0 }, l.args[2].value[0].to);
}

test "x86 pops what stdcall and fastcall take, and Linux's cdecl its hidden pointer" {
    var c = try checked();
    defer c.arena.deinit();
    const s = try c.plan("T.std", .windows_x86, &.{});
    try testing.expectEqual(12, s.pop);
    try testing.expectEqual(Plan.Loc.x87, s.ret.value[0].to);
    const f = try c.plan("T.fast", .windows_x86, &.{});
    try testing.expectEqual(Plan.Loc{ .int = 0 }, f.args[0].value[0].to);
    try testing.expectEqual(Plan.Loc{ .stack = 0 }, f.args[1].value[0].to);
    try testing.expectEqual(Plan.Loc{ .int = 1 }, f.args[2].value[0].to);
    try testing.expectEqual(8, f.pop);
    try testing.expectEqual(4, (try c.plan("T.big", .linux_x86, &.{})).pop);
    try testing.expectEqual(0, (try c.plan("T.big", .windows_x86, &.{})).pop);
    const small = try c.plan("T.small", .windows_x86, &.{});
    try testing.expectEqual(Plan.Loc{ .int = 0 }, small.ret.value[0].to);
    try testing.expect((try c.plan("T.small", .linux_x86, &.{})).ret == .sret);
}

test "a plan frees what it holds" {
    var c = try checked();
    defer c.arena.deinit();
    const d = c.unit.decl(c.unit.find("T.small").?);
    for (Unit.Platform.all) |platform| {
        const p = try Plan.make(testing.allocator, &c.unit, d.kind.function.signature, c.unit.variant(platform, &.{}).?, &.{});
        p.deinit(testing.allocator);
    }
}

test "a method's struct comes back through a pointer after its object, on Windows" {
    var c = try checked();
    defer c.arena.deinit();
    const x64 = try c.method("T.Thing", 0, .windows_x64);
    try testing.expectEqual(2, x64.args.len);
    try testing.expectEqual(Plan.Loc{ .int = 0 }, x64.args[0].value[0].to);
    try testing.expectEqual(Plan.Loc{ .int = 1 }, x64.ret.sret);
    try testing.expectEqual(Plan.Loc{ .int = 2 }, x64.args[1].value[0].to);
    try testing.expectEqual(8, x64.ret_size);
    const arm = try c.method("T.Thing", 0, .windows_arm64);
    try testing.expectEqual(Plan.Loc{ .int = 1 }, arm.ret.sret);
    // stdcall: everything on the stack, all popped
    const x86 = try c.method("T.Thing", 0, .windows_x86);
    try testing.expectEqual(Plan.Loc{ .stack = 0 }, x86.args[0].value[0].to);
    try testing.expectEqual(Plan.Loc{ .stack = 4 }, x86.ret.sret);
    try testing.expectEqual(Plan.Loc{ .stack = 8 }, x86.args[1].value[0].to);
    try testing.expectEqual(12, x86.pop);
    // thiscall: the object in ECX, the rest on the stack
    const this = try c.method("T.Shape", 0, .windows_x86);
    try testing.expectEqual(Plan.Loc{ .int = 0 }, this.args[0].value[0].to);
    try testing.expectEqual(Plan.Loc{ .stack = 0 }, this.ret.sret);
    try testing.expectEqual(Plan.Loc{ .stack = 4 }, this.args[1].value[0].to);
    try testing.expectEqual(8, this.pop);
}

test "a C++ function's struct goes after its object" {
    var c = try checked();
    defer c.arena.deinit();
    const a = c.arena.allocator();
    const u = &c.unit;
    const windows = u.variant(.windows_x64, &.{}).?;
    const span = u.decl(u.find("T.Body.span").?).kind.function;
    const p = try Plan.function(a, u, span, windows);
    try testing.expectEqual(Plan.Loc{ .int = 0 }, p.args[0].value[0].to);
    try testing.expectEqual(Plan.Loc{ .int = 1 }, p.ret.sret);
    try testing.expectEqual(Plan.Loc{ .int = 2 }, p.args[1].value[0].to);
    try testing.expectEqual(8, p.ret_size);
    // A detour's data comes before the object
    const detour = try Plan.functionWithData(a, u, span, windows);
    try testing.expectEqual(Plan.Loc{ .int = 1 }, detour.args[1].value[0].to);
    try testing.expectEqual(Plan.Loc{ .int = 2 }, detour.ret.sret);
    try testing.expectEqual(Plan.Loc{ .int = 3 }, detour.args[2].value[0].to);
    const count = try Plan.function(a, u, u.decl(u.find("T.Body.count").?).kind.function, windows);
    try testing.expectEqual(Plan.Loc{ .int = 0 }, count.ret.value[0].to);
    const linux = try Plan.function(a, u, span, u.variant(.linux_x64, &.{}).?);
    try testing.expectEqual(Plan.Loc{ .int = 0 }, linux.ret.value[0].to);
}

test "a method's scalar, and its struct off Windows, come back as a function's" {
    var c = try checked();
    defer c.arena.deinit();
    const count = try c.method("T.Thing", 1, .windows_x64);
    try testing.expectEqual(Plan.Loc{ .int = 0 }, count.ret.value[0].to);
    const linux = try c.method("T.Thing", 0, .linux_x64);
    try testing.expectEqual(Plan.Loc{ .int = 0 }, linux.ret.value[0].to);
    try testing.expectEqual(Plan.Loc{ .int = 1 }, linux.args[1].value[0].to);
}
