//! Counted bytes for the prelude's `Blob`. Each holder drops its own count.

const std = @import("std");
const Allocator = std.mem.Allocator;

const api = @import("api");
const Skry = api.Skry;

/// The count. The bytes come after it.
const Header = struct {
    gpa: Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    len: usize,

    const bytes_offset = std.mem.alignForward(usize, @sizeOf(Header), 16);

    fn whole(h: *Header) []align(16) u8 {
        const base: [*]align(16) u8 = @ptrCast(@alignCast(h));
        return base[0 .. bytes_offset + h.len];
    }

    pub fn drop(h: *Header) void {
        if (h.refs.fetchSub(1, .acq_rel) != 1) return;
        h.gpa.free(h.whole());
    }

    fn blob(h: *Header) Skry.Blob {
        return .{ .bytes = .from(h.whole()[bytes_offset..]), .owner = .from(h) };
    }
};

const table = &Skry.Owned.Impl(Header).table;

/// `size` zeroed bytes with one count, or none if memory's out.
pub fn make(gpa: Allocator, size: usize) Skry.Blob {
    const mem = gpa.alignedAlloc(u8, .@"16", Header.bytes_offset + size) catch return .{};
    @memset(mem, 0);
    const h: *Header = @ptrCast(mem.ptr);
    h.* = .{ .gpa = gpa, .len = size };
    return h.blob();
}

/// Adds a count to `b` if it's one of these, else copies it.
pub fn share(gpa: Allocator, b: Skry.Blob) Skry.Blob {
    if (b.owner.table == table) {
        const h: *Header = @ptrCast(@alignCast(b.owner.self));
        _ = h.refs.fetchAdd(1, .monotonic);
        return b;
    }
    const bytes = b.bytes.slice();
    const copy = make(gpa, bytes.len);
    if (copy.owner.table == null) return copy;
    @memcpy(@constCast(copy.bytes.slice()), bytes);
    return copy;
}
