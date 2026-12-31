//! Lays out each type the way the platform's C compiler does.

const std = @import("std");

const Unit = @import("../Unit.zig");
const check = @import("check.zig");

const Checker = check.Checker;
const Error = check.Error;
const Platform = Unit.Platform;
const targets = @import("targets.zig");

/// A variant and its platform.
const Where = struct {
    v: usize,
    platform: Platform,

    pub fn contains(w: Where, set: Unit.Variants) bool {
        return set.contains(w.v);
    }
};

const Mem = struct { size: u64, alignment: u64 };

const State = enum { waiting, visiting, done, failed };

pub fn run(c: *Checker) Error!void {
    const n = c.variants.len;
    const states = try c.a.alloc(State, c.decls.items.len * n);
    @memset(states, .waiting);
    const layouts = try c.a.alloc(?Unit.Layout, c.decls.items.len * n);
    @memset(layouts, null);
    var l: Layouter = .{ .c = c, .states = states, .layouts = layouts, .attrs = .{
        .offset = c.attributes.get("Skry.Offset").?,
        .size = c.attributes.get("Skry.Size").?,
        .alignment = c.attributes.get("Skry.Align").?,
        .pack = c.attributes.get("Skry.Pack").?,
        .bit = c.attributes.get("Skry.Bit").?,
    } };
    // Other libraries' are laid out already
    for (c.decls.items, c.pending.items, 0..) |d, p, i| if (p.item == .imported) for (d.layout, 0..) |lay, vi| if (lay != null) {
        states[i * n + vi] = .done;
        layouts[i * n + vi] = lay;
    };
    for (c.decls.items, c.pending.items, 0..) |*d, p, i| {
        if ((p.item == .imported and d.layout.len > 0) or !l.laidOut(d.*)) continue;
        for (c.variants, 0..) |v, vi| if (d.only.contains(vi)) {
            _ = try l.declMem(@fromBackingInt(@intCast(i)), .{ .v = vi, .platform = v.platform }, d.source);
        };
        d.layout = layouts[i * n ..][0..n];
    }
    if (c.diagnostics.items.len > 0) return;
    for (c.by_value.items) |x| try l.checkHalves(x);
    if (c.diagnostics.items.len > 0) return;
    for (c.decls.items) |*d| if (d.layout.len > 0) switch (d.kind) {
        .@"struct", .@"union" => |x| d.layout = try l.spelled(d.*, x),
        else => {},
    };
}

/// The best alignment a field can have at `offset`.
fn fitAlign(natural: u64, offset: u64, size: u64) u64 {
    var a = natural;
    while (a > 1 and (offset % a != 0 or size % a != 0)) a /= 2;
    return a;
}

const Layouter = struct {
    c: *Checker,

    /// By declaration, then variant.
    states: []State,

    layouts: []?Unit.Layout,

    /// Skry's layout attributes.
    attrs: struct { offset: Unit.DeclId, size: Unit.DeclId, alignment: Unit.DeclId, pack: Unit.DeclId, bit: Unit.DeclId },

    fn laidOut(l: *Layouter, d: Unit.Decl) bool {
        // Templates have no layout
        if (d.generics.len > 0) return false;
        if (d.instance) |i| if (i.open) return false;
        return switch (d.kind) {
            .@"struct", .@"union", .bitfield, .@"enum", .thin => true,
            .@"opaque" => for (d.attributes) |a| {
                if (a.decl == l.attrs.size) break true;
            } else false,
            else => false,
        };
    }

    /// Only some languages have a 16-bit float, and those pass it in other registers than the rest.
    fn checkHalves(l: *Layouter, x: check.ByValue) Error!void {
        if (!l.hasHalf(x.type)) return;
        if (l.isHalf(x.type)) return l.fail(x.source, "a function can't take or return an f16, so make it an f32 or a pointer", .{});
        for (l.c.variants, 0..) |v, vi| if (x.only.contains(vi)) switch (v.platform) {
            .windows_x86, .windows_x64, .linux_x86 => {},
            else => |platform| {
                const mem = try l.memOf(x.type, .{ .v = vi, .platform = platform }, x.source) orelse return;
                if (mem.size <= 16) return l.fail(x.source, "a function can't take or return a struct with an f16 on {s}, so make it a pointer", .{try targets.variantName(l.c, vi)});
            },
        };
    }

    fn isHalf(l: *Layouter, t: Unit.TypeId) bool {
        return switch (l.typeOf(t)) {
            .float => |width| width == 16,
            .decl => |d| switch (l.decl(d).kind) {
                .alias => |a| l.isHalf(a),
                .thin => |th| l.isHalf(th.backing),
                else => false,
            },
            else => false,
        };
    }

    /// Whether `t` is or holds one. Nothing here holds itself, as it's laid out.
    fn hasHalf(l: *Layouter, t: Unit.TypeId) bool {
        return switch (l.typeOf(t)) {
            .float => |width| width == 16,
            .array => |x| l.hasHalf(x.child),
            .optional => |x| l.hasHalf(x),
            .error_union => |x| l.hasHalf(x.payload),
            .decl => |d| switch (l.decl(d).kind) {
                .alias => |a| l.hasHalf(a),
                .thin => |th| l.hasHalf(th.backing),
                .@"struct", .@"union" => |x| {
                    if (x.base) |b| if (l.hasHalf(b)) return true;
                    return for (x.fields) |f| {
                        if (f.type) |ft| if (l.hasHalf(ft)) break true;
                    } else false;
                },
                else => false,
            },
            else => false,
        };
    }

    fn fail(l: *Layouter, at: Unit.Source, comptime fmt: []const u8, args: anytype) Error!void {
        return l.c.fail(at.file, at.at, fmt, args);
    }

    fn typeOf(l: *Layouter, t: Unit.TypeId) Unit.Type {
        return l.c.types.items[@backingInt(t)];
    }

    fn decl(l: *Layouter, id: Unit.DeclId) *Unit.Decl {
        return &l.c.decls.items[@backingInt(id)];
    }

    /// The number an attribute gives on `p`, if any.
    fn number(l: *Layouter, attrs: []const Unit.Attribute, which: Unit.DeclId, p: Where) ?u64 {
        _ = l;
        for (attrs) |a| if (a.decl == which) {
            var rest: ?Unit.Value = null;
            for (a.args) |arg| {
                const when = arg.when orelse {
                    rest = arg.value;
                    continue;
                };
                if (p.contains(when)) return @intCast(@max(arg.value.int, 0));
            }
            return if (rest) |v| @intCast(@max(v.int, 0)) else null;
        };
        return null;
    }

    /// An `Align` or `Pack`, which has to be a power of two.
    fn power(l: *Layouter, attrs: []const Unit.Attribute, which: Unit.DeclId, p: Where, at: Unit.Source) Error!?u64 {
        const n = l.number(attrs, which, p) orelse return null;
        if (n == 0 or !std.math.isPowerOfTwo(n)) {
            try l.fail(at, "{s} has to be a power of two, like 8", .{l.decl(which).name});
            return null;
        }
        return n;
    }

    /// `t`'s size and alignment on `p`, or null if it can't be stored there.
    fn memOf(l: *Layouter, t: Unit.TypeId, p: Where, at: Unit.Source) Error!?Mem {
        const ptr: u64 = p.platform.pointerSize();
        return switch (l.typeOf(t)) {
            .bool, .utf8 => .{ .size = 1, .alignment = 1 },
            .utf16 => .{ .size = 2, .alignment = 2 },
            .int => |i| scalar(i.bits / 8, p),
            .float => |width| scalar(width / 8, p),
            .usize, .isize, .cstring, .osstring, .pointer => .{ .size = ptr, .alignment = ptr },
            .string, .slice => .{ .size = 2 * ptr, .alignment = ptr },
            .optional => |child| {
                const cm = try l.memOf(child, p, at) orelse return null;
                if (l.c.nullable(child)) return cm;
                return .{ .size = std.mem.alignForward(u64, cm.size + 1, cm.alignment), .alignment = cm.alignment };
            },
            .error_union => |eu| {
                const em = try l.memOf(eu.set, p, at) orelse return null;
                if (l.typeOf(eu.payload) == .void) return em;
                const pm = try l.memOf(eu.payload, p, at) orelse return null;
                const alignment = @max(pm.alignment, em.alignment);
                const err_at = std.mem.alignForward(u64, pm.size, em.alignment);
                return .{ .size = std.mem.alignForward(u64, err_at + em.size, alignment), .alignment = alignment };
            },
            .array => |arr| {
                const child = try l.memOf(arr.child, p, at) orelse return null;
                return .{ .size = child.size * arr.len, .alignment = child.alignment };
            },
            .void => {
                try l.fail(at, "void can only be a return type or behind a pointer", .{});
                return null;
            },
            // A data pointer and a table, like a trait object
            .function => |f| {
                if (f.variadic) {
                    try l.fail(at, "a fn value can't be variadic", .{});
                    return null;
                }
                return .{ .size = 2 * ptr, .alignment = ptr };
            },
            .decl => |id| l.declMem(id, p, at),
            .param, .of, .name => unreachable,
        };
    }

    /// 32-bit Linux aligns 8-byte numbers to 4 in a struct.
    fn scalar(size: u64, p: Where) Mem {
        return .{ .size = size, .alignment = if (size == 8 and p.platform == .linux_x86) 4 else size };
    }

    fn declMem(l: *Layouter, id: Unit.DeclId, p: Where, at: Unit.Source) Error!?Mem {
        const d = l.decl(id);
        if (!p.contains(d.only)) {
            try l.fail(at, "{s} isn't on {s}", .{ d.name, try targets.variantName(l.c, p.v) });
            return null;
        }
        switch (d.kind) {
            .alias => |t| return l.memOf(t, p, at),
            .error_set => |e| return l.memOf(e.backing, p, at),
            .trait => |t| {
                if (t.dispatch == .object) return .{ .size = 2 * @as(u64, p.platform.pointerSize()), .alignment = p.platform.pointerSize() };
                try l.fail(at, "{s} can only go behind a pointer", .{d.name});
                return null;
            },
            .@"opaque" => if (l.number(d.attributes, l.attrs.size, p) == null) {
                try l.fail(at, "{s} has no Size, so it can only go behind a pointer", .{d.name});
                return null;
            },
            else => {},
        }
        const at_v = @as(usize, @backingInt(id)) * l.c.variants.len + p.v;
        const state = &l.states[at_v];
        switch (state.*) {
            .done => {
                const lay = l.layouts[at_v].?;
                return .{ .size = lay.size, .alignment = lay.alignment };
            },
            .failed => return null,
            .visiting => {
                try l.fail(d.source, "{s} holds itself; hold a pointer to it instead", .{d.name});
                state.* = .failed;
                return null;
            },
            .waiting => {},
        }
        state.* = .visiting;
        const lay = try l.layout(id, p) orelse {
            l.states[at_v] = .failed;
            return null;
        };
        l.layouts[at_v] = lay;
        l.states[at_v] = .done;
        return .{ .size = lay.size, .alignment = lay.alignment };
    }

    fn layout(l: *Layouter, id: Unit.DeclId, p: Where) Error!?Unit.Layout {
        const d = l.decl(id).*;
        return switch (d.kind) {
            .@"struct" => |x| l.structLayout(d, x, l.c.declared.get(id) orelse x.fields.len, p),
            .@"union" => |x| l.unionLayout(d, x, p),
            .bitfield => |x| l.bitfieldLayout(d, x, p),
            .@"enum" => |e| l.plain(try l.memOf(e.backing, p, d.source)),
            .thin => |t| l.plain(try l.memOf(t.backing, p, d.source)),
            .@"opaque" => {
                const size = l.number(d.attributes, l.attrs.size, p).?;
                const alignment = try l.power(d.attributes, l.attrs.alignment, p, d.source) orelse {
                    if (l.number(d.attributes, l.attrs.alignment, p) == null)
                        try l.fail(d.source, "an opaque with a Size needs an Align too, like Align(8)", .{});
                    return null;
                };
                if (size % alignment != 0) {
                    try l.fail(d.source, "its Size, {d}, isn't a multiple of its Align, {d}", .{ size, alignment });
                    return null;
                }
                return .{ .size = size, .alignment = alignment };
            },
            else => unreachable,
        };
    }

    fn plain(l: *Layouter, mem: ?Mem) ?Unit.Layout {
        _ = l;
        const m = mem orelse return null;
        return .{ .size = m.size, .alignment = m.alignment };
    }

    /// Fields from `declared` on are from `extend`s, which can't change its size.
    fn structLayout(l: *Layouter, d: Unit.Decl, x: Unit.Container, declared: usize, p: Where) Error!?Unit.Layout {
        var placed: std.ArrayList(Unit.Placed) = .empty;
        var cursor: u64 = 0;
        var end: u64 = 0;
        var max_align: u64 = 1;
        var ok = true;
        const pack = try l.power(d.attributes, l.attrs.pack, p, d.source);
        if (x.base) |b| if (try l.memOf(b, p, d.source)) |bm| {
            cursor = bm.size;
            end = bm.size;
            // Pack doesn't lower an Align of the base's own in MSVC
            const aligned = l.number(l.decl(l.c.resolved(b).decl).attributes, l.attrs.alignment, p) != null;
            max_align = if (pack != null and !aligned) @min(bm.alignment, pack.?) else bm.alignment;
        } else {
            ok = false;
        };
        const last = lastOn(x.fields[0..declared], p);
        const base_end = end;
        var before: ?Mem = null;
        for (x.fields, 0..) |f, i| {
            if (i == declared) before = try l.whole(d, p, if (placed.items.len == 0 and x.base == null) 1 else end, max_align) orelse return null;
            if (!p.contains(f.only)) continue;
            const fm = try l.memOf(f.type.?, p, f.source) orelse {
                ok = false;
                continue;
            };
            const given = l.number(f.attributes, l.attrs.offset, p);
            if (fm.size == 0 and l.typeOf(f.type.?) == .array and i != last and given == null) {
                try l.fail(f.source, "{s} takes no room, so it has to be last or have an Offset", .{f.name});
                ok = false;
                continue;
            }
            var field_align = if (pack) |n| @min(fm.alignment, n) else fm.alignment;
            if (try l.power(f.attributes, l.attrs.alignment, p, f.source)) |n| field_align = @max(field_align, n);
            const off = given orelse std.mem.alignForward(u64, cursor, field_align);
            if (given != null) for (placed.items) |o| {
                if (fm.size == 0 or o.size == 0 or off >= o.offset + o.size or o.offset >= off + fm.size) continue;
                try l.fail(f.source, "{s} at 0x{x} overlaps {s} at 0x{x}", .{ f.name, off, x.fields[o.field].name, o.offset });
                ok = false;
                break;
            };
            if (before) |w| {
                if (fm.size > 0 and off < base_end) {
                    try l.fail(f.source, "{s} at 0x{x} is in {s}'s base, which is 0x{x} long", .{ f.name, off, d.name, base_end });
                    ok = false;
                } else if (off + fm.size > w.size) {
                    try l.fail(f.source, "{s} ends at 0x{x}, but {s} is 0x{x} long", .{ f.name, off + fm.size, d.name, w.size });
                    ok = false;
                }
            }
            // A counted array is past the end, so its alignment doesn't matter
            if (l.typeOf(f.type.?) == .array and l.typeOf(f.type.?).array.count != null) {
                try placed.append(l.c.a, .{ .field = @intCast(i), .offset = off, .size = 0, .alignment = 1, .natural = 1 });
                continue;
            }
            // A field at an odd offset gets a lower alignment
            const fitted = fitAlign(field_align, off, 0);
            try placed.append(l.c.a, .{ .field = @intCast(i), .offset = off, .size = fm.size, .alignment = fitted, .natural = fm.alignment });
            // An empty array with an Offset doesn't move the next field
            if (fm.size > 0 or given == null) cursor = off + fm.size;
            end = @max(end, cursor);
            max_align = @max(max_align, fitted);
        }
        if (!ok) return null;
        // Even an empty struct takes a byte, as in C++ and C#
        if (placed.items.len == 0 and x.base == null) end = 1;
        const w = try l.whole(d, p, end, max_align) orelse return null;
        if (before) |b| if (w.size != b.size) {
            try l.fail(x.fields[declared].source, "what's added to {s} makes it 0x{x} long, not 0x{x}", .{ d.name, w.size, b.size });
            return null;
        };
        for (placed.items) |*o| o.alignment = @min(o.alignment, w.alignment);
        std.mem.sort(Unit.Placed, placed.items, {}, byOffset);
        return .{ .size = w.size, .alignment = w.alignment, .fields = placed.items };
    }

    fn byOffset(_: void, a: Unit.Placed, b: Unit.Placed) bool {
        return a.offset < b.offset;
    }

    /// The last field on `p`, where a `[0]` array can go.
    fn lastOn(fields: []const Unit.Field, p: Where) ?usize {
        var i = fields.len;
        while (i > 0) {
            i -= 1;
            if (p.contains(fields[i].only)) return i;
        }
        return null;
    }

    /// Its final size and alignment.
    fn whole(l: *Layouter, d: Unit.Decl, p: Where, end: u64, natural: u64) Error!?Mem {
        var alignment = natural;
        const said = try l.power(d.attributes, l.attrs.alignment, p, d.source);
        if (said) |n| alignment = @max(alignment, n);
        const size = l.number(d.attributes, l.attrs.size, p) orelse return .{ .size = std.mem.alignForward(u64, end, alignment), .alignment = alignment };
        if (size < end) {
            try l.fail(d.source, "{s} is Size(0x{x}), but its fields need 0x{x}", .{ d.name, size, end });
            return null;
        }
        if (said) |n| if (size % n != 0) {
            try l.fail(d.source, "its Size, {d}, isn't a multiple of its Align, {d}", .{ size, n });
            return null;
        };
        // A size that isn't a multiple of its alignment packs it
        return .{ .size = size, .alignment = fitAlign(alignment, 0, size) };
    }

    fn unionLayout(l: *Layouter, d: Unit.Decl, x: Unit.Container, p: Where) Error!?Unit.Layout {
        var tag: Mem = .{ .size = 0, .alignment = 1 };
        var ok = true;
        if (x.base) |b| if (try l.memOf(b, p, d.source)) |tm| {
            tag = tm;
        } else {
            ok = false;
        };
        const pack = try l.power(d.attributes, l.attrs.pack, p, d.source);
        var placed: std.ArrayList(Unit.Placed) = .empty;
        var size: u64 = 0;
        var alignment: u64 = 1;
        for (x.fields, 0..) |f, i| {
            if (!p.contains(f.only)) continue;
            const fm: Mem = if (f.type) |t| try l.memOf(t, p, f.source) orelse {
                ok = false;
                continue;
            } else .{ .size = 0, .alignment = 1 };
            var field_align = if (pack) |n| @min(fm.alignment, n) else fm.alignment;
            if (try l.power(f.attributes, l.attrs.alignment, p, f.source)) |n| field_align = @max(field_align, n);
            try placed.append(l.c.a, .{ .field = @intCast(i), .offset = 0, .size = fm.size, .alignment = field_align, .natural = fm.alignment });
            size = @max(size, fm.size);
            alignment = @max(alignment, field_align);
        }
        if (!ok) return null;
        const payload = std.mem.alignForward(u64, tag.size, alignment);
        const w = try l.whole(d, p, payload + size, @max(tag.alignment, alignment)) orelse return null;
        for (placed.items) |*o| {
            o.offset = payload;
            o.alignment = @min(o.alignment, w.alignment);
        }
        return .{ .size = w.size, .alignment = w.alignment, .fields = placed.items, .payload = payload };
    }

    /// `d`'s layouts with what a compiler needs told to get them.
    fn spelled(l: *Layouter, d: Unit.Decl, x: Unit.Container) Error![]const ?Unit.Layout {
        const out = try l.c.a.dupe(?Unit.Layout, d.layout);
        for (out, l.c.variants, 0..) |*maybe, v, vi| if (maybe.*) |*lay| {
            const first: Mem = if (x.base) |b| (try l.memOf(b, .{ .v = vi, .platform = v.platform }, d.source)).? else .{ .size = 0, .alignment = 1 };
            const fields = try l.c.a.dupe(Unit.Placed, lay.fields);
            lay.fields = fields;
            var natural = first.alignment;
            var below = false;
            for (fields) |f| {
                natural = @max(natural, f.natural);
                if (f.alignment < f.natural) below = true;
            }
            lay.pack = if (below or lay.alignment < natural) lay.alignment else null;
            const most = lay.pack orelse natural;
            lay.raised = lay.alignment > @min(natural, most);
            if (d.kind == .@"union") {
                var largest: u64 = 0;
                for (fields) |f| largest = @max(largest, f.size);
                lay.gap = lay.size - lay.payload - largest;
                continue;
            }
            var end = first.size;
            for (fields) |*f| {
                if (l.isCounted(x.fields[f.field])) continue;
                const usual = @min(f.natural, most);
                f.bytes = f.alignment < usual;
                f.gap = f.offset -| end;
                f.padded = f.gap >= if (f.bytes) 1 else usual;
                end = f.offset + f.size;
            }
            lay.gap = lay.size -| end;
        };
        return out;
    }

    fn isCounted(l: *Layouter, f: Unit.Field) bool {
        const t = l.typeOf(f.type.?);
        return t == .array and t.array.count != null;
    }

    fn bitfieldLayout(l: *Layouter, d: Unit.Decl, x: Unit.Container, p: Where) Error!?Unit.Layout {
        const base = x.base orelse {
            try l.fail(d.source, "a bitfield needs a type, like bitfield Flags: u32", .{});
            return null;
        };
        const backing = try l.memOf(base, p, d.source) orelse return null;
        const total = backing.size * 8;
        var placed: std.ArrayList(Unit.Placed) = .empty;
        var pos: u64 = 0;
        var ok = true;
        for (x.fields, 0..) |f, i| {
            if (!p.contains(f.only)) continue;
            const width: u64 = f.width orelse l.bits(f.type.?, p) orelse {
                try l.fail(f.source, "{s}: a bitfield's field has to be a bool, a whole number or an enum", .{f.name});
                ok = false;
                continue;
            };
            if (l.number(f.attributes, l.attrs.bit, p)) |b| pos = b;
            if (pos + width > total) {
                try l.fail(f.source, "{s} ends at bit {d}, but there are only {d}", .{ f.name, pos + width, total });
                ok = false;
                continue;
            }
            for (placed.items) |o| {
                if (pos >= o.offset + o.size or o.offset >= pos + width) continue;
                try l.fail(f.source, "{s} at bit {d} overlaps {s} at bit {d}", .{ f.name, pos, x.fields[o.field].name, o.offset });
                ok = false;
                break;
            }
            try placed.append(l.c.a, .{ .field = @intCast(i), .offset = pos, .size = width });
            pos += width;
        }
        if (!ok) return null;
        std.mem.sort(Unit.Placed, placed.items, {}, byOffset);
        return .{ .size = backing.size, .alignment = backing.alignment, .fields = placed.items };
    }

    /// How many bits a `t` takes if no width is given.
    fn bits(l: *Layouter, t: Unit.TypeId, p: Where) ?u64 {
        return switch (l.c.resolved(t)) {
            .bool => 1,
            .int => |i| i.bits,
            .usize, .isize => @as(u64, p.platform.pointerSize()) * 8,
            .decl => |id| switch (l.decl(id).kind) {
                .@"enum" => |e| l.bits(e.backing, p),
                else => null,
            },
            else => null,
        };
    }
};

const tests = struct {
    test fitAlign {
        try std.testing.expectEqual(4, fitAlign(4, 8, 0));
        try std.testing.expectEqual(1, fitAlign(4, 1, 0));
        try std.testing.expectEqual(2, fitAlign(8, 2, 6));
    }
};

test {
    _ = tests;
}
