//! Code built with an old unit and code built with a newer one, calling each other.

const std = @import("std");
const testing = std.testing;

const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const Bridge = @import("skry_rt").Bridge;
const Before = @import("before").Grown;
const After = @import("after").Grown;
const BeforeSkry = @import("before").Skry;
const AfterSkry = @import("after").Skry;

/// Both units, with a bridge between them.
const Both = struct {
    arena: std.heap.ArenaAllocator,
    units: [2]lang.Unit,
    bridge: *Bridge,

    fn init(x: *Both) !void {
        x.arena = .init(testing.allocator);
        errdefer x.arena.deinit();
        for (&x.units, [_][]const u8{ @embedFile("before.skry"), @embedFile("after.skry") }) |*u, text| u.* = try unitOf(x.arena.allocator(), text);
        try testing.expectEqual(0, (try lang.compat.compare(x.arena.allocator(), &x.units[0], &x.units[1])).breaks.len);
        var problems: std.ArrayList([]const u8) = .empty;
        x.bridge = (try Bridge.create(testing.allocator, &x.units[0], here(&x.units[0]), &x.units[1], here(&x.units[1]), x.arena.allocator(), &problems)).?;
    }

    fn deinit(x: *Both) void {
        x.bridge.destroy();
        x.arena.deinit();
    }
};

fn unitOf(a: std.mem.Allocator, text: []const u8) !lang.Unit {
    var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
    return lang.check(a, &.{.{ .path = "test.skry", .source = text }}, .{}, &diagnostics);
}

fn here(u: *const lang.Unit) usize {
    return u.variant(dyn.platform.?, &.{}).?;
}

/// Code built with the new unit.
const NewHost = struct {
    item: After.Item = .{ .name = .from("sword"), .weight = 3, .colour = 9, .tag = .from("sharp") },
    items: [3]After.Item = .{
        .{ .name = .from("a"), .weight = 1 },
        .{ .name = .from("b"), .weight = 2, .colour = 1 },
        .{ .name = .from("c"), .weight = 3 },
    },
    seen: After.Seen = .none,
    weighed: After.Pack = undefined,
    greeted: u32 = 0,
    best: u8 = 0,
    stopped: u32 = 99,
    patience: u32 = 0,
    mood: ?After.Kind = null,
    said_bye: bool = false,
    plain_: Plain = .{},
    promise: Later = .{},

    const Plain = struct {
        pub fn twice(_: *Plain, n: u32) u32 {
            return n * 2;
        }
    };

    const Later = struct {
        dropped: bool = false,

        pub fn settled(_: *Later) bool {
            return true;
        }

        pub fn take(_: *Later, out: *After.Item) AfterSkry.Failure {
            out.* = .{ .name = .from("late"), .weight = 8 };
            return @fromBackingInt(0);
        }

        pub fn then(_: *Later, _: anytype, _: AfterSkry.Queue) void {}

        pub fn cancel(_: *Later) bool {
            return false;
        }

        pub fn drop(l: *Later) void {
            l.dropped = true;
        }
    };

    pub fn newest(_: *NewHost) u32 {
        return 1;
    }

    pub fn plain(h: *NewHost) After.Plain {
        return .from(&h.plain_);
    }

    pub fn each(h: *NewHost, of: anytype) u32 {
        defer of.drop();
        var n: u32 = 0;
        for (h.items) |x| n += of.call(.{x});
        return n;
    }

    pub fn weigh(h: *NewHost, pack: After.Pack) u32 {
        h.weighed = pack;
        var n: u32 = pack.item.weight;
        for (pack.items.slice()) |x| {
            if (x.colour != 7) return 0;
            n += x.weight;
        }
        return n;
    }

    pub fn first(h: *NewHost, n: u32) After.Item {
        var out = h.item;
        out.weight = @intCast(n);
        return out;
    }

    pub fn list(h: *NewHost) []const After.Item {
        return &h.items;
    }

    pub fn look(h: *NewHost, seen: After.Seen) After.Seen {
        h.seen = seen;
        seen.see(h.item);
        // The old side doesn't have this one
        h.stopped = seen.more();
        return seen;
    }

    pub fn change(_: *NewHost, flat: *After.Flat) bool {
        flat.a += 1;
        flat.b *= 2;
        return flat.c == 0.5;
    }

    pub fn find(h: *NewHost, item: *const After.Item) After.Wrong.Error!After.Item {
        if (item.weight == 0) return error.broken;
        return h.first(item.weight);
    }

    pub fn part(_: *NewHost, x: After.Part) After.Part {
        return switch (x.get().?) {
            .item => |i| .of(.{ .item = .{ .name = i.name, .weight = i.weight + 1 } }),
            .number => |n| .of(.{ .number = n + 1 }),
            .nothing => .of(.nothing),
        };
    }

    pub fn later(h: *NewHost) AfterSkry.Promise(After.Item) {
        return .from(&h.promise);
    }

    pub fn guest(h: *NewHost, g: After.Guest) void {
        h.greeted = g.start(.from(h));
        h.stopped = g.stopped("done");
        h.patience = g.patience("done") catch 0;
        h.mood = g.mood();
        h.said_bye = if (g.bye("done")) true else |_| false;
        h.best = if (g.best(&h.items)) |x| x.weight else 0;
    }
};

/// Code built with the old unit.
const OldSeen = struct {
    last: Before.Item = undefined,
    dropped: u32 = 0,

    pub fn see(s: *OldSeen, item: Before.Item) void {
        s.last = item;
    }

    pub fn drop(s: *OldSeen) void {
        s.dropped += 1;
    }
};

const OldGuest = struct {
    host: ?*anyopaque = null,

    pub fn start(g: *OldGuest, host: Before.Host) u32 {
        g.host = host.self;
        return host.first(5).weight;
    }

    pub fn best(_: *OldGuest, items: []const Before.Item) ?Before.Item {
        return items[items.len - 1];
    }
};

fn weightOf(total: *u32, item: Before.Item) u32 {
    total.* += 1;
    return item.weight;
}

test "what's old calls what's new, and is called by it" {
    var both: Both = undefined;
    try both.init();
    defer both.deinit();
    var new: NewHost = .{};
    const host = try both.bridge.cross(Before.Host, .new, "Grown.Host", After.Host.from(&new));

    // Nothing changed in it, so it's the same table
    try testing.expectEqual(@intFromPtr(After.Plain.from(&new.plain_).table), @intFromPtr(host.plain().table));
    try testing.expectEqual(8, host.plain().twice(4));

    const got = host.first(200);
    try testing.expectEqualStrings("sword", got.name.slice());
    try testing.expectEqual(200, got.weight);
    const list = host.list();
    try testing.expectEqual(3, list.len);
    for (list, "abc", 1..) |x, name, weight| {
        try testing.expectEqual(name, x.name.slice()[0]);
        try testing.expectEqual(weight, x.weight);
    }

    // What the old side can't say gets the default, at any depth
    const items = [_]Before.Item{ .{ .name = .from("x"), .weight = 10 }, .{ .name = .from("y"), .weight = 20 } };
    try testing.expectEqual(35, host.weigh(.{ .item = .{ .name = .from("z"), .weight = 5 }, .items = .from(&items), .best = .from(@as(?Before.Item, items[1])), .kind = .large }));
    try testing.expectEqual(3, new.weighed.count);
    try testing.expectEqual(After.Kind.large, new.weighed.kind);
    try testing.expectEqual(7, new.weighed.best.get().?.colour);
    try testing.expectEqualStrings("y", new.weighed.best.get().?.name.slice());

    var flat: [2]Before.Flat = .{ .{ .a = 1, .b = 1.5 }, .{ .a = 77, .b = 7 } };
    try testing.expect(host.change(&flat[0]));
    try testing.expectEqual(Before.Flat{ .a = 2, .b = 3 }, flat[0]);
    try testing.expectEqual(Before.Flat{ .a = 77, .b = 7 }, flat[1]);

    try testing.expectEqual(10, (try host.find(&items[0])).weight);
    // An error it doesn't know is a number
    try testing.expectError(error.Unexpected, host.find(&.{ .name = .empty, .weight = 0 }));
    try testing.expectEqual(11, host.part(.of(.{ .item = items[0] })).get().?.item.weight);
    try testing.expectEqual(6, host.part(.of(.{ .number = 5 })).get().?.number);
    try testing.expect(host.part(.of(.nothing)).get().? == .nothing);

    var calls: u32 = 0;
    try testing.expectEqual(6, host.each(.init(&calls, weightOf)));
    try testing.expectEqual(3, calls);

    const later = host.later();
    var late: Before.Item = undefined;
    try later.take(&late);
    try testing.expectEqualStrings("late", late.name.slice());
    later.drop();
    try testing.expect(new.promise.dropped);
}

test "an object that comes back is the one that went, and a function the old one lacks gives its default, else zero" {
    var both: Both = undefined;
    try both.init();
    defer both.deinit();
    var new: NewHost = .{};
    const host = try both.bridge.cross(Before.Host, .new, "Grown.Host", After.Host.from(&new));

    var seen: OldSeen = .{};
    const given: Before.Seen = .from(&seen);
    const back = host.look(given);
    try testing.expectEqual(given, back);
    try testing.expectEqualStrings("sword", seen.last.name.slice());
    try testing.expectEqual(0, new.stopped);
    new.seen.drop();
    try testing.expectEqual(1, seen.dropped);

    var guest: OldGuest = .{};
    new.stopped = 99;
    host.guest(.from(&guest));
    try testing.expectEqual(5, new.greeted);
    try testing.expectEqual(0, new.stopped);
    try testing.expectEqual(6, new.patience);
    try testing.expectEqual(After.Kind.huge, new.mood);
    try testing.expect(new.said_bye);
    try testing.expectEqual(3, new.best);
    try testing.expectEqual(@as(?*anyopaque, &new), guest.host);
}

test "nothing's allocated once it's warm" {
    var both: Both = undefined;
    try both.init();
    defer both.deinit();
    var new: NewHost = .{};
    const host = try both.bridge.cross(Before.Host, .new, "Grown.Host", After.Host.from(&new));
    const items: [4]Before.Item = @splat(.{ .name = .from("x"), .weight = 10 });
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    both.bridge.gpa = failing.allocator();
    defer both.bridge.gpa = testing.allocator;
    var after_first: usize = 0;
    for (0..20) |i| {
        _ = host.list();
        _ = host.weigh(.{ .item = items[0], .items = .from(items[0 .. 4 - i % 2]), .best = .from(@as(?Before.Item, null)), .kind = .small });
        if (i == 0) after_first = failing.alloc_index;
    }
    try testing.expectEqual(after_first, failing.alloc_index);
}

test "what can't cross is named" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rest = "\nstruct Holds { one: *S }\ntrait T { fn many(list: [*]const S) void; fn gives() *S; fn takes(s: *S) void; }";
    const old = try unitOf(a, "struct S { a: u32 }" ++ rest);
    const new = try unitOf(a, "struct S { a: u32, b: ?u32 }" ++ rest);
    var problems: std.ArrayList([]const u8) = .empty;
    try testing.expectEqual(null, try Bridge.create(testing.allocator, &old, here(&old), &new, here(&new), a, &problems));
    try testing.expectEqualStrings(
        \\`Holds.one` is shared, and what it points at has changed
        \\`T.many`'s `list` points at any number of what's changed
        \\what `T.gives` gives is shared, and what it points at has changed
    , try std.mem.join(a, "\n", problems.items));
}

test "a value of a type that grew converts both ways by its counterpart" {
    var both: Both = undefined;
    try both.init();
    defer both.deinit();
    const old = &both.units[0];
    const new = &both.units[1];
    const old_type = old.decl(old.find("Grown.Item").?).type.?;
    const new_type = both.bridge.counterpart(.old, old_type).?;
    try testing.expect(!both.bridge.isAlike(.old, old_type));
    const given: Before.Item = .{ .name = .from("cup"), .weight = 2 };
    var grown: After.Item = undefined;
    try both.bridge.convertValue(.old, .at(old, here(old), old_type, @ptrCast(@constCast(&given))), .at(new, here(new), new_type, @ptrCast(&grown)));
    try testing.expectEqualStrings("cup", grown.name.slice());
    try testing.expectEqual(7, grown.colour);
    grown.weight = 5;
    var back: Before.Item = undefined;
    try both.bridge.convertValue(.new, .at(new, here(new), new_type, @ptrCast(&grown)), .at(old, here(old), old_type, @ptrCast(&back)));
    try testing.expectEqual(5, back.weight);
}
