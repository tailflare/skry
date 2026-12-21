//! Tests skry_rt's promises and queues through its Zig library.

const std = @import("std");
const testing = std.testing;

const skry_rt = @import("skry_rt");
const rt = @import("skry_rt_zig");
const Skry = rt.Skry;

const P = Skry.Promise(u32);

fn runtime() !rt.Runtime {
    return .from(try skry_rt.Runtime.create(testing.allocator));
}

test "settles and takes, and a failure is Zig's error" {
    const r = try runtime();
    defer r.drop();
    const pair = try rt.make(r, P);
    try testing.expect(!pair.promise.settled());
    rt.resolve(pair.resolver, @as(u32, 7));
    try testing.expectEqual(7, try rt.await(testing.io, pair.promise));

    const failing: P = .failed(r, error.gone);
    try testing.expectError(error.gone, rt.await(testing.io, failing));

    const ready: P = .ready(r, 8);
    try testing.expectEqual(8, try rt.await(testing.io, ready));
    try rt.await(testing.io, Skry.Done.ready(r));
    try testing.expectError(error.invalid, rt.await(testing.io, Skry.Done.failed(r, error.invalid)));

    const done = try rt.make(r, Skry.Done);
    rt.resolve(done.resolver, {});
    try rt.await(testing.io, done.promise);
}

test "a result's own errors join the promise's when awaited" {
    const r = try runtime();
    defer r.drop();
    const R = Skry.Promise(rt.api.skry.Result(Skry.Failure, u32));
    try testing.expectEqual(5, try rt.await(testing.io, R.ready(r, 5)));
    try testing.expectError(error.unsupported, rt.await(testing.io, R.ready(r, error.unsupported)));
}

const Settler = struct {
    fn run(io: std.Io, resolver: rt.Resolver) std.Io.Cancelable!void {
        try io.sleep(.fromMilliseconds(20), .awake);
        rt.resolve(resolver, @as(u32, 9));
    }
};

test "await waits for another thread to settle it" {
    const r = try runtime();
    defer r.drop();
    const pair = try rt.make(r, P);
    var settling = try testing.io.concurrent(Settler.run, .{ testing.io, pair.resolver });
    defer settling.cancel(testing.io) catch {};
    try testing.expectEqual(9, try rt.await(testing.io, pair.promise));
}

const Waiter = struct {
    fn run(io: std.Io, p: P) (rt.Failure || error{Canceled})!u32 {
        return rt.await(io, p);
    }
};

test "cancelling an await cancels the promise, and its resolver hears" {
    const r = try runtime();
    defer r.drop();
    const pair = try rt.make(r, P);
    const Heard = struct {
        n: u32 = 0,
        fn hit(h: *@This()) void {
            h.n += 1;
        }
    };
    var heard: Heard = .{};
    pair.resolver.on_cancel(.init(&heard, Heard.hit));
    var waiting = try testing.io.concurrent(Waiter.run, .{ testing.io, pair.promise });
    try testing.io.sleep(.fromMilliseconds(20), .awake);
    try testing.expectError(error.Canceled, waiting.cancel(testing.io));
    try testing.expect(pair.resolver.cancelled());
    try testing.expectEqual(1, heard.n);
    // Settling late only lets go
    rt.resolve(pair.resolver, @as(u32, 1));
}

test "awaitFor gives up once its time's up" {
    const r = try runtime();
    defer r.drop();
    const pair = try rt.make(r, P);
    try testing.expectError(error.Timeout, rt.awaitFor(testing.io, pair.promise, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }));
    try testing.expect(pair.resolver.cancelled());
    rt.resolve(pair.resolver, @as(u32, 1));
}

test "what a result points at is good until the task takes again" {
    const r = try runtime();
    defer r.drop();
    defer skry_rt.letGo();
    const Text = Skry.Promise(rt.api.skry.String);
    const first = try rt.make(r, Text);
    {
        var source = "beef".*;
        const held = try rt.holding(&first.resolver).dupe(u8, &source);
        rt.resolve(first.resolver, rt.api.skry.String.from(held));
        source = "dead".*;
    }
    const got = try rt.await(testing.io, first.promise);
    try testing.expectEqualStrings("beef", got);

    // A take on another task doesn't touch it
    const other = try std.Thread.spawn(.{}, struct {
        fn run(run_rt: rt.Runtime) void {
            const p = rt.make(run_rt, Text) catch return;
            const held = rt.holding(&p.resolver).dupe(u8, "cafe") catch return;
            rt.resolve(p.resolver, rt.api.skry.String.from(held));
            _ = rt.await(testing.io, p.promise) catch return;
        }
    }.run, .{r});
    other.join();
    try testing.expectEqualStrings("beef", got);
}

test "a task runs once, whichever comes first, on a queue once it's polled" {
    const r = try runtime();
    defer r.drop();
    const Count = struct {
        n: u32 = 0,
        fn hit(c: *@This()) void {
            c.n += 1;
        }
    };
    var before: Count = .{};
    const a = try rt.make(r, Skry.Done);
    a.promise.then(.init(&before, Count.hit), .none);
    try testing.expectEqual(0, before.n);
    rt.resolve(a.resolver, {});
    try testing.expectEqual(1, before.n);
    a.promise.drop();

    const q = r.queue();
    defer q.drop();
    var later: Count = .{};
    const b = try rt.make(r, Skry.Done);
    b.promise.then(.init(&later, Count.hit), q);
    const t = try std.Thread.spawn(.{}, struct {
        fn run(resolver: rt.Resolver) void {
            rt.resolve(resolver, {});
        }
    }.run, .{b.resolver});
    t.join();
    try testing.expectEqual(0, later.n);
    try testing.expectEqual(1, q.poll());
    try testing.expectEqual(1, later.n);
    b.promise.drop();
}

test "waiters carry on where the resolver says, even ones that come once it's settled" {
    const r = try runtime();
    defer r.drop();
    const q = r.queue();
    defer q.drop();
    const Ran = struct {
        n: u32 = 0,
        fn hit(c: *@This()) void {
            c.n += 1;
        }
    };
    for ([_]bool{ false, true }) |late| {
        const pair = try rt.make(r, P);
        pair.resolver.carry_on(q);
        var ran: Ran = .{};
        if (!late) pair.promise.then(.init(&ran, Ran.hit), .none);
        rt.resolve(pair.resolver, @as(u32, 1));
        if (late) pair.promise.then(.init(&ran, Ran.hit), .none);
        try testing.expectEqual(0, ran.n);
        _ = q.poll();
        try testing.expectEqual(1, ran.n);
        try testing.expectEqual(1, try rt.await(testing.io, pair.promise));
    }
}

test "on_cancel runs once, before or after cancelling, and not once settled" {
    const r = try runtime();
    defer r.drop();
    const Count = struct {
        n: u32 = 0,
        fn hit(c: *@This()) void {
            c.n += 1;
        }
    };
    var before: Count = .{};
    const early = try rt.make(r, P);
    early.resolver.on_cancel(.init(&before, Count.hit));
    _ = early.promise.cancel();
    rt.resolve(early.resolver, @as(u32, 1));
    try testing.expectEqual(1, before.n);

    var after: Count = .{};
    const late = try rt.make(r, P);
    _ = late.promise.cancel();
    late.resolver.on_cancel(.init(&after, Count.hit));
    rt.resolve(late.resolver, @as(u32, 1));
    try testing.expectEqual(1, after.n);

    var settled: Count = .{};
    const done = try rt.make(r, P);
    done.resolver.on_cancel(.init(&settled, Count.hit));
    rt.resolve(done.resolver, @as(u32, 1));
    _ = done.promise.cancel();
    try testing.expectEqual(0, settled.n);
}

test "a queue runs in order, and only what was there when it started" {
    const r = try runtime();
    defer r.drop();
    const q = r.queue();
    defer q.drop();
    const Log = struct {
        buf: [8]u8 = undefined,
        len: usize = 0,
        queue: Skry.Queue,

        fn a(l: *@This()) void {
            l.buf[l.len] = 'a';
            l.len += 1;
            // Posted while polling, so it waits for the next one
            _ = l.queue.post(.init(l, c));
        }

        fn b(l: *@This()) void {
            l.buf[l.len] = 'b';
            l.len += 1;
        }

        fn c(l: *@This()) void {
            l.buf[l.len] = 'c';
            l.len += 1;
        }
    };
    var log: Log = .{ .queue = q };
    _ = q.post(.init(&log, Log.a));
    _ = q.post(.init(&log, Log.b));
    try testing.expectEqual(2, q.poll());
    try testing.expectEqualStrings("ab", log.buf[0..log.len]);
    try testing.expectEqual(1, q.poll());
    try testing.expectEqualStrings("abc", log.buf[0..log.len]);
    try testing.expectEqual(0, q.poll());
}
