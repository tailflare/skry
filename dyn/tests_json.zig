//! JSON read into and written from values, against Zig's own extern structs of the same layout.

const std = @import("std");
const testing = std.testing;

const skry = @import("skry_lang");
const Unit = skry.Unit;
const Value = @import("Value.zig");
const json = @import("json.zig");
const fill = @import("fill.zig");
const platform = @import("native.zig").platform;

const source =
    \\namespace J;
    \\enum Arch: u8 { x64, x86 }
    \\struct Dep { id: string, min: ?string }
    \\union Code: Arch { x64: string, x86 }
    \\bitfield Flags: u8 { on: bool, level: u8: 4 }
    \\struct Base { format: u32 }
    \\struct Manifest: Base {
    \\    id: string,
    \\    title: ?cstring,
    \\    arch: Arch = x86,
    \\    unloads: bool = true,
    \\    depends: []Dep = {},
    \\    code: Code,
    \\    flags: Flags,
    \\    scale: f32 = 1.1,
    \\    point: ?*Dep,
    \\}
    \\struct Wide { big: u64, low: i64, small: u64, data: []u8, blob: Blob }
;

const Str = extern struct { ptr: ?[*]const u8, len: usize };
const Dep = extern struct { id: Str, min: Str };
const Code = extern struct { tag: u8, payload: extern union { x64: Str } };
const Manifest = extern struct {
    format: u32,
    id: Str,
    title: ?[*:0]const u8,
    arch: u8,
    unloads: bool,
    depends: extern struct { ptr: ?[*]const Dep, len: usize },
    code: Code,
    flags: u8,
    scale: f32,
    point: ?*const Dep,
};

fn str(s: Str) []const u8 {
    return s.ptr.?[0..s.len];
}

fn check(a: std.mem.Allocator) !Unit {
    var diagnostics: std.ArrayList(skry.CheckDiagnostic) = .empty;
    return skry.check(a, &.{.{ .path = "j.skry", .source = source }}, .{}, &diagnostics) catch |err| {
        for (diagnostics.items) |d| std.debug.print("{d}: {s}\n", .{ d.at, d.message });
        return err;
    };
}

fn typeNamed(u: *const Unit, name: []const u8) Unit.TypeId {
    return u.decl(u.find(name).?).type.?;
}

test "JSON reads into a struct, defaults and optionals filling what it leaves out, and writes back" {
    if (platform == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try check(a);
    const variant = u.variant(platform.?, &.{}).?;
    const text =
        \\{ "format": 1, "id": "example", "title": "Example",
        \\  "depends": [{ "id": "base", "min": "1.0" }, { "id": "other" }],
        \\  "code": { "x64": "example.dll" }, "flags": { "on": true, "level": 9 },
        \\  "point": { "id": "pointed" } }
    ;
    const x = try json.read(a, &u, variant, typeNamed(&u, "J.Manifest"), text, null);
    const m: *const Manifest = @ptrCast(@alignCast(x.ptr));
    try testing.expectEqual(1, m.format);
    try testing.expectEqualStrings("example", str(m.id));
    try testing.expectEqualStrings("Example", std.mem.span(m.title.?));
    try testing.expectEqual(1, m.arch);
    try testing.expect(m.unloads);
    try testing.expectEqual(2, m.depends.len);
    try testing.expectEqualStrings("base", str(m.depends.ptr.?[0].id));
    try testing.expectEqualStrings("1.0", str(m.depends.ptr.?[0].min));
    try testing.expectEqual(null, m.depends.ptr.?[1].min.ptr);
    try testing.expectEqual(0, m.code.tag);
    try testing.expectEqualStrings("example.dll", str(m.code.payload.x64));
    try testing.expectEqual(1 | (9 << 1), m.flags);
    try testing.expectEqual(1.1, m.scale);
    try testing.expectEqualStrings("pointed", str(m.point.?.id));

    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, x, .{});
    try testing.expectEqualStrings(
        \\{"format":1,"id":"example","title":"Example","arch":"x86","unloads":true,"depends":[{"id":"base","min":"1.0"},{"id":"other"}],"code":{"x64":"example.dll"},"flags":{"on":true,"level":9},"scale":1.1,"point":{"id":"pointed"}}
    , out.written());

    // What it wrote reads back the same
    const y = try json.read(a, &u, variant, typeNamed(&u, "J.Manifest"), out.written(), null);
    var again: std.Io.Writer.Allocating = .init(a);
    try json.write(&again.writer, y, .{});
    try testing.expectEqualStrings(out.written(), again.written());
}

test "a union member holding nothing is its name" {
    if (platform == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try check(a);
    const variant = u.variant(platform.?, &.{}).?;
    const x = try json.read(a, &u, variant, typeNamed(&u, "J.Code"), "\"x86\"", null);
    try testing.expectEqual(1, @as(*const Code, @ptrCast(@alignCast(x.ptr))).tag);
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, x, .{});
    try testing.expectEqualStrings("\"x86\"", out.written());
}

test "integers past 2^53 are strings, and bytes base64" {
    if (platform == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try check(a);
    const variant = u.variant(platform.?, &.{}).?;
    const text = "{\"big\":\"18446744073709551615\",\"low\":\"-9007199254740992\",\"small\":9007199254740991,\"data\":\"aGVsbG8=\",\"blob\":\"AAEC\"}";
    const x = try json.read(a, &u, variant, typeNamed(&u, "J.Wide"), text, null);
    try testing.expectEqual(std.math.maxInt(u64), try (try x.get("big")).int());
    try testing.expectEqual(-(1 << 53), try (try x.get("low")).int());
    try testing.expectEqual(3, try (try (try x.get("blob")).get("bytes")).len());
    var out: std.Io.Writer.Allocating = .init(a);
    try json.write(&out.writer, x, .{});
    try testing.expectEqualStrings(text, out.written());
    // Numbers are still fine where it'd write a string
    const y = try json.read(a, &u, variant, typeNamed(&u, "J.Wide"), "{\"big\":1,\"low\":2,\"small\":\"3\",\"data\":\"\",\"blob\":\"\"}", null);
    try testing.expectEqual(3, try (try y.get("small")).int());
    try testing.expectEqual(0, try (try y.get("data")).len());
}

test "reading says where it failed" {
    if (platform == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try check(a);
    const variant = u.variant(platform.?, &.{}).?;
    const t = typeNamed(&u, "J.Manifest");
    const cases = [_]struct { text: []const u8, err: json.Error, path: []const u8 }{
        .{ .text = "{\"format\": 1, \"code\": \"x86\", \"flags\": {}}", .err = error.Required, .path = ".id" },
        .{ .text = "{\"format\": 1, \"id\": \"a\", \"code\": \"x86\", \"flags\": {}, \"depends\": [{\"id\": 2}]}", .err = error.WrongKind, .path = ".depends[0].id" },
        .{ .text = "{\"format\": 1, \"id\": \"a\", \"code\": \"x86\", \"flags\": {}, \"extra\": 1}", .err = error.Missing, .path = ".extra" },
        .{ .text = "{\"format\": -1, \"id\": \"a\", \"code\": \"x86\", \"flags\": {}}", .err = error.OutOfRange, .path = ".format" },
        .{ .text = "{\"format\": 1, \"id\": \"a\", \"code\": \"arm\", \"flags\": {}}", .err = error.Missing, .path = ".code.arm" },
        .{ .text = "{\"format\": 1, \"id\": \"a\", \"arch\": \"arm\", \"code\": \"x86\", \"flags\": {}}", .err = error.Missing, .path = ".arch" },
    };
    for (cases) |c| {
        var problem: json.Problem = .{};
        try testing.expectError(c.err, json.read(a, &u, variant, t, c.text, &problem));
        try testing.expectEqualStrings(c.path, problem.path);
    }
    // Unknown fields are ignored if asked, at any depth, and what's wrong still fails
    const newer = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"format\": 1, \"id\": \"a\", \"code\": \"x86\", \"flags\": {}, \"extra\": 1, \"depends\": [{\"id\": \"b\", \"more\": {}}]}", .{});
    const known = try fill.make(a, &u, variant, t);
    try json.readKnown(a, known, newer, null);
    try testing.expectEqualStrings("b", (try (try (try (try known.get("depends")).element(0)).get("id")).text()).?);
    const wrong = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"format\": 1, \"id\": 2, \"code\": \"x86\", \"flags\": {}, \"extra\": 1}", .{});
    try testing.expectError(error.WrongKind, json.readKnown(a, try fill.make(a, &u, variant, t), wrong, null));

    var problem: json.Problem = .{};
    try testing.expectError(error.Syntax, json.read(a, &u, variant, t, "{\n\"id\": }", &problem));
    try testing.expectEqual(2, problem.line);
}

test "a constant's struct has the defaults of what it leaves out, inside others too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics: std.ArrayList(skry.CheckDiagnostic) = .empty;
    const unit = try skry.check(a, &.{.{ .path = "c.skry", .source =
        \\namespace C;
        \\struct Code { on: bool = true, n: i32 = 3, plain: i32 }
        \\struct Plugin { code: ?Code, scale: f32 = 1.5 }
        \\const some: Plugin = { code: { n: 4 } };
    }}, .{}, &diagnostics);
    const variant = unit.variant(platform.?, &.{}).?;
    const c = unit.decl(unit.find("C.some").?).kind.constant;
    const x = try fill.make(a, &unit, variant, c.type);
    try fill.fill(a, x, c.value);
    try testing.expectEqual(1.5, try (try x.get("scale")).float());
    const code = (try (try x.get("code")).some()).?;
    try testing.expect(try (try code.get("on")).boolean());
    try testing.expectEqual(4, try (try code.get("n")).int());
    try testing.expectEqual(0, try (try code.get("plain")).int());
}

/// Writes a `Dep`'s id as `its <id>`, and has no `gone`.
const Its = struct {
    read_count: usize = 0,

    fn hook(x: *Its) json.Hook {
        return .{ .context = x, .write = write, .read = read, .after = after };
    }

    fn isDep(x: Value) bool {
        return x.kind() == .@"struct" and std.mem.eql(u8, x.unit.decl(x.decl().?).name, "J.Dep");
    }

    fn write(_: *anyopaque, s: *std.json.Stringify, x: Value) json.WriteError!?Value {
        if (!isDep(x)) return x;
        try s.print("\"its {s}\"", .{(try (try x.get("id")).text()).?});
        return null;
    }

    fn read(_: *anyopaque, a: std.mem.Allocator, x: Value, j: std.json.Value) json.HookError!bool {
        if (!isDep(x) or j != .string) return false;
        if (std.mem.eql(u8, j.string, "its gone")) return error.Gone;
        try fill.text(a, try x.get("id"), j.string["its ".len..]);
        return true;
    }

    fn after(context: *anyopaque, _: Value) json.HookError!void {
        @as(*Its, @ptrCast(@alignCast(context))).read_count += 1;
    }
};

test "a hook reads and writes values its own way, and what's gone is left out of its list" {
    if (platform == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = try check(a);
    const variant = u.variant(platform.?, &.{}).?;
    const t = typeNamed(&u, "J.Manifest");
    var its: Its = .{};
    const hook = its.hook();
    const tree = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"format\": 1, \"id\": \"a\", \"code\": \"x86\", \"flags\": {}, \"depends\": [\"its b\", \"its gone\", \"its c\"]}", .{});
    const x = try fill.make(a, &u, variant, t);
    try json.readHooked(a, x, tree, &hook, null);
    try testing.expectEqual(1, its.read_count);
    var out: std.Io.Writer.Allocating = .init(a);
    var s: std.json.Stringify = .{ .writer = &out.writer };
    try json.writeHooked(&s, try x.get("depends"), &hook);
    try testing.expectEqualStrings("[\"its b\",\"its c\"]", out.written());
    // Nothing around it can be left out
    try testing.expectError(error.Gone, json.readHooked(a, try fill.make(a, &u, variant, typeNamed(&u, "J.Dep")), .{ .string = "its gone" }, &hook, null));
}
