//! Wraps an owner's objects so their calls stop once it closes, which makes it safe to unload its code.

const std = @import("std");
const Allocator = std.mem.Allocator;

const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const api = @import("api");
const rtz = @import("skry_rt_zig");

const U = lang.Unit;
const R = api.SkryRt;
const Owner = R.Owner;
const SpinLock = @import("promise.zig").SpinLock;
const TaskLocal = @import("task_local.zig").TaskLocal;

const Guards = @This();

gpa: Allocator,
unit: *const U,
variant: usize,
owner: *Owner,

/// Runs each call into the owner's code, if the host needs it somewhere special. Set it first.
around: ?Around = null,

/// Entry points for wrappers. Needs `lock`, like the lists.
stubs: dyn.Stubs = .{},

lock: SpinLock = .{},

/// Every guard made.
guards: std.ArrayList(*Guard) = .empty,

/// Dropped guards to reuse, by type.
free: std.hash_map.Auto(Kind, std.ArrayList(*Guard)) = .empty,

/// Its place in the list of `Guards`. Needs `live_lock`.
prev: ?*Guards = null,
next: ?*Guards = null,

var live: ?*Guards = null;
var live_lock: SpinLock = .{};

/// What a guard is for: a trait's object or a fn value.
pub const Kind = union(enum) {
    trait: U.DeclId,
    function: U.TypeId,
};

const Guard = struct {
    guards: *Guards,
    kind: Kind,

    /// The real object's data pointer and table.
    original: [2]usize,

    wrapper: *dyn.Wrapper,

    /// The slot of `Owned.drop`, if it's owned.
    drop: ?u32,
};

pub const Error = dyn.Wrapper.Error;

/// An owner whose code this task is in, so closing it from there doesn't wait for itself.
const Inside = struct { owner: *Owner, outer: ?*Inside };

/// The task's, as a call can park and go on in another thread.
var inside: TaskLocal(struct { newest: ?*Inside = null }) = .{};

/// How many calls this task is in that count for `o`, as calls through a child count for its parents.
pub fn insideOf(o: *const Owner) u32 {
    var n: u32 = 0;
    var at = if (inside.there()) |list| list.newest else null;
    while (at) |x| : (at = x.outer) {
        var owner: ?*const Owner = x.owner;
        while (owner) |y| : (owner = y.parent) if (y == o) {
            n += 1;
            break;
        };
    }
    return n;
}

/// One call into the owner's code. Only valid inside `around`, which has to run it once.
pub const Call = struct {
    context: *anyopaque,
    function: *const fn (context: *anyopaque) void,

    pub fn run(c: Call) void {
        c.function(c.context);
    }
};

/// What runs the calls.
pub const Around = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, call: Call) void,
};

fn into(g: *Guards, context: anytype, comptime function: fn (@TypeOf(context)) void) void {
    const a = g.around orelse return function(context);
    a.run(a.context, .{ .context = context, .function = struct {
        fn run(p: *anyopaque) void {
            function(@ptrCast(@alignCast(p)));
        }
    }.run });
}

/// Makes guards for `owner`'s code, with `unit`'s types.
pub fn create(gpa: Allocator, unit: *const U, variant: usize, owner: *Owner) Allocator.Error!*Guards {
    const g = try gpa.create(Guards);
    g.* = .{ .gpa = gpa, .unit = unit, .variant = variant, .owner = owner };
    live_lock.lock();
    defer live_lock.unlock();
    g.next = live;
    if (live) |n| n.prev = g;
    live = g;
    return g;
}

/// Whether `pair` is a guard for `top`'s code or a child's.
pub fn guarding(pair: [2]usize, top: *Owner) bool {
    live_lock.lock();
    defer live_lock.unlock();
    var at = live;
    while (at) |g| : (at = g.next) {
        if (!under(g.owner, top)) continue;
        g.lock.lock();
        defer g.lock.unlock();
        for (g.guards.items) |each| if (std.mem.eql(usize, &each.wrapper.pair(), &pair)) return true;
    }
    return false;
}

fn under(o: ?*Owner, top: *Owner) bool {
    var at = o;
    while (at) |x| : (at = x.parent) if (x == top) return true;
    return false;
}

/// Frees every guard. Only once the owner's closed and nothing uses them.
pub fn drop(g: *Guards) void {
    {
        live_lock.lock();
        defer live_lock.unlock();
        if (g.prev) |p| p.next = g.next else live = g.next;
        if (g.next) |n| n.prev = g.prev;
    }
    for (g.guards.items) |each| {
        each.wrapper.destroy(g.gpa, &g.stubs);
        g.gpa.destroy(each);
    }
    g.guards.deinit(g.gpa);
    var lists = g.free.valueIterator();
    while (lists.next()) |l| l.deinit(g.gpa);
    g.free.deinit(g.gpa);
    g.stubs.deinit(g.gpa);
    g.gpa.destroy(g);
}

/// Guards `object`, of the unit's trait `name`.
pub fn wrap(g: *Guards, comptime T: type, name: []const u8, object: T) Error!T {
    const pair = try g.make(.{ .trait = g.unit.find(name).? }, .{ @intFromPtr(object.self), @intFromPtr(object.table) });
    return .{ .self = @ptrFromInt(pair[0]), .table = @ptrFromInt(pair[1]) };
}

/// Replaces the `t` at `at` with a guarded one.
pub fn guardAt(g: *Guards, t: U.TypeId, at: *[2]usize) (Error || error{WrongKind})!void {
    const kind = g.kindOf(t) orelse return error.WrongKind;
    if (at[1] == 0) return;
    at.* = try g.make(kind, at.*);
}

/// `Guards.guard`, for hosts in any language.
pub fn guard(g: *Guards, value: R.Value) R.Status {
    if (value.address == 0) return .missing;
    g.guardAt(@fromBackingInt(@backingInt(value.type)), @ptrFromInt(value.address)) catch |err| return switch (err) {
        error.WrongKind => .wrong_kind,
        error.OutOfMemory => .out_of_memory,
        else => .unsupported,
    };
    return .ok;
}

/// The guard type for `t`, if it needs one. An `Any` doesn't get one, as its trait isn't known.
fn kindOf(g: *Guards, t: U.TypeId) ?Kind {
    const u = g.unit;
    const inner = switch (u.resolved(t)) {
        .optional => |c| c,
        else => t,
    };
    return switch (u.resolved(inner)) {
        .function => .{ .function = inner },
        .decl => |d| if (u.decl(d).kind == .trait and u.decl(d).kind.trait.dispatch == .object and !std.mem.eql(u8, u.decl(d).name, "Skry.Any")) .{ .trait = d } else null,
        else => null,
    };
}

pub fn make(g: *Guards, kind: Kind, original: [2]usize) Error![2]usize {
    g.lock.lock();
    defer g.lock.unlock();
    if (g.free.getPtr(kind)) |l| if (l.pop()) |reused| {
        reused.original = original;
        return reused.wrapper.pair();
    };
    const u = g.unit;
    const made = try g.gpa.create(Guard);
    errdefer g.gpa.destroy(made);
    made.* = .{ .guards = g, .kind = kind, .original = original, .drop = null, .wrapper = switch (kind) {
        .trait => |d| try dyn.Wrapper.trait(g.gpa, &g.stubs, u, g.variant, d, &call, made),
        .function => |t| try dyn.Wrapper.fnValue(g.gpa, &g.stubs, u, g.variant, u.resolved(t).function, &call, made, &dropped),
    } };
    errdefer made.wrapper.destroy(g.gpa, &g.stubs);
    if (kind == .trait) made.drop = dropSlot(u, kind.trait, 0);
    // Make its list now, so dropping can't run out of memory
    const l = try g.free.getOrPut(g.gpa, kind);
    if (!l.found_existing) l.value_ptr.* = .empty;
    try g.guards.append(g.gpa, made);
    return made.wrapper.pair();
}

/// Trait `d`'s slot for `Owned.drop`, in a table starting at `at`.
pub fn dropSlot(u: *const U, d: U.DeclId, at: u32) ?u32 {
    const t = u.decl(d).kind.trait;
    if (std.mem.eql(u8, u.decl(d).name, "Skry.Owned")) return at + t.functions[0].slot;
    var next = at;
    for (t.bases) |b| {
        const bd = u.resolved(b).decl;
        if (dropSlot(u, bd, next)) |s| return s;
        next += u.decl(bd).kind.trait.slots;
    }
    return null;
}

/// Saves a dropped guard to reuse.
fn retire(it: *Guard) void {
    const g = it.guards;
    g.lock.lock();
    defer g.lock.unlock();
    // No memory to save it, so it's freed with the rest
    g.free.getPtr(it.kind).?.append(g.gpa, it) catch {};
}

/// A call on a guard. Gives zero once its owner's closed.
fn call(data: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
    const it: *Guard = @ptrCast(@alignCast(data));
    const g = it.guards;
    // A fn value's call is second in its table
    const at = if (it.kind == .function) 1 else slot;
    const s = it.wrapper.slots[at];
    const plan = &s.plan.?;
    const out: [*]u8 = @ptrCast(result);
    if (!rtz.enter(g.owner)) return @memset(out[0..plan.ret_size], 0);
    defer rtz.leave(g.owner);
    // The original takes its own data pointer first
    var buffer: [16]*const anyopaque = undefined;
    const n = args.len + @intFromBool(s.self);
    const all = if (n <= buffer.len) buffer[0..n] else g.gpa.alloc(*const anyopaque, n) catch return @memset(out[0..plan.ret_size], 0);
    defer if (n > buffer.len) g.gpa.free(all);
    if (s.self) all[0] = &it.original[0];
    for (args, all[@intFromBool(s.self)..]) |arg, *to| to.* = arg;
    const table: [*]const usize = @ptrFromInt(it.original[1]);
    const Native = struct {
        plan: @TypeOf(plan),
        function: usize,
        args: @TypeOf(all),
        result: *anyopaque,

        owner: *Owner,

        fn run(n_: *@This()) void {
            // No memory to track it, so it isn't called
            const list = inside.get() orelse return @memset(@as([*]u8, @ptrCast(n_.result))[0..n_.plan.ret_size], 0);
            var in: Inside = .{ .owner = n_.owner, .outer = list.newest };
            list.newest = &in;
            defer list.newest = in.outer;
            dyn.call(n_.plan, n_.function, n_.args, n_.result);
        }
    };
    var native: Native = .{ .plan = plan, .function = table[at], .args = all, .result = result, .owner = g.owner };
    g.into(&native, Native.run);
    const ret = switch (it.kind) {
        .trait => s.method.?.signature.ret,
        .function => |t| g.unit.resolved(t).function.ret,
    };
    // No memory to guard it, so give none
    if (g.kindOf(ret) != null) g.guardAt(ret, @ptrCast(@alignCast(result))) catch @memset(out[0..plan.ret_size], 0);
    if (it.drop == at) retire(it);
}

/// A guarded fn value was dropped. Drops the real one and saves the guard.
fn dropped(data: ?*anyopaque) void {
    const it: *Guard = @ptrCast(@alignCast(data));
    const g = it.guards;
    const table: [*]const usize = @ptrFromInt(it.original[1]);
    if (table[0] != 0 and rtz.enter(g.owner)) {
        defer rtz.leave(g.owner);
        g.into(it, struct {
            fn run(each: *Guard) void {
                const drop_table: [*]const usize = @ptrFromInt(each.original[1]);
                const drop_fn: *const fn (?*anyopaque) callconv(.c) void = @ptrFromInt(drop_table[0]);
                drop_fn(@ptrFromInt(each.original[0]));
            }
        }.run);
    }
    retire(it);
}
