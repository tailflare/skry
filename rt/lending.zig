//! Copies of lent values. Each lasts until its handle ends, its lender closes or the list's dropped.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const R = api.SkryRt;
const root = @import("root.zig");
const handles = @import("handles.zig");
const promises = @import("promise.zig");
const SpinLock = promises.SpinLock;

const Lending = @This();

gpa: Allocator,
unit: *root.Unit,
type: R.Type,
lock: SpinLock = .{},
entries: std.ArrayList(*Entry) = .empty,

/// One for the holder and one for each entry, so a late end still finds the list.
refs: std.atomic.Value(u32) = .init(1),

/// Goes up when entries come and go.
moved: std.atomic.Value(u32) = .init(0),

const Entry = struct {
    list: *Lending,
    copy: *root.Copy,
    handle: usize = 0,

    /// One for the list and one for each snapshot.
    refs: std.atomic.Value(u32) = .init(1),

    removed: std.atomic.Value(bool) = .init(false),

    fn ref(e: *Entry) void {
        _ = e.refs.fetchAdd(1, .monotonic);
    }

    fn unref(e: *Entry) void {
        if (e.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = e.list.gpa;
        e.copy.drop();
        gpa.destroy(e);
    }

    /// Its handle ended.
    fn ended(e: *Entry) void {
        e.list.take(e);
    }

    fn value(e: *Entry) R.Value {
        return .{ .type = e.list.type, .address = @intFromPtr(e.copy.copy.value.ptr), .count = .none };
    }
};

pub fn create(gpa: Allocator, unit: *root.Unit, t: R.Type) ?*Lending {
    const l = gpa.create(Lending) catch return null;
    l.* = .{ .gpa = gpa, .unit = unit, .type = t };
    return l;
}

fn unref(l: *Lending) void {
    if (l.refs.fetchSub(1, .acq_rel) != 1) return;
    l.entries.deinit(l.gpa);
    l.gpa.destroy(l);
}

pub fn lend(l: *Lending, v: R.Value, lender: ?*R.Owner) usize {
    const copy = root.Copy.make(l.unit, v) catch return 0;
    const e = l.gpa.create(Entry) catch {
        copy.drop();
        return 0;
    };
    e.* = .{ .list = l, .copy = copy };
    {
        l.lock.lock();
        defer l.lock.unlock();
        l.entries.append(l.gpa, e) catch {
            e.unref();
            return 0;
        };
    }
    _ = l.refs.fetchAdd(1, .monotonic);
    _ = l.moved.fetchAdd(1, .release);
    // List it first, in case it ends right away
    e.handle = handles.hold(lender, .init(e, Entry.ended));
    if (e.handle == 0) l.take(e);
    return e.handle;
}

/// Takes it out of the list, once.
fn take(l: *Lending, e: *Entry) void {
    if (e.removed.swap(true, .acq_rel)) return;
    {
        l.lock.lock();
        defer l.lock.unlock();
        for (l.entries.items, 0..) |x, i| if (x == e) {
            _ = l.entries.orderedRemove(i);
            break;
        };
    }
    _ = l.moved.fetchAdd(1, .release);
    e.unref();
    l.unref();
}

const Snapshot = struct {
    gpa: Allocator,
    entries: []*Entry,
    values: []R.Value,

    pub fn drop(s: *Snapshot) void {
        for (s.entries) |e| e.unref();
        s.gpa.free(s.entries);
        s.gpa.free(s.values);
        s.gpa.destroy(s);
    }
};

pub fn snapshot(l: *Lending, out: *api.skry.ConstSlice(R.Value)) api.Skry.Owned {
    out.* = .empty;
    const s = l.gpa.create(Snapshot) catch return .none;
    s.* = .{ .gpa = l.gpa, .entries = &.{}, .values = &.{} };
    l.lock.lock();
    const n = l.entries.items.len;
    s.entries = l.gpa.alloc(*Entry, n) catch {
        l.lock.unlock();
        l.gpa.destroy(s);
        return .none;
    };
    @memcpy(s.entries, l.entries.items);
    for (s.entries) |e| e.ref();
    l.lock.unlock();
    s.values = l.gpa.alloc(R.Value, n) catch {
        s.values = &.{};
        s.drop();
        return .none;
    };
    for (s.entries, s.values) |e, *v| v.* = e.value();
    out.* = .from(s.values);
    return .from(s);
}

pub fn changes(l: *Lending) u32 {
    return l.moved.load(.acquire);
}

/// Ends every handle and frees the copies.
pub fn drop(l: *Lending) void {
    while (true) {
        const handle = blk: {
            l.lock.lock();
            defer l.lock.unlock();
            if (l.entries.items.len == 0) break;
            break :blk l.entries.items[l.entries.items.len - 1].handle;
        };
        // It's already ending, and that takes it out
        if (!handles.end(handle)) std.Thread.yield() catch {};
    }
    l.unref();
}
