//! Why a call failed. The failing task sets it, its promise carries it, and whoever takes that can read it.

const std = @import("std");
const Allocator = std.mem.Allocator;

const task_local = @import("task_local.zig");
const TaskLocal = task_local.TaskLocal;

/// An error's name and why, in one allocation.
pub const Told = struct {
    gpa: Allocator,
    name_len: usize,
    message_len: usize,

    fn bytes(t: *Told) []u8 {
        const base: [*]u8 = @ptrCast(t);
        return base[@sizeOf(Told)..][0 .. t.name_len + t.message_len];
    }

    pub fn name(t: *Told) []const u8 {
        return t.bytes()[0..t.name_len];
    }

    pub fn message(t: *Told) []const u8 {
        return t.bytes()[t.name_len..];
    }

    pub fn make(gpa: Allocator, error_name: []const u8, why: []const u8) ?*Told {
        const mem = gpa.alignedAlloc(u8, .of(Told), @sizeOf(Told) + error_name.len + why.len) catch return null;
        const t: *Told = @ptrCast(mem.ptr);
        t.* = .{ .gpa = gpa, .name_len = error_name.len, .message_len = why.len };
        @memcpy(t.bytes()[0..error_name.len], error_name);
        @memcpy(t.bytes()[error_name.len..], why);
        return t;
    }

    pub fn free(t: ?*Told) void {
        const x = t orelse return;
        const base: [*]align(@alignOf(Told)) u8 = @ptrCast(x);
        x.gpa.free(base[0 .. @sizeOf(Told) + x.name_len + x.message_len]);
    }
};

/// What a task was told but hasn't passed on, and what it last read.
const Slot = struct {
    pending: ?*Told = null,
    read: ?*Told = null,

    pub fn deinit(s: *Slot) void {
        Told.free(s.pending);
        Told.free(s.read);
    }
};

var slots: TaskLocal(Slot) = .{};

/// Says this task's call fails with `name`, and why. It's the task's, not the plugin's.
pub fn explain(name: []const u8, message: []const u8) void {
    const s = slots.get() orelse return;
    Told.free(s.pending);
    s.pending = Told.make(task_local.gpa, name, message);
}

/// Why this task's call failed with `name`, or empty. Clears it. Lasts until the next call.
pub fn explanation(name: []const u8) []const u8 {
    const s = slots.there() orelse return "";
    const t = s.pending orelse return "";
    if (!std.mem.eql(u8, t.name(), name)) return "";
    Told.free(s.read);
    s.read = t;
    s.pending = null;
    return t.message();
}

/// What this task was last told, whatever the error. Lasts until the next call.
pub fn last() ?*Told {
    const s = slots.there() orelse return null;
    const t = s.pending orelse return null;
    Told.free(s.read);
    s.read = t;
    s.pending = null;
    return t;
}

/// Frees what this task was told and read.
pub fn letGo() void {
    const s = slots.there() orelse return;
    s.deinit();
    s.* = .{};
}

/// Whether this task has anything to free.
pub fn holding() bool {
    const s = slots.there() orelse return false;
    return s.pending != null or s.read != null;
}

/// Takes what this task was told. The caller frees it.
pub fn pass() ?*Told {
    const s = slots.there() orelse return null;
    defer s.pending = null;
    return s.pending;
}

/// Gives this task what a promise carried.
pub fn receive(t: *Told) void {
    const s = slots.get() orelse return Told.free(t);
    Told.free(s.pending);
    s.pending = t;
}
