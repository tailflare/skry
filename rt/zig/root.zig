//! skry_rt for Zig: make promises, and await them with `std.Io`. It doesn't link skry_rt.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `rt.skry`'s generated types, and Skry's own.
pub const api = @import("api");

pub const Skry = api.Skry;
pub const Runtime = api.SkryRt.Runtime;
pub const Resolver = api.SkryRt.Resolver;

pub const Owner = api.SkryRt.Owner;

/// Why a promise failed, as a Zig error.
pub const Failure = Skry.Failure.Error;

/// What a promise gives: `T` for `Skry.Promise(T)`, `void` for `Skry.Done`.
pub fn Value(comptime P: type) type {
    if (P == Skry.Done) return void;
    return @typeInfo(@typeInfo(@TypeOf(P.take)).@"fn".param_types[1].?).pointer.child;
}

/// A pending promise and its resolver.
pub fn Pair(comptime P: type) type {
    return struct { promise: P, resolver: Resolver };
}

/// Makes a pending `P` and its resolver.
pub fn make(rt: Runtime, comptime P: type) error{OutOfMemory}!Pair(P) {
    var resolver: Resolver = .none;
    if (P == Skry.Done) {
        const d = rt.done(&resolver);
        if (d.table == null) return error.OutOfMemory;
        return .{ .promise = d, .resolver = resolver };
    }
    const p = rt.promise(@sizeOf(Value(P)), &resolver);
    if (p.table == null) return error.OutOfMemory;
    return .{ .promise = .{ .self = p.self, .table = @ptrCast(p.table) }, .resolver = resolver };
}

/// Settles with `value`, or `{}` for a `Skry.Done`.
pub fn resolve(r: Resolver, value: anytype) void {
    const none: u8 = 0;
    r.resolve(if (@TypeOf(value) == void) &none else @ptrCast(&value));
}

/// Memory for what the value points at, freed after it's taken. Use it before settling.
pub fn holding(r: *const Resolver) Allocator {
    return .{ .ptr = @constCast(r), .vtable = &hold_vtable };
}

const hold_vtable: Allocator.VTable = .{
    .alloc = holdAlloc,
    .resize = Allocator.noResize,
    .remap = Allocator.noRemap,
    .free = Allocator.noFree,
};

fn holdAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const r: *const Resolver = @ptrCast(@alignCast(ctx));
    return @ptrCast(r.hold(len, alignment.toByteUnits()));
}

/// What awaiting a `P` gives, in Zig's types: a result's own errors join the promise's.
pub fn Awaited(comptime P: type, comptime E: type) type {
    const I = api.skry.Idiom(Value(P));
    return switch (@typeInfo(I)) {
        .error_union => |u| (Failure || E || u.error_set)!u.payload,
        else => (Failure || E)!I,
    };
}

/// Whether `err` is the promise's own, a `Failure`, cancel or timeout, not its result's.
pub fn isFailure(err: anyerror) bool {
    inline for (@typeInfo(Failure || error{ Canceled, Timeout }).error_set.error_names.?) |name| if (err == @field(anyerror, name)) return true;
    return false;
}

/// Waits for `p` and gives its result. What that points at lasts until the task's next take. Cancelling cancels `p` too.
pub fn await(io: std.Io, p: anytype) Awaited(@TypeOf(p), error{Canceled}) {
    return awaitFor(io, p, .none) catch |err| switch (err) {
        error.Timeout => unreachable,
        else => |e| e,
    };
}

/// Like `await`, but gives up after `timeout` and cancels `p`.
pub fn awaitFor(io: std.Io, p: anytype, timeout: std.Io.Timeout) Awaited(@TypeOf(p), error{ Canceled, Timeout }) {
    if (p.table == null) return error.gone;
    if (!p.settled()) {
        const Waiting = struct {
            event: std.Io.Event = .unset,
            io: std.Io,

            fn ready(w: *@This()) void {
                // `w` can go once it's set
                const at = w.io;
                w.event.set(at);
            }
        };
        var w: Waiting = .{ .io = io };
        p.then(.init(&w, Waiting.ready), .none);
        w.event.waitTimeout(io, timeout) catch |err| {
            // It was done first, so its task is coming and needs `w`
            if (p.cancel()) w.event.waitUncancelable(io);
            return err;
        };
    }
    defer p.drop();
    if (@TypeOf(p) == Skry.Done) return p.take();
    var out: Value(@TypeOf(p)) = undefined;
    try p.take(&out);
    return api.skry.idiom(out);
}

/// Gives `err` back after saying why. The next promise this task settles passes it on.
pub fn explain(rt: Runtime, err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
    // The runtime frees it, so use its memory
    const made = rt.blob(@intCast(std.fmt.count(fmt, args)));
    if (made.owner.table == null) {
        rt.explain(@errorName(err), "");
        return err;
    }
    defer made.owner.drop();
    const why = std.fmt.bufPrint(@constCast(made.bytes.slice()), fmt, args) catch unreachable;
    rt.explain(@errorName(err), why);
    return err;
}

/// Why this task's call failed with `err`, or empty. Clears it. Lasts until the next call.
pub fn explanation(rt: Runtime, err: anyerror) []const u8 {
    return rt.explanation(@errorName(err));
}

const closed_bit: u32 = 1 << 31;

/// False if `o` or a parent is closed. Call `leave` after each true.
pub fn enter(o: *Owner) bool {
    if (o.parent) |p| if (!enter(p)) return false;
    if (@atomicRmw(u32, &o.calls, .Add, 1, .acquire) & closed_bit == 0) return true;
    _ = @atomicRmw(u32, &o.calls, .Sub, 1, .release);
    if (o.parent) |p| leave(p);
    return false;
}

pub fn leave(o: *Owner) void {
    _ = @atomicRmw(u32, &o.calls, .Sub, 1, .release);
    if (o.parent) |p| leave(p);
}

/// False if `o` or a parent is closed.
pub fn isOpen(o: *const Owner) bool {
    if (o.parent) |p| if (!isOpen(p)) return false;
    return @atomicLoad(u32, &o.calls, .acquire) & closed_bit == 0;
}
