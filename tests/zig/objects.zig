//! Implements objects.skry's traits in Zig and calls them.

const std = @import("std");
const unit = @import("unit");
const Objects = unit.Objects;
const skry = unit.skry;

comptime {
    @import("refall.zig").refAll(unit);
}

const Cube = struct {
    side: f32,

    pub fn name(_: *Cube) [*:0]const u8 {
        return "cube";
    }

    pub fn area(c: *Cube) f32 {
        return 6 * c.side * c.side;
    }

    pub fn scale(c: *Cube, by: f32) void {
        c.side *= by;
    }

    pub fn volume(c: *Cube, depth: f32) f32 {
        return c.side * c.side * depth;
    }
};

const Exported = struct {
    cube: Cube = .{ .side = 1 },

    pub fn version() u32 {
        return 3;
    }

    pub fn shape(e: *Exported) Objects.Shape {
        return .from(&e.cube);
    }

    pub fn find(e: *Exported, name: [*:0]const u8) Objects.Shape {
        return if (std.mem.orderZ(u8, name, "cube") == .eq) e.shape() else .none;
    }
};

var exported: Exported = .{};

fn turned(at: f32, turns: u8) f32 {
    return at + @as(f32, @floatFromInt(turns));
}

comptime {
    Objects.api.give(&exported);
    Objects.turned.give(turned);
}

const Reader = struct {
    dropped: u32 = 0,

    pub fn read(_: *Reader, into: []u8) usize {
        @memcpy(into, "skry"[0..into.len]);
        return into.len;
    }

    pub fn drop(r: *Reader) void {
        r.dropped += 1;
    }
};

/// Leaves out all it can.
const Leaves = struct {
    pub fn needed(_: *Leaves) u32 {
        return 1;
    }
};

/// Has some of what it could leave out.
const Has = struct {
    pub fn needed(_: *Has) u32 {
        return 1;
    }

    pub fn count(_: *Has) u32 {
        return 70;
    }

    pub fn tried(_: *Has, _: u32) Objects.Gone.Error!u32 {
        return error.Missing;
    }

    pub fn level() u32 {
        return 20;
    }
};

const Starts = struct {
    wide: u64 = 0,

    pub fn start(s: *Starts, value: Objects.Cell) Objects.Gone.Error!void {
        s.wide = value.wide;
    }
};

fn defaults() !void {
    var leaves: Leaves = .{};
    const q: Objects.Quiet = .from(&leaves);
    q.nothing(1);
    try q.checked(1);
    if (q.needed() != 1 or q.count() != 7 or q.share() != -0.5 or !q.ready() or q.suit() != .hearts) return error.Default;
    if (try q.tried(1) != 4 or q.maybe() != null or q.some() != 3 or Objects.Level.from(&leaves).level() != 2 or !q.taken(Objects.Cell, 1)) return error.Default;
    if (q.made().table != null or q.stream().table != null or q.at() != null) return error.Default;
    var has: Has = .{};
    const h: Objects.Quiet = .from(&has);
    if (h.count() != 70 or Objects.Level.from(&has).level() != 20 or !h.ready()) return error.Has;
    if (h.tried(1)) |_| return error.Has else |err| if (err != error.Missing) return error.Has;
    var starts: Starts = .{};
    const s: Objects.Quieter(Objects.Cell) = .from(&starts);
    try s.start(.{ .wide = 5 });
    try s.changed(.{ .wide = 6 });
    s.stop();
    if (starts.wide != 5 or try s.left() != 5) return error.Default;
}

/// Counts down, for an instance of a generic trait.
const Countdown = struct {
    at: u32,
    dropped: bool = false,

    pub fn next(c: *Countdown, out: *u32) bool {
        if (c.at == 0) return false;
        c.at -= 1;
        out.* = c.at;
        return true;
    }

    pub fn left(c: *Countdown) u32 {
        return c.at;
    }

    pub fn each(c: *Countdown, visit: anytype) u32 {
        var seen: u32 = 0;
        var n: u32 = 0;
        while (c.next(&n)) {
            seen += 1;
            if (!visit.call(.{n})) break;
        }
        return seen;
    }

    pub fn eachFor(c: *Countdown, _: unit.Skry.TypeId, visit: anytype) u32 {
        return if (visit.table == null) 100 else c.each(visit);
    }

    pub fn drop(c: *Countdown) void {
        c.dropped = true;
    }
};

const Numbers = struct {
    countdown: Countdown = .{ .at = 3 },

    pub fn numbers(n: *Numbers) Objects.Source(u32) {
        return .from(&n.countdown);
    }

    pub fn pairs(_: *Numbers) Objects.Source(Objects.Pair) {
        return .none;
    }
};

/// Like `mark`, giving Skry's own optional.
fn markPlainly(_: Objects.Tag, n: u32, maybe: ?Objects.Tag) skry.Opt(Objects.Tag) {
    return if (n == 7) .from(maybe) else .none;
}

fn mark(_: Objects.Tag, n: u32, maybe: ?Objects.Tag) ?Objects.Tag {
    return if (n == 7) maybe else null;
}

fn isSeven(code: u32) bool {
    return code == 7;
}

/// State for handlers.
const Above = struct {
    least: u32,
    dropped: bool = false,

    fn above(a: *const Above, code: u32) bool {
        return code >= a.least;
    }

    fn below(a: *const Above, code: u32) bool {
        return code < a.least;
    }

    fn drop(a: *Above) void {
        a.dropped = true;
    }
};

/// Holds one object of any trait.
const Shelf = struct {
    of: unit.Skry.TypeId = .{},
    it: unit.Skry.Any = .none,

    pub fn put(s: *Shelf, T: unit.Skry.TypeId, it: unit.Skry.Any, at: u32) bool {
        s.* = .{ .of = T, .it = it };
        return at == 4;
    }

    pub fn get(s: *Shelf, T: unit.Skry.TypeId) unit.Skry.Any {
        return if (T.hash == s.of.hash) s.it else .none;
    }

    pub fn find(s: *Shelf, T: unit.Skry.TypeId, at: u32) skry.Result(Objects.Gone, unit.Skry.Any) {
        return .from(if (T.hash == s.of.hash and at == 4) s.it else error.Missing);
    }
};

/// Has four of each, by value.
fn Cells(comptime T: type) type {
    return struct {
        all_: [4]T,
        read: ??T = null,

        const Self = @This();

        pub fn set(c: *Self, at: u32, value: T) Objects.Gone {
            if (at >= 4) return .Missing;
            c.all_[at] = value;
            return @fromBackingInt(@intCast(0));
        }

        pub fn raw(c: *Self, at: u32) ?T {
            return if (at < 4) c.all_[at] else null;
        }

        pub fn take(c: *Self, at: u32) Objects.Gone.Error!T {
            return if (at < 4) c.all_[at] else error.Missing;
        }

        pub fn find(c: *Self, at: u32) Objects.Gone.Error!?T {
            return if (at < 4) c.all_[at] else if (at == 4) null else error.Missing;
        }

        pub fn first(c: *Self, other: ?T) T {
            return other orelse c.all_[0];
        }

        pub fn each(c: *Self, visit: anytype) u32 {
            for (c.all_, 0..) |x, i| if (!visit.call(.{ @as(u32, @intCast(i)), x })) return @intCast(i);
            return if (visit.call(.{ 4, null })) 5 else 4;
        }

        pub fn map(c: *Self, read: anytype, write: anytype) void {
            c.read = read.call(.{2});
            if (write.table != null) write.call(.{ 2, c.all_[2] }) catch {
                c.read = @as(?T, null);
            };
        }

        pub fn all(c: *Self) []const T {
            return &c.all_;
        }
    };
}

/// Remembers the last value, whatever the key.
const Last = struct {
    key: Objects.Cell = .{ .wide = 0 },
    last: ?Objects.Suit = null,

    pub fn swap(l: *Last, key: Objects.Cell, value: ?Objects.Suit) ?Objects.Suit {
        defer l.* = .{ .key = key, .last = value };
        return l.last;
    }

    pub fn each(l: *Last, visit: anytype) void {
        visit.call(.{ l.key, l.last });
    }
};

/// Only gets the type.
const Store = struct {
    asked: unit.Skry.TypeId = undefined,
    of: Cells(Objects.Cell),
    last: Last = .{},

    pub fn cells(s: *Store, T: unit.Skry.TypeId) Objects.Cells(unit.Skry.AnyValue) {
        s.asked = T;
        if (T.hash != Objects.Cell.skry_type.hash) return .none;
        return skry.cast(Objects.Cells(unit.Skry.AnyValue), Objects.Cells(Objects.Cell).from(&s.of));
    }

    pub fn same(_: *Store, T: unit.Skry.TypeId, value: *const unit.Skry.AnyValue, again: ?*const unit.Skry.AnyValue, out: *unit.Skry.AnyValue) void {
        const n: usize = if (T.hash == Objects.Cell.skry_type.hash) @sizeOf(Objects.Cell) else @sizeOf(Objects.Suit);
        @memcpy(@as([*]u8, @ptrCast(out))[0..n], @as([*]const u8, @ptrCast(again orelse value))[0..n]);
    }

    pub fn called(_: *Store, T: unit.Skry.TypeId, _: *const unit.Skry.AnyValue) skry.String {
        return T.name;
    }

    pub fn pairs(s: *Store, K: unit.Skry.TypeId, V: unit.Skry.TypeId) Objects.Both(unit.Skry.AnyValue, unit.Skry.AnyValue) {
        if (K.hash != Objects.Cell.skry_type.hash or V.hash != Objects.Suit.skry_type.hash) return .none;
        return skry.cast(Objects.Both(unit.Skry.AnyValue, unit.Skry.AnyValue), Objects.Both(Objects.Cell, Objects.Suit).from(&s.last));
    }

    pub fn both(s: *Store, K: unit.Skry.TypeId, V: unit.Skry.TypeId, key: *const unit.Skry.AnyValue, _: *const unit.Skry.AnyValue, again: ?*const unit.Skry.AnyValue, out: *unit.Skry.AnyValue) void {
        if (V.hash == Objects.Suit.skry_type.hash) s.same(K, key, again, out);
    }
};

const Seen = struct {
    sum: u64 = 0,
    written: u64 = 0,

    fn visit(s: *Seen, at: u32, value: ?Objects.Cell) bool {
        const x = value orelse return at != 4;
        s.sum += x.wide;
        return true;
    }

    fn pair(s: *Seen, key: Objects.Cell, value: ?Objects.Suit) void {
        s.written = if (value == .hearts) key.wide else 0;
    }

    fn read(_: *Seen, at: u32) ?Objects.Cell {
        return .{ .wide = at, .narrow = 9 };
    }

    fn write(s: *Seen, at: u32, value: Objects.Cell) Objects.Gone.Error!void {
        s.written = at + value.wide;
    }
};

fn generics() !void {
    var s: Store = .{ .of = .{ .all_ = .{ .{ .wide = 1 }, .{ .wide = 2 }, .{ .wide = 3 }, .{ .wide = 4 } } } };
    const store: Objects.Store = .from(&s);
    const cells = store.cells(Objects.Cell);
    if (!std.mem.eql(u8, s.asked.name.slice(), "Objects.Cell")) return error.Asked;
    if (store.cells(Objects.Pair).table != null) return error.Other;
    try cells.set(1, .{ .wide = 1 << 40, .narrow = 5 });
    if (cells.set(4, .{ .wide = 0 })) |_| return error.Set else |err| if (err != error.Missing) return err;
    const raw = cells.raw(1).?;
    if (raw.wide != 1 << 40 or raw.narrow != 5 or cells.raw(4) != null) return error.Raw;
    if ((try cells.take(3)).wide != 4) return error.Take;
    if (cells.take(4)) |_| return error.Take else |err| if (err != error.Missing) return err;
    if ((try cells.find(0)).?.wide != 1 or (try cells.find(4)) != null) return error.Find;
    if (cells.find(5)) |_| return error.Find else |err| if (err != error.Missing) return err;
    if (cells.first(null).wide != 1 or cells.first(.{ .wide = 8 }).wide != 8) return error.First;
    var seen: Seen = .{};
    if (cells.each(.init(&seen, Seen.visit)) != 4 or seen.sum != 8 + (1 << 40)) return error.Each;
    cells.map(.init(&seen, Seen.read), .init(&seen, Seen.write));
    if (s.of.read.?.?.narrow != 9 or seen.written != 5) return error.Map;
    cells.map(.init(&seen, Seen.read), .none);
    if (cells.all()[1].narrow != 5) return error.All;
    if (store.same(Objects.Suit, .hearts, null) != .hearts or store.same(Objects.Cell, .{ .wide = 1 }, .{ .wide = 2 }).wide != 2) return error.Same;
    if (!std.mem.eql(u8, store.called(Objects.Suit, .clubs), "Objects.Suit")) return error.Called;
    if (store.both(Objects.Cell, Objects.Suit, .{ .wide = 6 }, .clubs, null).wide != 6) return error.Both;
    const pairs = store.pairs(Objects.Cell, Objects.Suit);
    const bends: Objects.TwoBone = .{ .bend = 2 };
    var chain: Objects.Chain = .{};
    if (chain.solver.as(Objects.TwoBone) != null or chain.bones != 3) return error.AnyStruct;
    chain.solver = .from(&bends);
    if (chain.solver.as(Objects.TwoBone).?.bend != 2 or chain.solver.as(Objects.Ccd) != null) return error.AnyStruct;
    if (store.pairs(Objects.Pair, Objects.Cell).table != null or pairs.swap(.{ .wide = 7 }, .hearts) != null) return error.Pairs;
    pairs.each(.init(&seen, Seen.pair));
    if (seen.written != 7 or pairs.swap(.{ .wide = 0 }, null) != .hearts) return error.Pair;
}

/// Sees every function as `fn() void`, and calls it as its shape says.
const Hooked = struct {
    gave: u64 = 0,

    pub fn add(h: *Hooked, F: *const unit.Skry.FnShape, at: ?*const fn () callconv(.c) void, detour: anytype) skry.Result(Objects.Gone, Objects.Detour(fn () callconv(.c) void)) {
        const p = F.params.slice();
        if (F.convention != .c or p.len != 3 or p[0].kind != .int or p[0].size != 4 or p[1].kind != .float or p[2].kind != .aggregate or p[2].size != @sizeOf(Objects.Pair) or F.result.kind != .int or F.result.size != 8) return .from(error.Missing);
        const call: *const fn (?*anyopaque, u32, f64, Objects.Pair) callconv(.c) u64 = @ptrCast(detour.table.?.call);
        h.gave = call(detour.self, 2, 0.5, .{ .value = 3 });
        return .from(Objects.Detour(fn () callconv(.c) void){ .original = at orelse return .from(error.Missing), .on = true });
    }

    pub fn fill(_: *Hooked, _: *const unit.Skry.FnShape, at: ?*const fn () callconv(.c) void, into: *Objects.Detour(fn () callconv(.c) void)) Objects.Gone {
        into.* = .{ .original = at orelse return .Missing, .on = true };
        return @fromBackingInt(@intCast(0));
    }

    pub fn shaped(_: *Hooked, F: *const unit.Skry.FnShape) u32 {
        return @intCast(F.params.len);
    }
};

fn sum(a: u32, b: f64, pair: Objects.Pair) callconv(.c) u64 {
    return a + @as(u64, @intFromFloat(b * 10)) + pair.value;
}

fn plainSum(a: u32, b: f64, pair: Objects.Pair) u64 {
    return sum(a, b, pair);
}

const Adds = struct {
    base: u64,

    fn add(x: *Adds, a: u32, b: f64, pair: Objects.Pair) u64 {
        return x.base + sum(a, b, pair);
    }
};

fn detours() !void {
    var h: Hooked = .{};
    const d: Objects.Detours = .from(&h);
    var adds: Adds = .{ .base = 100 };
    const got = try d.add(Objects.Sum, &sum, .init(&adds, Adds.add));
    if (got.original != &sum or !got.on or h.gave != 110) return error.Detour;
    _ = try d.add(Objects.Sum, &sum, .from(plainSum));
    if (h.gave != 10) return error.Plain;
    if (d.add(Objects.Sum, null, .from(plainSum))) |_| return error.Null else |e| if (e != error.Missing) return e;
    var filled: Objects.Detour(Objects.Sum) = undefined;
    try d.fill(Objects.Sum, &sum, &filled);
    if (filled.original != &sum or !filled.on) return error.Filled;
    if (d.fill(Objects.Sum, null, &filled)) |_| return error.Null else |e| if (e != error.Missing) return e;
    if (d.shaped(Objects.Sum) != 3 or d.shaped(fn () callconv(.c) void) != 0) return error.Shaped;
}

const Jobs = struct {
    counting: Ready(u32),
    finishing: Ready(void),

    pub fn count(j: *Jobs) unit.Skry.Promise(u32) {
        return .from(&j.counting);
    }

    pub fn finish(j: *Jobs) unit.Skry.Done {
        return .from(&j.finishing);
    }

    pub fn pair(_: *Jobs) unit.Skry.Promise(Objects.Pair) {
        return .none;
    }
};

const Task = @typeInfo(@TypeOf(unit.Skry.Queue.post)).@"fn".param_types[1].?;

/// A promise that's already done, written by hand.
fn Ready(comptime T: type) type {
    return struct {
        value: T,
        fails: bool = false,
        dropped: bool = false,

        pub fn settled(_: *@This()) bool {
            return true;
        }

        pub const take = if (T == void) takeNothing else takeValue;

        fn takeValue(r: *@This(), out: *T) unit.Skry.Failure {
            if (r.fails) return .gone;
            out.* = r.value;
            return @fromBackingInt(@intCast(0));
        }

        fn takeNothing(r: *@This()) unit.Skry.Failure {
            return if (r.fails) .gone else @fromBackingInt(@intCast(0));
        }

        pub fn then(_: *@This(), task: Task, _: unit.Skry.Queue) void {
            task.call(.{});
            task.drop();
        }

        pub fn cancel(r: *@This()) bool {
            r.dropped = true;
            return true;
        }

        pub fn drop(r: *@This()) void {
            r.dropped = true;
        }
    };
}

pub fn main() !void {
    var cube: Cube = .{ .side = 2 };
    const solid = Objects.Solid.from(&cube);
    if (solid.area() != 24) return error.Area;
    solid.scale(2);
    if (solid.volume(1) != 16) return error.Volume;
    if (!std.mem.eql(u8, std.mem.span(solid.name()), "cube")) return error.Name;
    if (solid.asShape().area() != 96) return error.Base;

    const given = @extern(Objects.api.Fn, .{ .name = Objects.api.name })();
    if (@extern(Objects.turned.Fn, .{ .name = Objects.turned.name })(2, 3) != 5) return error.Given;
    if (given.self != @as(*anyopaque, &exported) or given.shape().area() != 6 or given.find("none").table != null) return error.Entry;

    var reader: Reader = .{};
    const stream = Objects.Stream.from(&reader);
    var buffer: [3]u8 = undefined;
    if (stream.read(&buffer) != 3 or buffer[2] != 'r') return error.Read;
    stream.asOwned().drop();
    stream.drop();
    if (reader.dropped != 2) return error.Drop;

    var numbers: Numbers = .{};
    const feed = Objects.Feed.from(&numbers);
    const source = feed.numbers();
    var n: u32 = 0;
    if (!source.next(&n) or n != 2 or source.left() != 2) return error.Generic;
    if (source.each(.from(isSeven)) != 1 or source.left() != 1) return error.GenericFn;
    if (source.eachFor(Objects.Pair, .from(isSeven)) != 1 or source.eachFor(Objects.Pair, .none) != 100) return error.GenericBoth;
    source.drop();
    if (!numbers.countdown.dropped or feed.pairs().table != null) return error.GenericDrop;

    const marks: Objects.Marks = .{ .mark = .from(mark) };
    const tag: Objects.Tag = .{};
    if (marks.mark.call(.{ tag, 7, tag }) == null or marks.mark.call(.{ tag, 7, null }) != null) return error.Empty;
    const plain: Objects.Marks = .{ .mark = .from(markPlainly) };
    if (plain.mark.call(.{ tag, 7, tag }) == null or plain.mark.call(.{ tag, 6, tag }) != null) return error.Plain;

    var events: Objects.Events = undefined;
    events.handler = .from(isSeven);
    if (!events.handler.call(.{7}) or events.handler.call(.{8})) return error.Call;
    events.handler.drop();
    var state: Above = .{ .least = 5 };
    events.handler = .init(&state, Above.above);
    if (!events.handler.call(.{6}) or events.handler.call(.{4})) return error.Bound;
    events.handler.drop();
    if (state.dropped) return error.Borrowed;
    events.handler = .owned(&state, Above.below, Above.drop);
    if (!events.handler.call(.{4})) return error.Bound;
    events.handler.drop();
    if (!state.dropped) return error.Owned;
    events.maybe = .from(null);
    if (events.maybe.table != null) return error.None;

    const pair: Objects.Pair = .{ .value = 3 };
    if (pair.kind != .keyed or pair.key != 7) return error.Default;
    const grid: Objects.Grid = .{};
    if (grid.cells[3] != 4) return error.Default;
    // Fields without a default start at zero
    const table: Objects.Table = .{};
    if (table.size != 0 or table.after != 0) return error.Zeroed;

    var memory: [16]u64 = @splat(0);
    const list: *Objects.List = @ptrCast(&memory);
    list.count = 2;
    list.items()[1].value = 9;
    // Aligned to the items, which is 4 on x86 Linux
    const at = std.mem.alignForward(usize, 4, @alignOf(Objects.Pair)) + @sizeOf(Objects.Pair) + @offsetOf(Objects.Pair, "value");
    if (std.mem.readInt(u64, std.mem.asBytes(&memory)[at..][0..8], .little) != 9) return error.Counted;

    // A promise's task, result and drop
    var jobs: Jobs = .{ .counting = .{ .value = 5 }, .finishing = .{ .value = {} } };
    const api = Objects.Jobs.from(&jobs);
    const Ran = struct {
        n: u32 = 0,
        fn hit(r: *@This()) void {
            r.n += 1;
        }
    };
    var ran: Ran = .{};
    const counted = api.count();
    counted.then(.init(&ran, Ran.hit), .none);
    var got: u32 = 0;
    try counted.take(&got);
    if (ran.n != 1 or !counted.settled() or got != 5) return error.Take;
    counted.drop();
    if (!jobs.counting.dropped) return error.Drop;
    const finished = api.finish();
    try finished.take();
    if (!finished.cancel() or !jobs.finishing.dropped) return error.Cancel;

    // Failing, where `check` gives a Zig error
    jobs.counting = .{ .value = 5, .fails = true };
    if (api.count().take(&got)) |_| return error.Failed else |err| if (err != error.gone) return error.Failed;

    // Dropping nothing does nothing
    Objects.Stream.none.drop();
    unit.Skry.Owned.none.drop();
    @as(@TypeOf(counted), .none).drop();

    // Generic functions with a trait
    var keeps: Shelf = .{};
    const shelf: Objects.Shelf = .from(&keeps);
    var one: Cube = .{ .side = 2 };
    if (!shelf.put(Objects.Solid, .from(&one), 4) or !std.mem.eql(u8, keeps.of.name.slice(), "Objects.Solid")) return error.Put;
    if (shelf.get(Objects.Solid).area() != 24 or shelf.get(Objects.Bus).table != null) return error.Get;
    if ((try shelf.find(Objects.Solid, 4)).volume(3) != 12) return error.Find;
    if (shelf.find(Objects.Bus, 4)) |_| return error.Found else |err| if (err != error.Missing) return error.Found;

    try generics();
    try detours();
    try defaults();

    // What `skry hash` says for it
    if (!std.mem.eql(u8, Objects.Jobs.skry_hash, "a7aed566a15dd5a2")) return error.Hash;
}
