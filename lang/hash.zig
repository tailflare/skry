//! Hashes each declaration by its text and the types in it. What's behind a pointer counts by name only.

const std = @import("std");
const Unit = @import("Unit.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Error = Allocator.Error || Writer.Error;

/// Fills in the hashes in `decls` from `from` on. Those before it came with theirs.
pub fn fill(a: Allocator, u: *const Unit, decls: []Unit.Decl, from: usize) Allocator.Error!void {
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    for (decls[from..], from..) |*d, i| {
        out.clearRetainingCapacity();
        text(a, u, .{ .decl = @fromBackingInt(@intCast(i)) }, &out.writer) catch return error.OutOfMemory;
        d.hash = sum(out.written());
        if (d.kind == .trait) for (@constCast(d.kind.trait.functions)) |*m| {
            out.clearRetainingCapacity();
            text(a, u, .{ .method = m }, &out.writer) catch return error.OutOfMemory;
            m.hash = sum(out.written());
        }
    }
}

fn sum(bytes: []const u8) u64 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.mem.readInt(u64, digest[0..8], .big);
}

/// What to hash.
pub const Root = union(enum) {
    decl: Unit.DeclId,

    /// A trait function's signature, without its name.
    method: *const Unit.Trait.Method,
};

/// The text that `root`'s hash is made from.
pub fn text(a: Allocator, u: *const Unit, root: Root, w: *Writer) Error!void {
    var s: Spelling = .{ .a = a, .u = u, .w = w };
    defer s.seen.deinit(a);
    defer s.queue.deinit(a);
    switch (root) {
        .decl => |d| try s.reach(d, true),
        .method => |m| {
            try s.w.writeAll(if (m.static) "static fn" else "fn");
            try s.signature(m.signature);
            try s.only(m.only);
            try s.w.writeByte('\n');
        },
    }
    var i: usize = 0;
    while (i < s.queue.items.len) : (i += 1) try s.define(s.queue.items[i]);
}

const Spelling = struct {
    a: Allocator,
    u: *const Unit,
    w: *Writer,
    seen: std.hash_map.Auto(Unit.DeclId, void) = .empty,
    queue: std.ArrayList(Reached) = .empty,

    const Reached = struct { decl: Unit.DeclId, full: bool };

    /// Queues `d` once. A trait's only written out for the root and its bases.
    fn reach(s: *Spelling, d: Unit.DeclId, full: bool) Allocator.Error!void {
        if ((try s.seen.getOrPut(s.a, d)).found_existing) return;
        try s.queue.append(s.a, .{ .decl = d, .full = full or s.u.decl(d).kind != .trait });
    }

    fn define(s: *Spelling, r: Reached) Error!void {
        const x = s.u.decl(r.decl);
        switch (x.kind) {
            .trait => |t| {
                try s.w.print("trait {s}", .{x.name});
                if (!r.full) {
                    // An instance's arguments still count, like in `Promise<Pair>`
                    if (x.instance) |inst| for (inst.args) |arg| switch (arg) {
                        .type => |at| try s.visit(at),
                        .number => {},
                    };
                    return s.w.writeAll(";\n");
                }
                if (t.dispatch != .object) try s.w.print(" {t}", .{t.dispatch});
                if (t.iid) |g| try s.w.print(" {x:0>8}-{x:0>4}-{x:0>4}-{x}", .{ g.data1, g.data2, g.data3, &g.data4 });
                for (t.bases, 0..) |b, i| {
                    const bd = s.u.resolved(b).decl;
                    try s.w.print("{s}{s}", .{ if (i == 0) ": " else ", ", s.u.decl(bd).name });
                    try s.reach(bd, true);
                }
                try s.w.writeAll(" {\n");
                for (t.functions) |m| {
                    try s.w.print("    {s}fn {s}", .{ if (m.static) "static " else "", m.name });
                    try s.signature(m.signature);
                    try s.placing(m.attributes);
                    try s.only(m.only);
                    try s.w.writeAll(";\n");
                }
                try s.w.writeAll("}\n");
            },
            .@"struct", .@"union", .bitfield, .attribute => {
                const fields = switch (x.kind) {
                    .attribute => |at| at.fields,
                    inline .@"struct", .@"union", .bitfield => |c| c.fields,
                    else => unreachable,
                };
                try s.w.print("{t} {s}", .{ x.kind, x.name });
                try s.placing(x.attributes);
                switch (x.kind) {
                    inline .@"struct", .@"union", .bitfield => |c| if (c.base) |b| {
                        try s.w.writeAll(": ");
                        try s.spell(b);
                    },
                    else => {},
                }
                try s.w.writeAll(" {\n");
                for (fields) |f| {
                    try s.w.print("    {s}: ", .{f.name});
                    if (f.type) |t| try s.spell(t) else try s.w.writeAll("void");
                    if (f.any) |x_| try s.w.print(" any {s}", .{s.u.decl(x_).name});
                    if (f.width) |n| try s.w.print(" : {d}", .{n});
                    try s.placing(f.attributes);
                    try s.only(f.only);
                    try s.w.writeAll(";\n");
                }
                try s.w.writeAll("}\n");
            },
            .@"enum", .error_set => |e| {
                try s.w.print("{s} {s}: ", .{ if (x.kind == .error_set) "error" else "enum", x.name });
                try s.spell(e.backing);
                try s.w.writeAll(" {\n");
                for (e.members) |m| {
                    try s.w.print("    {s} = {d}", .{ m.name, m.value });
                    try s.only(m.only);
                    try s.w.writeAll(";\n");
                }
                try s.w.writeAll("}\n");
            },
            .thin => |t| {
                try s.w.print("thin {s}: ", .{x.name});
                try s.spell(t.backing);
                try s.placing(x.attributes);
                try s.w.writeAll(";\n");
            },
            .alias => |t| {
                try s.w.print("type {s} = ", .{x.name});
                try s.spell(t);
                try s.w.writeAll(";\n");
            },
            .@"opaque" => |o| {
                try s.w.print("opaque {s}", .{x.name});
                if (o.base) |b| {
                    try s.w.writeAll(": ");
                    try s.spell(b);
                }
                try s.placing(x.attributes);
                try s.w.writeAll(";\n");
            },
            .constant => |k| {
                try s.w.print("const {s}: ", .{x.name});
                try s.spell(k.type);
                try s.w.writeAll(" = ");
                try s.value(k.value);
                try s.w.writeAll(";\n");
            },
            .function => |f| {
                try s.w.print("fn {s}", .{x.name});
                try s.signature(f.signature);
                try s.w.writeAll(";\n");
            },
            .static => |st| {
                try s.w.print("{s} {s}: ", .{ if (st.instance) "instance" else "static", x.name });
                try s.spell(st.type);
                try s.w.writeAll(";\n");
            },
            .table => |t| {
                try s.w.print("table {s}: {s} {{\n", .{ x.name, s.u.decl(t.loader).name });
                for (t.functions) |f| {
                    try s.w.print("    {s};\n", .{s.u.decl(f).name});
                    try s.reach(f, false);
                }
                try s.w.writeAll("}\n");
            },
        }
        if (x.generics.len > 0) {
            try s.w.writeAll("<");
            for (x.generics, 0..) |g, i| try s.w.print("{s}{s}{s}", .{ if (i > 0) ", " else "", g.name, if (g.function) ": fn" else "" });
            try s.w.writeAll(">\n");
        }
        if (x.only.written.len > 0) {
            try s.only(x.only);
            try s.w.writeByte('\n');
        }
    }

    /// Its layout attributes.
    fn placing(s: *Spelling, attributes: []const Unit.Attribute) Error!void {
        for (attributes) |*at| {
            const name = s.u.decl(at.decl).name;
            for ([_][]const u8{ "Skry.Offset", "Skry.Size", "Skry.Align", "Skry.Pack", "Skry.Bit", "Skry.Slot" }) |one| {
                if (std.mem.eql(u8, name, one)) break;
            } else continue;
            try s.w.print(" {s}(", .{name});
            for (at.args, 0..) |arg, i| {
                if (i > 0) try s.w.writeAll(", ");
                if (arg.when) |w| try s.w.print("{s}: ", .{w.written});
                try s.value(arg.value);
            }
            try s.w.writeByte(')');
        }
    }

    /// Which variants it's on, if not all.
    fn only(s: *Spelling, on: Unit.Variants) Error!void {
        if (on.written.len > 0) try s.w.print(" only({s})", .{on.written});
    }

    fn signature(s: *Spelling, sig: Unit.Signature) Error!void {
        try s.signatureAs(sig, true);
    }

    fn signatureAs(s: *Spelling, sig: Unit.Signature, reaching: bool) Error!void {
        try s.w.writeByte('(');
        for (sig.params, 0..) |p, i| {
            if (i > 0) try s.w.writeAll(", ");
            try s.w.print("{s}: ", .{p.name});
            try s.spellAs(p.type, reaching);
        }
        if (sig.variadic) try s.w.writeAll(if (sig.params.len > 0) ", ..." else "...");
        try s.w.writeAll(") ");
        if (sig.convention != .c) try s.w.print("callconv({t}) ", .{sig.convention});
        try s.spellAs(sig.ret, reaching);
    }

    fn value(s: *Spelling, v: Unit.Value) Error!void {
        switch (v) {
            .int => |n| try s.w.print("{d}", .{n}),
            .float => |f| try s.w.print("{e}", .{f}),
            .bool => |b| try s.w.print("{}", .{b}),
            .string => |t| try s.w.print("\"{f}\"", .{std.zig.fmtString(t)}),
            .null => try s.w.writeAll("null"),
            .member => |m| try s.w.print("#{d}", .{m}),
            .name => |n| {
                try s.w.writeAll(s.u.decl(n.decl).name);
                for (n.fields) |f| try s.w.print(".{s}", .{f});
            },
            .fields => |fs| {
                try s.w.writeAll(".{");
                for (fs, 0..) |f, i| {
                    try s.w.print("{s}.{s} = ", .{ if (i > 0) ", " else " ", f.name });
                    try s.value(f.value);
                }
                try s.w.writeAll(" }");
            },
            .items => |items| {
                try s.w.writeAll(".{");
                for (items, 0..) |item, i| {
                    try s.w.writeAll(if (i > 0) ", " else " ");
                    try s.value(item);
                }
                try s.w.writeAll(" }");
            },
            .case => |k| {
                try s.w.print("#{d}", .{k.field});
                if (k.value) |held| {
                    try s.w.writeAll("(");
                    try s.value(held.*);
                    try s.w.writeAll(")");
                }
            },
        }
    }

    /// Queues what `t` uses without writing it.
    fn visit(s: *Spelling, t: Unit.TypeId) Error!void {
        var discard: Writer.Discarding = .init(&.{});
        const w = s.w;
        s.w = &discard.writer;
        defer s.w = w;
        try s.spell(t);
    }

    /// Writes `t` without aliases, and queues what it uses.
    fn spell(s: *Spelling, t: Unit.TypeId) Error!void {
        try s.spellAs(t, true);
    }

    fn spellAs(s: *Spelling, t: Unit.TypeId, reaching: bool) Error!void {
        switch (s.u.resolved(t)) {
            .int => |i| try s.w.print("{c}{d}", .{ @as(u8, if (i.signed) 'i' else 'u'), i.bits }),
            .float => |bits| try s.w.print("f{d}", .{bits}),
            .pointer => |ptr| {
                try s.w.writeAll(if (ptr.many) "[*]" else "*");
                if (ptr.constant) try s.w.writeAll("const ");
                if (ptr.@"volatile") try s.w.writeAll("volatile ");
                try s.spellAs(ptr.child, false);
            },
            .optional => |child| {
                try s.w.writeByte('?');
                try s.spellAs(child, reaching);
            },
            .array => |arr| {
                if (arr.len_param) |i| try s.w.print("[#{d}]", .{i}) else if (arr.count) |n| try s.w.print("[{s}]", .{n}) else try s.w.print("[{d}]", .{arr.len});
                try s.spellAs(arr.child, reaching);
            },
            .slice => |sl| {
                try s.w.writeAll(if (sl.constant) "[]const " else "[]");
                try s.spellAs(sl.child, reaching);
            },
            .error_union => |eu| {
                try s.spellAs(eu.set, reaching);
                try s.w.writeByte('!');
                try s.spellAs(eu.payload, reaching);
            },
            .function => |f| {
                try s.w.writeAll("fn");
                try s.signatureAs(f, reaching);
            },
            .decl => |d| {
                try s.w.writeAll(s.u.decl(d).name);
                if (reaching) try s.reach(d, false);
            },
            .param => |p| try s.w.writeAll(s.u.decl(p.decl).generics[p.index].name),
            else => |other| try s.w.writeAll(@tagName(other)),
        }
    }
};

const tests = struct {
    const check = @import("check/check.zig");

    const Checked = struct {
        arena: std.heap.ArenaAllocator,
        unit: Unit,

        fn init(source: []const u8) !Checked {
            var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
            errdefer arena.deinit();
            var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
            const u = try check.check(arena.allocator(), &.{.{ .path = "test.skry", .source = source }}, .{}, &diagnostics);
            return .{ .arena = arena, .unit = u };
        }

        fn of(c: *const Checked, name: []const u8) *const Unit.Decl {
            return c.unit.decl(c.unit.find(name).?);
        }
    };

    fn hashOf(source: []const u8, name: []const u8) !u64 {
        var c: Checked = try .init(source);
        defer c.arena.deinit();
        return c.of(name).hash;
    }

    test "a hash follows what's in memory or on the wire, not names it doesn't send" {
        const base = "struct Pair { key: u32, value: u64 }\ntrait Store { async fn get(key: u32) Pair; }";
        const h = try hashOf(base, "Store");
        try std.testing.expectEqual(h, try hashOf("// a comment\n" ++ base, "Store"));
        try std.testing.expectEqual(h, try hashOf("type Key = u32;\nstruct Pair { key: Key, value: u64 }\ntrait Store { async fn get(key: Key) Pair; }", "Store"));
        try std.testing.expectEqual(h, try hashOf("struct Pair { key: u32, value: u64 = 3 }\ntrait Store { async fn get(key: u32) Pair; }", "Store"));
        try std.testing.expect(h != try hashOf("struct Pair { key: u32, value: u32 }\ntrait Store { async fn get(key: u32) Pair; }", "Store"));
        try std.testing.expect(h != try hashOf("struct Pair { key: u32, value: u64 }\ntrait Store { async fn fetch(key: u32) Pair; }", "Store"));
        try std.testing.expect(h != try hashOf("struct Pair { key: u32, value: u64 }\ntrait Store { async fn get(id: u32) Pair; }", "Store"));
        try std.testing.expect(h != try hashOf("struct Pair { key: u32, value: u64 }\ntrait Store { fn get(key: u32) Pair; }", "Store"));
        // A different offset is a different layout
        try std.testing.expect(try hashOf("struct Pair { key: u32, value: u64 }", "Pair") != try hashOf("struct Pair { key: u32, [Offset(16)] value: u64 }", "Pair"));
        try std.testing.expect(try hashOf("[Pack(1)] struct Pair { key: u32, value: u64 }", "Pair") != try hashOf("[Pack(2)] struct Pair { key: u32, value: u64 }", "Pair"));
    }

    test "what else is in the unit doesn't change a hash" {
        const of = "[Size(x64: 64, x86: 32)] struct Cpu { a: usize, [Only(x64)] b: u64, [Offset(x86: 8, !x86: 16)] c: u32 }";
        const h = try hashOf(of, "Cpu");
        try std.testing.expectEqual(h, try hashOf(of ++ "\ntargets Game { One: windows-x64 }", "Cpu"));
        try std.testing.expectEqual(h, try hashOf(of ++ "\ntargets Game { One, Two: x86 }\ndefine Demo;", "Cpu"));
        try std.testing.expect(h != try hashOf("[Size(x64: 64, x86: 32)] struct Cpu { a: usize, [Only(x64, windows)] b: u64, [Offset(x86: 8, !x86: 16)] c: u32 }", "Cpu"));
    }

    test "behind a pointer, and a trait an argument names, count by name" {
        const h = try hashOf("struct Big { a: u32 }\ntrait Sink {}\nstruct Holder { big: *Big, sink: Sink }", "Holder");
        try std.testing.expectEqual(h, try hashOf("struct Big { a: u64 }\ntrait Sink { fn put(n: u32) void; }\nstruct Holder { big: *Big, sink: Sink }", "Holder"));
        try std.testing.expect(h != try hashOf("struct Big { a: u32 }\ntrait Sink {}\nstruct Holder { big: *const Big, sink: Sink }", "Holder"));
        // A list of itself is fine
        _ = try hashOf("struct Node { children: []Node }", "Node");
    }

    test "a trait function's hash is its signature's, without its name" {
        var c: Checked = try .init("struct Pair { key: u32 }\ntrait Store { fn get(key: u32) Pair; fn take(key: u32) Pair; fn put(key: u32, pair: Pair) void; }");
        defer c.arena.deinit();
        const fs = c.of("Store").kind.trait.functions;
        try std.testing.expectEqual(fs[0].hash, fs[1].hash);
        try std.testing.expect(fs[0].hash != fs[2].hash and fs[0].hash != 0);
        var wider: Checked = try .init("struct Pair { key: u64 }\ntrait Store { fn get(key: u32) Pair; }");
        defer wider.arena.deinit();
        try std.testing.expect(fs[0].hash != wider.of("Store").kind.trait.functions[0].hash);
    }

    test "the text a hash is of" {
        var c: Checked = try .init("error Lost { gone }\ntrait Store { fn count() Lost!u32; static fn open(name: string) ?Store; }");
        defer c.arena.deinit();
        var out: Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        try text(std.testing.allocator, &c.unit, .{ .decl = c.unit.find("Store").? }, &out.writer);
        try std.testing.expectEqualStrings(
            \\trait Store {
            \\    fn count() Lost!u32;
            \\    static fn open(name: string) ?Store;
            \\}
            \\error Lost: i32 {
            \\    gone = 1;
            \\}
            \\
        , out.written());
    }
};

test {
    _ = tests;
}
