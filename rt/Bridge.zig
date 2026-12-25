//! Passes objects between code built with an old unit and code built with a newer one. Structs that grew are copied.

const std = @import("std");
const Allocator = std.mem.Allocator;

const lang = @import("skry_lang");
const dyn = @import("skry_dyn");

const U = lang.Unit;
const Value = dyn.Value;
const SpinLock = @import("promise.zig").SpinLock;

const Bridge = @This();

gpa: Allocator,
units: [2]*const U,
variants: [2]usize,

/// What each declaration is in the other unit, and whether it's the same there.
matches: [2][]const ?Match,

/// For `matches` and `defaults`.
arena: std.heap.ArenaAllocator,

/// The new unit's struct defaults, where they differ.
defaults: []const ?Value,

/// Held for everything below.
lock: SpinLock = .{},

stubs: dyn.Stubs = .{},
shapes: std.hash_map.Auto(Crossing, *Shape) = .empty,
tables: std.hash_map.Auto(TableKey, *Table) = .empty,

/// `tables` by the one each made.
made: std.hash_map.Auto(usize, *Table) = .empty,

copies: std.hash_map.Auto(CopyKey, []align(16) u8) = .empty,

/// Copies that got too small. Someone may still be reading them.
outgrown: std.ArrayList([]align(16) u8) = .empty,

pub const Side = enum(u1) {
    old,
    new,

    pub fn other(s: Side) Side {
        return if (s == .old) .new else .old;
    }
};

const Match = struct { decl: U.DeclId, alike: bool };

/// A trait or fn type going from `from`'s unit to the other.
const Crossing = struct { from: Side, kind: Kind };

const Kind = union(enum) { trait: U.DeclId, function: U.TypeId };
const TableKey = struct { crossing: Crossing, table: usize };
const CopyKey = struct { from: Side, type: U.TypeId, address: usize };

/// How to call each slot of the other side's table. Null if it isn't there.
const Shape = struct {
    calls: []?Call,

    const Call = struct {
        slot: u32,

        /// Takes the object's data pointer first.
        self: bool,

        plan: dyn.Plan,
        from: U.Signature,
        to: U.Signature,
    };
};

const Table = struct {
    bridge: *Bridge,
    crossing: Crossing,

    /// The one it stands in for.
    original: usize,

    shape: *const Shape,
    wrapper: *dyn.Wrapper,
};

pub const Error = dyn.Wrapper.Error || dyn.fill.Error;

/// Bridges `old` and `new`, which need to be compatible. Null if something can't cross, with why in `problems`.
pub fn create(gpa: Allocator, old: *const U, old_variant: usize, new: *const U, new_variant: usize, a: Allocator, problems: *std.ArrayList([]const u8)) Error!?*Bridge {
    const b = try gpa.create(Bridge);
    errdefer gpa.destroy(b);
    b.* = .{ .gpa = gpa, .units = .{ old, new }, .variants = .{ old_variant, new_variant }, .matches = undefined, .arena = .init(gpa), .defaults = &.{} };
    errdefer b.arena.deinit();
    try b.match();
    try b.findProblems(a, problems);
    if (problems.items.len > 0) {
        b.arena.deinit();
        gpa.destroy(b);
        return null;
    }
    const in = b.arena.allocator();
    const defaults = try in.alloc(?Value, new.decls.len);
    for (new.decls, defaults, b.matches[1]) |d, *to, m| {
        to.* = null;
        if (d.kind != .@"struct" or d.generics.len > 0 or m == null or m.?.alike) continue;
        const v = try dyn.fill.make(in, new, new_variant, d.type.?);
        try dyn.fill.fill(in, v, .{ .fields = &.{} });
        to.* = v;
    }
    b.defaults = defaults;
    return b;
}

/// Call it once neither side has the other's objects.
pub fn destroy(b: *Bridge) void {
    var tables = b.tables.valueIterator();
    while (tables.next()) |t| {
        t.*.wrapper.destroy(b.gpa, &b.stubs);
        b.gpa.destroy(t.*);
    }
    b.tables.deinit(b.gpa);
    b.made.deinit(b.gpa);
    var shapes = b.shapes.valueIterator();
    while (shapes.next()) |s| b.freeShape(s.*);
    b.shapes.deinit(b.gpa);
    var copies = b.copies.valueIterator();
    while (copies.next()) |c| b.gpa.free(c.*);
    b.copies.deinit(b.gpa);
    for (b.outgrown.items) |x| b.gpa.free(x);
    b.outgrown.deinit(b.gpa);
    b.stubs.deinit(b.gpa);
    b.arena.deinit();
    b.gpa.destroy(b);
}

/// Passes `object` from `from`'s side to the other.
pub fn cross(b: *Bridge, comptime To: type, from: Side, name: []const u8, object: anytype) Error!To {
    const pair = try b.crossPair(from, .{ .trait = b.unit(from).find(name).? }, .{ @intFromPtr(object.self), @intFromPtr(object.table) });
    return .{ .self = @ptrFromInt(pair[0]), .table = @ptrFromInt(pair[1]) };
}

/// The other unit's type for the type declared as `t` on `side`.
pub fn counterpart(b: *const Bridge, side: Side, t: U.TypeId) ?U.TypeId {
    const d = switch (b.unit(side).resolved(t)) {
        .decl => |d| d,
        else => return null,
    };
    const m = b.matchOf(side, d) orelse return null;
    return b.unit(side.other()).decl(m.decl).type;
}

/// Converts `from`, on `side`, into `to`, the other unit's. What it points at is copied, good while that is.
pub fn convertValue(b: *Bridge, side: Side, from: Value, to: Value) Error!void {
    return b.convert(side, from, to);
}

/// Whether a value of `t`, on `side`, is the same on both.
pub fn isAlike(b: *const Bridge, side: Side, t: U.TypeId) bool {
    return b.alike(side, t);
}

fn unit(b: *const Bridge, s: Side) *const U {
    return b.units[@backingInt(s)];
}

fn variantOf(b: *const Bridge, s: Side) usize {
    return b.variants[@backingInt(s)];
}

fn matchOf(b: *const Bridge, s: Side, d: U.DeclId) ?Match {
    return b.matches[@backingInt(s)][@backingInt(d)];
}

// What's the same

/// Pairs up the declarations, then finds which ones are the same on both sides.
fn match(b: *Bridge) Allocator.Error!void {
    const a = b.arena.allocator();
    const old = b.units[0];
    const new = b.units[1];
    const olds = try a.alloc(?Match, old.decls.len);
    const news = try a.alloc(?Match, new.decls.len);
    @memset(olds, null);
    @memset(news, null);
    b.matches = .{ olds, news };
    var by_name: std.hash_map.String(U.DeclId) = .empty;
    defer by_name.deinit(b.gpa);
    for (new.decls, 0..) |d, i| if (d.kind != .attribute and d.instance == null) try by_name.put(b.gpa, d.name, @fromBackingInt(@intCast(i)));
    for (old.decls, 0..) |d, i| if (d.kind != .attribute and d.instance == null) {
        const n = by_name.get(d.name) orelse continue;
        if (std.meta.activeTag(new.decl(n).kind) != std.meta.activeTag(d.kind)) continue;
        olds[i] = .{ .decl = n, .alike = true };
        news[@backingInt(n)] = .{ .decl = @fromBackingInt(@intCast(i)), .alike = true };
    };
    // An instance of another instance needs that one found first
    var found = true;
    while (found) {
        found = false;
        for (old.decls, olds, 0..) |d, *m, i| if (d.instance != null and m.* == null) for (new.decls, news, 0..) |n, *w, j| {
            if (n.instance == null or w.* != null or !b.sameInstance(d.instance.?, n.instance.?)) continue;
            m.* = .{ .decl = @fromBackingInt(@intCast(j)), .alike = true };
            w.* = .{ .decl = @fromBackingInt(@intCast(i)), .alike = true };
            found = true;
            break;
        };
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (olds, 0..) |*m, i| if (m.*) |*x| if (x.alike and !b.alikeDecl(@fromBackingInt(@intCast(i)), x.decl)) {
            x.alike = false;
            news[@backingInt(x.decl)].?.alike = false;
            changed = true;
        };
    }
}

fn sameInstance(b: *const Bridge, x: U.Instance, y: U.Instance) bool {
    const of = b.matchOf(.old, x.of) orelse return false;
    if (of.decl != y.of or x.open != y.open or x.args.len != y.args.len) return false;
    for (x.args, y.args) |s, t| switch (s) {
        .type => |at| if (t != .type or !b.sameType(at, t.type, false)) return false,
        .number => |n| if (t != .number or t.number != n) return false,
    };
    return true;
}

/// Whether the old unit's `x` is the new one's `y`. With `alike` the layout has to match too.
fn sameType(b: *const Bridge, x: U.TypeId, y: U.TypeId, alike_too: bool) bool {
    const s = b.units[0].resolved(x);
    const t = b.units[1].resolved(y);
    if (std.meta.activeTag(s) != std.meta.activeTag(t)) return false;
    return switch (s) {
        .pointer => |p| p.many == t.pointer.many and p.constant == t.pointer.constant and b.sameType(p.child, t.pointer.child, alike_too),
        .optional => |c| b.sameType(c, t.optional, alike_too),
        .array => |r| r.len == t.array.len and b.sameType(r.child, t.array.child, alike_too),
        .slice => |l| l.constant == t.slice.constant and b.sameType(l.child, t.slice.child, alike_too),
        .error_union => |e| b.sameType(e.set, t.error_union.set, alike_too) and b.sameType(e.payload, t.error_union.payload, alike_too),
        .function => |f| f.convention == t.function.convention and b.sameSignature(f, t.function, alike_too),
        .decl => |d| {
            const m = b.matchOf(.old, d) orelse return false;
            return m.decl == t.decl and (m.alike or !alike_too);
        },
        .int => |i| std.meta.eql(i, t.int),
        .float => |bits| bits == t.float,
        .param => |p| p.index == t.param.index,
        else => true,
    };
}

fn sameSignature(b: *const Bridge, x: U.Signature, y: U.Signature, alike_too: bool) bool {
    if (x.params.len != y.params.len) return false;
    for (x.params, y.params) |p, q| if (!b.sameType(p.type, q.type, alike_too)) return false;
    return b.sameType(x.ret, y.ret, alike_too);
}

/// Whether the old one works as the new one, going by what's known so far.
fn alikeDecl(b: *const Bridge, x: U.DeclId, y: U.DeclId) bool {
    const s = b.units[0].decl(x);
    const t = b.units[1].decl(y);
    if (s.generics.len > 0) return true;
    switch (s.kind) {
        .@"struct" => |f| return b.alikeFields(f, t.kind.@"struct"),
        .@"union" => |f| return b.alikeFields(f, t.kind.@"union"),
        .trait => |f| {
            const g = t.kind.trait;
            const v = b.variantOf(.old);
            const w = b.variantOf(.new);
            if (f.slotsOn(v) != g.slotsOn(w) or f.bases.len != g.bases.len or f.functions.len != g.functions.len) return false;
            for (f.bases, g.bases) |p, q| if (!b.sameType(p, q, true)) return false;
            for (f.functions, g.functions) |p, q| if (p.slotOn(v) != q.slotOn(w) or !std.mem.eql(u8, p.name, q.name) or !b.sameSignature(p.signature, q.signature, true)) return false;
            return true;
        },
        .thin => |f| return b.sameType(f.backing, t.kind.thin.backing, true),
        .alias => |f| return b.sameType(f, t.kind.alias, true),
        else => return true,
    }
}

fn alikeFields(b: *const Bridge, x: U.Container, y: U.Container) bool {
    if (x.fields.len != y.fields.len or (x.base == null) != (y.base == null)) return false;
    if (x.base) |base| if (!b.sameType(base, y.base.?, true)) return false;
    for (x.fields, y.fields) |p, q| {
        if ((p.type == null) != (q.type == null)) return false;
        if (p.type) |t| if (!b.sameType(t, q.type.?, true)) return false;
    }
    return true;
}

/// Whether `from`'s `t` is the same on the other side.
fn alike(b: *const Bridge, from: Side, t: U.TypeId) bool {
    return switch (b.unit(from).resolved(t)) {
        .pointer => |p| b.alike(from, p.child),
        .optional => |c| b.alike(from, c),
        .array => |r| b.alike(from, r.child),
        .slice => |l| b.alike(from, l.child),
        .error_union => |e| b.alike(from, e.payload),
        .function => |f| {
            for (f.params) |p| if (!b.alike(from, p.type)) return false;
            return b.alike(from, f.ret);
        },
        .decl => |d| (b.matchOf(from, d) orelse return false).alike,
        else => true,
    };
}

// What can't cross

fn findProblems(b: *const Bridge, a: Allocator, problems: *std.ArrayList([]const u8)) Allocator.Error!void {
    for (b.units[0].decls, b.matches[0]) |d, m| {
        if (m == null or m.?.alike or d.generics.len > 0) continue;
        switch (d.kind) {
            .@"struct", .@"union" => |c| {
                if (d.kind == .@"union" and c.base == null) try problems.append(a, try std.fmt.allocPrint(a, "`{s}` doesn't say which of its members is there, and one has changed", .{d.name}));
                for (c.fields) |f| if (f.type) |t| if (b.stuck(t, false)) |why| try problems.append(a, try std.fmt.allocPrint(a, "`{s}.{s}` {s}", .{ d.name, f.name, why }));
            },
            .trait => |t| if (t.dispatch != .object) {
                try problems.append(a, try std.fmt.allocPrint(a, "`{s}` isn't Skry's own kind of trait, and what it takes or gives has changed", .{d.name}));
            } else for (t.functions) |f| {
                for (f.signature.params) |p| if (b.stuck(p.type, true)) |why| try problems.append(a, try std.fmt.allocPrint(a, "`{s}.{s}`'s `{s}` {s}", .{ d.name, f.name, p.name, why }));
                if (b.stuck(f.signature.ret, false)) |why| try problems.append(a, try std.fmt.allocPrint(a, "what `{s}.{s}` gives {s}", .{ d.name, f.name, why }));
            },
            else => {},
        }
    }
}

/// Why the old side's `t` can't cross, or null if it can.
fn stuck(b: *const Bridge, t: U.TypeId, is_param: bool) ?[]const u8 {
    if (b.alike(.old, t)) return null;
    return switch (b.units[0].resolved(t)) {
        .pointer => |p| if (p.many)
            "points at any number of what's changed"
        else if (!p.constant and !is_param)
            "is shared, and what it points at has changed"
        else
            b.stuck(p.child, false),
        .optional => |c| b.stuck(c, is_param),
        .array => |r| if (r.count != null) "is as long as another field says, and what's in it has changed" else b.stuck(r.child, false),
        .slice => |l| b.stuck(l.child, false),
        .error_union => |e| b.stuck(e.payload, false),
        .function => |f| {
            if (f.variadic) return "takes any number of arguments, and one has changed";
            for (f.params) |p| if (b.stuck(p.type, true)) |why| return why;
            return b.stuck(f.ret, false);
        },
        else => null,
    };
}

// Values

/// Converts `from` into `to`. Writes each part once, as another task could be reading it.
fn convert(b: *Bridge, side: Side, from: Value, to: Value) Error!void {
    if (b.alike(side, from.type)) return @memcpy(to.ptr[0..@intCast(to.size())], from.ptr[0..@intCast(from.size())]);
    const u = b.unit(side);
    const v = b.unit(side.other());
    switch (u.resolved(from.type)) {
        .pointer => |p| to.setWord(0, try b.copied(side, @intCast(from.word(0)), p.child, v.resolved(to.type).pointer.child, 1)),
        .slice => |l| {
            const n = try from.len();
            try to.setSlice(try b.copied(side, @intCast(from.word(0)), l.child, v.resolved(to.type).slice.child, @intCast(n)), n);
        },
        .optional => if (try from.some()) |inside| {
            try b.convert(side, inside, .at(v, to.variant, v.resolved(to.type).optional, to.ptr));
            _ = try to.setSome();
        } else try to.setNone(),
        .array => |r| for (0..@intCast(r.len)) |i| try b.convert(side, try from.element(i), try to.element(i)),
        .error_union => {
            const failure = try (try from.failure()).int();
            try (try to.failure()).setInt(failure);
            if (failure == 0) try b.convert(side, try from.payload(), try to.payload());
        },
        .function => try b.convertPair(side, .{ .function = from.type }, from, to),
        .decl => |d| switch (u.decl(d).kind) {
            .trait => try b.convertPair(side, .{ .trait = d }, from, to),
            .thin => try b.convert(side, try from.inner(), try to.inner()),
            .@"struct" => |x| {
                if (try from.base()) |base| try b.convert(side, base, (try to.base()).?);
                const target = v.resolved(to.type).decl;
                for (v.decl(target).kind.@"struct".fields, 0..) |f, i| {
                    if (f.type == null or !f.only.contains(to.variant)) continue;
                    const at: u32 = @intCast(i);
                    const into = try to.field(at);
                    if (i < x.fields.len) {
                        try b.convert(side, try from.field(at), into);
                    } else {
                        const default = try b.defaults[@backingInt(target)].?.field(at);
                        @memcpy(into.ptr[0..@intCast(into.size())], default.ptr[0..@intCast(default.size())]);
                    }
                }
            },
            .@"union" => {
                const tag = (try from.base()).?;
                try b.convert(side, tag, (try to.base()).?);
                const i = (try from.fieldIndex((try tag.member()) orelse return)) orelse return;
                if ((try from.fields())[i].type != null) try b.convert(side, try from.field(i), try to.field(i));
            },
            else => unreachable,
        },
        else => unreachable,
    }
}

fn convertPair(b: *Bridge, side: Side, kind: Kind, from: Value, to: Value) Error!void {
    const x = try from.pair();
    const pair = try b.crossPair(side, kind, .{ @intCast(x.self), @intCast(x.table) });
    try to.setPair(.{ .self = pair[0], .table = pair[1] });
}

/// Copies the `n` items of `t` at `address` as the other unit's `as`.
fn copied(b: *Bridge, side: Side, address: usize, t: U.TypeId, as: U.TypeId, n: usize) Error!usize {
    if (address == 0 or n == 0 or b.alike(side, t)) return address;
    const u = b.unit(side);
    const v = b.unit(side.other());
    const vs = b.variantOf(side);
    const vt = b.variantOf(side.other());
    const size = std.math.mul(usize, @intCast(v.mem(as, vt).size), n) catch return error.OutOfMemory;
    const at = @intFromPtr((try b.room(.{ .from = side, .type = t, .address = address }, size)).ptr);
    for (0..n) |i| try b.convert(side, nth(u, vs, t, address, i), nth(v, vt, as, at, i));
    return at;
}

/// `size` bytes for the copy `key`. The same key gets the same memory.
fn room(b: *Bridge, key: CopyKey, size: usize) Allocator.Error![]align(16) u8 {
    b.lock.lock();
    defer b.lock.unlock();
    const got = try b.copies.getOrPut(b.gpa, key);
    if (!got.found_existing) got.value_ptr.* = &.{};
    const before = got.value_ptr.*;
    if (before.len >= size) return before;
    try b.outgrown.ensureUnusedCapacity(b.gpa, 1);
    const bytes = try b.gpa.alignedAlloc(u8, .@"16", @max(size, before.len * 2));
    @memset(bytes, 0);
    if (before.len > 0) b.outgrown.appendAssumeCapacity(before);
    got.value_ptr.* = bytes;
    return bytes;
}

fn nth(u: *const U, variant: usize, t: U.TypeId, address: usize, i: usize) Value {
    return .at(u, variant, t, @ptrFromInt(address + i * @as(usize, @intCast(u.mem(t, variant).size))));
}

// Objects

/// Converts an object's or fn value's data pointer and table.
fn crossPair(b: *Bridge, side: Side, kind: Kind, pair: [2]usize) Error![2]usize {
    if (pair[1] == 0) return pair;
    const is_same = switch (kind) {
        .trait => |d| (b.matchOf(side, d) orelse return error.Missing).alike,
        .function => |t| b.alike(side, t),
    };
    return if (is_same) pair else .{ pair[0], try b.tableFor(.{ .from = side, .kind = kind }, pair[1]) };
}

fn tableFor(b: *Bridge, crossing: Crossing, table: usize) Error!usize {
    b.lock.lock();
    defer b.lock.unlock();
    // It came from that side, so hand back the original
    if (b.made.get(table)) |t| if (t.crossing.from != crossing.from and b.isBack(t.crossing.kind, crossing)) return t.original;
    const key: TableKey = .{ .crossing = crossing, .table = table };
    if (b.tables.get(key)) |t| return t.wrapper.tableAddress();

    const other = crossing.from.other();
    const shape = b.shapes.get(crossing) orelse blk: {
        const s = try b.makeShape(crossing);
        errdefer b.freeShape(s);
        try b.shapes.put(b.gpa, crossing, s);
        break :blk s;
    };
    const t = try b.gpa.create(Table);
    errdefer b.gpa.destroy(t);
    t.* = .{ .bridge = b, .crossing = crossing, .original = table, .shape = shape, .wrapper = undefined };
    t.wrapper = switch (crossing.kind) {
        .trait => |d| try dyn.Wrapper.sharedTrait(b.gpa, &b.stubs, b.unit(other), b.variantOf(other), b.matchOf(crossing.from, d).?.decl, &call, t),
        .function => try dyn.Wrapper.sharedFn(b.gpa, &b.stubs, b.unit(other), b.variantOf(other), shape.calls[1].?.to, &call, t),
    };
    errdefer t.wrapper.destroy(b.gpa, &b.stubs);
    try b.made.ensureUnusedCapacity(b.gpa, 1);
    try b.tables.put(b.gpa, key, t);
    b.made.putAssumeCapacity(t.wrapper.tableAddress(), t);
    return t.wrapper.tableAddress();
}

/// Whether the table was made for the same thing `crossing` needs.
fn isBack(b: *const Bridge, kind: Kind, crossing: Crossing) bool {
    return switch (kind) {
        .trait => |d| crossing.kind == .trait and b.matchOf(crossing.from, crossing.kind.trait).?.decl == d,
        .function => |t| crossing.kind == .function and
            (if (crossing.from == .old) b.sameType(crossing.kind.function, t, false) else b.sameType(t, crossing.kind.function, false)),
    };
}

const Placed = struct { slot: u32, of: U.DeclId, method: U.Trait.Method };

/// Adds trait `d`'s functions and its bases', from slot `at`.
fn place(b: *const Bridge, side: Side, d: U.DeclId, at: u32, out: *std.ArrayList(Placed)) Allocator.Error!void {
    const u = b.unit(side);
    const t = u.decl(d).kind.trait;
    var next = at;
    for (t.bases) |base| {
        const bd = u.resolved(base).decl;
        try b.place(side, bd, next, out);
        next += u.decl(bd).kind.trait.slotsOn(b.variantOf(side));
    }
    for (t.functions) |m| if (m.only.contains(b.variantOf(side))) try out.append(b.gpa, .{ .slot = at + m.slotOn(b.variantOf(side)), .of = d, .method = m });
}

fn makeShape(b: *Bridge, crossing: Crossing) Error!*Shape {
    const from = crossing.from;
    const u = b.unit(from);
    const variant = b.variantOf(from);
    const s = try b.gpa.create(Shape);
    s.* = .{ .calls = &.{} };
    errdefer b.freeShape(s);
    switch (crossing.kind) {
        .function => |t| {
            s.calls = try b.gpa.alloc(?Shape.Call, 2);
            @memset(s.calls, null);
            const sig = u.resolved(t).function;
            const to = b.otherFn(from, t) orelse return error.Missing;
            s.calls[1] = .{ .slot = 1, .self = true, .plan = try .withData(b.gpa, u, sig, variant), .from = sig, .to = to };
        },
        .trait => |d| {
            const target = b.matchOf(from, d).?.decl;
            s.calls = try b.gpa.alloc(?Shape.Call, b.unit(from.other()).decl(target).kind.trait.slotsOn(b.variantOf(from.other())));
            @memset(s.calls, null);
            var here: std.ArrayList(Placed) = .empty;
            defer here.deinit(b.gpa);
            var there: std.ArrayList(Placed) = .empty;
            defer there.deinit(b.gpa);
            try b.place(from, d, 0, &here);
            try b.place(from.other(), target, 0, &there);
            for (there.items) |y| for (here.items) |x| {
                if (b.matchOf(from, x.of).?.decl != y.of or !std.mem.eql(u8, x.method.name, y.method.name)) continue;
                const sig = x.method.signature;
                s.calls[y.slot] = .{
                    .slot = x.slot,
                    .self = !x.method.static,
                    .plan = if (x.method.static) try .make(b.gpa, u, sig, variant, &.{}) else try .withData(b.gpa, u, sig, variant),
                    .from = sig,
                    .to = y.method.signature,
                };
                break;
            };
        },
    }
    return s;
}

fn freeShape(b: *Bridge, s: *Shape) void {
    for (s.calls) |c| if (c) |x| x.plan.deinit(b.gpa);
    b.gpa.free(s.calls);
    b.gpa.destroy(s);
}

/// `side`'s fn type `t` in the other unit.
fn otherFn(b: *const Bridge, side: Side, t: U.TypeId) ?U.Signature {
    for (b.unit(side.other()).types, 0..) |x, i| if (x == .function) {
        const id: U.TypeId = @fromBackingInt(@intCast(i));
        if (if (side == .old) b.sameType(t, id, false) else b.sameType(id, t, false)) return x.function;
    };
    return null;
}

// Calls

/// Memory for a call's arguments. Uses the heap once its own is full.
const Scratch = struct {
    gpa: Allocator,
    bytes: [1024]u8 align(16) = undefined,
    used: usize = 0,
    more: std.ArrayList([]align(16) u8) = .empty,

    /// `size` zeroed bytes.
    fn take(s: *Scratch, size: usize) Allocator.Error![*]align(16) u8 {
        const n = std.mem.alignForward(usize, @max(size, 1), 16);
        if (n <= s.bytes.len - s.used) {
            const out: []align(16) u8 = @alignCast(s.bytes[s.used..][0..n]);
            s.used += n;
            @memset(out, 0);
            return out.ptr;
        }
        try s.more.ensureUnusedCapacity(s.gpa, 1);
        const out = try s.gpa.alignedAlloc(u8, .@"16", n);
        s.more.appendAssumeCapacity(out);
        @memset(out, 0);
        return out.ptr;
    }

    fn deinit(s: *Scratch) void {
        for (s.more.items) |x| s.gpa.free(x);
        s.more.deinit(s.gpa);
    }
};

/// Passes a call on to the same function on the other side. Gives its default, else zero, if it isn't there.
fn call(data: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
    const t: *Table = @ptrCast(@alignCast(data));
    const original: [*]const usize = @ptrFromInt(t.original);
    if (t.crossing.kind == .function and slot == 0) {
        if (original[0] == 0) return;
        const drop: *const fn (?*anyopaque) callconv(.c) void = @ptrFromInt(original[0]);
        return drop(@as(*const ?*anyopaque, @ptrCast(@alignCast(args[0]))).*);
    }
    const out = @as([*]u8, @ptrCast(result))[0..t.wrapper.slots[slot].plan.?.ret_size];
    const c = if (t.shape.calls[slot]) |*x| x else {
        @memset(out, 0);
        const m = t.wrapper.slots[slot].method orelse return;
        const b = t.bridge;
        const other = t.crossing.from.other();
        if (m.default) |val| dyn.fill.result(b.gpa, .at(b.unit(other), b.variantOf(other), m.signature.ret, @ptrCast(result)), val) catch {};
        return;
    };
    t.bridge.pass(t.crossing.from, c, original[c.slot], args, result) catch @memset(out, 0);
}

fn pass(b: *Bridge, side: Side, c: *const Shape.Call, function: usize, args: []const *anyopaque, result: *anyopaque) Error!void {
    const other = side.other();
    const u = b.unit(side);
    const v = b.unit(other);
    const vs = b.variantOf(side);
    const vt = b.variantOf(other);
    var scratch: Scratch = .{ .gpa = b.gpa };
    defer scratch.deinit();
    const all = @as([*]*anyopaque, @ptrCast(try scratch.take(args.len * @sizeOf(usize))))[0..args.len];
    const first = @intFromBool(c.self);
    if (c.self) all[0] = args[0];
    for (c.from.params, c.to.params, args[first..], all[first..]) |p, q, arg, *to| {
        if (b.alike(side, p.type)) {
            to.* = arg;
            continue;
        }
        to.* = try scratch.take(@intCast(u.mem(p.type, vs).size));
        const from: Value = .at(v, vt, q.type, arg);
        const into: Value = .at(u, vs, p.type, to.*);
        const theirs = written(v, q.type) orelse {
            try b.convert(other, from, into);
            continue;
        };
        if (from.word(0) == 0) continue;
        // Give it a copy to write to, filled in if it's safe to read
        const ours = written(u, p.type).?;
        const n: usize = if (theirs.slice) @intCast(from.word(from.wordSize())) else 1;
        const size = std.math.mul(usize, @intCast(u.mem(ours.child, vs).size), n) catch return error.OutOfMemory;
        const at = @intFromPtr(try scratch.take(size));
        if (flat(v, theirs.child)) for (0..n) |i| try b.convert(other, nth(v, vt, theirs.child, @intCast(from.word(0)), i), nth(u, vs, ours.child, at, i));
        into.setWord(0, at);
        if (theirs.slice) into.setWord(into.wordSize(), n);
    }
    if (b.alike(side, c.from.ret)) {
        dyn.call(&c.plan, function, all, result);
    } else {
        const given: Value = .at(u, vs, c.from.ret, try scratch.take(@intCast(u.mem(c.from.ret, vs).size)));
        dyn.call(&c.plan, function, all, given.ptr);
        try b.convert(side, given, .at(v, vt, c.to.ret, result));
    }
    for (c.from.params, c.to.params, args[first..], all[first..]) |p, q, arg, mine| {
        if (b.alike(side, p.type)) continue;
        const theirs = written(v, q.type) orelse continue;
        const ours = written(u, p.type).?;
        const from: Value = .at(u, vs, p.type, mine);
        const to: Value = .at(v, vt, q.type, arg);
        if (to.word(0) == 0) continue;
        const n: usize = if (theirs.slice) @intCast(to.word(to.wordSize())) else 1;
        for (0..n) |i| try b.convert(side, nth(u, vs, ours.child, @intCast(from.word(0)), i), nth(v, vt, theirs.child, @intCast(to.word(0)), i));
    }
}

/// What a `t` points at, if a function can write to it.
fn written(u: *const U, t: U.TypeId) ?struct { child: U.TypeId, slice: bool } {
    return switch (u.resolved(t)) {
        .optional => |c| written(u, c),
        .pointer => |p| if (p.constant) null else .{ .child = p.child, .slice = false },
        .slice => |l| if (l.constant) null else .{ .child = l.child, .slice = true },
        else => null,
    };
}

/// Whether `t` has no pointers in it, so it's always safe to read.
fn flat(u: *const U, t: U.TypeId) bool {
    return switch (u.resolved(t)) {
        .pointer, .cstring, .osstring, .string, .slice, .function => false,
        .optional => |c| flat(u, c),
        .array => |r| r.count == null and flat(u, r.child),
        .error_union => |e| flat(u, e.payload),
        .decl => |d| switch (u.decl(d).kind) {
            .@"struct", .@"union" => |c| {
                for (c.fields) |f| if (f.type) |ft| if (!flat(u, ft)) return false;
                return c.base == null or flat(u, c.base.?);
            },
            .trait => false,
            .thin => |x| flat(u, x.backing),
            else => true,
        },
        else => true,
    };
}
