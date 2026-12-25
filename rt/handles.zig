//! Handles for `hold`. Each has a slot and a generation, so old ones safely find nothing. Finding one needs no lock.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const Owner = api.SkryRt.Owner;
const Task = @import("promise.zig").Task;
const SpinLock = @import("promise.zig").SpinLock;
const Guards = @import("guards.zig");

const is64 = @sizeOf(usize) == 8;

/// 32-bit handles fit about a million at once, with 4096 generations.
const index_bits = if (is64) 28 else 20;
const gen_bits = if (is64) 32 else 12;
const chunk_bits = 12;
const chunk_len = 1 << chunk_bits;
const max_chunks = 1 << (index_bits - chunk_bits);
const Gen = @Int(.unsigned, gen_bits);

const Slot = struct {
    /// Its generation, with the low bit set while it's live. A usize so it's atomic on x86 too.
    state: std.atomic.Value(usize) = .init(0),

    owner: ?*Owner = null,
    end: Task = .none,
    next_free: u32 = 0,
};

var chunks: [max_chunks]std.atomic.Value(?*[chunk_len]Slot) = @splat(.init(null));
var lock: SpinLock = .{};

/// Frees every slot before unloading. Only once there are no handles.
pub fn releaseAll() void {
    lock.lock();
    defer lock.unlock();
    for (&chunks) |*c| std.heap.page_allocator.destroy(c.swap(null, .acq_rel) orelse break);
    made = 0;
    free_head = 0;
}

/// How many slots there are, and the first free one plus 1, or 0.
var made: u32 = 0;
var free_head: u32 = 0;

fn slotAt(index: u32) ?*Slot {
    const chunk = chunks[index >> chunk_bits].load(.acquire) orelse return null;
    return &chunk[index & (chunk_len - 1)];
}

fn live(gen: Gen) usize {
    return (@as(usize, gen) << 1) | 1;
}

fn split(handle: usize) struct { u32, Gen } {
    return .{ @intCast(handle & ((1 << index_bits) - 1)), @truncate(handle >> index_bits) };
}

fn join(index: u32, gen: Gen) usize {
    return (@as(usize, gen) << index_bits) | index;
}

/// Makes a handle that runs `end` once, when it's ended or `owner` closes. 0 if memory's out.
pub fn hold(owner: ?*Owner, ends: Task) usize {
    lock.lock();
    defer lock.unlock();
    const index = if (free_head != 0) blk: {
        const i = free_head - 1;
        free_head = slotAt(i).?.next_free;
        break :blk i;
    } else blk: {
        if (made >= max_chunks * chunk_len) return 0;
        if (made % chunk_len == 0) {
            const chunk = std.heap.page_allocator.create([chunk_len]Slot) catch return 0;
            chunk.* = @splat(.{});
            chunks[made >> chunk_bits].store(chunk, .release);
        }
        made += 1;
        break :blk made - 1;
    };
    const s = slotAt(index).?;
    // Generations start at 1, so a handle's never 0
    const next: Gen = @truncate((s.state.load(.monotonic) >> 1) +% 1);
    const gen: Gen = if (next == 0) 1 else next;
    s.owner = owner;
    s.end = ends;
    s.state.store(live(gen), .release);
    return join(index, gen);
}

/// Takes `handle` out and gives its end. Only works once.
fn take(handle: usize) ?Task {
    const index, const gen = split(handle);
    const s = slotAt(index) orelse return null;
    if (s.state.cmpxchgStrong(live(gen), live(gen) & ~@as(usize, 1), .acq_rel, .acquire) != null) return null;
    lock.lock();
    defer lock.unlock();
    const task = s.end;
    s.end = .none;
    s.owner = null;
    s.next_free = free_head;
    free_head = index + 1;
    return task;
}

/// Runs `handle`'s end. False if it already ran.
pub fn end(handle: usize) bool {
    const task = take(handle) orelse return false;
    task.call(.{});
    task.drop();
    return true;
}

fn under(o: ?*Owner, top: *Owner) bool {
    var at = o;
    while (at) |x| : (at = x.parent) if (x == top) return true;
    return false;
}

/// The first live handle that `match` picks.
fn firstWhere(top: *Owner, match: *const fn (*Owner, *const Slot) bool) ?usize {
    lock.lock();
    defer lock.unlock();
    for (0..made) |i| {
        const s = slotAt(@intCast(i)).?;
        const state = s.state.load(.acquire);
        if (state & 1 == 0 or !match(top, s)) continue;
        return join(@intCast(i), @truncate(state >> 1));
    }
    return null;
}

fn heldUnder(top: *Owner, s: *const Slot) bool {
    return under(s.owner, top);
}

fn endsUnder(top: *Owner, s: *const Slot) bool {
    return Guards.guarding(.{ @intFromPtr(s.end.self), @intFromPtr(s.end.table) }, top);
}

/// Runs the ends `o` and its children hold. Drops others' ends that are in their code.
pub fn letGo(o: *Owner) void {
    while (firstWhere(o, heldUnder)) |handle| _ = end(handle);
    while (firstWhere(o, endsUnder)) |handle| if (take(handle)) |task| task.drop();
}
