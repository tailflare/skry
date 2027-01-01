//! Deep copies by type. Fn values, trait objects and pointers with no length keep their address.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Unit = @import("skry_lang").Unit;
const Value = @import("Value.zig");

/// Checks that `len` bytes at `address` can be read.
pub const Readable = struct {
    ctx: ?*anyopaque = null,
    check: *const fn (ctx: ?*anyopaque, address: u64, len: u64) bool,
};

pub const Options = struct {
    /// Without one, everything counts as readable.
    readable: ?Readable = null,
};

pub const Error = Allocator.Error || Value.Error || error{
    /// A pointer led to memory that can't be read.
    Unreadable,
};

/// A copy, all in its own arena.
pub const Copy = struct {
    arena: std.heap.ArenaAllocator,
    value: Value,

    pub fn deinit(c: *Copy) void {
        c.arena.deinit();
    }
};

/// What copying works in. Reuse it to allocate only once.
pub const Scratch = struct {
    seen: std.hash_map.Auto(Key, u64) = .empty,
    work: std.ArrayList(Work) = .empty,

    pub fn deinit(s: *Scratch, gpa: Allocator) void {
        s.seen.deinit(gpa);
        s.work.deinit(gpa);
    }
};

/// Copies `x` and everything it points at.
pub fn copy(gpa: Allocator, x: Value, options: Options) Error!Copy {
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const value = try copyIn(gpa, arena.allocator(), x, options, &scratch);
    return .{ .arena = arena, .value = value };
}

/// Copies `x` and everything it points at into `a`, like an arena used again. `scratch` is what it works in, from `gpa`.
pub fn copyIn(gpa: Allocator, a: Allocator, x: Value, options: Options, scratch: *Scratch) Error!Value {
    scratch.seen.clearRetainingCapacity();
    scratch.work.clearRetainingCapacity();
    var c: Copier = .{ .gpa = gpa, .a = a, .options = options, .seen = &scratch.seen, .work = &scratch.work };
    const n = try x.extent();
    const root = try c.bytes(@intFromPtr(x.ptr), n, x, 1, x.unit.mem(x.type, x.variant).alignment);
    const to: [*]u8 = @ptrFromInt(@as(usize, @intCast(root)));
    var from: Value = .at(x.unit, x.variant, x.type, x.ptr);
    from.count = x.count;
    try c.work.append(gpa, .{ .to = to, .from = from });
    while (c.work.pop()) |w| try c.walk(moved(w.from, w.to), w.from);
    return moved(x, to);
}

/// `x`'s type, somewhere else.
fn moved(x: Value, to: [*]u8) Value {
    var out = x;
    out.ptr = to;
    return out;
}

const Key = struct { address: u64, unit: *const Unit, type: Unit.TypeId, len: u64 };

/// A copied item that still needs its insides copied.
const Work = struct { to: [*]u8, from: Value };

const Copier = struct {
    gpa: Allocator,
    a: Allocator,
    options: Options,
    seen: *std.hash_map.Auto(Key, u64),
    work: *std.ArrayList(Work),

    fn check(c: *Copier, address: u64, len: u64) Error!void {
        const r = c.options.readable orelse return;
        if (len > 0 and !r.check(r.ctx, address, len)) return error.Unreadable;
    }

    /// Copies `len` bytes of `x`'s type, or gives the copy made earlier.
    fn bytes(c: *Copier, address: u64, len: u64, x: Value, n: u64, alignment: u64) Error!u64 {
        const key: Key = .{ .address = address, .unit = x.unit, .type = x.type, .len = n };
        const got = try c.seen.getOrPut(c.gpa, key);
        if (got.found_existing) return got.value_ptr.*;
        errdefer _ = c.seen.remove(key);
        try c.check(address, len);
        const size = std.math.cast(usize, len) orelse return error.OutOfRange;
        const to = c.a.rawAlloc(@max(size, 1), .fromByteUnits(@intCast(@max(alignment, 1))), @returnAddress()) orelse return error.OutOfMemory;
        @memcpy(to[0..size], @as([*]const u8, @ptrFromInt(@as(usize, @intCast(address))))[0..size]);
        got.value_ptr.* = @intFromPtr(to);
        return @intFromPtr(to);
    }

    /// Copies `n` items `x` leads to, to be walked later.
    fn items(c: *Copier, x: Value, address: u64, t: Unit.TypeId, n: u64) Error!u64 {
        if (address == 0) return 0;
        const m = x.unit.mem(t, x.variant);
        const one: Value = .at(x.unit, x.variant, t, @ptrFromInt(@as(usize, @intCast(address))));
        // A counted array runs past the item's end
        const len = if (n == 1) try one.extent() else n * m.size;
        if (n == 1) try c.check(address, m.size);
        const seen = c.seen.contains(.{ .address = address, .unit = one.unit, .type = one.type, .len = n });
        const to = try c.bytes(address, len, one, n, m.alignment);
        if (!seen and !plain(x.unit, t)) for (0..@as(usize, @intCast(n))) |i| {
            const off: usize = @intCast(i * m.size);
            try c.work.append(c.gpa, .{ .to = @as([*]u8, @ptrFromInt(@as(usize, @intCast(to)))) + off, .from = moved(one, one.ptr + off) });
        }
        return to;
    }

    /// Copies the string `x` starts with.
    fn string(c: *Copier, x: Value) Error!u64 {
        const a = x.word(0);
        const n = x.word(x.wordSize());
        return if (a == 0) 0 else c.bytes(a, n, x, n, 1);
    }

    /// Copies a zero-terminated string.
    fn text(c: *Copier, x: Value, unit: u8) Error!u64 {
        const address = x.word(0);
        if (address == 0) return 0;
        try c.check(address, unit);
        const n: u64 = if (unit == 2)
            std.mem.len(@as([*:0]const u16, @ptrFromInt(@as(usize, @intCast(address)))))
        else
            std.mem.len(@as([*:0]const u8, @ptrFromInt(@as(usize, @intCast(address)))));
        return c.bytes(address, (n + 1) * unit, x, n, unit);
    }

    /// Copies what `from` points at and updates `to`.
    fn walk(c: *Copier, to: Value, from: Value) Error!void {
        const u = from.unit;
        switch (from.kind()) {
            .pointer => {
                const p = u.resolved(from.type).pointer;
                if (p.many or !follows(u, p.child)) return;
                to.setWord(0, try c.items(from, from.word(0), p.child, 1));
            },
            .cstring => to.setWord(0, try c.text(from, 1)),
            .osstring => to.setWord(0, try c.text(from, if (u.variants[from.variant].platform.os() == .windows) 2 else 1)),
            .string => to.setWord(0, try c.string(from)),
            .any => if (try from.held()) |x| {
                to.setWord(0, try c.string(from));
                (try to.get("value")).setWord(0, try c.items(x, @intFromPtr(x.ptr), x.type, 1));
            } else if (try from.heldName() != null) {
                // Nobody knows what's in it
                to.setWord(0, try c.string(from));
                (try to.get("value")).setWord(0, 0);
            } else try to.holdNone(),
            .slice => to.setWord(0, try c.items(from, from.word(0), u.resolved(from.type).slice.child, try from.len())),
            .optional => if (try from.some()) |inside| try c.walk((try to.some()).?, inside),
            .array => {
                if (plain(u, u.resolved(from.type).array.child)) return;
                for (0..@as(usize, @intCast(try from.len()))) |i| try c.walk(try to.element(i), try from.element(i));
            },
            .@"struct" => {
                if (try from.base()) |b| try c.walk((try to.base()).?, b);
                for (try from.fields(), 0..) |f, i| {
                    if (!f.only.contains(from.variant) or f.type == null or plain(u, f.type.?)) continue;
                    try c.walk(try to.field(@intCast(i)), try from.field(@intCast(i)));
                }
            },
            // Only a tagged union knows which member it has
            .@"union" => {
                const tag = (try from.base()) orelse return;
                const name = (try tag.member()) orelse return;
                const i = (try from.fieldIndex(name)) orelse return;
                if ((try from.fields())[i].type == null) return;
                try c.walk(try to.field(i), try from.field(i));
            },
            .error_union => if (try (try from.failure()).int() == 0) try c.walk(try to.payload(), try from.payload()),
            .thin => try c.walk(try to.inner(), try from.inner()),
            else => {},
        }
    }
};

/// Whether a pointer to `t` is followed.
pub fn follows(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.resolved(t)) {
        .void, .function, .param => false,
        .decl => |d| switch (u.decl(d).kind) {
            .@"opaque", .trait => false,
            else => true,
        },
        else => true,
    };
}

/// Whether `t` can be copied as plain bytes.
pub fn plain(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.resolved(t)) {
        .pointer, .cstring, .osstring, .string, .slice => false,
        .optional => |child| plain(u, child),
        .array => |arr| plain(u, arr.child),
        .error_union => |eu| plain(u, eu.payload),
        .decl => |d| switch (u.decl(d).kind) {
            .@"struct", .@"union" => |x| {
                if (x.base) |b| if (!plain(u, b)) return false;
                for (x.fields) |f| if (f.type) |ft| if (!plain(u, ft)) return false;
                return true;
            },
            .thin => |th| plain(u, th.backing),
            else => true,
        },
        else => true,
    };
}

test {
    _ = @import("tests_copy.zig");
}
