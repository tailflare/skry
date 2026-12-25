//! Promises and their resolvers. One future type is behind all of them.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const TaskLocal = @import("task_local.zig").TaskLocal;
const explain = @import("explain.zig");

const Skry = api.Skry;
const Owner = api.SkryRt.Owner;
const Queue = Skry.Queue;
const Failure = Skry.Failure;
pub const Task = @typeInfo(@TypeOf(Queue.post)).@"fn".param_types[1].?;

const ok: Failure = @fromBackingInt(0);

/// Memory a value points at, stored with its future.
const Held = struct {
    next: ?*Held,
    gpa: Allocator,

    /// The whole block, this header included.
    all: []align(16) u8,

    const before = std.mem.alignForward(usize, @sizeOf(Held), 16);

    fn freeAll(first: ?*Held) void {
        var at = first;
        while (at) |h| {
            at = h.next;
            h.gpa.free(h.all);
        }
    }
};

/// What a task's last result points at. Lasts until it takes another.
const Taken = struct {
    held: ?*Held = null,

    pub fn deinit(t: *Taken) void {
        Held.freeAll(t.held);
    }
};

var taken: TaskLocal(Taken) = .{};

/// Frees what this task last took.
pub fn letGo() void {
    const t = taken.there() orelse return;
    Held.freeAll(t.held);
    t.held = null;
}

/// The header before a value's bytes, so every type uses one table.
pub const Future = struct {
    gpa: Allocator,

    /// One for the promise and one for the resolver.
    refs: std.atomic.Value(u32) = .init(2),

    bits: std.atomic.Value(u32) = .init(0),
    failure: Failure = ok,
    size: usize,
    waiter: Task = .none,

    /// Where the waiter runs. None means `carries_on`.
    where: Queue = .none,

    /// Where the resolver wants waiters to run. None means the settling thread.
    carries_on: Queue = .none,

    /// What the value points at. Only the resolver adds to it, and only before settling.
    held: ?*Held = null,

    /// The resolver's task, for when the waiter cancels.
    cancelling: Task = .none,

    /// Why it failed, for whoever takes it.
    told: ?*explain.Told = null,

    /// Who has to settle it, and its place in that list. Needs `owed_lock`.
    owed: ?*Owner = null,
    owed_prev: ?*Future = null,
    owed_next: ?*Future = null,

    const settled_bit: u32 = 1;
    const waiter_bit: u32 = 2;
    const cancelled_bit: u32 = 4;
    const on_cancel_bit: u32 = 8;

    /// Whoever sets it runs `cancelling`, so it only runs once.
    const on_cancel_ran_bit: u32 = 16;

    /// Whoever sets it settles it, so that only happens once.
    const claimed_bit: u32 = 32;

    /// Where the value goes, aligned for anything.
    const value_offset = std.mem.alignForward(usize, @sizeOf(Future), 16);

    pub fn create(gpa: Allocator, size: usize) Allocator.Error!*Future {
        const bytes = try gpa.alignedAlloc(u8, .@"16", value_offset + size);
        const f: *Future = @ptrCast(bytes.ptr);
        f.* = .{ .gpa = gpa, .size = size };
        return f;
    }

    /// Makes a promise for a value of `size` bytes, and its resolver.
    pub fn promise(gpa: Allocator, size: usize, resolver: *api.SkryRt.Resolver) Skry.Promise(u8) {
        const f = create(gpa, size) catch {
            resolver.* = .none;
            return .none;
        };
        resolver.* = .from(f);
        return .from(f);
    }

    /// Makes a promise with no value, and its resolver.
    pub fn done(gpa: Allocator, resolver: *api.SkryRt.Resolver) Skry.Done {
        const f = create(gpa, 0) catch {
            resolver.* = .none;
            return .none;
        };
        resolver.* = .from(f);
        return .from(@as(*AsDone, @ptrCast(f)));
    }

    fn value(f: *Future) [*]u8 {
        const base: [*]u8 = @ptrCast(f);
        return base + value_offset;
    }

    fn unref(f: *Future) void {
        if (f.refs.fetchSub(1, .acq_rel) != 1) return;
        Held.freeAll(f.held);
        explain.Told.free(f.told);
        // Already settled, so it never ran
        if (f.bits.load(.acquire) & on_cancel_ran_bit == 0) f.cancelling.drop();
        const base: [*]align(16) u8 = @ptrCast(@alignCast(f));
        f.gpa.free(base[0 .. value_offset + f.size]);
    }

    fn settle(f: *Future, failure: Failure, from: ?*const anyopaque) void {
        if (f.bits.fetchOr(claimed_bit, .acq_rel) & claimed_bit != 0) return;
        if (@atomicLoad(?*Owner, &f.owed, .acquire) != null) {
            owed_lock.lock();
            defer owed_lock.unlock();
            unlink(f);
        }
        f.failure = failure;
        f.told = explain.pass();
        if (from) |v| @memcpy(f.value()[0..f.size], @as([*]const u8, @ptrCast(v))[0..f.size]);
        const was = f.bits.fetchOr(settled_bit, .acq_rel);
        if (was & waiter_bit != 0 and was & cancelled_bit == 0) run(f.waiter, f.target());
    }

    fn target(f: *const Future) Queue {
        return if (f.where.table != null) f.where else f.carries_on;
    }

    fn run(task: Task, where: Queue) void {
        // Posting only fails if memory's out, so run it here
        if (where.table != null and where.post(task)) return;
        task.call(.{});
        task.drop();
    }

    // The promise's side, for whoever waits

    pub fn settled(f: *Future) bool {
        return f.bits.load(.acquire) & settled_bit != 0;
    }

    pub fn take(f: *Future, out: *u8) Failure {
        if (!f.settled()) return .invalid;
        if (f.told) |t| {
            f.told = null;
            explain.receive(t);
        }
        if (f.failure != ok) return f.failure;
        @memcpy(@as([*]u8, @ptrCast(out))[0..f.size], f.value()[0..f.size]);
        if (f.held != null) {
            // Leaks if memory's out, as freeing it would break the value
            if (taken.get()) |t| {
                Held.freeAll(t.held);
                t.held = f.held;
            }
            f.held = null;
        }
        return ok;
    }

    pub fn then(f: *Future, task: Task, where: Queue) void {
        f.waiter = task;
        f.where = where;
        const was = f.bits.fetchOr(waiter_bit, .acq_rel);
        if (was & settled_bit != 0) run(task, f.target());
    }

    pub fn cancel(f: *Future) bool {
        const was = f.bits.fetchOr(cancelled_bit, .acq_rel);
        if (was & on_cancel_bit != 0) f.runOnCancel();
        const runs = was & settled_bit != 0;
        // It won't run now, so drop it
        if (!runs and was & waiter_bit != 0) f.waiter.drop();
        f.unref();
        return runs and was & waiter_bit != 0;
    }

    fn runOnCancel(f: *Future) void {
        const was = f.bits.fetchOr(on_cancel_ran_bit, .acq_rel);
        if (was & on_cancel_ran_bit != 0) return;
        if (was & settled_bit == 0) f.cancelling.call(.{});
        f.cancelling.drop();
    }

    pub fn drop(f: *Future) void {
        f.unref();
    }

    // The resolver's side, for whoever does the work

    pub fn hold(f: *Future, size: usize, alignment: usize) ?*anyopaque {
        if (alignment > 16 or f.settled()) return null;
        const room = std.math.add(usize, Held.before, size) catch return null;
        const all = f.gpa.alignedAlloc(u8, .@"16", room) catch return null;
        const h: *Held = @ptrCast(all.ptr);
        h.* = .{ .next = f.held, .gpa = f.gpa, .all = all };
        f.held = h;
        return all.ptr + Held.before;
    }

    pub fn resolve(f: *Future, v: *const anyopaque) void {
        f.settle(ok, v);
        f.unref();
    }

    pub fn fail(f: *Future, failure: Failure) void {
        f.settle(if (failure == ok) .internal else failure, null);
        f.unref();
    }

    pub fn cancelled(f: *Future) bool {
        return f.bits.load(.acquire) & cancelled_bit != 0;
    }

    pub fn on_cancel(f: *Future, task: Task) void {
        f.cancelling = task;
        const was = f.bits.fetchOr(on_cancel_bit, .acq_rel);
        if (was & cancelled_bit != 0) f.runOnCancel();
    }

    pub fn carry_on(f: *Future, where: Queue) void {
        f.carries_on = where;
    }

    pub fn owed_by(f: *Future, owner: *Owner) void {
        owed_lock.lock();
        defer owed_lock.unlock();
        if (f.owed != null or f.bits.load(.acquire) & claimed_bit != 0) return;
        f.owed_next = owed_head;
        if (owed_head) |h| h.owed_prev = f;
        owed_head = f;
        @atomicStore(?*Owner, &f.owed, owner, .release);
    }

    fn owes(f: *const Future, o: *Owner) bool {
        var at: ?*Owner = f.owed;
        while (at) |x| : (at = x.parent) if (x == o) return true;
        return false;
    }
};

/// Futures that owners still have to settle, newest first.
var owed_head: ?*Future = null;

var owed_lock: SpinLock = .{};

pub const SpinLock = struct {
    held: std.atomic.Value(u32) = .init(0),

    pub fn lock(l: *SpinLock) void {
        while (l.held.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.Thread.yield() catch {};
    }

    pub fn unlock(l: *SpinLock) void {
        l.held.store(0, .release);
    }
};

/// Needs `owed_lock`. Does nothing if it's not in the list.
fn unlink(f: *Future) void {
    if (f.owed == null) return;
    if (f.owed_prev) |p| p.owed_next = f.owed_next else owed_head = f.owed_next;
    if (f.owed_next) |n| n.owed_prev = f.owed_prev;
    @atomicStore(?*Owner, &f.owed, null, .release);
    f.owed_prev = null;
    f.owed_next = null;
}

/// Settles what `o` and its children still owe with `gone`, once it's closed.
pub fn settleOwed(o: *Owner) void {
    while (true) {
        const f = blk: {
            owed_lock.lock();
            defer owed_lock.unlock();
            var at = owed_head;
            while (at) |x| : (at = x.owed_next) if (x.owes(o)) {
                unlink(x);
                // Hold it while settling, as its resolver could let go
                _ = x.refs.fetchAdd(1, .acq_rel);
                break :blk x;
            };
            return;
        };
        f.settle(.gone, null);
        f.unref();
    }
}

/// A future as a `Skry.Done`.
const AsDone = opaque {
    fn of(d: *AsDone) *Future {
        return @ptrCast(@alignCast(d));
    }

    pub fn settled(d: *AsDone) bool {
        return of(d).settled();
    }

    pub fn take(d: *AsDone) Failure {
        var none: u8 = 0;
        return of(d).take(&none);
    }

    pub fn then(d: *AsDone, task: Task, where: Queue) void {
        of(d).then(task, where);
    }

    pub fn cancel(d: *AsDone) bool {
        return of(d).cancel();
    }

    pub fn drop(d: *AsDone) void {
        of(d).drop();
    }
};

/// Work for one thread. Posting adds to a list, polling takes the whole list.
pub const Local = struct {
    gpa: Allocator,
    head: std.atomic.Value(?*Node) = .init(null),

    const Node = struct {
        next: ?*Node,
        task: Task,
    };

    pub fn make(gpa: Allocator) Queue {
        const q = gpa.create(Local) catch return .none;
        q.* = .{ .gpa = gpa };
        return .from(q);
    }

    pub fn post(q: *Local, task: Task) bool {
        const node = q.gpa.create(Node) catch return false;
        node.task = task;
        var head = q.head.load(.monotonic);
        while (true) {
            node.next = head;
            head = q.head.cmpxchgWeak(head, node, .release, .monotonic) orelse return true;
        }
    }

    pub fn poll(q: *Local) u32 {
        // Newest first, so reverse it
        var list = q.head.swap(null, .acquire);
        var oldest: ?*Node = null;
        while (list) |n| {
            list = n.next;
            n.next = oldest;
            oldest = n;
        }
        var count: u32 = 0;
        while (oldest) |n| {
            oldest = n.next;
            const task = n.task;
            q.gpa.destroy(n);
            task.call(.{});
            task.drop();
            count += 1;
        }
        return count;
    }

    /// Drops anything still posted without running it.
    pub fn drop(q: *Local) void {
        var list = q.head.swap(null, .acquire);
        while (list) |n| {
            list = n.next;
            n.task.drop();
            q.gpa.destroy(n);
        }
        q.gpa.destroy(q);
    }
};
