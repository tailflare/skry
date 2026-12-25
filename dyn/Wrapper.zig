//! A fn value or trait made at run time. Every call goes to one handler.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const Unit = @import("skry_lang").Unit;
const dyn = @import("root.zig");
const Plan = dyn.Plan;
const Stubs = dyn.Stubs;
const Closure = dyn.Closure;

const Wrapper = @This();

/// A COM or Virtual object's table. The object is this field's address.
vtbl: usize,

handler: Handler,
data: ?*anyopaque,

/// Called when a fn value is dropped.
dropped: ?*const fn (data: ?*anyopaque) void,

/// Many objects share this table, so the handler gets the data pointer first. `drop` is slot 0 and `call` slot 1.
shared: bool = false,

table: []usize,
slots: []Slot,

/// Gets the slot, a pointer to each argument, and where to write the result.
pub const Handler = *const fn (data: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void;

pub const Slot = struct {
    wrapper: *Wrapper,
    index: u32,

    /// Null for a gap or a fn value's call.
    method: ?Unit.Trait.Method = null,

    /// Whether it takes an object pointer, which the handler isn't given.
    self: bool = true,

    plan: ?Plan = null,
    closure: ?*Closure = null,
};

pub const Error = Plan.Error || error{WrongKind};

/// A fn value of `sig`.
pub fn fnValue(a: Allocator, stubs: *Stubs, u: *const Unit, v: usize, sig: Unit.Signature, handler: Handler, data: ?*anyopaque, dropped: ?*const fn (?*anyopaque) void) Error!*Wrapper {
    const w = try make(a, 2, handler, data);
    errdefer w.destroy(a, stubs);
    w.dropped = dropped;
    if (dropped != null) w.table[0] = @intFromPtr(&drop);
    w.slots[1].plan = try Plan.withData(a, u, sig, v);
    try w.bind(a, stubs, 1);
    return w;
}

/// An object for trait `d`.
pub fn trait(a: Allocator, stubs: *Stubs, u: *const Unit, v: usize, d: Unit.DeclId, handler: Handler, data: ?*anyopaque) Error!*Wrapper {
    const t = switch (u.decl(d).kind) {
        .trait => |t| t,
        else => return error.WrongKind,
    };
    const w = try make(a, t.slotsOn(v), handler, data);
    errdefer w.destroy(a, stubs);
    try w.place(a, u, v, d, 0, t.dispatch);
    for (0..w.slots.len) |i| if (w.slots[i].plan != null) try w.bind(a, stubs, @intCast(i));
    return w;
}

/// A shared table for fn values of `sig`.
pub fn sharedFn(a: Allocator, stubs: *Stubs, u: *const Unit, v: usize, sig: Unit.Signature, handler: Handler, data: ?*anyopaque) Error!*Wrapper {
    const w = try make(a, 2, handler, data);
    errdefer w.destroy(a, stubs);
    w.shared = true;
    const none = for (u.types, 0..) |t, i| {
        if (t == .void) break @as(Unit.TypeId, @fromBackingInt(@intCast(i)));
    } else return error.Unsupported;
    w.slots[0].plan = try Plan.withData(a, u, .{ .params = &.{}, .ret = none }, v);
    w.slots[1].plan = try Plan.withData(a, u, sig, v);
    try w.bind(a, stubs, 0);
    try w.bind(a, stubs, 1);
    return w;
}

/// A shared table for Skry trait `d`.
pub fn sharedTrait(a: Allocator, stubs: *Stubs, u: *const Unit, v: usize, d: Unit.DeclId, handler: Handler, data: ?*anyopaque) Error!*Wrapper {
    const t = switch (u.decl(d).kind) {
        .trait => |t| if (t.dispatch == .object) t else return error.WrongKind,
        else => return error.WrongKind,
    };
    const w = try make(a, t.slotsOn(v), handler, data);
    errdefer w.destroy(a, stubs);
    w.shared = true;
    try w.place(a, u, v, d, 0, t.dispatch);
    for (0..w.slots.len) |i| if (w.slots[i].plan != null) try w.bind(a, stubs, @intCast(i));
    return w;
}

fn make(a: Allocator, n: u32, handler: Handler, data: ?*anyopaque) Allocator.Error!*Wrapper {
    const w = try a.create(Wrapper);
    errdefer a.destroy(w);
    const table = try a.alloc(usize, n);
    errdefer a.free(table);
    @memset(table, 0);
    const slots = try a.alloc(Slot, n);
    for (slots, 0..) |*s, i| s.* = .{ .wrapper = w, .index = @intCast(i) };
    w.* = .{ .vtbl = @intFromPtr(table.ptr), .handler = handler, .data = data, .dropped = null, .table = table, .slots = slots };
    return w;
}

/// Fills in trait `d`'s functions and its bases', from slot `at`.
fn place(w: *Wrapper, a: Allocator, u: *const Unit, v: usize, d: Unit.DeclId, at: u32, dispatch: Unit.Trait.Dispatch) Error!void {
    const t = u.decl(d).kind.trait;
    var next = at;
    for (t.bases) |b| {
        const bd = u.resolved(b).decl;
        try w.place(a, u, v, bd, next, dispatch);
        next += u.decl(bd).kind.trait.slotsOn(v);
    }
    for (t.functions) |m| {
        if (!m.only.contains(v)) continue;
        // COM and Virtual tables carry on from their base's slots
        const s = &w.slots[if (dispatch == .object) at + m.slot else m.slotOn(v)];
        s.method = m;
        s.self = !m.static;
        s.plan = if (dispatch != .object) try Plan.method(a, u, m.signature, v) else if (m.static) try Plan.make(a, u, m.signature, v, &.{}) else try Plan.withData(a, u, m.signature, v);
    }
}

fn bind(w: *Wrapper, a: Allocator, stubs: *Stubs, i: u32) Error!void {
    const s = &w.slots[i];
    s.closure = try Closure.make(a, stubs, &s.plan.?, &call, s);
    w.table[i] = s.closure.?.code;
}

fn call(data: ?*anyopaque, args: []const *anyopaque, result: *anyopaque) void {
    const s: *Slot = @ptrCast(@alignCast(data));
    if (s.wrapper.shared) return s.wrapper.handler(s.wrapper.data, s.index, args, result);
    // The handler sees a call as slot 0, but the table has `drop` there
    const slot = if (s.method == null) 0 else s.index;
    s.wrapper.handler(s.wrapper.data, slot, if (s.self) args[1..] else args, result);
}

fn drop(self: ?*anyopaque) callconv(.c) void {
    const w: *Wrapper = @ptrCast(@alignCast(self));
    w.dropped.?(w.data);
}

/// Its data pointer and table.
pub fn pair(w: *Wrapper) [2]usize {
    return .{ @intFromPtr(w), @intFromPtr(w.table.ptr) };
}

/// The table shared objects hold.
pub fn tableAddress(w: *Wrapper) usize {
    return @intFromPtr(w.table.ptr);
}

/// A COM or Virtual object's address.
pub fn object(w: *Wrapper) usize {
    return @intFromPtr(&w.vtbl);
}

/// Only once nothing can call it.
pub fn destroy(w: *Wrapper, a: Allocator, stubs: *Stubs) void {
    for (w.slots) |*s| {
        if (s.closure) |c| c.destroy(a, stubs);
        if (s.plan) |p| p.deinit(a);
    }
    a.free(w.slots);
    a.free(w.table);
    a.destroy(w);
}

test {
    _ = @import("tests_wrapper.zig");
}
