//! Tests skry_rpc end to end, with two peers joined by queues on one thread.

const std = @import("std");
const testing = std.testing;

const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const Peer = @import("skry_rpc").Peer;
const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const unit = @import("unit");
const Rpc = unit.Rpc;
const Skry = unit.Skry;
const skry = unit.skry;

const Task = @typeInfo(@TypeOf(Skry.Queue.post)).@"fn".param_types[1].?;

/// Already done, written by hand.
fn Ready(comptime T: type) type {
    return struct {
        value: T,
        dropped: u32 = 0,

        pub fn settled(_: *@This()) bool {
            return true;
        }

        pub const take = if (T == void) takeNothing else takeValue;

        fn takeValue(r: *@This(), out: *T) Skry.Failure {
            out.* = r.value;
            return @fromBackingInt(@intCast(0));
        }

        fn takeNothing(_: *@This()) Skry.Failure {
            return @fromBackingInt(@intCast(0));
        }

        pub fn then(_: *@This(), task: Task, _: Skry.Queue) void {
            task.call(.{});
            task.drop();
        }

        pub fn cancel(r: *@This()) bool {
            r.dropped += 1;
            return true;
        }

        pub fn drop(r: *@This()) void {
            r.dropped += 1;
        }
    };
}

/// Never finishes, until it's cancelled or dropped.
const Held = struct {
    task: Task = .none,
    dropped: bool = false,

    pub fn settled(_: *Held) bool {
        return false;
    }

    pub fn take(_: *Held, _: *u32) Skry.Failure {
        return .invalid;
    }

    pub fn then(h: *Held, task: Task, _: Skry.Queue) void {
        h.task = task;
    }

    pub fn cancel(h: *Held) bool {
        h.dropped = true;
        h.task.drop();
        return false;
    }

    pub fn drop(h: *Held) void {
        h.dropped = true;
        h.task.drop();
    }
};

/// Finishes as it's cancelled, so its task still runs.
const Late = struct {
    task: Task = .none,

    pub fn settled(_: *Late) bool {
        return false;
    }

    pub fn take(_: *Late, out: *u32) Skry.Failure {
        out.* = 1;
        return @fromBackingInt(@intCast(0));
    }

    pub fn then(l: *Late, task: Task, _: Skry.Queue) void {
        l.task = task;
    }

    pub fn cancel(_: *Late) bool {
        return true;
    }

    pub fn drop(_: *Late) void {}

    fn run(l: *Late) void {
        l.task.call(.{});
        l.task.drop();
    }
};

const Store = struct {
    found: Ready(Rpc.Item) = .{ .value = .{} },
    stored: Ready(void) = .{ .value = {} },
    taken: Ready(skry.Result(Rpc.Lost, u32)) = .{ .value = .{ .value = 0, .@"error" = @fromBackingInt(@intCast(0)) } },
    watched: Ready(void) = .{ .value = {} },
    held: Held = .{},
    late: ?*Late = null,
    last: [32]u8 = undefined,
    last_len: usize = 0,
    tags: [2]skry.String = undefined,

    pub fn find(s: *Store, name: skry.String, limit: u32) Skry.Promise(Rpc.Item) {
        s.tags = .{ .from("red"), .from("ripe") };
        s.found.value = .{ .name = name, .count = limit * 2, .tags = .from(@as([]skry.String, &s.tags)) };
        return .from(&s.found);
    }

    pub fn put(s: *Store, item: Rpc.Item) Skry.Done {
        @memcpy(s.last[0..item.name.slice().len], item.name.slice());
        s.last_len = item.name.slice().len;
        return .from(&s.stored);
    }

    pub fn take(s: *Store, name: skry.String) Skry.Promise(skry.Result(Rpc.Lost, u32)) {
        s.taken.value = if (std.mem.eql(u8, name.slice(), "apple")) .{ .value = 7, .@"error" = @fromBackingInt(@intCast(0)) } else .{ .value = 0, .@"error" = .missing };
        // Its peer replies from this task, so it can read it
        if (s.taken.value.@"error" == .missing) skry_rt.explain.explain(testing.allocator, "missing", "no such fruit");
        return .from(&s.taken);
    }

    pub fn watch(s: *Store, changed: anytype) Skry.Done {
        changed.call(.{1});
        changed.call(.{2});
        changed.drop();
        return .from(&s.watched);
    }

    pub fn slow(s: *Store) Skry.Promise(u32) {
        if (s.late) |l| return .from(l);
        return .from(&s.held);
    }
};

/// What `promise` gives, once the lines are through.
fn result(p: *Pair, promise: anytype) (rt.Failure || error{Canceled})!rt.Value(@TypeOf(promise)) {
    p.pump();
    return rt.await(testing.io, promise);
}

/// Two peers, each writing to a queue the other reads.
const Pair = struct {
    arena: std.heap.ArenaAllocator,
    rt: rt.Runtime,
    unit: lang.Unit,
    to_b: std.Io.Writer.Allocating,
    to_a: std.Io.Writer.Allocating,
    a: *Peer,
    b: *Peer,
    store: Store = .{},
    client: Rpc.Store = undefined,

    fn init(p: *Pair) !void {
        p.arena = .init(testing.allocator);
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        p.unit = try lang.check(p.arena.allocator(), &.{.{ .path = "rpc.skry", .source = @embedFile("rpc.skry") }}, .{}, &diagnostics);
        const v = p.unit.variant(dyn.platform.?, &.{}).?;
        p.to_b = .init(testing.allocator);
        p.to_a = .init(testing.allocator);
        p.rt = .from(try skry_rt.Runtime.create(testing.allocator));
        p.a = try Peer.create(testing.allocator, testing.io, p.rt, &p.unit, v, &p.to_b.writer);
        p.b = try Peer.create(testing.allocator, testing.io, p.rt, &p.unit, v, &p.to_a.writer);
        p.store = .{};
        const served = Rpc.Store.from(&p.store);
        const store = p.unit.find("Rpc.Store").?;
        try p.b.serve(store, .{ .self = @intFromPtr(served.self), .table = @intFromPtr(served.table) });
        const c = try p.a.client(store);
        p.client = .{ .self = @ptrFromInt(@as(usize, @intCast(c.self))), .table = @ptrFromInt(@as(usize, @intCast(c.table))) };
    }

    fn deinit(p: *Pair) void {
        p.a.close();
        p.b.close();
        p.a.destroy();
        p.b.destroy();
        p.free();
    }

    /// Frees what's left after the peers.
    fn free(p: *Pair) void {
        p.to_a.deinit();
        p.to_b.deinit();
        p.arena.deinit();
        skry_rt.letGo();
        p.rt.drop();
    }

    /// Passes lines both ways until there are none.
    fn pump(p: *Pair) void {
        while (p.to_a.written().len + p.to_b.written().len > 0) {
            deliver(&p.to_b, p.b);
            deliver(&p.to_a, p.a);
        }
    }

    fn deliver(queue: *std.Io.Writer.Allocating, to: *Peer) void {
        const text = testing.allocator.dupe(u8, queue.written()) catch unreachable;
        defer testing.allocator.free(text);
        queue.clearRetainingCapacity();
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| if (l.len > 0) to.receive(l) catch {};
    }
};

test "calls and their results cross, values and errors" {
    if (dyn.platform == null) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.a.hello();
    try p.b.hello();
    p.pump();

    const found = try result(&p, p.client.find(.from("apple"), 3));
    try testing.expectEqualStrings("apple", found.name.slice());
    try testing.expectEqual(6, found.count);
    try testing.expectEqualStrings("ripe", found.tags.slice()[1].slice());
    try testing.expectEqual(1, p.store.found.dropped);

    try result(&p, p.client.put(.{ .name = .from("pear"), .count = 1 }));
    try testing.expectEqualStrings("pear", p.store.last[0..p.store.last_len]);

    try testing.expectEqual(7, try (try result(&p, p.client.take(.from("apple")))).get());
    try testing.expectError(error.missing, (try result(&p, p.client.take(.from("plum")))).get());
    // The serving peer read it, so only the wire could bring it back
    try testing.expectEqualStrings("no such fruit", rt.explanation(p.rt, error.missing));
    try testing.expectEqualStrings("", rt.explanation(p.rt, error.missing));
}

test "serving a failed call lets go of why, once it's replied" {
    if (dyn.platform == null) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.a.hello();
    try p.b.hello();
    p.pump();

    skry_rt.letGo();
    const call = p.client.take(.from("plum"));
    // Only the serving end, which replies from this task
    Pair.deliver(&p.to_b, p.b);
    try testing.expect(!skry_rt.explain.holding());
    try testing.expectError(error.missing, (try result(&p, call)).get());
}

test "serving allocates nothing, once it's warm" {
    if (dyn.platform == null) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    var counted: testing.FailingAllocator = .init(testing.allocator, .{});
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const v = p.unit.variant(dyn.platform.?, &.{}).?;
    const b = try Peer.create(counted.allocator(), testing.io, p.rt, &p.unit, v, &out.writer);
    defer b.destroy();
    defer b.close();
    const served = Rpc.Store.from(&p.store);
    try b.serve(p.unit.find("Rpc.Store").?, .{ .self = @intFromPtr(served.self), .table = @intFromPtr(served.table) });
    const asked = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"Rpc.Store.find\",\"params\":{\"name\":\"apple\",\"limit\":3}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"Rpc.Store.put\",\"params\":{\"item\":{\"name\":\"pear\",\"count\":1,\"tags\":[]}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"Rpc.Store.nothing\",\"params\":{}}",
    };
    for (0..4) |_| for (asked) |x| try b.receive(x);
    const before = counted.allocations;
    out.clearRetainingCapacity();
    for (0..4) |_| for (asked) |x| try b.receive(x);
    try testing.expectEqual(8, std.mem.count(u8, out.written(), "\"result\":"));
    try testing.expectEqual(before, counted.allocations);
}

test "a fn parameter calls back while its call is going" {
    if (dyn.platform == null) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    const Counts = struct {
        seen: [4]u32 = undefined,
        n: usize = 0,
        fn changed(c: *@This(), count: u32) void {
            c.seen[c.n] = count;
            c.n += 1;
        }
    };
    var counts: Counts = .{};
    try result(&p, p.client.watch(.init(&counts, Counts.changed)));
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, counts.seen[0..counts.n]);
}

test "cancelling a promise cancels its call, and closing fails the rest" {
    if (dyn.platform == null) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    // Cancelling early cancels it on the other end too
    const first = p.client.slow();
    p.pump();
    try testing.expect(!p.store.held.dropped);
    try testing.expect(!first.cancel());
    p.pump();
    try testing.expect(p.store.held.dropped);

    // Still waiting when the connection closes, so it's gone
    p.store.held = .{};
    const second = p.client.slow();
    p.pump();
    p.a.close();
    try testing.expectError(error.gone, rt.await(testing.io, second));
    // After that, calls fail right away
    try testing.expectError(error.gone, result(&p, p.client.slow()));
    p.b.close();
    try testing.expect(p.store.held.dropped);
}

test "a call's task that runs once its peer's destroyed frees it, sending nothing" {
    if (dyn.platform == null) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    var late: Late = .{};
    p.store.late = &late;
    const call = p.client.slow();
    p.pump();
    p.a.close();
    p.b.close();
    try testing.expectError(error.gone, rt.await(testing.io, call));
    const sent = p.to_a.written().len;
    p.a.destroy();
    p.b.destroy();
    late.run();
    try testing.expectEqual(sent, p.to_a.written().len);
    p.free();
}

test "a trait the other end serves with another hash is unsupported" {
    if (dyn.platform == null) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.b.hello();
    p.to_a.clearRetainingCapacity();
    try p.a.receive("{\"jsonrpc\":\"2.0\",\"method\":\"$/hello\",\"params\":{\"version\":1,\"traits\":{\"Rpc.Store\":\"0000000000000001\"}}}");
    try testing.expectError(error.unsupported, result(&p, p.client.find(.from("apple"), 3)));
}

test "bad params and unknown methods come back as errors" {
    if (dyn.platform == null) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try p.b.hello();
    p.to_a.clearRetainingCapacity();
    try p.b.receive("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"Rpc.Store.find\",\"params\":{\"name\":3,\"limit\":1}}");
    try testing.expect(std.mem.indexOf(u8, p.to_a.written(), "\"code\":-32602") != null);
    try testing.expect(std.mem.indexOf(u8, p.to_a.written(), "\"path\":\"name\"") != null);
    p.to_a.clearRetainingCapacity();
    try p.b.receive("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"Rpc.Store.nothing\",\"params\":{}}");
    try testing.expect(std.mem.indexOf(u8, p.to_a.written(), "\"code\":-32601") != null);
    try testing.expectError(error.Refused, p.b.receive("not json"));
}

test "run reads lines till the stream ends, then closes" {
    if (dyn.platform == null) return error.SkipZigTest;
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    var in: std.Io.Reader = .fixed(
        \\{"jsonrpc":"2.0","method":"$/hello","params":{"version":1,"traits":{}}}
        \\{"jsonrpc":"2.0","id":1,"method":"Rpc.Store.find","params":{"name":"fig","limit":2}}
        \\
    );
    p.b.run(&in);
    const out = p.to_a.written();
    try testing.expect(std.mem.startsWith(u8, out, "{\"jsonrpc\":\"2.0\",\"method\":\"$/hello\""));
    try testing.expect(std.mem.indexOf(u8, out, "\"id\":1,\"result\":{\"name\":\"fig\",\"count\":4") != null);
    try testing.expect(p.b.closed);
    p.to_a.clearRetainingCapacity();
}
