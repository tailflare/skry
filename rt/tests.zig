//! Tests skry_rt through its export, like another language would.

const std = @import("std");
const testing = std.testing;

const rt = @import("root.zig");
const api = @import("api");
const skry = api.skry;
const lang = @import("skry_lang");
const R = api.SkryRt;
const rtz = @import("skry_rt_zig");

const source =
    \\namespace T;
    \\[Locates, On(fn, static)] attribute At { n: u32 }
    \\struct Point { x: i32, y: f32 }
    \\enum Mode: u8 { off, on }
    \\bitfield Flags: u8 { a: bool, b: u8: 3, const both: Flags = { a: true, b: 5 }, const all: Flags = 0xff }
    \\struct Holder { p: Point, mode: Mode, name: cstring, items: []u16, next: ?*Holder, flags: Flags }
    \\const origin: Point = { x: 3, y: -1.5 };
    \\const title: string = "hi";
    \\const primes: []const u32 = { 2, 3, 5 };
    \\attribute Tag { n: u32 }
    \\attribute Note { text: string, more: ?string }
    \\[Tag(x86: 7, 8), At(1), Note("sums")] fn add(a: i32, b: i32) i32;
    \\[At(2)] static counter: u32;
    \\type Callback = fn(x: i32) i32;
    \\type Ended = fn() void;
    \\[At(3)] fn symbol(scale: i32, name: cstring) ?*u8;
    \\[Loads(symbol)] namespace Ops { fn scaled(x: i32) i32; fn gone() void; }
    \\trait Thing: Owned { fn get() u32; fn child() ?Thing; }
    \\struct Lent { name: string, n: u32 }
;

const Point = extern struct { x: i32, y: f32 };
const Holder = extern struct {
    p: Point,
    mode: u8,
    name: ?[*:0]const u8,
    items: extern struct { ptr: ?[*]u16, len: usize },
    next: ?*Holder,
    flags: u8,
};

fn add(a: i32, b: i32) callconv(.c) i32 {
    return a + b;
}

var counter: u32 = 41;

var scale: i32 = 0;

fn scaled(x: i32) callconv(.c) i32 {
    return x * scale;
}

/// Finds `scaled` by name, and remembers the scale.
fn symbol(by: i32, name: [*:0]const u8) callconv(.c) ?*anyopaque {
    scale = by;
    return if (std.mem.eql(u8, std.mem.span(name), "scaled")) @ptrCast(@constCast(&scaled)) else null;
}

/// Finds `add`, `counter` and `symbol` by their `At`'s number.
const Finder = struct {
    pub fn locate(_: *Finder, unit: R.Unit, decl: []const u8, attribute: u32) usize {
        var v: R.Value = undefined;
        var n: u64 = 0;
        if (unit.argument(decl, attribute, "n", &v) != .ok or unit.uint(v, &n) != .ok) return 0;
        return switch (n) {
            1 => @intFromPtr(&add),
            2 => @intFromPtr(&counter),
            3 => @intFromPtr(&symbol),
            else => 0,
        };
    }
};

const Loaded = struct {
    runtime: R.Runtime,
    unit: R.Unit,

    fn deinit(l: Loaded) void {
        l.runtime.drop();
    }

    fn typeNamed(l: Loaded, name: []const u8) !R.Type {
        var t: R.Type = undefined;
        try ok(l.unit.type_named(name, &t));
        return t;
    }

    fn field(l: Loaded, v: R.Value, name: []const u8) !R.Value {
        var out: R.Value = undefined;
        try ok(l.unit.field(v, name, &out));
        return out;
    }

    fn int(l: Loaded, v: R.Value) !i64 {
        var n: i64 = 0;
        try ok(l.unit.int(v, &n));
        return n;
    }
};

fn ok(s: R.Status) !void {
    if (s != .ok) {
        std.debug.print("status {d}\n", .{@backingInt(s)});
        return error.NotOk;
    }
}

fn at(t: R.Type, address: usize) R.Value {
    return .{ .type = t, .address = address, .count = .none };
}

fn loaded() !Loaded {
    const runtime = rt.skry_rt();
    if (runtime.table == null) return error.OutOfMemory;
    errdefer runtime.drop();
    const sources = [_]R.Source{.{ .path = .from("t.skry"), .text = .from(source) }};
    var problems: skry.String = .empty;
    const unit = runtime.load(&sources, &.{}, &.{}, &problems);
    if (unit.table == null) {
        std.debug.print("{s}\n", .{problems.slice()});
        return error.LoadFailed;
    }
    return .{ .runtime = runtime, .unit = unit };
}

test "a unit that fails to check says why" {
    const runtime = rt.skry_rt();
    defer runtime.drop();
    const sources = [_]R.Source{.{ .path = .from("bad.skry"), .text = .from("struct A { x: Missing }") }};
    var problems: skry.String = .empty;
    try testing.expectEqual(null, runtime.load(&sources, &.{}, &.{}, &problems).table);
    try testing.expect(std.mem.indexOf(u8, problems.slice(), "bad.skry:1:") != null);
    try testing.expect(std.mem.indexOf(u8, problems.slice(), "Missing") != null);
}

test "a unit uses a library given as its .skb" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    const lib = try lang.check(a, &.{.{ .path = "l.skry", .source = "namespace L;\nstruct P { x: u32, y: u32 }" }}, .{ .name = "L" }, &diagnostics);
    var text: std.Io.Writer.Allocating = .init(a);
    try lang.skb.write(a, lib, &text.writer);
    const runtime = rt.skry_rt();
    defer runtime.drop();
    const sources = [_]R.Source{.{ .path = .from("t.skry"), .text = .from("namespace T;\nstruct Uses { p: L.P, n: u8 }") }};
    const libraries = [_]R.Library{.{ .name = .from("L"), .skb = .from(text.written()) }};
    var problems: skry.String = .empty;
    const unit = runtime.load(&sources, &libraries, &.{}, &problems);
    errdefer std.debug.print("{s}\n", .{problems.slice()});
    try testing.expect(unit.table != null);
    const l: Loaded = .{ .runtime = runtime, .unit = unit };
    try testing.expectEqual(12, unit.size_of(try l.typeNamed("T.Uses")));
    try testing.expectEqual(8, unit.size_of(try l.typeNamed("L.P")));
}

test "types and values by name" {
    const l = try loaded();
    defer l.deinit();
    const u = l.unit;
    const holder = try l.typeNamed("T.Holder");
    try testing.expectEqual(R.Kind.@"struct", u.kind(holder));
    try testing.expectEqualStrings("T.Holder", u.type_name(holder));
    try testing.expectEqual(@sizeOf(Holder), u.size_of(holder));
    try testing.expectEqual(6, u.field_count(holder));
    try testing.expectEqualStrings("mode", u.field_name(holder, 1));
    try testing.expectEqualStrings("on", u.member_name(try l.typeNamed("T.Mode"), 1));

    var items = [_]u16{ 7, 8 };
    var next: Holder = std.mem.zeroes(Holder);
    next.p.x = 99;
    var h: Holder = .{ .p = .{ .x = -4, .y = 0.5 }, .mode = 1, .name = "hero", .items = .{ .ptr = &items, .len = 2 }, .next = &next, .flags = 1 | (5 << 1) };
    const v = at(holder, @intFromPtr(&h));

    const x = try l.field(try l.field(v, "p"), "x");
    try testing.expectEqual(-4, try l.int(x));
    try ok(u.set_int(x, 12));
    try testing.expectEqual(12, h.p.x);
    var out: R.Value = undefined;
    try testing.expectEqual(R.Status.missing, u.field(try l.field(v, "p"), "z", &out));
    try testing.expectEqual(R.Status.wrong_kind, u.field(x, "x", &out));
    try testing.expectEqual(R.Status.missing, u.field(at(holder, 0), "p", &out));

    var name: skry.String = .empty;
    try ok(u.member(try l.field(v, "mode"), &name));
    try testing.expectEqualStrings("on", name.slice());
    try ok(u.text(try l.field(v, "name"), &name));
    try testing.expectEqualStrings("hero", name.slice());
    var n: i64 = 0;
    try ok(u.bits(try l.field(v, "flags"), "b", &n));
    try testing.expectEqual(5, n);

    const list = try l.field(v, "items");
    var len: u64 = 0;
    try ok(u.len(list, &len));
    try testing.expectEqual(2, len);
    try ok(u.element(list, 1, &out));
    try testing.expectEqual(8, try l.int(out));

    var inside: R.Value = undefined;
    try ok(u.some(try l.field(v, "next"), &inside));
    try ok(u.deref(inside, &out));
    try testing.expectEqual(99, try l.int(try l.field(try l.field(out, "p"), "x")));
}

test "constants are held by the unit" {
    const l = try loaded();
    defer l.deinit();
    const u = l.unit;
    var v: R.Value = undefined;
    var x: f64 = 0;
    try ok(u.constant("T.origin", &v));
    try ok(u.float(try l.field(v, "y"), &x));
    try testing.expectEqual(-1.5, x);
    var s: skry.String = .empty;
    try ok(u.constant("T.title", &v));
    try ok(u.text(v, &s));
    try testing.expectEqualStrings("hi", s.slice());
    var item: R.Value = undefined;
    var n: u64 = 0;
    try ok(u.constant("T.primes", &v));
    try ok(u.element(v, 2, &item));
    try ok(u.uint(item, &n));
    try testing.expectEqual(5, n);
    // Declared inside a bitfield
    var bits: i64 = 0;
    try ok(u.constant("T.Flags.both", &v));
    try ok(u.bits(v, "b", &bits));
    try testing.expectEqual(5, bits);
    try testing.expectEqual(1 | (5 << 1), @as(*const u8, @ptrFromInt(v.address)).*);
    try ok(u.constant("T.Flags.all", &v));
    try testing.expectEqual(0xff, @as(*const u8, @ptrFromInt(v.address)).*);
}

test "located functions and statics through a locator" {
    const l = try loaded();
    defer l.deinit();
    const u = l.unit;
    var finder: Finder = .{};
    try ok(l.runtime.set_locator("At", .from(&finder)));
    var f: R.Function = .none;
    try ok(u.function("T.add", &f));
    var a: i32 = 40;
    var b: i32 = 2;
    var result: i32 = 0;
    const args = [_]*anyopaque{ &a, &b };
    try ok(f.call(&args, &result));
    try testing.expectEqual(42, result);

    var v: R.Value = undefined;
    var n: u64 = 0;
    try ok(u.static_named("T.counter", &v));
    try ok(u.uint(v, &n));
    try testing.expectEqual(41, n);
    try testing.expectEqual(R.Status.missing, u.function("T.nothing", &f));
}

test "fn values call their handler, and are dropped" {
    const l = try loaded();
    defer l.deinit();
    const H = struct {
        slot: u32 = 99,
        dropped: bool = false,

        pub fn call(h: *@This(), slot: u32, args: [*]const *anyopaque, result: *anyopaque) void {
            h.slot = slot;
            const x = @as(*const i32, @ptrCast(@alignCast(args[0]))).*;
            @as(*i32, @ptrCast(@alignCast(result))).* = x * 3;
        }

        pub fn drop(h: *@This()) void {
            h.dropped = true;
        }
    };
    var h: H = .{};
    var v: R.Value = undefined;
    const w = l.unit.wrap(try l.typeNamed("T.Callback"), .from(&h), &v);
    try testing.expect(w.table != null);
    defer w.drop();
    var data: usize = 0;
    var table: usize = 0;
    try ok(l.unit.pair(v, &data, &table));
    const Table = extern struct {
        drop: *const fn (?*anyopaque) callconv(.c) void,
        call: *const fn (?*anyopaque, i32) callconv(.c) i32,
    };
    const t: *const Table = @ptrFromInt(table);
    try testing.expectEqual(21, t.call(@ptrFromInt(data), 7));
    try testing.expectEqual(0, h.slot);
    t.drop(@ptrFromInt(data));
    try testing.expect(h.dropped);
}

test "what the readable check refuses isn't read, and copies are their own" {
    const l = try loaded();
    defer l.deinit();
    const u = l.unit;
    var p: Point = .{ .x = 1, .y = 2 };
    const Refuse = struct {
        pub fn check(_: *@This(), _: usize, _: usize) bool {
            return false;
        }
    };
    var refuse: Refuse = .{};
    l.runtime.set_readable(.from(&refuse));
    var f: R.Value = undefined;
    const v = at(try l.typeNamed("T.Point"), @intFromPtr(&p));
    try testing.expectEqual(R.Status.unreadable, u.field(v, "x", &f));
    l.runtime.set_readable(.none);
    try testing.expectEqual(1, try l.int(try l.field(v, "x")));

    var copied: R.Value = undefined;
    const c = u.copy(v, &copied);
    try testing.expect(c.table != null);
    defer c.drop();
    p.x = 5;
    try testing.expect(copied.address != v.address);
    try testing.expectEqual(1, try l.int(try l.field(copied, "x")));
}

test "values read from JSON and written as it" {
    const l = try loaded();
    defer l.deinit();
    const u = l.unit;
    const t = try l.typeNamed("T.Holder");
    var problem: skry.String = .empty;
    var v: R.Value = undefined;
    const text =
        \\{"p":{"x":3,"y":-1.5},"mode":"on","name":"example","items":[1,2],"flags":{"a":true,"b":5}}
    ;
    const read = u.from_json(t, text, &v, &problem);
    try testing.expect(read.table != null);
    defer read.drop();
    const h: *const Holder = @ptrFromInt(v.address);
    try testing.expectEqual(3, h.p.x);
    try testing.expectEqual(1, h.mode);
    try testing.expectEqualStrings("example", std.mem.span(h.name.?));
    try testing.expectEqual(2, h.items.ptr.?[1]);
    try testing.expectEqual(null, h.next);
    try testing.expectEqual(1 | (5 << 1), h.flags);

    var json: skry.String = .empty;
    const written = u.to_json(v, &json);
    try testing.expect(written.table != null);
    defer written.drop();
    try testing.expectEqualStrings(text, json.slice());

    try testing.expectEqual(null, u.from_json(t, "{\"p\":{\"x\":\"no\"}}", &v, &problem).table);
    try testing.expectEqualStrings(".p.x: WrongKind", problem.slice());
    try testing.expectEqual(null, u.from_json(t, "{\n,", &v, &problem).table);
    try testing.expectEqualStrings("line 2: not JSON", problem.slice());
}

test "a Loads namespace's functions come from its loader, per load" {
    const l = try loaded();
    defer l.deinit();
    const u = l.unit;
    var finder: Finder = .{};
    try ok(l.runtime.set_locator("At", .from(&finder)));
    var f: R.Function = .none;
    try testing.expectEqual(R.Status.wrong_kind, u.function("T.Ops.scaled", &f));

    var by: i32 = 3;
    var table: R.Table = .none;
    try ok(u.load_table("T.Ops", &.{@ptrCast(&by)}, &table));
    defer table.drop();
    try testing.expectEqual(3, scale);
    try testing.expectEqual(R.Status.missing, table.function("gone", &f));
    try ok(table.function("T.Ops.scaled", &f));
    var x: i32 = 7;
    var result: i32 = 0;
    try ok(f.call(&.{@ptrCast(&x)}, &result));
    try testing.expectEqual(21, result);

    by = 5;
    var again: R.Table = .none;
    try ok(u.load_table("T.Ops", &.{@ptrCast(&by)}, &again));
    defer again.drop();
    try testing.expectEqual(5, scale);
    var not: R.Table = .none;
    try testing.expectEqual(R.Status.wrong_kind, u.load_table("T.symbol", &.{}, &not));
}

test "attribute arguments by platform, one left out none" {
    const l = try loaded();
    defer l.deinit();
    const u = l.unit;
    const add_ = "T.add";
    try testing.expectEqual(3, u.attribute_count(add_));
    try testing.expectEqualStrings("T.Tag", u.attribute_name(add_, 0));
    try testing.expectEqualStrings("T.At", u.attribute_name(add_, 1));
    try testing.expectEqualStrings("", u.attribute_name(add_, 3));

    var v: R.Value = undefined;
    try ok(u.argument(add_, 0, "n", &v));
    try testing.expectEqual(if (@import("builtin").cpu.arch == .x86) 7 else 8, try l.int(v));
    var again: R.Value = undefined;
    try ok(u.argument(add_, 0, "n", &again));
    try testing.expectEqual(v.address, again.address);

    var text: skry.String = .empty;
    try ok(u.argument(add_, 2, "text", &v));
    try ok(u.text(v, &text));
    try testing.expectEqualStrings("sums", text.slice());
    try ok(u.argument(add_, 2, "more", &v));
    try testing.expectEqual(R.Status.missing, u.some(v, &v));
    try testing.expectEqual(R.Status.missing, u.argument(add_, 0, "other", &v));
    try testing.expectEqual(R.Status.missing, u.argument(add_, 5, "n", &v));
}

test "an owner refuses calls once closed, and closing a parent closes its children" {
    var plugin: R.Owner = .{};
    var service: R.Owner = .{ .parent = &plugin };
    try testing.expect(rtz.enter(&service));
    // A call through the child counts for the parent too
    try testing.expectEqual(1, plugin.calls);
    rtz.leave(&service);
    rt.close(&plugin);
    try testing.expect(!rtz.isOpen(&service));
    try testing.expect(!rtz.enter(&service));
    try testing.expectEqual(0, service.calls);
}

test "close waits for another thread's call" {
    var o: R.Owner = .{};
    const Worker = struct {
        var inside: std.atomic.Value(bool) = .init(false);
        var done: std.atomic.Value(bool) = .init(false);

        fn run(owner: *R.Owner) void {
            _ = rtz.enter(owner);
            inside.store(true, .release);
            for (0..200) |_| std.Thread.yield() catch {};
            done.store(true, .release);
            rtz.leave(owner);
        }
    };
    const t = try std.Thread.spawn(.{}, Worker.run, .{&o});
    while (!Worker.inside.load(.acquire)) std.Thread.yield() catch {};
    rt.close(&o);
    try testing.expect(Worker.done.load(.acquire));
    t.join();
}

test "what a closing owner owes is settled gone, and only that" {
    const runtime = rt.skry_rt();
    defer runtime.drop();
    var plugin: R.Owner = .{};
    var service: R.Owner = .{ .parent = &plugin };
    var owed: R.Resolver = .none;
    const p = runtime.promise(4, &owed);
    defer p.drop();
    owed.owed_by(&service);
    var paid: R.Resolver = .none;
    const q = runtime.promise(4, &paid);
    defer q.drop();
    paid.owed_by(&plugin);
    const n: u32 = 9;
    paid.resolve(&n);
    runtime.close(&plugin);
    var got: u8 = 0;
    try testing.expectError(error.gone, p.take(&got));
    try q.take(&got);
    // Settling it late does nothing
    owed.resolve(&n);
}

const Thing = struct {
    n: u32,
    drops: u32 = 0,
    kid: ?*Thing = null,

    const Table = extern struct {
        drop: *const fn (*Thing) callconv(.c) void,
        get: *const fn (*Thing) callconv(.c) u32,
        child: *const fn (*Thing) callconv(.c) Pair,
    };

    const table: Table = .{ .drop = drop, .get = get, .child = child };

    fn drop(t: *Thing) callconv(.c) void {
        t.drops += 1;
    }

    fn get(t: *Thing) callconv(.c) u32 {
        return t.n;
    }

    fn child(t: *Thing) callconv(.c) Pair {
        const k = t.kid orelse return .{};
        return .{ .data = @intFromPtr(k), .table = @intFromPtr(&table) };
    }

    const Pair = extern struct { data: usize = 0, table: usize = 0 };
};

test "a trait object is guarded, what it gives back too, and closed calls give zeros" {
    const l = try loaded();
    defer l.deinit();
    var owner: R.Owner = .{};
    const guards = l.unit.guards(&owner);
    try testing.expect(guards.table != null);
    var kid: Thing = .{ .n = 2 };
    var top: Thing = .{ .n = 1, .kid = &kid };
    var pair: [2]usize = .{ @intFromPtr(&top), @intFromPtr(&Thing.table) };
    try ok(guards.guard(at(try l.typeNamed("T.Thing"), @intFromPtr(&pair))));
    try testing.expect(pair[1] != @intFromPtr(&Thing.table));
    const t: *const Thing.Table = @ptrFromInt(pair[1]);
    const self: *Thing = @ptrFromInt(pair[0]);
    try testing.expectEqual(1, t.get(self));
    const got = t.child(self);
    try testing.expect(got.table != @intFromPtr(&Thing.table));
    const kt: *const Thing.Table = @ptrFromInt(got.table);
    try testing.expectEqual(2, kt.get(@ptrFromInt(got.data)));
    kt.drop(@ptrFromInt(got.data));
    try testing.expectEqual(1, kid.drops);
    // A dropped guard gets reused
    const again = t.child(self);
    try testing.expectEqual(got, again);
    var callback: [2]usize = .{ 0, 0 };
    try testing.expectEqual(R.Status.wrong_kind, guards.guard(at(try l.typeNamed("T.Point"), @intFromPtr(&callback))));
    // Its trait isn't known, so it's left alone
    try testing.expectEqual(R.Status.wrong_kind, guards.guard(at(try l.typeNamed("Skry.Any"), @intFromPtr(&pair))));
    l.runtime.close(&owner);
    try testing.expectEqual(0, t.get(self));
    try testing.expectEqual(Thing.Pair{}, t.child(self));
    guards.drop();
}

test "closing an owner from inside a call into its code doesn't wait for that call" {
    const l = try loaded();
    defer l.deinit();
    const Closer = struct {
        var owner: R.Owner = .{};

        fn get(_: *Thing) callconv(.c) u32 {
            rt.close(&owner);
            return 7;
        }

        const table: Thing.Table = .{ .drop = Thing.drop, .get = get, .child = Thing.child };
    };
    const guards = l.unit.guards(&Closer.owner);
    var thing: Thing = .{ .n = 1 };
    var pair: [2]usize = .{ @intFromPtr(&thing), @intFromPtr(&Closer.table) };
    try ok(guards.guard(at(try l.typeNamed("T.Thing"), @intFromPtr(&pair))));
    const t: *const Thing.Table = @ptrFromInt(pair[1]);
    const self: *Thing = @ptrFromInt(pair[0]);
    try testing.expectEqual(7, t.get(self));
    try testing.expectEqual(0, t.get(self));
    guards.drop();
}

test "a fn value is guarded, its drop passed on" {
    const l = try loaded();
    defer l.deinit();
    var owner: R.Owner = .{};
    const guards = l.unit.guards(&owner);
    defer guards.drop();
    const Count = struct {
        var calls: u32 = 0;
        var drops: u32 = 0;

        fn drop(_: ?*anyopaque) callconv(.c) void {
            drops += 1;
        }

        fn call(_: ?*anyopaque, x: i32) callconv(.c) i32 {
            calls += 1;
            return x + 1;
        }
    };
    const Table = extern struct {
        drop: *const fn (?*anyopaque) callconv(.c) void,
        call: *const fn (?*anyopaque, i32) callconv(.c) i32,
    };
    const original: Table = .{ .drop = Count.drop, .call = Count.call };
    var pair: [2]usize = .{ 0, @intFromPtr(&original) };
    try ok(guards.guard(at(try l.typeNamed("T.Callback"), @intFromPtr(&pair))));
    const t: *const Table = @ptrFromInt(pair[1]);
    try testing.expectEqual(8, t.call(@ptrFromInt(pair[0]), 7));
    t.drop(@ptrFromInt(pair[0]));
    try testing.expectEqual(1, Count.calls);
    try testing.expectEqual(1, Count.drops);
    l.runtime.close(&owner);
    try testing.expectEqual(0, t.call(@ptrFromInt(pair[0]), 7));
    try testing.expectEqual(1, Count.calls);
}

test "a host runs calls into guarded code where it wants" {
    const l = try loaded();
    defer l.deinit();
    var owner: R.Owner = .{};
    const guards = l.unit.guards(&owner);
    defer guards.drop();
    const Around = struct {
        fn call(context: *anyopaque, c: rt.Guards.Call) void {
            const ran: *u32 = @ptrCast(@alignCast(context));
            ran.* += 1;
            c.run();
        }
    };
    const native: *rt.Guards = @ptrCast(@alignCast(guards.self.?));
    var ran: u32 = 0;
    native.around = .{ .context = &ran, .run = Around.call };
    var thing: Thing = .{ .n = 9 };
    var pair: [2]usize = .{ @intFromPtr(&thing), @intFromPtr(&Thing.table) };
    try ok(guards.guard(at(try l.typeNamed("T.Thing"), @intFromPtr(&pair))));
    const t: *const Thing.Table = @ptrFromInt(pair[1]);
    try testing.expectEqual(9, t.get(@ptrFromInt(pair[0])));
    try testing.expectEqual(1, ran);
    l.runtime.close(&owner);
    try testing.expectEqual(0, t.get(@ptrFromInt(pair[0])));
    try testing.expectEqual(1, ran);
}

const Fiber = struct {
    extern "kernel32" fn CreateFiber(stack: usize, start: *const fn (?*anyopaque) callconv(.winapi) void, param: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn DeleteFiber(fiber: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn SwitchToFiber(fiber: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn ConvertThreadToFiber(param: ?*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn ConvertFiberToThread() callconv(.winapi) i32;
};

/// A guarded call that parks, going on in another thread.
const Parked = struct {
    var owner: R.Owner = .{};
    var home: ?*anyopaque = null;
    var fiber: ?*anyopaque = null;
    var pair: [2]usize = undefined;
    var after: u32 = 0;

    fn get(_: *Thing) callconv(.c) u32 {
        Fiber.SwitchToFiber(home.?);
        after = rt.Guards.insideOf(&owner);
        return 3;
    }

    fn run(_: ?*anyopaque) callconv(.winapi) void {
        const t: *const Thing.Table = @ptrFromInt(pair[1]);
        _ = t.get(@ptrFromInt(pair[0]));
        Fiber.SwitchToFiber(home.?);
    }

    /// Runs the fiber here till it parks or ends.
    fn go(left: *u32) void {
        home = Fiber.ConvertThreadToFiber(null);
        defer _ = Fiber.ConvertFiberToThread();
        Fiber.SwitchToFiber(fiber.?);
        left.* = rt.Guards.insideOf(&owner);
    }
};

test "a guarded call that parks is its task's, not its thread's" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const l = try loaded();
    defer l.deinit();
    const guards = l.unit.guards(&Parked.owner);
    defer guards.drop();
    var table = Thing.table;
    table.get = Parked.get;
    var thing: Thing = .{ .n = 0 };
    Parked.pair = .{ @intFromPtr(&thing), @intFromPtr(&table) };
    try ok(guards.guard(at(try l.typeNamed("T.Thing"), @intFromPtr(&Parked.pair))));
    Parked.fiber = Fiber.CreateFiber(256 << 10, Parked.run, null).?;
    defer Fiber.DeleteFiber(Parked.fiber.?);
    var left: u32 = 9;
    Parked.go(&left);
    try testing.expectEqual(0, left);
    const other = try std.Thread.spawn(.{}, Parked.go, .{&left});
    other.join();
    try testing.expectEqual(0, left);
    try testing.expectEqual(1, Parked.after);
    try testing.expectEqual(0, rt.Guards.insideOf(&Parked.owner));
    l.runtime.close(&Parked.owner);
}

test "blobs are counted, and others' are copied" {
    const runtime = rt.skry_rt();
    defer runtime.drop();
    const b = runtime.blob(5);
    try testing.expect(b.owner.table != null);
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0 }, b.bytes.slice());
    @memcpy(@constCast(b.bytes.slice()), "hello");
    const again = runtime.share(b);
    try testing.expectEqual(b.bytes.ptr, again.bytes.ptr);
    b.owner.drop();
    try testing.expectEqualStrings("hello", again.bytes.slice());
    again.owner.drop();
    const theirs: api.Skry.Blob = .{ .bytes = .from("theirs"), .owner = .none };
    const copy = runtime.share(theirs);
    defer copy.owner.drop();
    try testing.expect(copy.bytes.ptr != theirs.bytes.ptr);
    try testing.expectEqualStrings("theirs", copy.bytes.slice());
}

const Ends = struct {
    count: u32 = 0,
    drops: u32 = 0,

    fn end(e: *Ends) void {
        e.count += 1;
    }

    fn dropped(e: *Ends) void {
        e.drops += 1;
    }
};

test "a handle ends once, by its end or its owner closing" {
    const runtime = rt.skry_rt();
    defer runtime.drop();
    var ends: Ends = .{};
    const h = runtime.hold(null, .owned(&ends, Ends.end, Ends.dropped));
    try testing.expect(h != 0);
    try testing.expect(runtime.end(h));
    try testing.expect(!runtime.end(h));
    try testing.expectEqual(1, ends.count);
    try testing.expectEqual(1, ends.drops);

    var plugin: R.Owner = .{};
    var service: R.Owner = .{ .parent = &plugin };
    var other: R.Owner = .{};
    const mine = runtime.hold(&service, .owned(&ends, Ends.end, Ends.dropped));
    const theirs = runtime.hold(&other, .owned(&ends, Ends.end, Ends.dropped));
    runtime.close(&plugin);
    try testing.expectEqual(2, ends.count);
    try testing.expect(!runtime.end(mine));
    try testing.expect(runtime.end(theirs));
    try testing.expectEqual(3, ends.count);
}

test "what another holds that ends in a closing owner's code goes without its end" {
    const l = try loaded();
    defer l.deinit();
    var plugin: R.Owner = .{};
    const guards = l.unit.guards(&plugin);
    defer guards.drop();
    const Count = struct {
        var calls: u32 = 0;

        fn call(_: ?*anyopaque) callconv(.c) void {
            calls += 1;
        }
    };
    const Table = extern struct {
        drop: ?*const fn (?*anyopaque) callconv(.c) void,
        call: *const fn (?*anyopaque) callconv(.c) void,
    };
    const original: Table = .{ .drop = null, .call = Count.call };
    var pair: [2]usize = .{ 0, @intFromPtr(&original) };
    try ok(guards.guard(at(try l.typeNamed("T.Ended"), @intFromPtr(&pair))));
    var host: R.Owner = .{};
    const h = l.runtime.hold(&host, .{ .self = @ptrFromInt(pair[0]), .table = @ptrFromInt(pair[1]) });
    l.runtime.close(&plugin);
    try testing.expect(!l.runtime.end(h));
    try testing.expectEqual(0, Count.calls);
}

test "an explanation goes with what settles next, to whoever takes it" {
    const runtime = rt.skry_rt();
    defer runtime.drop();
    var resolver: R.Resolver = .none;
    const p = runtime.promise(4, &resolver);
    defer p.drop();
    const Worker = struct {
        fn run(r: R.Resolver, on: R.Runtime) void {
            const err = rtz.explain(on, error.NotFound, "no {s} here", .{"apple"});
            std.debug.assert(err == error.NotFound);
            r.fail(.internal);
        }
    };
    const t = try std.Thread.spawn(.{}, Worker.run, .{ resolver, runtime });
    t.join();
    try testing.expectEqualStrings("", rtz.explanation(runtime, error.NotFound));
    var got: u8 = 0;
    try testing.expectError(error.internal, p.take(&got));
    try testing.expectEqualStrings("", rtz.explanation(runtime, error.Other));
    try testing.expectEqualStrings("no apple here", rtz.explanation(runtime, error.NotFound));
    try testing.expectEqualStrings("", rtz.explanation(runtime, error.NotFound));
    const long: [5000]u8 = @splat('x');
    try testing.expectEqual(error.NotFound, rtz.explain(runtime, error.NotFound, "{s}", .{&long}));
    try testing.expectEqualStrings(&long, rtz.explanation(runtime, error.NotFound));
    rt.letGo();
}

test "an explanation is the task's, so dropping the runtime that said it frees nothing of it" {
    const runtime = rt.skry_rt();
    try testing.expectEqual(error.NotFound, rtz.explain(runtime, error.NotFound, "no {s} here", .{"apple"}));
    runtime.drop();
    try testing.expect(rt.explain.holding());
    try testing.expectEqualStrings("no apple here", rt.explain.explanation("NotFound"));
    rt.letGo();
    try testing.expect(!rt.explain.holding());
}

test "lent values are copied and kept till their handle ends or their lender closes" {
    const l = try loaded();
    defer l.deinit();
    const list = l.unit.lending(try l.typeNamed("T.Lent"));
    try testing.expect(list.table != null);
    const Lent = extern struct { name: skry.String, n: u32 };
    var name = "apple".*;
    var apple: Lent = .{ .name = .from(&name), .n = 1 };
    var lender: R.Owner = .{};
    const t = try l.typeNamed("T.Lent");
    const a = list.lend(at(t, @intFromPtr(&apple)), &lender);
    try testing.expect(a != 0);
    var pear: Lent = .{ .name = .from("pear"), .n = 2 };
    const b = list.lend(at(t, @intFromPtr(&pear)), null);
    const before = list.changes();
    name[0] = 'A';

    var values: skry.ConstSlice(R.Value) = .empty;
    const snap = list.snapshot(&values);
    try testing.expectEqual(2, values.len);
    const first: *const Lent = @ptrFromInt(values.slice()[0].address);
    try testing.expectEqualStrings("apple", first.name.slice());

    l.runtime.close(&lender);
    try testing.expect(list.changes() != before);
    // The snapshot still has them
    try testing.expectEqualStrings("apple", first.name.slice());
    snap.drop();
    var now: skry.ConstSlice(R.Value) = .empty;
    const again = list.snapshot(&now);
    try testing.expectEqual(1, now.len);
    again.drop();
    try testing.expect(l.runtime.end(b));
    const empty = list.snapshot(&now);
    try testing.expectEqual(0, now.len);
    empty.drop();
    _ = list.lend(at(t, @intFromPtr(&pear)), null);
    list.drop();
}
