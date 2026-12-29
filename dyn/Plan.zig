//! Where a call's values go under a platform's C ABI.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Unit = @import("skry_lang").Unit;
const Platform = Unit.Platform;

platform: Platform,

/// The signature's arguments, then the variadic ones.
args: []const Arg,

ret: Ret,

/// The result's size.
ret_size: u32,

/// Bytes of stack arguments, not counting shadow space.
stack: u32,

/// Bytes for copies of arguments passed by reference.
copies: u32,

/// Bytes the callee pops, on x86.
pop: u32 = 0,

pub const Error = Allocator.Error || error{Unsupported};

/// A register, or an offset into the stack arguments.
pub const Loc = union(enum) {
    int: u8,
    float: u8,
    stack: u32,

    /// Top of the x87 stack, for x86 results.
    x87,
};

/// Copies `size` bytes from `offset` to `to`, extended to `width`.
pub const Move = struct {
    offset: u32,
    size: u32,
    to: Loc,
    width: u32,
    signed: bool = false,
};

pub const Arg = union(enum) {
    /// One move per piece.
    value: []const Move,

    /// A pointer at `to` to a copy at `copy`.
    ref: struct { to: Loc, copy: u32, size: u32 },
};

pub const Ret = union(enum) {
    void,

    /// One move per result register.
    value: []const Move,

    /// Written through a hidden pointer passed at `to`.
    sret: Loc,
};

/// Plans a call to `sig` on variant `v`. `rest` is the variadic arguments.
pub fn make(a: Allocator, u: *const Unit, sig: Unit.Signature, v: usize, rest: []const Unit.TypeId) Error!@This() {
    if (rest.len > 0 and !sig.variadic) return error.Unsupported;
    var types: std.ArrayList(Unit.TypeId) = .empty;
    defer types.deinit(a);
    for (sig.params) |p| try types.append(a, p.type);
    try types.appendSlice(a, rest);
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const shapes = try arena.allocator().alloc(Shape, types.items.len);
    for (types.items, shapes) |t, *s| s.* = try shape(arena.allocator(), u, t, v);
    const ret = try shape(arena.allocator(), u, sig.ret, v);
    return build(a, u.variants[v].platform, sig.convention, shapes, ret, sig.params.len);
}

/// Plans a call to declared function `f`.
pub fn function(a: Allocator, u: *const Unit, f: Unit.Function, v: usize) Error!@This() {
    return if (u.isAfter(f, v)) leading(a, u, f.signature, v, false, 1) else make(a, u, f.signature, v, &.{});
}

/// Plans a call to `f` that takes a data pointer first, as a detour does.
pub fn functionWithData(a: Allocator, u: *const Unit, f: Unit.Function, v: usize) Error!@This() {
    return leading(a, u, f.signature, v, true, if (u.isAfter(f, v)) 2 else null);
}

/// Plans a COM or `[Virtual]` method call, with the object as the first argument.
pub fn method(a: Allocator, u: *const Unit, sig: Unit.Signature, v: usize) Error!@This() {
    return leading(a, u, sig, v, true, if (u.resultAfterSelf(sig.ret, v)) 1 else null);
}

/// Plans a call that takes a data pointer first, like a fn value's.
pub fn withData(a: Allocator, u: *const Unit, sig: Unit.Signature, v: usize) Error!@This() {
    return leading(a, u, sig, v, true, null);
}

/// With a pointer before `sig`'s parameters if `first`, and the result through one that's argument `result`.
fn leading(a: Allocator, u: *const Unit, sig: Unit.Signature, v: usize, first: bool, result: ?usize) Error!@This() {
    if (sig.variadic) return error.Unsupported;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const platform = u.variants[v].platform;
    const word = platform.pointerSize();
    const pointer: Shape = .{ .size = word, .alignment = word, .parts = try ar.dupe(Part, &.{.{ .offset = 0, .size = word, .float = false }}), .aggregate = false };
    var list: std.ArrayList(Shape) = .empty;
    if (first) try list.append(ar, pointer);
    for (sig.params) |p| try list.append(ar, try shape(ar, u, p.type, v));
    if (result) |at| try list.insert(ar, at, pointer);
    const shapes = list.items;
    const ret = try shape(ar, u, sig.ret, v);
    const at = result orelse return build(a, platform, sig.convention, shapes, ret, shapes.len);
    // The hidden pointer is both an argument and the return value
    var p = try build(a, platform, sig.convention, shapes, pointer, shapes.len);
    const to = p.args[at].value[0].to;
    a.free(p.args[at].value);
    a.free(p.ret.value);
    const args = try a.alloc(Arg, p.args.len - 1);
    @memcpy(args[0..at], p.args[0..at]);
    @memcpy(args[at..], p.args[at + 1 ..]);
    a.free(p.args);
    p.args = args;
    p.ret = .{ .sret = to };
    p.ret_size = @intCast(ret.size);
    return p;
}

fn build(a: Allocator, platform: Platform, conv: Unit.Convention, shapes: []const Shape, ret: Shape, fixed: usize) Error!@This() {
    var b: Builder = .{ .a = a, .platform = platform, .args = try a.alloc(Arg, shapes.len) };
    errdefer b.free();
    switch (platform.arch()) {
        .x86 => try b.x86(conv, shapes, ret),
        // The rest are the same as C here, except vectorcall on Windows x64
        .x64 => if (platform.os() == .windows) {
            if (conv == .vectorcall) return error.Unsupported;
            try b.win64(shapes, ret, fixed);
        } else try b.sysv(shapes, ret),
        .arm64 => try b.arm64(shapes, ret, fixed),
    }
    return .{
        .platform = platform,
        .args = b.args,
        .ret = b.ret,
        .ret_size = @intCast(ret.size),
        .stack = @intCast(std.mem.alignForward(u64, b.stack, 16)),
        .copies = @intCast(b.copies),
        .pop = b.pop,
    };
}

pub fn deinit(p: @This(), a: Allocator) void {
    for (p.args) |x| if (x == .value) a.free(x.value);
    a.free(p.args);
    if (p.ret == .value) a.free(p.ret.value);
}

// Shapes

/// A scalar inside a value.
const Part = struct { offset: u64, size: u64, float: bool, signed: bool = false };

/// A value's size and scalars. Structs, unions and arrays are always aggregates.
const Shape = struct {
    size: u64,
    alignment: u64,
    parts: []const Part,
    aggregate: bool,

    fn int(s: Shape) bool {
        return !s.aggregate and s.parts.len == 1 and !s.parts[0].float;
    }

    fn float(s: Shape) bool {
        return !s.aggregate and s.parts.len == 1 and s.parts[0].float;
    }

    /// How many floats, if it's one to four of the same kind. An HFA on arm64.
    fn hfa(s: Shape) ?u64 {
        if (!s.aggregate or s.parts.len == 0) return null;
        const each = s.parts[0].size;
        for (s.parts) |p| if (!p.float or p.size != each or p.offset % each != 0) return null;
        if (s.size % each != 0 or s.size / each > 4) return null;
        return s.size / each;
    }
};

fn shape(a: Allocator, u: *const Unit, t: Unit.TypeId, v: usize) Error!Shape {
    var parts: std.ArrayList(Part) = .empty;
    try flatten(a, u, t, v, 0, &parts);
    const m = u.mem(t, v);
    return .{ .size = m.size, .alignment = m.alignment, .parts = parts.items, .aggregate = aggregate(u, t) };
}

fn aggregate(u: *const Unit, t: Unit.TypeId) bool {
    return switch (u.typeOf(t)) {
        .string, .slice, .function, .array => true,
        .optional => |c| !u.nullable(c) or aggregate(u, c),
        .error_union => |eu| u.typeOf(eu.payload) != .void,
        .decl => |d| switch (u.decl(d).kind) {
            .alias => |x| aggregate(u, x),
            .@"struct", .@"union", .@"opaque", .trait => true,
            else => false,
        },
        else => false,
    };
}

fn flatten(a: Allocator, u: *const Unit, t: Unit.TypeId, v: usize, at: u64, out: *std.ArrayList(Part)) Error!void {
    const ptr: u64 = u.variants[v].platform.pointerSize();
    switch (u.typeOf(t)) {
        .void => {},
        .bool, .utf8 => try out.append(a, .{ .offset = at, .size = 1, .float = false }),
        .utf16 => try out.append(a, .{ .offset = at, .size = 2, .float = false }),
        .int => |i| try out.append(a, .{ .offset = at, .size = i.bits / 8, .float = false, .signed = i.signed }),
        .float => |bits| try out.append(a, .{ .offset = at, .size = bits / 8, .float = true }),
        .isize => try out.append(a, .{ .offset = at, .size = ptr, .float = false, .signed = true }),
        .usize, .cstring, .osstring, .pointer => try out.append(a, .{ .offset = at, .size = ptr, .float = false }),
        .string, .slice, .function => try out.appendSlice(a, &.{
            .{ .offset = at, .size = ptr, .float = false },
            .{ .offset = at + ptr, .size = ptr, .float = false },
        }),
        .optional => |c| {
            try flatten(a, u, c, v, at, out);
            if (!u.nullable(c)) try out.append(a, .{ .offset = at + u.mem(c, v).size, .size = 1, .float = false });
        },
        .error_union => |eu| {
            try flatten(a, u, eu.payload, v, at, out);
            const em = u.mem(eu.set, v);
            try flatten(a, u, eu.set, v, at + std.mem.alignForward(u64, u.mem(eu.payload, v).size, em.alignment), out);
        },
        .array => |arr| {
            const each = u.mem(arr.child, v).size;
            var i: u64 = 0;
            while (i < arr.len) : (i += 1) try flatten(a, u, arr.child, v, at + i * each, out);
        },
        .decl => |id| {
            const d = u.decl(id);
            switch (d.kind) {
                .alias => |x| try flatten(a, u, x, v, at, out),
                .@"enum", .error_set => |e| try flatten(a, u, e.backing, v, at, out),
                .thin => |x| try flatten(a, u, x.backing, v, at, out),
                .bitfield => |c| try flatten(a, u, c.base.?, v, at, out),
                .@"struct", .@"union" => |c| {
                    if (c.base) |base| try flatten(a, u, base, v, at, out);
                    const lay = d.layout[v] orelse return error.Unsupported;
                    for (lay.fields) |f| if (c.fields[f.field].type) |ft| try flatten(a, u, ft, v, at + f.offset, out);
                    if (d.kind == .@"struct" and c.isEmpty()) try flattenBytes(a, lay.size, at, out);
                },
                .@"opaque" => try flattenBytes(a, (d.layout[v] orelse return error.Unsupported).size, at, out),
                .trait => |x| {
                    if (x.dispatch != .object) return error.Unsupported;
                    try out.appendSlice(a, &.{
                        .{ .offset = at, .size = ptr, .float = false },
                        .{ .offset = at + ptr, .size = ptr, .float = false },
                    });
                },
                else => return error.Unsupported,
            }
        },
        .param, .of, .name => return error.Unsupported,
    }
}

/// For raw bytes with no fields.
fn flattenBytes(a: Allocator, size: u64, at: u64, out: *std.ArrayList(Part)) Error!void {
    var o: u64 = 0;
    while (o < size) : (o += 8) try out.append(a, .{ .offset = at + o, .size = @min(8, size - o), .float = false });
}

// Placing

const Builder = struct {
    a: Allocator,
    platform: Platform,
    args: []Arg,
    ret: Ret = .void,
    ints: u8 = 0,
    floats: u8 = 0,
    stack: u64 = 0,
    copies: u64 = 0,
    pop: u32 = 0,
    filled: usize = 0,

    fn free(b: *Builder) void {
        for (b.args[0..b.filled]) |x| if (x == .value) b.a.free(x.value);
        b.a.free(b.args);
        if (b.ret == .value) b.a.free(b.ret.value);
    }

    fn set(b: *Builder, i: usize, x: Arg) void {
        b.args[i] = x;
        b.filled = i + 1;
    }

    fn moves(b: *Builder, list: []const Move) Allocator.Error![]const Move {
        return b.a.dupe(Move, list);
    }

    /// Puts the whole value on the stack.
    fn onStack(b: *Builder, s: Shape, alignment: u64, room: u64) Allocator.Error![]const Move {
        b.stack = std.mem.alignForward(u64, b.stack, alignment);
        defer b.stack += room;
        const signed = s.int() and s.parts[0].signed;
        const width = if (s.int()) room else s.size;
        return b.moves(&.{.{ .offset = 0, .size = @intCast(s.size), .to = .{ .stack = @intCast(b.stack) }, .width = @intCast(width), .signed = signed }});
    }

    /// Puts a copy's address at `to`.
    fn ref(b: *Builder, s: Shape, to: Loc) Arg {
        b.copies = std.mem.alignForward(u64, b.copies, @max(s.alignment, 16));
        defer b.copies += s.size;
        return .{ .ref = .{ .to = to, .copy = @intCast(b.copies), .size = @intCast(s.size) } };
    }

    /// Puts a scalar in a register.
    fn reg(b: *Builder, s: Shape, to: Loc, width: u32) Allocator.Error![]const Move {
        return b.moves(&.{.{ .offset = 0, .size = @intCast(s.size), .to = to, .width = width, .signed = s.int() and s.parts[0].signed }});
    }

    /// One register's worth of an aggregate, up to 8 bytes.
    fn chunk(s: Shape, from: u64, to: Loc) Move {
        return .{ .offset = @intCast(from), .size = @intCast(@min(8, s.size - from)), .to = to, .width = 8 };
    }

    // x86: arguments on the stack, plus ECX and EDX for thiscall and fastcall. Windows returns small aggregates in EDX:EAX.
    fn x86(b: *Builder, conv: Unit.Convention, params: []const Shape, ret: Shape) Error!void {
        const windows = b.platform.os() == .windows;
        const Conv = enum { cdecl, stdcall, thiscall, fastcall };
        const c: Conv = switch (conv) {
            .c => .cdecl,
            .system => if (windows) .stdcall else .cdecl,
            .stdcall => .stdcall,
            .thiscall => .thiscall,
            .fastcall => .fastcall,
            .vectorcall => if (windows) return error.Unsupported else .cdecl,
        };
        const max_regs: u8 = switch (c) {
            .cdecl, .stdcall => 0,
            .thiscall => 1,
            .fastcall => 2,
        };
        var sret = false;
        if (ret.size == 0) {
            b.ret = .void;
        } else if (ret.float()) {
            b.ret = .{ .value = try b.reg(ret, .x87, @intCast(ret.size)) };
        } else if ((ret.int() or (windows and ret.aggregate)) and switch (ret.size) {
            1, 2, 4, 8 => true,
            else => false,
        }) {
            b.ret = .{ .value = if (ret.size == 8)
                try b.moves(&.{ .{ .offset = 0, .size = 4, .to = .{ .int = 0 }, .width = 4 }, .{ .offset = 4, .size = 4, .to = .{ .int = 1 }, .width = 4 } })
            else
                try b.reg(ret, .{ .int = 0 }, 4) };
        } else {
            sret = true;
        }
        // MSVC methods take the hidden pointer on the stack, with `this` still in ECX
        if (sret) {
            b.ret = .{ .sret = .{ .stack = 0 } };
            b.stack = 4;
        }
        for (params, 0..) |s, i| {
            const fits = s.int() and s.size <= 4;
            const in_reg = b.ints < max_regs and fits and (c != .thiscall or i == 0);
            if (in_reg) {
                b.set(i, .{ .value = try b.reg(s, .{ .int = b.ints }, 4) });
                b.ints += 1;
            } else {
                b.set(i, .{ .value = try b.onStack(s, 4, std.mem.alignForward(u64, s.size, 4)) });
            }
        }
        b.pop = switch (c) {
            .cdecl => if (!windows and sret) 4 else 0,
            else => @intCast(b.stack),
        };
    }

    // Windows x64: four register slots by position. Aggregates of 1, 2, 4 or 8 bytes go as ints, others by reference.
    fn win64(b: *Builder, params: []const Shape, ret: Shape, fixed: usize) Error!void {
        var slot: u8 = 0;
        if (ret.size == 0) {
            b.ret = .void;
        } else if (ret.float()) {
            b.ret = .{ .value = try b.reg(ret, .{ .float = 0 }, 8) };
        } else if (small(ret)) {
            b.ret = .{ .value = try b.reg(ret, .{ .int = 0 }, 8) };
        } else {
            b.ret = .{ .sret = .{ .int = 0 } };
            slot = 1;
        }
        for (params, 0..) |s, i| {
            defer slot += 1;
            const where: Loc = if (slot < 4) .{ .int = slot } else .{ .stack = (slot - 4) * 8 };
            if (slot >= 4) b.stack = (slot - 3) * 8;
            if (s.float()) {
                if (slot >= 4) {
                    b.set(i, .{ .value = try b.reg(s, where, 8) });
                } else if (i >= fixed) {
                    b.set(i, .{ .value = try b.moves(&.{
                        .{ .offset = 0, .size = @intCast(s.size), .to = .{ .float = slot }, .width = 8 },
                        .{ .offset = 0, .size = @intCast(s.size), .to = .{ .int = slot }, .width = 8 },
                    }) });
                } else {
                    b.set(i, .{ .value = try b.reg(s, .{ .float = slot }, 8) });
                }
            } else if (s.int() or small(s)) {
                b.set(i, .{ .value = try b.reg(s, where, 8) });
            } else {
                b.set(i, b.ref(s, where));
            }
        }
    }

    fn small(s: Shape) bool {
        return switch (s.size) {
            1, 2, 4, 8 => true,
            else => false,
        };
    }

    // System V x64: aggregates up to 16 bytes go in registers by eightbyte, bigger ones on the stack.
    fn sysv(b: *Builder, params: []const Shape, ret: Shape) Error!void {
        if (ret.size > 0) {
            if (try b.eightbytes(ret, true)) |list| {
                b.ret = .{ .value = list };
            } else {
                b.ret = .{ .sret = .{ .int = 0 } };
                b.ints = 1;
            }
        }
        for (params, 0..) |s, i| {
            if (s.size == 0) {
                b.set(i, .{ .value = &.{} });
            } else if (try b.eightbytes(s, false)) |list| {
                b.set(i, .{ .value = list });
            } else {
                b.set(i, .{ .value = try b.onStack(s, @max(8, s.alignment), std.mem.alignForward(u64, s.size, 8)) });
            }
        }
    }

    /// The registers for each eightbyte, or null for the stack.
    fn eightbytes(b: *Builder, s: Shape, result: bool) Allocator.Error!?[]const Move {
        if (s.size > 16) return null;
        for (s.parts) |p| if (p.offset % p.size != 0) return null;
        const n: usize = @intCast((s.size + 7) / 8);
        var int = [2]bool{ false, false };
        for (s.parts) |p| {
            if (!p.float) int[@intCast(p.offset / 8)] = true;
        }
        var need_ints: u8 = 0;
        var need_floats: u8 = 0;
        for (0..n) |k| {
            if (int[k]) need_ints += 1 else need_floats += 1;
        }
        var ints: u8 = if (result) 0 else b.ints;
        var floats: u8 = if (result) 0 else b.floats;
        if (!result and (ints + need_ints > 6 or floats + need_floats > 8)) return null;
        var list: [2]Move = undefined;
        for (0..n) |k| {
            const to: Loc = if (int[k]) .{ .int = ints } else .{ .float = floats };
            if (int[k]) ints += 1 else floats += 1;
            list[k] = chunk(s, k * 8, to);
            if (!s.aggregate) list[k].signed = s.int() and s.parts[0].signed;
        }
        if (!result) {
            b.ints = ints;
            b.floats = floats;
        }
        return try b.moves(list[0..n]);
    }

    // arm64: HFAs go in float registers, up to 16 bytes in int registers, bigger ones by reference. macOS packs its stack.
    fn arm64(b: *Builder, params: []const Shape, ret: Shape, fixed: usize) Error!void {
        const macos = b.platform.os() == .macos;
        const windows = b.platform.os() == .windows;
        if (ret.size > 0) {
            if (ret.float()) {
                b.ret = .{ .value = try b.reg(ret, .{ .float = 0 }, 8) };
            } else if (ret.int()) {
                b.ret = .{ .value = try b.reg(ret, .{ .int = 0 }, 8) };
            } else if (ret.hfa()) |n| {
                b.ret = .{ .value = try b.hfaMoves(ret, n, 0) };
            } else if (ret.size <= 16) {
                b.ret = .{ .value = try b.intChunks(ret, 0) };
            } else {
                b.ret = .{ .sret = .{ .int = 8 } };
            }
        }
        for (params, 0..) |s, i| {
            const variadic = i >= fixed;
            if (s.size == 0) {
                b.set(i, .{ .value = &.{} });
                continue;
            }
            if (variadic and macos) {
                if (!s.aggregate or s.size <= 16) {
                    b.set(i, .{ .value = try b.onStack(s, 8, std.mem.alignForward(u64, s.size, 8)) });
                } else {
                    const to: Loc = .{ .stack = @intCast(std.mem.alignForward(u64, b.stack, 8)) };
                    b.stack = std.mem.alignForward(u64, b.stack, 8) + 8;
                    b.set(i, b.ref(s, to));
                }
                continue;
            }
            const as_int = variadic and windows;
            if (s.float() and !as_int) {
                if (b.floats < 8) {
                    b.set(i, .{ .value = try b.reg(s, .{ .float = b.floats }, 8) });
                    b.floats += 1;
                } else {
                    b.set(i, .{ .value = try b.armStack(s, macos) });
                }
            } else if (!s.aggregate) {
                if (b.ints < 8) {
                    b.set(i, .{ .value = try b.reg(s, .{ .int = b.ints }, 8) });
                    b.ints += 1;
                } else {
                    b.set(i, .{ .value = try b.armStack(s, macos) });
                }
            } else if (if (as_int) null else s.hfa()) |n| {
                if (b.floats + n <= 8) {
                    b.set(i, .{ .value = try b.hfaMoves(s, n, b.floats) });
                    b.floats += @intCast(n);
                } else {
                    b.floats = 8;
                    const each = s.parts[0].size;
                    const room = if (macos) s.size else std.mem.alignForward(u64, s.size, 8);
                    b.set(i, .{ .value = try b.onStack(s, if (macos) each else 8, room) });
                }
            } else if (s.size <= 16) {
                const n = (s.size + 7) / 8;
                if (b.ints + n <= 8) {
                    b.set(i, .{ .value = try b.intChunks(s, b.ints) });
                    b.ints += @intCast(n);
                } else {
                    b.ints = 8;
                    b.set(i, .{ .value = try b.onStack(s, 8, std.mem.alignForward(u64, s.size, 8)) });
                }
            } else if (b.ints < 8) {
                b.set(i, b.ref(s, .{ .int = b.ints }));
                b.ints += 1;
            } else {
                const to: Loc = .{ .stack = @intCast(std.mem.alignForward(u64, b.stack, 8)) };
                b.stack = std.mem.alignForward(u64, b.stack, 8) + 8;
                b.set(i, b.ref(s, to));
            }
        }
    }

    /// A scalar on the stack. 8 bytes each, or its own size on macOS.
    fn armStack(b: *Builder, s: Shape, macos: bool) Allocator.Error![]const Move {
        return if (macos) b.onStack(s, s.size, s.size) else b.onStack(s, 8, 8);
    }

    fn hfaMoves(b: *Builder, s: Shape, n: u64, first: u8) Allocator.Error![]const Move {
        const each = s.parts[0].size;
        var list: [4]Move = undefined;
        for (0..@intCast(n)) |k| list[k] = .{ .offset = @intCast(k * each), .size = @intCast(each), .to = .{ .float = first + @as(u8, @intCast(k)) }, .width = 8 };
        return b.moves(list[0..@intCast(n)]);
    }

    fn intChunks(b: *Builder, s: Shape, first: u8) Allocator.Error![]const Move {
        var list: [2]Move = undefined;
        const n: usize = @intCast((s.size + 7) / 8);
        for (0..n) |k| list[k] = chunk(s, k * 8, .{ .int = first + @as(u8, @intCast(k)) });
        return b.moves(list[0..n]);
    }
};
