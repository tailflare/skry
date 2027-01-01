//! The checker's tests.

const std = @import("std");
const testing = std.testing;

const Unit = @import("../Unit.zig");
const check = @import("check.zig");

const Checked = struct {
    arena: std.heap.ArenaAllocator,
    unit: Unit,

    fn deinit(c: *Checked) void {
        c.arena.deinit();
    }

    fn decl(c: *const Checked, name: []const u8) *const Unit.Decl {
        return c.unit.decl(c.unit.find(name) orelse std.debug.panic("no {s}", .{name}));
    }

    fn typeOf(c: *const Checked, id: Unit.TypeId) Unit.Type {
        return c.unit.typeOf(id);
    }
};

fn ok(source: []const u8) !Checked {
    return okWith(source, .{});
}

fn okWith(source: []const u8, options: check.Options) !Checked {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    const unit = check.check(arena.allocator(), &.{.{ .path = "test.skry", .source = source }}, options, &diagnostics) catch |err| {
        for (diagnostics.items) |d| std.debug.print("{d}: {s}\n", .{ d.at, d.message });
        return err;
    };
    return .{ .arena = arena, .unit = unit };
}

/// Expects a problem containing `want`.
fn fails(source: []const u8, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    _ = check.check(arena.allocator(), &.{.{ .path = "test.skry", .source = source }}, .{}, &diagnostics) catch {
        for (diagnostics.items) |d| if (std.mem.indexOf(u8, d.message, want) != null) return;
        for (diagnostics.items) |d| std.debug.print("got: {s}\n", .{d.message});
        return error.TestUnexpectedResult;
    };
    return error.TestExpectedError;
}

test "a type that isn't there is all that's said of what has it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    try testing.expectError(error.CheckFailed, check.check(arena.allocator(), &.{.{ .path = "test.skry", .source = "const a: Gone = { x: 1 };" }}, .{}, &diagnostics));
    try testing.expectEqual(1, diagnostics.items.len);
    try testing.expectEqualStrings("nothing's named Gone", diagnostics.items[0].message);
    try fails("const a: void = 1;", "has no constants");
}

test "names: a file's namespace, nested ones, and use" {
    var c = try ok(
        \\namespace Example.Shapes;
        \\struct Vec2 { x: f32, y: f32 }
        \\namespace Inner { struct Box { min: Vec2, max: Vec2 } }
        \\struct Holder { box: Inner.Box, again: Example.Shapes.Vec2 }
    );
    defer c.deinit();
    const box = c.decl("Example.Shapes.Inner.Box").kind.@"struct";
    try testing.expectEqual(c.unit.find("Example.Shapes.Vec2").?, c.typeOf(box.fields[0].type.?).decl);
    try testing.expectEqual(c.unit.find("Example.Shapes.Inner.Box").?, c.typeOf(c.decl("Example.Shapes.Holder").kind.@"struct".fields[0].type.?).decl);

    var used = try ok(
        \\namespace Other { struct Point { x: i32 } }
        \\namespace Mine;
        \\use Other;
        \\struct Line { a: Point }
    );
    defer used.deinit();
    try testing.expectEqual(used.unit.find("Other.Point").?, used.typeOf(used.decl("Mine.Line").kind.@"struct".fields[0].type.?).decl);
}

test "names that clash or don't exist" {
    try fails("struct A { x: u8 }\nstruct A { y: u8 }", "A is declared twice");
    try fails("struct A { x: Missing }", "nothing's named Missing");
    try fails("namespace P { struct X {} } namespace Q { struct X {} } namespace R; use P; use Q; struct Y { x: X }", "X is in more than one namespace you use");
    try fails("const n: u32 = 1;\nstruct A { x: n }", "n isn't a type");
}

/// Checks `files`, each `.{ path, source }`, as one unit.
fn okFiles(files: []const [2][]const u8) !Checked {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    const inputs = try arena.allocator().alloc(check.Input, files.len);
    for (files, inputs) |f, *in| in.* = .{ .path = f[0], .source = f[1] };
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    const unit = check.check(arena.allocator(), inputs, .{}, &diagnostics) catch |err| {
        for (diagnostics.items) |d| std.debug.print("{d}: {s}\n", .{ d.at, d.message });
        return err;
    };
    return .{ .arena = arena, .unit = unit };
}

test "an extern declaration is filled by one of its name, in either order, keeping its doc and attributes" {
    const imported = "namespace Example;\nenum Format: u32 { rgba8 = 28, a8 = 65 }\nstruct Vec2 { x: f32, y: f32 }\n";
    const declared = "namespace Example;\nattribute Note {}\n/// A pixel's format.\n[Note] extern enum Format;\nextern struct Vec2;\nstruct Line { a: Vec2, format: Format }\n";
    for ([_][2][2][]const u8{ .{ .{ "a.skry", declared }, .{ "b.skry", imported } }, .{ .{ "b.skry", imported }, .{ "a.skry", declared } } }) |files| {
        var c = try okFiles(&files);
        defer c.deinit();
        const format = c.decl("Example.Format");
        try testing.expectEqualStrings("A pixel's format.", format.doc.?);
        try testing.expectEqual(1, format.attributes.len);
        try testing.expectEqual(65, format.kind.@"enum".members[1].value);
        try testing.expectEqual(2, c.decl("Example.Vec2").kind.@"struct".fields.len);
    }
    try fails("extern struct Vec2;\nstruct Line { a: Vec2 }", "Vec2 is extern, and no declaration of its name fills it");
    try fails("extern enum E;\nextern enum E;", "E is declared twice");
    try fails("extern fn f();", "extern goes before struct, union or enum, not 'fn'");
    try fails("enum E;", "expected '{'");
}

test "an extend adds to a struct in another file, seeing what's around itself" {
    const declared =
        \\namespace Example.Render;
        \\struct Thread { wrong: u8 }
        \\/// Draws.
        \\[Size(0x20)] struct Manager { [Offset(0x8)] views: u32, struct_: u32, [Export("a.dll")] fn draw() void; }
    ;
    const more =
        \\namespace Example;
        \\struct Thread { right: u32 }
        \\extend struct Render.Manager {
        \\    /// Which frame it is.
        \\    [Offset(0x18)] frame: u32,
        \\    [Offset(0)] thread: *Thread,
        \\    [Offset(0x10)] flags: bitfield: u8 { [Bit(1)] isOn: bool },
        \\    [Offset(0x1C)] rest: [most]u8,
        \\    const most: u32 = 4;
        \\    [Export("a.dll")] fn update(seconds: f32) void;
        \\    [Export("a.dll")] static fn count() u32;
        \\}
    ;
    const fixed = try std.mem.replaceOwned(u8, testing.allocator, more, "= 4;", "= 4,");
    defer testing.allocator.free(fixed);
    for ([_][2][2][]const u8{ .{ .{ "a.skry", declared }, .{ "b.skry", fixed } }, .{ .{ "b.skry", fixed }, .{ "a.skry", declared } } }) |files| {
        var c = try okFiles(&files);
        defer c.deinit();
        const manager = c.decl("Example.Render.Manager");
        try testing.expectEqualStrings("Draws.", manager.doc.?);
        const fields = manager.kind.@"struct".fields;
        try testing.expectEqual(6, fields.len);
        try testing.expectEqualStrings("Which frame it is.", fields[2].doc.?);
        try testing.expectEqualStrings("b.skry", c.unit.files[fields[2].source.file].path);
        try testing.expectEqual(c.unit.find("Example.Thread").?, c.typeOf(c.typeOf(fields[3].type.?).pointer.child).decl);
        try testing.expectEqual(4, c.typeOf(fields[5].type.?).array.len);
        const placed = manager.layout[0].?;
        try testing.expectEqual(0x20, placed.size);
        for (placed.fields, [_]u64{ 0, 8, 0xC, 0x10, 0x18, 0x1C }) |f, offset| try testing.expectEqual(offset, f.offset);
        const update = c.decl("Example.Render.Manager.update");
        try testing.expectEqual(c.unit.find("Example.Render.Manager").?, update.owner.?);
        try testing.expectEqualStrings("this", update.kind.function.signature.params[0].name);
        const count = c.decl("Example.Render.Manager.count");
        try testing.expectEqual(update.owner.?, count.owner.?);
        try testing.expectEqual(0, count.kind.function.signature.params.len);
        try testing.expect(c.unit.find("Example.Render.Manager.flags") != null);
    }
}

test "an extended struct is the same as one with it all written in it" {
    var whole = try ok("[Size(16)] struct S { a: u32, [Offset(8)] b: u64, [Export(\"a.dll\")] fn f(x: u32) void; }");
    defer whole.deinit();
    var parts = try ok("extend struct S { [Offset(8)] b: u64 }\nextend struct S { [Export(\"a.dll\")] fn f(x: u32) void; }\n[Size(16)] struct S { a: u32 }");
    defer parts.deinit();
    for ([_][]const u8{ "S", "S.f" }) |name| try testing.expectEqual(whole.decl(name).hash, parts.decl(name).hash);
}

test "an extend on some targets, and of an internal or private struct" {
    var c = try ok(
        \\targets Game { V1, V2, V3 }
        \\namespace N;
        \\[Size(16)] internal struct S { a: u32 }
        \\[Size(8)] private struct P { a: u32 }
        \\extend struct P { [Offset(4)] b: u32, [Export("a.dll")] fn f() void; }
        \\[Only(V2..)] namespace Later { extend struct S { [Offset(8)] b: u32, [Export("a.dll")] fn f() void; } }
        \\extend struct S { [Offset(V1: 8)] b: u64 }
    );
    defer c.deinit();
    const s = c.decl("N.S");
    try testing.expectEqual(3, s.kind.@"struct".fields.len);
    for (c.unit.variants, s.layout, 0..) |_, layout, v| {
        const first = c.unit.targets[0].tags.len > 0 and !c.decl("N.S.f").only.contains(v);
        try testing.expectEqual(2, layout.?.fields.len);
        try testing.expectEqual(if (first) @as(u64, 8) else 4, layout.?.fields[1].size);
    }
    try testing.expectEqual(.internal, c.decl("N.S.f").visibility);
    try testing.expectEqual(.private, c.decl("N.P.f").visibility);
}

test "an extend can't clash, move anything or reach another library" {
    const s = "[Size(16)] struct S { a: u32, const top: u32 = 1, [Export(\"a.dll\")] fn f() void; }\n";
    try fails(s ++ "extend struct S { b: u32 }", "b needs an Offset, as S is laid out already");
    try fails(s ++ "extend struct S { [Offset(2)] b: u32 }", "b at 0x2 overlaps a at 0x0");
    try fails(s ++ "extend struct S { [Offset(4)] b: u32 }\nextend struct S { [Offset(4)] c: u32 }", "c at 0x4 overlaps b at 0x4");
    try fails(s ++ "extend struct S { [Offset(14)] b: u32 }", "b ends at 0x12, but S is 0x10 long");
    try fails(s ++ "extend struct S { [Offset(8)] a: u32 }", "S has a a already");
    try fails(s ++ "extend struct S { [Offset(8)] f: u32 }", "S has a f already");
    try fails(s ++ "extend struct S { [Offset(8)] top: u32 }", "S has a top already");
    try fails(s ++ "extend struct S { [Export(\"a.dll\")] fn a() void; }", "S has a a already");
    try fails(s ++ "extend struct S { [Export(\"a.dll\")] fn f() void; }", "S.f is declared twice");
    try fails("struct S { a: u32, [Offset(16)] b: u32 }\nextend struct S { [Offset(8)] c: *u32 }\ntargets T { V: x64 }", "makes it 0x18 long");
    try fails("struct B { a: u32, [Offset(12)] b: u32 }\n[Size(32)] struct S: B {}\nextend struct S { [Offset(4)] c: u32 }", "c at 0x4 is in S's base, which is 0x10 long");
    try fails("extend struct Gone { [Offset(0)] a: u32 }", "nothing's named Gone");
    try fails("union U { a: u32 }\nextend struct U { [Offset(0)] b: u32 }", "U isn't a struct");
    try fails("struct G<T> { a: T }\nextend struct G { [Offset(0)] b: u32 }", "G is generic");
    try fails("extend struct Skry.Done { [Offset(0)] b: u32 }", "another library's");
}

test "an extend adds attributes and a doc to a field by its name" {
    const marked = "[On(field)] attribute Mark { n: u32 }\n[On(field)] attribute Other {}\n";
    var whole = try ok(marked ++ "struct S {\n/// Its first.\n[Other, Mark(3)] a: u32, b: u32 }");
    defer whole.deinit();
    var parts = try ok(marked ++ "struct S { [Other] a: u32, b: u32 }\nextend struct S {\n/// Its first.\n[Mark(3)] a }");
    defer parts.deinit();
    const field = parts.decl("S").kind.@"struct".fields[0];
    try testing.expectEqual(2, field.attributes.len);
    try testing.expectEqualStrings("Its first.", field.doc.?);
    try testing.expectEqual(whole.decl("S").hash, parts.decl("S").hash);
    try testing.expectEqual(whole.decl("S").kind.@"struct".fields.len, parts.decl("S").kind.@"struct".fields.len);

    const s = marked ++ "struct S { [Mark(1)] a: u32, b: u32 }\n";
    try fails(s ++ "extend struct S { [Mark(2)] a }", "a has a Mark already");
    try fails(s ++ "extend struct S { [Offset(8)] b }", "Offset can't be added to b, only a tool's own attributes");
    try fails(s ++ "extend struct S { [Mark(2)] c }", "S has no c, so it needs a type and an Offset");
    try fails(s ++ "extend struct S { b }", "S has a b already, so this adds nothing");
    try fails(marked ++ "targets T { V1, V2 }\nstruct S { b: u32 }\nextend struct S { [Only(V1), Mark(2)] b }", "Only can't be added to b");
}

test "an extend adds a tool's attributes to its struct" {
    const marked = "[On(struct)] attribute Mark { n: u32 }\n[On(struct)] attribute Other {}\n[On(field)] attribute Else {}\n";
    var parts = try ok(marked ++ "[Mark(3)] extend struct S {}\n[Other] struct S { a: u32 }");
    defer parts.deinit();
    try testing.expectEqual(2, parts.decl("S").attributes.len);

    const s = marked ++ "targets T { V1, V2 }\n[Mark(1)] struct S { a: u32 }\n";
    try fails(s ++ "[Mark(2)] extend struct S {}", "S has a Mark already");
    try fails(s ++ "[Other] extend struct S {}\n[Other] extend struct S {}", "S has a Other already");
    try fails(s ++ "[Size(8)] extend struct S {}", "Size can't be added to S, only a tool's own attributes");
    try fails(s ++ "[Else] extend struct S {}", "Else doesn't go on a struct");
    try fails(s ++ "[Only(V1), Other] extend struct S {}", "Only can't be added to S");
    try fails(s ++ "[Only(V1)] namespace Some { [Other] extend struct S {} }", "attributes on only some of its targets");
}

test "an extend in a private file is shared, unless its struct is private to it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shared: check.Input = .{ .path = "a.skry", .source = "[Size(8)] struct S { a: u32 }" };
    const mine: check.Input = .{ .path = "b.wrs", .private = true, .outside = true, .source = "[Size(8)] struct P { a: u32 }\nextend struct P { [Offset(4)] b: u32 }\nextend struct S { [Offset(4)] b: u32 }" };
    try testing.expect(try check.hasShared(a, mine));
    const unit = (try several(a, &.{ shared, mine })).unit;
    try testing.expectEqual(2, unit.decl(unit.find("S").?).kind.@"struct".fields.len);
    try testing.expectEqual(null, unit.find("P"));
}

test "types are interned, and pointers keep what they are" {
    var c = try ok("struct P { a: *const u8, b: *const u8, c: [*]u8, d: ?*volatile u8, e: ?*fn(x: i32, ...) void }");
    defer c.deinit();
    const f = c.decl("P").kind.@"struct".fields;
    try testing.expectEqual(f[0].type.?, f[1].type.?);
    try testing.expect(c.typeOf(f[0].type.?).pointer.constant);
    try testing.expect(c.typeOf(f[2].type.?).pointer.many);
    try testing.expect(c.typeOf(c.typeOf(f[3].type.?).optional).pointer.@"volatile");
    const fp = c.typeOf(c.typeOf(f[4].type.?).optional).pointer;
    try testing.expect(c.typeOf(fp.child).function.variadic);
    try fails("struct P { a: ??*u8 }", "it's already optional");
    try fails("struct P { a: [*]fn() void }", "write a function pointer as `*fn`, without `[*]`, `const` or `volatile`");
}

test "an inline type is a declaration named for its field" {
    var c = try ok("struct Event { kind: u32, data: union { key: u32, pos: struct { x: f32, y: f32 } } }");
    defer c.deinit();
    const data = c.decl("Event.data");
    try testing.expect(data.kind == .@"union");
    try testing.expect(c.decl("Event.data.pos").kind == .@"struct");
    try testing.expectEqual(c.unit.find("Event.data").?, c.typeOf(c.decl("Event").kind.@"struct".fields[1].type.?).decl);

    var e = try ok("struct Event { kind: enum: u8 { key = 3, mouse } }");
    defer e.deinit();
    try testing.expectEqual(4, e.decl("Event.kind").kind.@"enum".members[1].value);
    try fails("type Kinds = [2]enum { a };", "can only go in a field");
}

test "enums count on from the last value, and must fit" {
    var c = try ok("enum Job: u8 { warrior = 1, mage, thief = 10, bard }\nenum Plain { a, b }");
    defer c.deinit();
    const job = c.decl("Job").kind.@"enum";
    try testing.expectEqual(2, job.members[1].value);
    try testing.expectEqual(11, job.members[3].value);
    try testing.expectEqual(Unit.Type{ .int = .{ .signed = true, .bits = 32 } }, c.typeOf(c.decl("Plain").kind.@"enum".backing));
    try fails("enum E: u8 { a = 256 }", "doesn't fit u8");
    try fails("enum E: f32 { a }", "whole number type");
}

test "constants, from numbers, text, members, structs and other constants" {
    var c = try ok(
        \\const count: u32 = 4 * 2 + 1;
        \\const again: u32 = count;
        \\const name: cstring = "a\tb";
        \\enum Mode { off, on }
        \\const mode: Mode = on;
        \\struct Vec2 { x: f32, y: f32 }
        \\const origin: Vec2 = { x: 1, y: -2.5 };
        \\struct Grid { cells: [count]u8 }
        \\const nothing: ?*u8 = null;
    );
    defer c.deinit();
    try testing.expectEqual(9, c.decl("count").kind.constant.value.int);
    try testing.expectEqual(9, c.decl("again").kind.constant.value.int);
    try testing.expectEqualStrings("a\tb", c.decl("name").kind.constant.value.string);
    try testing.expectEqual(1, c.decl("mode").kind.constant.value.member);
    try testing.expectEqual(-2.5, c.decl("origin").kind.constant.value.fields[1].value.float);
    try testing.expectEqual(9, c.typeOf(c.decl("Grid").kind.@"struct".fields[0].type.?).array.len);
    try testing.expect(c.decl("nothing").kind.constant.value == .null);
    try fails("const a: u32 = b;\nconst b: u32 = a;", "depends on itself");
    try fails("const a: u32 = 1 / 0;", "divides by zero");
    try fails("struct V { x: f32 }\nconst v: V = { y: 1 };", "no field y");
}

test "a union's constant is a member by name, or one holding a value in braces" {
    var c = try ok(
        \\enum Kind { unity, custom }
        \\union Engine: Kind { unity, custom: string }
        \\const fdk: Engine = { custom: "FDK" };
        \\const plain: Engine = unity;
        \\struct Game { engine: Engine = unity }
        \\[On(struct)]
        \\attribute Uses { engine: Engine }
        \\[Uses({ custom: "FDK" })]
        \\struct Made {}
    );
    defer c.deinit();
    const fdk = c.decl("fdk").kind.constant.value.case;
    try testing.expectEqual(1, fdk.field);
    try testing.expectEqualStrings("FDK", fdk.value.?.string);
    try testing.expectEqual(Unit.Value{ .case = .{ .field = 0 } }, c.decl("plain").kind.constant.value);
    try testing.expectEqual(Unit.Value{ .case = .{ .field = 0 } }, c.decl("Game").kind.@"struct".fields[0].default.?);
    try testing.expectEqualStrings("FDK", c.unit.attribute(c.decl("Made").attributes, "Uses").?.args[0].value.case.value.?.string);
    const engine = "enum Kind { unity, custom }\nunion Engine: Kind { unity, custom: string }\n";
    try fails(engine ++ "const a: Engine = { custom: \"a\", unity: {} };", "a union holds one member");
    try fails(engine ++ "const a: Engine = godot;", "godot isn't one of Engine's");
    try fails(engine ++ "const a: Engine = custom;", "custom holds a value, so it's in braces");
    try fails(engine ++ "const a: Engine = { unity: 1 };", "unity holds nothing, so it's named alone");
    try fails("union Raw { a: u32, b: f32 }\nattribute A { raw: Raw }", "an attribute's field has to be");
}

test "a thin type is over a number or a struct" {
    var c = try ok("type Window: isize;\nstruct Vec2 { x: f32, y: f32 }\ntype Point: Vec2;\nconst none: Window = 0;\nconst corner: Point = { x: 1, y: 1 };");
    defer c.deinit();
    try testing.expect(c.decl("Point").kind == .thin);
    try testing.expectEqual(1.0, c.decl("corner").kind.constant.value.fields[0].value.float);
    try fails("type Bad: *u8;", "a thin type has to be a number or a struct");
}

test "a struct's or opaque's functions take it as this, unless static" {
    var c = try ok(
        \\opaque Object { [Export("e.dll")] fn name() u32; [Export("e.dll")] static fn count() u32; }
        \\opaque Component: Object { [Export("e.dll")] fn owner() *Object; }
        \\opaque Transform: Component { [Export("e.dll")] fn name() u32; [Export("e.dll")] static instance: u32; }
        \\struct Box { x: u32, [Export("e.dll")] fn grow(by: u32) void; }
        \\struct Big: Box { y: u32 }
    );
    defer c.deinit();
    const grow = c.decl("Box.grow").kind.function.signature;
    try testing.expectEqual(2, grow.params.len);
    try testing.expectEqualStrings("this", grow.params[0].name);
    try testing.expectEqual(0, c.decl("Object.count").kind.function.signature.params.len);
    try testing.expect(c.decl("Transform.instance").kind == .static);
    // A base's is found from what comes from it, unless it has its own
    const transform = c.unit.find("Transform").?;
    try testing.expectEqual(c.unit.find("Component.owner"), c.unit.memberOf(transform, "owner"));
    try testing.expectEqual(c.unit.find("Transform.name"), c.unit.memberOf(transform, "name"));
    try testing.expectEqual(c.unit.find("Box.grow"), c.unit.memberOf(c.unit.find("Big").?, "grow"));
    try testing.expectEqual(null, c.unit.memberOf(transform, "count"));
    for ([_][2][]const u8{ .{ "Object.count", "Object" }, .{ "Transform.instance", "Transform" }, .{ "Component.owner", "Component" } }) |x| try testing.expectEqual(c.unit.find(x[1]).?, c.decl(x[0]).owner.?);
    try testing.expect(c.decl("Transform").kind.@"opaque".base != null);

    try fails("struct S { x: u32 }\nopaque A: S {}", "an opaque's base has to be an opaque");
    try fails("union U { a: u32, [Export(\"e.dll\")] fn f() void; }", "only a struct or opaque can have functions");
    try fails("struct W<T> { x: T, [Export(\"e.dll\")] fn f() void; }", "a generic struct can't have functions");
    try fails("opaque A { [Export(\"e.dll\")] fn f(this: u32) void; }", "can't have that name");
}

test "a function that says nothing of where it is, given by the code" {
    var c = try ok("namespace A.B;\nfn turn(by: f32) f32;\nfn made() f32 js { 1 }\nopaque T { fn size() f32; }");
    defer c.deinit();
    try testing.expectEqualStrings("A_B_turn", c.decl("A.B.turn").kind.function.found.given);
    try testing.expectEqualStrings("A_B_T_size", c.decl("A.B.T.size").kind.function.found.given);
    try testing.expectEqual(1, c.decl("A.B.T.size").kind.function.signature.params.len);
    try testing.expect(c.decl("A.B.made").kind.function.found == .made);
    try fails("fn f(n: u32, ...) void;", "can't be variadic");
}

test "an opaque's located fields, as functions and where they are" {
    const find = "[Locates, On(field, struct)] attribute Find { by: string }\n[On(field)] attribute Note { text: string }\n";
    var c = try ok(find ++
        \\opaque Base { [Find("base"), Note("hi")] on: bool }
        \\opaque Canvas: Base { [Find("scale")] scale: f32, [Find("in")] in: Base }
    );
    defer c.deinit();
    const get = c.decl("Canvas.scale").kind.function;
    const set = c.decl("Canvas.scale_set").kind.function;
    try testing.expectEqual(1, get.signature.params.len);
    try testing.expectEqual(2, set.signature.params.len);
    try testing.expect(get.found.field.does == .gets and set.found.field.does == .sets);
    const place = c.unit.decl(get.found.field.place);
    try testing.expectEqualStrings("Canvas.scale_place", place.name);
    try testing.expectEqualStrings("Skry.FieldPlace", c.unit.decl(c.typeOf(place.kind.static.type).decl).name);
    // One in it is only pointed at
    const in = c.decl("Canvas.in").kind.function;
    try testing.expect(in.found.field.does == .points and c.typeOf(in.signature.ret) == .pointer);
    try testing.expectEqual(null, c.unit.find("Canvas.in_set"));
    try testing.expect(c.unit.attribute(c.decl("Base.on").attributes, "Note") != null);
    try testing.expectEqual(1, c.decl("Base.on_place").attributes.len);

    try fails("opaque A { x: u32 }", "an opaque's field has to be found");
    try fails(find ++ "struct A { [Find(\"x\")] x: u32 }", "only an opaque's field can be found");
    try fails(find ++ "opaque A { [Find(\"x\")] x: u32 = 2 }", "can't have a default");
    try fails(find ++ "opaque A { [Find(\"x\")] x: [4]u32 }", "can't be an array");
    try fails(find ++ "opaque A { [Find(\"x\")] x: ?string }", "can't be a string");
    try fails(find ++ "opaque A { [Find(\"x\")] x: u32, [Find(\"y\")] x: u32 }", "declared twice");
}

test "a field's default, of its type" {
    var c = try ok("enum Kind: u32 { a = 1, b = 2 }\nstruct S { kind: Kind = b, n: u32 = 7, x: u32 }");
    defer c.deinit();
    const fields = c.decl("S").kind.@"struct".fields;
    try testing.expectEqual(Unit.Value{ .member = 1 }, fields[0].default.?);
    try testing.expectEqual(Unit.Value{ .int = 7 }, fields[1].default.?);
    try testing.expectEqual(null, fields[2].default);
}

test "a trait whose methods name it, and one extending it" {
    var c = try ok("trait Stream { fn clone(into: *?Stream) void; fn big() ?Big; }\ntrait Big: Stream { fn more() ?Big; }");
    defer c.deinit();
    try testing.expectEqual(1, c.decl("Big").kind.trait.bases.len);
}

test "functions, statics and traits" {
    var c = try ok(
        \\[Export("libc.so.6")] fn printf(format: cstring, ...) i32;
        \\[Export("example.dll")] static count: u32;
        \\trait Shape { fn area() f32; fn scale(by: f32) void; }
        \\trait Solid: Shape { fn volume() f32; }
    );
    defer c.deinit();
    const printf = c.decl("printf").kind.function.signature;
    try testing.expect(printf.variadic and printf.params.len == 1);
    try testing.expect(c.decl("count").kind == .static);
    try testing.expectEqual(2, c.decl("Shape").kind.trait.functions.len);
    try testing.expectEqual(c.unit.find("Shape").?, c.typeOf(c.decl("Solid").kind.trait.bases[0]).decl);
    try fails("struct S { x: u8 }\ntrait T: S { fn f() void; }", "a trait can only extend traits");
}

test "attributes: Skry's own and a tool's, lowered to values of their fields" {
    var c = try ok(
        \\enum Level { low, high }
        \\[On(struct, field)]
        \\attribute Range { min: f64, max: f64, level: Level }
        \\[Size(16), Pack(8, x86: 4), Range(0, max: 1.5, level: high)]
        \\struct Pos { [Offset(8)] x: f32 }
        \\[Export("kernel32.dll"), System]
        \\fn Sleep(ms: u32) void;
    );
    defer c.deinit();
    const pos = c.decl("Pos");
    const pack = c.unit.attribute(pos.attributes, "Skry.Pack").?;
    try testing.expectEqual(2, pack.args.len);
    try testing.expectEqual(8, pack.args[0].value.int);
    try testing.expect(on(pack.args[1].when.?, .linux_x86));
    try testing.expect(!on(pack.args[1].when.?, .linux_x64));
    const range = c.unit.attribute(pos.attributes, "Range").?;
    try testing.expectEqual(1.5, range.args[1].value.float);
    try testing.expectEqual(1, range.args[2].value.member);
    try testing.expectEqual(8, c.unit.attribute(pos.kind.@"struct".fields[0].attributes, "Skry.Offset").?.args[0].value.int);
    const sleep = c.decl("Sleep");
    try testing.expectEqualStrings("kernel32.dll", c.unit.attribute(sleep.attributes, "Skry.Export").?.args[0].value.string);
    try testing.expect(c.unit.attribute(sleep.attributes, "Skry.System") != null);
    try testing.expect(c.decl("Skry.Offset").kind.attribute.on.contains(.field));
}

test "attributes that don't fit" {
    try fails("[Offset(4)] struct S {}", "Skry.Offset doesn't go on a struct");
    try fails("struct S { [Offset(4), Offset(8)] x: u8 }", "Skry.Offset is on it twice");
    try fails("struct S { [Offset] x: u8 }", "Skry.Offset needs bytes");
    try fails("struct S { [Offset(4, 8)] x: u8 }", "takes 1 arguments");
    try fails("struct S { [Offset(\"a\")] x: u8 }", "expected a whole number");
    try fails("struct S { [Offset(V2: 4)] x: u8 }", "V2 isn't a platform");
    try fails("attribute Two { a: u8, b: u8 }\n[Two(1, x86: 2)] struct S {}", "only attributes with one field can differ by platform");
    try fails("struct T {}\n[T] struct S {}", "no attribute's named T");
    try fails("[On(struct)] struct S {}", "On goes on an attribute");
    try fails("[On(thing)] attribute A {}", "On can't be thing");
    try fails("attribute A { p: *u8 }", "an attribute's field has to be a number, bool, string, enum, name, expr, attribute or tagged union of those, or an optional or list of those");
    try fails("[Size(4)] namespace N { }", "Size doesn't go on a namespace");
}

test "a struct that's located has the one there is" {
    var c = try ok(
        \\[Locates, On(struct)] attribute At { where: string, then: ?i32 }
        \\[Size(8), At("here", 4)] struct Manager { count: u32 }
        \\struct Other { at: *Manager }
    );
    defer c.deinit();
    const one = c.decl("Manager.instance");
    try testing.expectEqual(0, one.kind.static.found.located);
    try testing.expectEqualStrings("here", one.attributes[0].args[0].value.string);
    try testing.expectEqual(1, one.attributes.len);
    // It's there itself
    try testing.expect(one.kind.static.instance);
    try testing.expectEqualStrings("Manager", c.unit.decl(c.typeOf(one.kind.static.type).decl).name);
    const at = "[Locates] attribute At { n: u32 }\n";
    try fails(at ++ "[At(1)] struct S { instance: u32 }", "a field can't have its name");
    try fails(at ++ "[At(1)] struct S { x: u32, const instance: u32 = 1 }", "S.instance is declared twice");
    try fails(at ++ "[At(1)] struct S<T> { x: T }", "S is generic");
    try fails(at ++ "[Locates] attribute By {}\n[At(1), By] struct S { x: u32 }", "S is found two ways");
}

test "a trait's generic function has its type's id first, and any object where its type is" {
    var c = try ok(
        \\error E { Gone }
        \\trait Box { fn put<T: trait>(at: u32, it: T, run: fn(it: ?T) void) E!T; async fn get<T: trait>() T; }
    );
    defer c.deinit();
    const put, const get = c.decl("Box").kind.trait.functions[0..2].*;
    try testing.expectEqualStrings("T", put.generics[0].name);
    const asked = put.asked.?;
    try testing.expectEqual(put.signature.params.len, asked.params.len);
    const it = c.typeOf(asked.params[2].type).of;
    try testing.expect(it.index == 0 and it.can_be == .trait);
    try testing.expect(get.asked != null);
    try testing.expectEqualStrings("Skry.TypeId", c.unit.decl(c.typeOf(put.signature.params[0].type).decl).name);
    try testing.expectEqualStrings("Skry.Any", c.unit.decl(c.typeOf(put.signature.params[2].type).decl).name);
    try testing.expectEqual(1, get.signature.params.len);
    try fails("fn f<T: trait>(x: T) void c { }", "only a trait's functions can be generic");
    try fails("trait B { fn f<T: enum>(x: T) void; }", "like `T: trait`");
    try fails("trait B { fn f<T: trait>(T: T) void; }", "T is the function's own type parameter");
    try fails("[Virtual] trait B { fn f<T: trait>(x: T) void; }", "a COM or Virtual trait can't have generic functions");
}

test "a generic trait's values are lent by pointer, and given in a last parameter" {
    var c = try ok(
        \\error E { Gone }
        \\trait Cells<T> { fn set(x: T, or: ?T) void; fn get() T; fn find() E!?T; fn all() []const T; fn each(run: fn(x: T) void) void; }
        \\trait Store { fn cells<T: struct>() Cells<T>; fn same<T>(x: T) T; }
        \\struct Uses { cells: Cells<u64> }
    );
    defer c.deinit();
    const set, const get, const find, const all, const each = c.decl("Cells<u64>").kind.trait.functions[0..5].*;
    for (set.signature.params, [_]bool{ false, true }) |p, optional| {
        try testing.expect(p.lent);
        try testing.expectEqual(optional, c.typeOf(p.type) == .optional);
    }
    try testing.expectEqual(.value, get.signature.result.?);
    try testing.expectEqual(1, get.signature.params.len);
    try testing.expectEqual(.optional, find.signature.result.?);
    try testing.expectEqual(null, all.signature.result);
    try testing.expect(c.typeOf(each.signature.params[0].type).function.params[0].lent);
    const cells, const same = c.decl("Store").kind.trait.functions[0..2].*;
    try testing.expectEqual(.@"struct", cells.generics[0].can_be);
    try testing.expectEqual(.any, same.generics[0].can_be);
    try testing.expectEqualStrings("Skry.AnyValue", c.unit.decl(c.typeOf(c.typeOf(same.signature.params[1].type).pointer.child).decl).name);
    try fails("struct W<T> { x: T }\ntrait B<T> { fn f(x: W<T>) void; }", "by pointer");
    try fails("trait B<T> { fn f(x: [2]T) void; }", "by pointer");
    try fails("trait B { fn f<T: struct>(x: T, run: fn(x: T) void) void; }", "a fn parameter can't use T, as only the caller knows what it is");
}

test "a field for any struct with an attribute" {
    const solvers = "[On(struct)] attribute Solver {}\n[On(enum)] attribute Other {}\n";
    var c = try ok(solvers ++ "struct Chain { solver: any Solver, all: []any Solver, any: u32, type: any }\nstruct any { x: u8 }");
    defer c.deinit();
    const fields = c.decl("Chain").kind.@"struct".fields;
    try testing.expectEqualStrings("Skry.AnyStruct", c.unit.decl(c.typeOf(fields[0].type.?).decl).name);
    for (fields[0..2]) |f| try testing.expectEqualStrings("Solver", c.unit.decl(f.any.?).name);
    try testing.expect(fields[0].default != null and fields[2].any == null and fields[3].any == null);
    try fails(solvers ++ "struct S { x: any Missing }", "Missing");
    try fails(solvers ++ "struct S { x: any Other }", "Other doesn't go on a struct");
    try fails(solvers ++ "struct S { x: ?any Solver }", "it can already have none");
    try fails(solvers ++ "trait T { fn f(x: any Solver) void; }", "only a field can hold any struct with an attribute");
}

test "a trait's generic function has as many types as it's given" {
    var c = try ok(
        \\trait Changes<Of, V> { fn note(of: Of, from: ?V) void; }
        \\trait History { fn changes<Of: struct, V>() Changes<Of, V>; fn swap<K, T: trait>(key: K, it: ?T) T; }
    );
    defer c.deinit();
    const changes, const swap = c.decl("History").kind.trait.functions[0..2].*;
    try testing.expectEqual(2, changes.generics.len);
    try testing.expectEqualStrings("V", changes.generics[1].name);
    try testing.expectEqual(.@"struct", changes.generics[0].can_be);
    try testing.expectEqual(2, changes.signature.params.len);
    try testing.expectEqual(1, c.typeOf(swap.asked.?.ret).of.index);
    try fails("trait B { fn f<T, T>(x: T) void; }", "T is there twice");
}

test "an attribute can have a type's name, unless it locates" {
    var c = try ok(
        \\[On(namespace)] attribute Key { chord: string }
        \\enum Key { a, b }
        \\struct Press { key: Key }
        \\[Key("F5")] namespace N { const n: u32 = 1; }
    );
    defer c.deinit();
    const key = c.typeOf(c.decl("Press").kind.@"struct".fields[0].type.?).decl;
    try testing.expect(c.unit.decl(key).kind == .@"enum" and c.unit.find("Key") == key);
    try testing.expectEqualStrings("F5", c.unit.attribute(c.unit.namespaces[0].attributes, "Key").?.args[0].value.string);
    try fails("[Locates, On(static)] attribute At { x: string }\nstruct At {}", "At is declared twice");
    try fails("attribute A {}\nattribute A {}", "A is declared twice");
}

test "a tag built on another is it too, but for what's its own" {
    var c = try ok(
        \\[On(tag)] attribute Exes { names: []string }
        \\[On(tag)] attribute Id { id: string }
        \\targets Game { [Id("one"), Exes("a.exe")] V1: windows-x64, V2: windows-x64, [Exes("b.exe")] V1Jp: V1, V1Jp2: V1Jp, V2Jp: V2 }
        \\struct S { [Offset(V1: 8, V2: 16, V1Jp: 4)] a: u32, [Only(V1)] b: u32, [Only(V1, !V1Jp)] c: u32, [Only(V2..)] d: u32 }
    );
    defer c.deinit();
    const tags = c.unit.targets[0].tags;
    try testing.expectEqual(0, tags[2].base.?);
    try testing.expectEqual(null, tags[0].base);
    try testing.expectEqual(1, tags[3].platforms.count());
    try testing.expectEqualStrings("b.exe", c.unit.attribute(tags[3].attributes, "Exes").?.args[0].value.items[0].string);
    try testing.expectEqual(1, tags[2].attributes.len - 1);
    try testing.expectEqualStrings("one", c.unit.attribute(tags[3].attributes, "Id").?.args[0].value.string);
    const fields = c.decl("S").kind.@"struct".fields;
    for ([_]i128{ 8, 16, 4, 4, 16 }, 0..) |offset, i| {
        const v = c.unit.variant(.windows_x64, &.{tags[i].name}).?;
        try testing.expectEqual(offset, c.unit.attribute(fields[0].attributes, "Skry.Offset").?.arg(0, v).?.int);
        try testing.expectEqual(i != 1 and i != 4, fields[1].only.contains(v));
        try testing.expectEqual(i == 0, fields[2].only.contains(v));
        try testing.expectEqual(i != 0, fields[3].only.contains(v));
    }
    try fails("targets Game { V1Jp: V1, V1: x64 }", "V1 isn't a platform");
    try fails("targets Game { V1, V1Jp: V1 }\nstruct S { [Offset(V1: 8, V1: 4)] a: u32 }", "given twice");
    try fails("targets Game { V1, V1Jp: V1 }\nstruct S { [Offset(V1Jp: 8, V1..: 4)] a: u32 }", "given twice");
}

test "a target set's tags have attributes, whose lists can be just one" {
    var c = try ok(
        \\[On(tag)] attribute Exes { names: []string }
        \\targets Game { [Exes({ "a.exe", "b.exe" })] V1: x86, [Exes("c.exe")] V2: x64, V3 }
    );
    defer c.deinit();
    const tags = c.unit.targets[0].tags;
    const two = c.unit.attribute(tags[0].attributes, "Exes").?.args[0].value.items;
    try testing.expectEqual(2, two.len);
    try testing.expectEqualStrings("b.exe", two[1].string);
    const one = c.unit.attribute(tags[1].attributes, "Exes").?.args[0].value.items;
    try testing.expectEqualStrings("c.exe", one[0].string);
    try testing.expectEqual(0, tags[2].attributes.len);
    try fails("[On(struct)] attribute A {}\ntargets Game { [A] V1 }", "A doesn't go on a tag");
    try fails("targets Game { [Nope] V1 }", "Nope");
    try fails("targets Game { [Only(x64)] V1 }", "where a tag runs goes after it");
    try fails("attribute A { n: []i32 }\n[A(\"x\")] struct S {}", "expected a whole number");
}

test "a list followed by optional fields takes the rest, and those are given by name" {
    var c = try ok(
        \\attribute Names { names: []string, exact: ?bool, why: ?string }
        \\[Names("a", "b", exact: true)] struct S {}
        \\[Names("c")] struct T {}
    );
    defer c.deinit();
    const s = c.unit.attribute(c.decl("S").attributes, "Names").?;
    try testing.expectEqual(2, s.args.len);
    try testing.expectEqualStrings("b", s.args[1].value.items[1].string);
    try testing.expect(s.args[0].value.bool);
    const t = c.unit.attribute(c.decl("T").attributes, "Names").?;
    try testing.expectEqual(1, t.args.len);
    try testing.expectEqualStrings("c", t.args[0].value.items[0].string);
    // Before one that isn't optional, a list's only one argument
    try fails("attribute A { n: []u32, more: u32 }\n[A(1, 2, 3)] struct S {}", "A takes 2 arguments");
}

test "Only picks platforms, a namespace's covering what's in it" {
    var c = try ok(
        \\[Only(windows)] namespace Win {
        \\    [Only(x64 | arm64)] struct Big { a: u64, [Only(x64)] b: u32 }
        \\}
        \\[Only(windows-x86 | linux), Export("example.dll")] fn f() void;
        \\struct S { [Offset(0), Only(x86)] small: u32, [Offset(x86: 4)] big: u32 }
        \\[Only(linux, x64)] struct One { a: u8 }
    );
    defer c.deinit();
    const big = c.decl("Win.Big");
    try testing.expectEqual(2, big.only.count());
    try testing.expect(on(big.only, .windows_arm64) and !on(big.only, .linux_x64));
    // A field's also needs its struct's
    const b = big.kind.@"struct".fields[1].only;
    try testing.expect(b.count() == 1 and on(b, .windows_x64));
    try testing.expectEqual(4, c.decl("f").only.count());
    // Separate arguments all have to hold
    try testing.expectEqual(1, c.decl("One").only.count());
    // An offset on only some variants puts the field only on those
    const big_field = c.decl("S").kind.@"struct".fields[1].only;
    try testing.expect(big_field.count() == 2 and on(big_field, .linux_x86));
    try fails("[Only(V2..)] struct S {}", "a range like V2.. only works with a target set's tags");
    try fails("[Only(nowhere)] struct S {}", "nowhere isn't a platform, tag or define");
}

fn lay(c: *const Checked, name: []const u8, p: Unit.Platform) Unit.Layout {
    return layOn(c, name, p, &.{});
}

fn layOn(c: *const Checked, name: []const u8, p: Unit.Platform, tags: []const []const u8) Unit.Layout {
    const v = c.unit.variant(p, tags) orelse std.debug.panic("no variant on {s} with those tags", .{p.name()});
    const d = c.decl(name);
    if (d.layout.len == 0) std.debug.panic("{s} isn't laid out", .{name});
    return d.layout[v] orelse std.debug.panic("{s} isn't laid out on {s}", .{ name, p.name() });
}

/// Without target sets, a platform's variant is its index.
fn on(set: Unit.Variants, p: Unit.Platform) bool {
    return set.contains(@backingInt(p));
}

fn offsets(l: Unit.Layout, want: []const u64) !void {
    try testing.expectEqual(want.len, l.fields.len);
    for (l.fields, want) |f, w| try testing.expectEqual(w, f.offset);
}

test "layout: as C does, per platform" {
    var c = try ok(
        \\struct Mixed { a: u8, b: u32, c: u16 }
        \\struct Wide { a: u8, b: u64 }
        \\struct Ptr { p: *u8, n: u32 }
        \\struct Base { x: u32 }
        \\struct Derived: Base { y: u8 }
        \\struct Tail { n: u32, items: [0]u16 }
        \\struct Text { s: string, n: u8 }
    );
    defer c.deinit();
    const mixed = lay(&c, "Mixed", .windows_x64);
    try offsets(mixed, &.{ 0, 4, 8 });
    try testing.expectEqual(12, mixed.size);
    try testing.expectEqual(4, mixed.alignment);
    // 32-bit Linux aligns a u64 to 4 in a struct, 32-bit Windows to 8
    try offsets(lay(&c, "Wide", .linux_x86), &.{ 0, 4 });
    try testing.expectEqual(12, lay(&c, "Wide", .linux_x86).size);
    try offsets(lay(&c, "Wide", .windows_x86), &.{ 0, 8 });
    try testing.expectEqual(16, lay(&c, "Wide", .windows_x86).size);
    try testing.expectEqual(8, lay(&c, "Ptr", .windows_x86).size);
    try testing.expectEqual(16, lay(&c, "Ptr", .macos_arm64).size);
    try offsets(lay(&c, "Derived", .linux_x64), &.{4});
    try testing.expectEqual(8, lay(&c, "Derived", .linux_x64).size);
    try testing.expectEqual(4, lay(&c, "Tail", .linux_x64).size);
    try offsets(lay(&c, "Text", .windows_x64), &.{ 0, 16 });
    try testing.expectEqual(24, lay(&c, "Text", .windows_x64).size);
}

test "layout: Pack packs the base too, as C++ does" {
    var c = try ok(
        \\struct Base { x: u64 }
        \\[Pack(1)] struct One: Base { a: u8, b: u32 }
        \\[Pack(2)] struct Two: Base { a: u8, b: u32 }
        \\[Pack(4)] struct Four: Base { a: u8, b: u32 }
        \\[Pack(4)] struct Short: Base { a: u8 }
        \\[Size(12)] struct Sized: Base { a: u8 }
    );
    defer c.deinit();
    const Want = struct { []const u8, u64, u64, u64 };
    for ([_]Want{ .{ "One", 13, 1, 9 }, .{ "Two", 14, 2, 10 }, .{ "Four", 16, 4, 12 } }) |want| {
        const name, const size, const alignment, const b = want;
        const l = lay(&c, name, .windows_x64);
        try testing.expectEqual(size, l.size);
        try testing.expectEqual(alignment, l.alignment);
        try testing.expectEqual(alignment, l.pack.?);
        try testing.expect(!l.raised);
        try offsets(l, &.{ 8, b });
    }
    for ([_][]const u8{ "Short", "Sized" }) |name| {
        const l = lay(&c, name, .windows_x64);
        try testing.expect(l.size == 12 and l.alignment == 4 and l.pack.? == 4 and !l.raised);
    }
}

test "layout: gaps, and what a compiler wouldn't leave" {
    var c = try ok(
        \\struct Base { x: u32 }
        \\[Size(32)] struct S: Base { y: u8, [Offset(8)] a: u32, [Offset(20)] b: u32 }
        \\[Align(16)] struct Raised { a: u32 }
        \\[Size(12)] union Any { a: u32, b: u8 }
    );
    defer c.deinit();
    const s = lay(&c, "S", .linux_x64);
    try testing.expect(s.fields[1].gap == 3 and !s.fields[1].padded);
    try testing.expect(s.fields[2].gap == 8 and s.fields[2].padded);
    try testing.expect(s.gap == 8 and s.pack == null and !s.raised);
    try testing.expect(lay(&c, "Raised", .linux_x64).raised);
    try testing.expectEqual(8, lay(&c, "Any", .linux_x64).gap);
}

test "layout: Offset, Size, Align and Pack" {
    var c = try ok(
        \\[Size(0x40)] struct Unit { [Offset(0x10)] hp: u32, mp: u32 }
        \\[Pack(1)] struct Packed { a: u8, b: u32 }
        \\[Pack(8, x86: 2)] struct Some { a: u8, b: u32 }
        \\[Align(16)] struct Vec { x: f32 }
        \\struct Odd { a: u8, [Offset(1)] b: u32 }
        \\[Size(40), Align(8)] opaque Lock;
        \\struct Guarded { lock: Lock, n: u32 }
        \\struct Field { a: u8, [Align(8)] b: u32 }
    );
    defer c.deinit();
    const u = lay(&c, "Unit", .windows_x64);
    try offsets(u, &.{ 0x10, 0x14 });
    try testing.expectEqual(0x40, u.size);
    try testing.expectEqual(5, lay(&c, "Packed", .linux_x64).size);
    try testing.expectEqual(1, lay(&c, "Packed", .linux_x64).alignment);
    try offsets(lay(&c, "Some", .windows_x86), &.{ 0, 2 });
    try offsets(lay(&c, "Some", .windows_x64), &.{ 0, 4 });
    try testing.expectEqual(16, lay(&c, "Vec", .linux_x64).size);
    try testing.expectEqual(16, lay(&c, "Vec", .linux_x64).alignment);
    // An odd offset lowers the field's alignment, and the struct's
    const odd = lay(&c, "Odd", .linux_x64);
    try testing.expectEqual(1, odd.fields[1].alignment);
    try testing.expectEqual(5, odd.size);
    try testing.expectEqual(48, lay(&c, "Guarded", .linux_x64).size);
    try offsets(lay(&c, "Field", .linux_x64), &.{ 0, 8 });
}

test "layout: unions, tagged ones, and bitfields" {
    var c = try ok(
        \\union Raw { i: u32, f: f64 }
        \\enum Kind: u8 { int, float, none }
        \\union Tagged: Kind { int: u32, float: f64, none }
        \\enum Job: u8 { a, b }
        \\bitfield Flags: u16 { on: bool, level: u8: 3, job: Job: 2, [Bit(12)] last: bool }
    );
    defer c.deinit();
    try testing.expectEqual(8, lay(&c, "Raw", .windows_x86).size);
    const tagged = lay(&c, "Tagged", .linux_x64);
    try testing.expectEqual(8, tagged.payload);
    try testing.expectEqual(16, tagged.size);
    try testing.expectEqual(4, lay(&c, "Tagged", .linux_x86).payload);
    try testing.expectEqual(12, lay(&c, "Tagged", .linux_x86).size);
    const flags = lay(&c, "Flags", .windows_x64);
    try testing.expectEqual(2, flags.size);
    try offsets(flags, &.{ 0, 1, 4, 12 });
    try testing.expectEqual(3, flags.fields[1].size);
}

test "only a tagged union's member goes without a type" {
    try fails("struct S { u }", "u needs a type");
    try fails("struct S { a: u32, u, }", "u needs a type");
    try fails("struct S { inside: struct { u } }", "u needs a type");
    try fails("struct S<T> { a: T, u }", "u needs a type");
    try fails("struct S { n, items: [n]u8 }", "n needs a type");
    try fails("bitfield F: u8 { u }", "u needs a type");
    try fails("union U { a: u32, u }", "u needs a type");
    try fails("enum K: u8 { n, items }\nunion U: K { n, items: [n]u8 }", "only a struct's array can use a field as its length");
}

test "layout: what can't be laid out" {
    try fails("struct Node { next: Node }", "Node holds itself");
    try fails("struct S { [Offset(0)] a: u32, [Offset(2)] b: u32 }", "b at 0x2 overlaps a at 0x0");
    try fails("[Size(2)] struct S { a: u32 }", "S is Size(0x2), but its fields need 0x4");
    try fails("struct S { items: [0]u8, n: u32 }", "items takes no room, so it has to be last or have an Offset");
    try fails("opaque Hidden;\nstruct S { h: Hidden }", "Hidden has no Size, so it can only go behind a pointer");
    try fails("[Size(40)] opaque Lock;", "an opaque with a Size needs an Align too");
    try fails("fn f(x: f16) void;", "a function can't take or return an f16");
    try fails("type T: f16; type A = T; fn f() A;", "a function can't take or return an f16");
    try fails("struct S { x: [2]f16 } fn f(s: S) void;", "a function can't take or return a struct with an f16 on windows-arm64");
    try fails("struct S { v: void }", "void can only be a return type or behind a pointer");
    try fails("[Only(windows)] struct W { x: u8 }\nstruct S { w: W }", "W isn't on linux-x86");
    try fails("[Pack(3)] struct S { a: u8 }", "Skry.Pack has to be a power of two");
    try fails("bitfield F: u8 { a: u8: 6, b: u8: 3 }", "b ends at bit 9, but there are only 8");
    try fails("bitfield F: u8 { a: u8: 4, [Bit(2)] b: u8: 2 }", "b at bit 2 overlaps a at bit 0");
}

test "calls: conventions and how a function is found" {
    var c = try ok(
        \\[Export("kernel32.dll"), System] fn Sleep(ms: u32) void;
        \\[Export("user32.dll!MessageBoxW")] fn box() i32;
        \\[Export(linux: "libvulkan.so.1", windows: "vulkan-1.dll")] fn vkCreateInstance() i32;
        \\[Locates, On(fn, static)] attribute Sig { pattern: string, offset: ?i32 }
        \\[Sig("48 8B ??")] fn tick(dt: f32) void;
        \\[Sig("48 8B ??", 4)] fn walk() void;
        \\[Sig("8B 0D")] static frame: u32;
        \\[Stdcall] type Callback = *fn(code: i32) void;
        \\[Thiscall] trait Actor { fn update() void; [Cdecl] fn log(text: cstring, ...) void; }
    );
    defer c.deinit();
    const sleep = c.decl("Sleep").kind.function;
    try testing.expectEqual(.system, sleep.signature.convention);
    try testing.expectEqualStrings("Sleep", sleep.found.@"export".names[0].symbol);
    const box = c.decl("box").kind.function.found.@"export".names[0];
    try testing.expectEqualStrings("user32.dll", box.library);
    try testing.expectEqualStrings("MessageBoxW", box.symbol);
    const vk = c.decl("vkCreateInstance").kind.function.found.@"export".names;
    try testing.expect(vk[0].when != null);
    try testing.expectEqualStrings("vulkan-1.dll", vk[1].library);
    try testing.expectEqual(0, c.decl("tick").kind.function.found.located);
    try testing.expect(c.decl("frame").kind.static.found == .located);
    try testing.expectEqual(1, c.decl("tick").attributes[0].args.len);
    try testing.expectEqual(4, c.decl("walk").attributes[0].args[1].value.int);
    const cb = c.typeOf(c.decl("Callback").kind.alias).pointer;
    try testing.expectEqual(.stdcall, c.typeOf(cb.child).function.convention);
    const actor = c.decl("Actor").kind.trait.functions;
    try testing.expectEqual(.thiscall, actor[0].signature.convention);
    try testing.expectEqual(.c, actor[1].signature.convention);
    try fails("[Export(\"a.dll\"), Export(\"b.dll\")] fn f() void;", "Skry.Export is on it twice");
    try fails("[Locates] attribute L { at: u64 }\n[Export(\"a.dll\"), L(1)] fn f() void;", "f is found two ways");
    try fails("[EntryPoint(\"f\"), Export(\"a.dll\")] fn f() void;", "f is found two ways");
    try fails("[EntryPoint(\"f\")] fn f(n: u32) void;", "an entry takes nothing");
    try fails("[Locates(static)] attribute L {}", "Locates takes nothing");
    try fails("[Export(\"a.dll\"), Cdecl, System] fn f() void;", "two conventions");
    try fails("[Export(\"!f\")] fn f() void;", "an export needs a library, and can have a symbol");
    try fails("[Export(\"a.dll\", linux: \"liba.so\")] fn f() void;", "name each library's platform");
    try fails("[System] type T = u32;", "conventions can only go on a function type");
}

test "a type's virtual functions, and results that go after `this`" {
    var c = try ok(
        \\struct Pair { x: u32, y: u32 }
        \\struct Thing {
        \\    table: *u8,
        \\    [Slot(1)] fn pair() Pair;
        \\    [Slot(2), Cdecl] fn id() Pair;
        \\    [Slot(3)] fn hide() void;
        \\    [Slot(4)] fn count() u32;
        \\    [Export("a.dll"), Thiscall] fn made() Pair;
        \\    [Export("a.dll")] fn plain() Pair;
        \\}
        \\struct More: Thing { z: u32 }
    );
    defer c.deinit();
    for ([_][]const u8{ "Thing", "More" }) |of| {
        for ([_][]const u8{ "pair", "id", "hide", "count", "made", "plain" }, [_]bool{ true, false, false, false, true, false }) |name, after| {
            const f = c.unit.decl(c.unit.memberOf(c.unit.find(of).?, name).?).kind.function;
            for (c.unit.variants, 0..) |v, i| try testing.expectEqual(after and v.platform.os() == .windows, c.unit.isAfter(f, i));
        }
    }
}

test "big-endian numbers" {
    var c = try ok(
        \\enum Kind: u16 { a = 1 }
        \\bitfield Bits: u16 { on: bool }
        \\struct Inner { n: u32 }
        \\type Id: u32;
        \\[BigEndian] struct Head { n: u32 = 7, kind: Kind = a, bits: Bits, id: Id, f: f64, tiny: u8, many: [2][3]u16, inner: Inner, items: [n]u32 }
        \\struct One { a: u32, [BigEndian] b: u32 }
        \\[BigEndian] union Word { whole: u32, bytes: [4]u8 }
    );
    defer c.deinit();
    const f = c.decl("Head").kind.@"struct".fields;
    for ([_]usize{ 0, 1, 2, 3, 4 }) |i| try testing.expect(c.unit.bigOf(f[i].type.?) != null);
    for ([_]usize{ 5, 7 }) |i| try testing.expectEqual(null, c.unit.bigOf(f[i].type.?));
    try testing.expect(c.unit.bigOf(c.typeOf(c.typeOf(f[6].type.?).array.child).array.child) != null);
    try testing.expect(c.unit.bigOf(c.typeOf(f[8].type.?).array.child) != null);
    try testing.expectEqual(7, f[0].default.?.int);
    const one = c.decl("One").kind.@"struct".fields;
    try testing.expect(c.unit.bigOf(one[0].type.?) == null and c.unit.bigOf(one[1].type.?) != null);

    try fails("[BigEndian] struct S { p: *u32 }", "only numbers of a fixed size, enums and bitfields can be big endian");
    try fails("[BigEndian] struct S { n: usize }", "only numbers of a fixed size");
    try fails("[BigEndian] struct S<T> { x: T }", "write it as Skry.Big<T>");
    try fails("struct S { [BigEndian] n: u8 }", "one byte is the same big endian");
    try fails("struct I { n: u32 }\nstruct S { [BigEndian] i: I }", "put BigEndian on I");
    try fails("bitfield B: u16 { [BigEndian] n: u16: 9 }", "put BigEndian on what has the bitfield");
    try fails("enum K: u32 { a }\n[BigEndian] union U: K { a: u32 }", "a tagged union can't be big endian");
}

test "traits: COM and virtual tables, slots after their bases'" {
    var c = try ok(
        \\[Iid("00000000-0000-0000-C000-000000000046")]
        \\trait IUnknown { fn QueryInterface(iid: *const Guid, out: *?*u8) i32; fn AddRef() u32; fn Release() u32; }
        \\[Iid("000214F9-0000-0000-C000-000000000046")]
        \\trait IShellLinkW: IUnknown { fn GetPath() i32; [Slot(6)] fn SetPath() i32; }
        \\[Virtual, Thiscall] trait Entity { fn destroy() void; [Slot(4)] fn tick(dt: f32) void; }
        \\trait Shape { fn area() f32; }
        \\trait Api { static fn version() u32; fn close() void; }
        \\trait Solid: Shape { fn volume() f32; }
        \\const CLSID_ShellLink: Guid = "00021401-0000-0000-C000-000000000046";
        \\struct Holder { shape: Shape, link: *IShellLinkW }
    );
    defer c.deinit();
    const unknown = c.decl("IUnknown").kind.trait;
    try testing.expectEqual(.com, unknown.dispatch);
    try testing.expectEqual(0xC0, unknown.iid.?.data4[0]);
    try testing.expectEqual(3, unknown.slots);
    try testing.expectEqual(.system, unknown.functions[2].signature.convention);
    const link = c.decl("IShellLinkW").kind.trait;
    try testing.expectEqual(3, link.functions[0].slot);
    try testing.expectEqual(.system, link.functions[0].signature.convention);
    try testing.expectEqual(.thiscall, c.decl("Entity").kind.trait.functions[0].signature.convention);
    try testing.expectEqual(6, link.functions[1].slot);
    try testing.expectEqual(7, link.slots);
    try testing.expectEqual(.virtual, c.decl("Entity").kind.trait.dispatch);
    try testing.expectEqual(4, c.decl("Entity").kind.trait.functions[1].slot);
    try testing.expectEqual(1, c.decl("Solid").kind.trait.functions[0].slot);
    try testing.expect(c.decl("Api").kind.trait.functions[0].static);
    try testing.expectEqual(0x00021401, c.decl("CLSID_ShellLink").kind.constant.value.fields[0].value.int);
    try testing.expectEqual(24, lay(&c, "Holder", .linux_x64).size);
    try fails("[Iid(\"bad\")] trait I { fn f() void; }", "an Iid should look like \"00000000-0000-0000-C000-000000000046\"");
    try fails("[Virtual] trait V { static fn f() void; }", "a COM or Virtual trait can't have static functions");
    try fails("[Virtual] trait V { fn a() void; fn b() void; [Slot(1)] fn c() void; }", "slot 1 is taken; the next is 2");
    try fails("[Slot(3)] fn f() void;", "only a function that takes its object can have a Slot, in a type and not static");
    try fails("struct S { a: *u8, [Slot(3)] static fn f() void; }", "only a function that takes its object can have a Slot, in a type and not static");
    try fails("trait T { [Slot(3)] fn f() void; }", "Slot only works in COM and Virtual traits");
    try fails("[Virtual] trait V { fn f() void; }\ntrait T: V { fn g() void; }", "a trait's bases have to be object too");
    try fails("[Virtual] trait A {}\n[Virtual] trait B {}\n[Virtual] trait C: A, B {}", "a virtual trait can only have one base");
    try fails("[Virtual] trait V { fn f() void; }\nstruct S { v: V }", "V can only go behind a pointer");
}

test "a Virtual trait's slots and table can differ by target" {
    var c = try ok(
        \\targets Version { Old: x64, New: x64 }
        \\[Locates, On(trait)] attribute At { where: string }
        \\[Virtual, At(Old: "a", New: "b")] trait Calls {
        \\    fn first() void;
        \\    [Slot(Old: 3, New: 5)] fn second() void;
        \\    [Slot(New: 7)] fn third() void;
        \\    fn fourth() void;
        \\}
        \\[Virtual] trait More: Calls { fn fifth() void; }
        \\[Virtual] trait Not { [Slot(4)] fn only() void; }
    );
    defer c.deinit();
    const old = c.unit.variant(.windows_x64, &.{"Old"}).?;
    const new = c.unit.variant(.windows_x64, &.{"New"}).?;
    const t = c.decl("Calls").kind.trait;
    for ([_][2]u32{ .{ 0, 0 }, .{ 3, 5 }, .{ 4, 7 }, .{ 4, 8 } }, t.functions, 0..) |want, m, i| {
        try testing.expect(m.only.contains(new));
        try testing.expectEqual(i != 2, m.only.contains(old));
        if (i != 2) try testing.expectEqual(want[0], m.slotOn(old));
        try testing.expectEqual(want[1], m.slotOn(new));
    }
    try testing.expectEqual(5, t.slotsOn(old));
    try testing.expectEqual(9, t.slotsOn(new));
    const fifth = c.decl("More").kind.trait.functions[0];
    try testing.expectEqual(5, fifth.slotOn(old));
    try testing.expectEqual(9, fifth.slotOn(new));
    try testing.expectEqual(0, c.decl("Not").kind.trait.functions[0].slot_on.len);
    const table = c.decl("Calls_table").kind.static;
    try testing.expect(table.table and table.instance and table.found == .located);
    try fails("[Locates] attribute At { n: u32 }\n[At(1)] trait T { fn f() void; }", "only a Virtual trait's table can be found");
    try fails("targets V { A: x64, B: x64 }\n[Virtual] trait T { fn a() void; fn b() void; [Slot(A: 2, B: 1)] fn c() void; }", "slot 1 is taken; the next is 2");
}

test "fn values, Owned and Blob: trait objects of the prelude's" {
    var c = try ok(
        \\struct Events { on_key: fn(code: u32) bool, maybe: ?fn() void, data: Blob }
        \\trait Stream: Owned { fn read(into: []u8) usize; }
        \\type Handler = fn(code: u32) void;
        \\struct Uses { handler: Handler, raw: *Handler }
        \\[Export("example.dll")] fn subscribe(handler: fn(code: u32) void) u32;
    );
    defer c.deinit();
    try testing.expectEqual(64, lay(&c, "Events", .linux_x64).size);
    try testing.expectEqual(16, lay(&c, "Events", .linux_x86).fields[2].offset);
    try testing.expectEqual(24, lay(&c, "Uses", .linux_x64).size);
    try testing.expectEqual(1, c.decl("Stream").kind.trait.functions[0].slot);
    try fails("struct S { f: fn(x: i32, ...) void }", "a fn value can't be variadic");
    try fails("[Export(\"a.dll\")] fn f(g: fn(x: i32, ...) void) void;", "a fn value can't be variadic");
    try fails("trait A { fn f(x: void) void; }", "a parameter isn't void");
    try fails("trait P<T> { fn then(done: fn(value: T) void) void; } trait A { fn f() P<void>; }", "a parameter isn't void");
}

test "async: a Promise of the result, or Done for none" {
    var c = try ok(
        \\error Lost { gone }
        \\trait Store { async fn count() u32; async fn save() void; async fn load() Lost!u64; static async fn open() Store; }
    );
    defer c.deinit();
    const fs = c.decl("Store").kind.trait.functions;
    const promise = c.unit.find("Skry.Promise").?;
    for ([_]usize{ 0, 2, 3 }) |i| try testing.expectEqual(promise, c.unit.decl(c.typeOf(fs[i].signature.ret).decl).instance.?.of);
    try testing.expectEqual(c.unit.find("Skry.Promise<u32>").?, c.typeOf(fs[0].signature.ret).decl);
    try testing.expectEqual(c.unit.find("Skry.Done").?, c.typeOf(fs[1].signature.ret).decl);
    try fails("trait A { async static fn f() void; }", "expected 'fn'");
    try fails("async n: u32;", "expected 'fn'");
}

test "name: a declaration or a field in one, in an attribute" {
    const tool =
        \\use Game.Parts;
        \\attribute Maps { to: name, how: ?u8 }
        \\attribute Tags { tags: []name }
        \\attribute Near { to: ?name }
        \\
    ;
    var c = try ok(tool ++
        \\namespace Game.Parts {
        \\    struct At { x: f32, y: f32 }
        \\    struct Base { at: At }
        \\    struct Transform: Base { world: [16]f32 }
        \\    type Place: Transform;
        \\}
        \\struct Character {}
        \\trait T {}
        \\namespace Example {
        \\    [Tags({ Character, T })] struct Actor {
        \\        [Maps(Transform.world, 2)] a: u32,
        \\        [Maps(Game.Parts.Transform.at.y)] b: u32,
        \\        [Maps(Place)] c: u32,
        \\        [Maps(Actor.a)] d: u32,
        \\        [Near(null)] e: u32,
        \\        [Near(Place.at)] f: u32,
        \\    }
        \\    [Tags(Character)] struct One { n: u8 }
        \\}
    );
    defer c.deinit();
    const actor = c.decl("Example.Actor");
    const tags = c.unit.attribute(actor.attributes, "Tags").?.args[0].value.items;
    try testing.expectEqualStrings("Character", c.unit.decl(tags[0].name.decl).name);
    try testing.expectEqualStrings("T", c.unit.decl(tags[1].name.decl).name);
    try testing.expectEqual(1, c.unit.attribute(c.decl("Example.One").attributes, "Tags").?.args[0].value.items.len);
    const fields = actor.kind.@"struct".fields;
    for ([_][]const []const u8{ &.{"world"}, &.{ "at", "y" }, &.{}, &.{"a"} }, [_][]const u8{ "Game.Parts.Transform", "Game.Parts.Transform", "Game.Parts.Place", "Example.Actor" }, fields[0..4]) |path, decl, f| {
        const got = c.unit.attribute(f.attributes, "Maps").?.args[0].value.name;
        try testing.expectEqualStrings(decl, c.unit.decl(got.decl).name);
        try testing.expectEqual(path.len, got.fields.len);
        for (path, got.fields) |x, y| try testing.expectEqualStrings(x, y);
    }
    try testing.expectEqual(.null, c.unit.attribute(fields[4].attributes, "Near").?.args[0].value);
    try testing.expectEqualStrings("at", c.unit.attribute(fields[5].attributes, "Near").?.args[0].value.name.fields[0]);

    try fails(tool ++ "struct S { [Maps(Gone.x)] a: u32 }", "nothing's named Gone.x");
    try fails(tool ++ "struct R { x: u32 }\nstruct S { [Maps(R.y)] a: u32 }", "R has no field y");
    try fails(tool ++ "struct R { x: u32 }\nstruct S { [Maps(R.x.y)] a: u32 }", "x has no fields, so it can't have y");
    try fails(tool ++ "struct S { [Maps(\"R.x\")] a: u32 }", "expected a name, like Transform or Transform.world");
    try fails("struct S { a: name }", "nothing's named name");
    try fails("[Locates, On(fn)] attribute A { to: ?name }", "an attribute that Locates can't have a name");
}

test "expr and attribute: what's written in an attribute, checked and given as text" {
    const tool =
        \\namespace Tool;
        \\enum Source { Live, Disk }
        \\[Locates, On(fn, static, struct)] attribute At { location: expr }
        \\[On(At)] attribute Sig { pattern: string, steps: []attribute }
        \\[On(Sig)] attribute Rip {}
        \\[On(Sig)] attribute Offset { by: expr }
        \\[On(Sig)] attribute Sources { from: []Source }
        \\[On(At)] attribute Near { what: string, most: ?i32, how: ?Source }
        \\[On(struct)] attribute Other { n: ?expr }
        \\
    ;
    const cases = [_][2][]const u8{
        .{ "game.exe+0x10", "game.exe + 0x10" },
        .{ "\"my-game.exe\" + 0x10", "\"my-game.exe\" + 0x10" },
        .{ "\"my-game.exe+0x10\"", "my-game.exe+0x10" },
        .{ "Sig(\"48 8B ??\", Rip)", "Sig(\"48 8B ??\", Rip)" },
        .{ "Sig(\"48\")", "Sig(\"48\")" },
        .{ "Tool.Sig(\"48\", { Rip, Rip })", "Sig(\"48\", Rip, Rip)" },
        .{ "Sig(\"48\", Rip, Offset(-8), Sources(Live, Disk))", "Sig(\"48\", Rip, Offset(-8), Sources(Live, Disk))" },
        .{ "[Sig(\"48\", Rip) + 8] - (2 - x.y) * 3", "[Sig(\"48\", Rip) + 8] - (2 - x.y) * 3" },
        .{ "1 - (2 - 3) - 4 / (5 / 6)", "1 - (2 - 3) - 4 / (5 / 6)" },
        .{ "(1 + 2) + -(3 + 4)", "1 + 2 + -(3 + 4)" },
        .{ "Near(\"say \\\"x\\\"\", how: Disk)", "Near('say \"x\"', null, Disk)" },
    };
    for (cases) |case| {
        const source = try std.fmt.allocPrint(testing.allocator, "{s}[At({s})] static x: u32;", .{ tool, case[0] });
        defer testing.allocator.free(source);
        var c = try ok(source);
        defer c.deinit();
        try testing.expectEqualStrings(case[1], c.decl("Tool.x").attributes[0].args[0].value.string);
        const at = c.decl("Tool.At").kind.attribute;
        try testing.expectEqual(.expr, at.form(0));
        try testing.expectEqual(.string, c.typeOf(at.fields[0].type.?));
    }
    var c = try ok(tool ++ "[At(x86: a + 1, x64: Sig(\"48\"))] fn f() void;\n[Other(null)] struct S {}");
    defer c.deinit();
    try testing.expectEqual(2, c.decl("Tool.f").attributes[0].args.len);
    try testing.expectEqual(.null, c.decl("Tool.S").attributes[0].args[0].value);
    try testing.expectEqual(1, c.decl("Tool.Sig").kind.attribute.within.len);

    try fails(tool ++ "[Sig(\"48\")] static x: u32;", "Tool.Sig doesn't go on a static");
    try fails(tool ++ "[At(Rip)] static x: u32;\n[At(Offset(1))] static y: u32;", "Tool.Offset doesn't go in Tool.At");
    try fails(tool ++ "[At(Sgi(\"48\"))] static x: u32;", "no attribute's named Sgi");
    try fails(tool ++ "[At(Sig(\"48\", Ripp))] static x: u32;", "no attribute's named Ripp");
    try fails(tool ++ "[At(Sig(\"48\", Rip + 1))] static x: u32;", "expected an attribute that goes in Tool.Sig");
    try fails(tool ++ "[At(Sig(\"48\", Sources(Moon)))] static x: u32;", "Moon isn't one of Tool.Source's");
    try fails(tool ++ "[At(Sig())] static x: u32;", "Tool.Sig needs pattern");
    try fails(tool ++ "[At({ 1 })] static x: u32;", "expected names, numbers or text");
    try fails("struct S { a: expr }", "nothing's named expr");
    try fails("const x: u32 = [4];", "expected a whole number");
}

test "an empty struct is a byte" {
    var c = try ok("struct Empty {}\nstruct Row { a: u32, tag: Empty, maybe: ?Empty }\n[Size(4)] struct Four {}\nconst e: Empty = {};");
    defer c.deinit();
    const e = c.decl("Empty").layout[0].?;
    try testing.expectEqual(1, e.size);
    try testing.expectEqual(1, e.alignment);
    try testing.expect(c.decl("Empty").kind.@"struct".isEmpty());
    const row = c.decl("Row").layout[0].?;
    try testing.expectEqual(8, row.size);
    try testing.expectEqual(5, row.fields[2].offset);
    try testing.expectEqual(4, c.decl("Four").layout[0].?.size);
}

test "Deprecated: on what can be removed, saying why" {
    var c = try ok(
        \\[Deprecated("Use New")] struct Old { [Deprecated("Use b")] a: u32 }
        \\enum E { [Deprecated("Use y")] x, y }
        \\trait T { [Parks, Deprecated("Use g")] fn f() void; }
    );
    defer c.deinit();
    const name = "Skry.Deprecated";
    const old = c.decl("Old");
    try testing.expectEqualStrings("Use New", c.unit.attribute(old.attributes, name).?.args[0].value.string);
    try testing.expectEqualStrings("Use b", c.unit.attribute(old.kind.@"struct".fields[0].attributes, name).?.args[0].value.string);
    try testing.expectEqualStrings("Use y", c.unit.attribute(c.decl("E").kind.@"enum".members[0].attributes, name).?.args[0].value.string);
    // So is its async version
    for (c.decl("T").kind.trait.functions) |f| try testing.expectEqualStrings("Use g", c.unit.attribute(f.attributes, name).?.args[0].value.string);
    try testing.expectEqual(2, c.decl("T").kind.trait.functions.len);
    var bare = try ok("struct Old { a: u32 }");
    defer bare.deinit();
    try testing.expectEqual(bare.decl("Old").layout[0].?.size, old.layout[0].?.size);
}

test "attributes: a field left out is its default" {
    var c = try ok(
        \\enum Side: u8 { left, right }
        \\[On(struct)] attribute Placed { side: Side = right, by: u32 = 4 }
        \\[Placed] struct A { a: u32 }
        \\[Placed(left)] struct B { b: u32 }
    );
    defer c.deinit();
    for ([_][]const u8{ "A", "B" }, [_]u32{ 1, 0 }) |name, side| {
        const args = c.unit.attribute(c.decl(name).attributes, "Placed").?.args;
        try testing.expectEqual(2, args.len);
        try testing.expectEqual(Unit.Value{ .member = side }, args[0].value);
        try testing.expectEqual(4, args[1].value.int);
    }
}

test "Parks: an async version comes after it" {
    var c = try ok(
        \\error Lost { gone }
        \\trait Waiter: Owned { [Parks] fn wait(ms: u32) Lost!bool; [Parks] fn rest() void; fn after() void; }
    );
    defer c.deinit();
    const fs = c.decl("Waiter").kind.trait.functions;
    try testing.expectEqual(5, fs.len);
    for (fs, 1..) |f, slot| try testing.expectEqual(slot, f.slot);
    try testing.expectEqualStrings("waitAsync", fs[1].name);
    try testing.expectEqual(1, fs[0].async_version.?);
    try testing.expectEqual(0, fs[1].async_of.?);
    try testing.expectEqual(1, fs[1].signature.params.len);
    try testing.expectEqual(c.unit.find("Skry.Promise").?, c.unit.decl(c.typeOf(fs[1].signature.ret).decl).instance.?.of);
    try testing.expectEqual(c.unit.find("Skry.Done").?, c.typeOf(fs[3].signature.ret).decl);
    try testing.expectEqual(null, fs[4].async_version);
    try fails("trait A { [Parks] fn f() void; fn fAsync() void; }", "fAsync is already the async version of f");
    try fails("trait A { [Parks] fn f() void; fn fSync() void; }", "fSync is already what waits for f in some languages");
    try fails("trait A { [Parks] async fn f() void; }", "an async function can't have Parks. Without `async`, Parks adds its async version");
    try fails("[Virtual] trait A { [Parks] fn f() void; }", "Parks doesn't work in COM and Virtual traits");
}

test "a trait's function can have a default, a fixed value it gives when left out" {
    var c = try ok(
        \\enum Suit { clubs, hearts }
        \\error Lost { gone }
        \\const most: u32 = 9;
        \\trait Quiet<T> {
        \\    fn needed(value: T) void;
        \\    fn stop(value: T) void = {};
        \\    fn tried() Lost!void = {};
        \\    fn count() Lost!u32 = most;
        \\    fn suit() Suit = hearts;
        \\    fn maybe() ?Uses = null;
        \\}
        \\trait Uses { fn it() Quiet<u32>; }
    );
    defer c.deinit();
    const fs = c.decl("Quiet<u32>").kind.trait.functions;
    try testing.expectEqual(null, fs[0].default);
    for (fs[1..3]) |f| try testing.expectEqual(0, f.default.?.items.len);
    try testing.expectEqual(9, fs[3].default.?.int);
    try testing.expectEqual(1, fs[4].default.?.member);
    try testing.expect(fs[5].default.? == .null);
    try fails("trait A { fn f() bool = 1; }", "expected true or false");
    try fails("trait A { fn f() void = 1; }", "a function that gives nothing has {} as its default");
    try fails("trait A { fn f() string = \"a\"; }", "a default can only be a number, a bool, an enum's member or null");
    try fails("trait A { async fn f() void = {}; }", "an async function can't have a default");
    try fails("trait A { [Parks] fn f() void = {}; }", "a function with Parks can't have a default");
    try fails("[Virtual] trait A { fn f() void = {}; }", "a COM or Virtual trait's functions can't have defaults");
    try fails("trait A<T> { fn f() ?T = null; } trait B { fn a() A<u8>; }", "a function that gives a generic's type can't have a default");
    try fails("trait O: Skry.Owned {} trait A { fn f(o: ?O) void = {}; }", "f can't have a default, as nothing would drop its o");
    try fails("trait A { fn f(run: fn() void) void = {}; }", "f can't have a default, as nothing would drop its run");
    try fails("struct S { fn f() void = {}; }", "only a trait's functions can have defaults");
    try fails("fn f() void = {};", "expected ';'");
}

test "counted arrays: as long as a sibling field, taking no room" {
    var c = try ok(
        \\struct Pair { key: u32, value: u64 }
        \\struct List { count: u32, items: [count]Pair }
        \\struct Table { size: u16, [Offset(0x80)] pairs: [size]Pair, after: u32 }
    );
    defer c.deinit();
    const items = c.typeOf(c.decl("List").kind.@"struct".fields[1].type.?).array;
    try testing.expectEqualStrings("count", items.count.?);
    // Past the struct, with Pair's alignment
    try testing.expectEqual(4, lay(&c, "List", .linux_x64).size);
    try testing.expectEqual(8, lay(&c, "List", .linux_x64).fields[1].offset);
    const table = lay(&c, "Table", .linux_x64);
    try testing.expectEqual(8, table.size);
    try testing.expectEqual(4, table.fields[1].offset);
    try testing.expectEqual(0x80, table.fields[2].offset);
    try fails("struct S { count: u32, items: [count]u8, n: u32 }", "items takes no room, so it has to be last or have an Offset");
    try fails("struct S { count: f32, items: [count]u8 }", "items uses count as its length, but that isn't a whole number");
    try fails("union U { count: u32, items: [count]u8 }", "only a struct's array can use a field as its length");
}

test "tables: a namespace's functions, filled by its loader" {
    var c = try ok(
        \\opaque Device;
        \\[Export("vulkan-1.dll")] fn vkGetDeviceProcAddr(device: *Device, name: cstring) ?*fn() void;
        \\[Loads(vkGetDeviceProcAddr)] namespace DeviceTable {
        \\    fn vkDestroyDevice(device: *Device) void;
        \\    fn vkDeviceWaitIdle(device: *Device) i32;
        \\}
    );
    defer c.deinit();
    const table = c.decl("DeviceTable").kind.table;
    try testing.expectEqual(c.unit.find("vkGetDeviceProcAddr").?, table.loader);
    try testing.expectEqual(2, table.functions.len);
    try testing.expectEqual(c.unit.find("DeviceTable").?, c.decl("DeviceTable.vkDestroyDevice").kind.function.found.table);
    try fails("[Export(\"a.dll\")] fn get(n: u32) ?*u8;\n[Loads(get)] namespace T { fn f() void; }", "a loader has to be a function outside the table that returns a pointer and takes a cstring name last");
    try fails("[Export(\"a.dll\")] fn get(n: cstring) ?*u8;\n[Loads(get)] namespace T { [Export(\"a.dll\")] fn f() void; }", "f is found two ways");
    try fails("[Loads(get)] namespace T;", "a table needs braces");
    try fails("[Export(\"a.dll\"), Loads(x)] fn f() void;", "Loads can only go on a namespace");
}

test "Skry's own: slices, optional values and error unions" {
    var c = try ok(
        \\error Fail: u16 { missing, denied = 5, busy }
        \\struct Own { items: []const u32, name: ?string, hp: ?u32, wide: ?u64, done: Fail!void, got: Fail!u64 }
        \\const primes: []const u32 = { 2, 3, 5 };
        \\const greeting: []const u8 = "hi";
    );
    defer c.deinit();
    const fail = c.decl("Fail").kind.error_set;
    try testing.expectEqual(1, fail.members[0].value);
    try testing.expectEqual(6, fail.members[2].value);
    try offsets(lay(&c, "Own", .linux_x64), &.{ 0, 16, 32, 40, 56, 64 });
    try testing.expectEqual(80, lay(&c, "Own", .linux_x64).size);
    // On 32-bit Linux a u64 aligns to 4, so the next byte is at 8
    try offsets(lay(&c, "Own", .linux_x86), &.{ 0, 8, 16, 24, 36, 40 });
    try testing.expectEqual(52, lay(&c, "Own", .linux_x86).size);
    try testing.expectEqual(3, c.decl("primes").kind.constant.value.items.len);
    try testing.expectEqualStrings("hi", c.decl("greeting").kind.constant.value.string);
    try fails("error E { a = 0 }", "an error can't be 0, as that means no error");
    try fails("struct S { x: u32!u8 }", "expected an error set before '!'");
}

test "generics: a template, and an instance per use" {
    var c = try ok(
        \\struct StdVector<T> { first: *T, last: *T, end: *T }
        \\struct Ring<T, N: usize> { items: [N]T, head: u32 }
        \\const size: usize = 4;
        \\struct Node<T> { value: T, next: ?*Node<T> }
        \\trait Source<T> { fn next() ?*T; }
        \\struct Uses { names: StdVector<cstring>, ring: Ring<u16, 8>, again: Ring<u16, size>, list: Node<u64>, table: Map<cstring, u32> }
    );
    defer c.deinit();
    const vector = c.decl("StdVector");
    try testing.expectEqual(1, vector.generics.len);
    try testing.expectEqual(0, c.typeOf(c.typeOf(vector.kind.@"struct".fields[0].type.?).pointer.child).param.index);
    try testing.expect(vector.layout.len == 0);
    try testing.expectEqual(1, c.typeOf(c.decl("Ring").kind.@"struct".fields[0].type.?).array.len_param);
    const names = c.decl("StdVector<cstring>");
    try testing.expectEqual(c.unit.find("StdVector").?, names.instance.?.of);
    try testing.expectEqual(24, lay(&c, "StdVector<cstring>", .linux_x64).size);
    try testing.expectEqual(12, lay(&c, "StdVector<cstring>", .linux_x86).size);
    try testing.expectEqual(20, lay(&c, "Ring<u16, 8>", .linux_x64).size);
    // A constant names the same instance
    try testing.expectEqual(c.unit.find("Ring<u16, 4>").?, c.typeOf(c.decl("Uses").kind.@"struct".fields[2].type.?).decl);
    try testing.expectEqual(16, lay(&c, "Node<u64>", .linux_x64).size);
    try testing.expectEqual(16, lay(&c, "Skry.Map<cstring, u32>", .linux_x64).size);
    try testing.expectEqual(16, lay(&c, "Skry.Entry<cstring, u32>", .linux_x64).size);
    try testing.expect(c.decl("Skry.Entry<K, V>").instance.?.open);
    try testing.expect(c.decl("Skry.Entry<K, V>").layout.len == 0);
    try fails("struct V<T> { x: T }\nstruct S { v: V }", "V takes 1, like V<T>");
    try fails("struct V { x: u8 }\nstruct S { v: V<u8> }", "V isn't generic");
    try fails("struct R<N: usize> { x: [N]u8 }\nstruct S { r: R<u8> }", "N is a number");
    try fails("struct R<N: usize> { x: [N]u8 }\nstruct S { r: R<*u8> }", "N is a number");
    try fails("struct V<T> { x: T }\nstruct S { v: V<4> }", "T is a type");
}

test "a generic over function types takes its shape, and a function pointer and fn value of its type" {
    var c = try ok(
        \\struct Detour<F: fn> { original: *F, call: F }
        \\type Add = fn(a: u32) u32;
        \\struct Uses { d: Detour<Add> }
        \\trait Hooks { fn add<F: fn>(at: ?*F, detour: F) Detour<F>; }
    );
    defer c.deinit();
    try testing.expect(c.decl("Detour").generics[0].function);
    try testing.expectEqual(24, lay(&c, "Detour<Add>", .linux_x64).size);
    const add = c.decl("Hooks").kind.trait.functions[0];
    try testing.expectEqualStrings("Skry.FnShape", c.unit.decl(c.typeOf(c.typeOf(add.signature.params[0].type).pointer.child).decl).name);
    try testing.expect(c.typeOf(add.asked.?.params[2].type).of.can_be == .@"fn");
    try fails("struct D<F: fn> { f: *F }\nstruct S { d: D<u32> }", "F is a function type");
}

const trails =
    \\targets Trails { Kai: x64, Kuro: x64, Cs2: x86, Cs1: x86 }
    \\define Demo;
    \\struct Status {
    \\    [Offset(0)] id: u32,
    \\    [Offset(Kai: 4)] level: u32,
    \\    [Offset(Kai: 0x18, Kuro: 0x14)] ep: i32,
    \\    [Only(Kai | Kuro), Offset(0xC)] hp: i32,
    \\}
    \\[Only(Cs2 | Cs1)] struct Fighter { [Offset(0x280, Cs1: 0x1C8)] hp: i32 }
    \\[Only(Kuro..)] const late: u32 = 1;
    \\[Only(!Demo)] const full: u32 = 1;
;

test "targets: a variant per platform and game, layouts per variant" {
    var c = try ok(trails);
    defer c.deinit();
    // Two games on each x64 platform, two on each x86 one, none on arm64
    try testing.expectEqual(10, c.unit.variants.len);
    const kai = layOn(&c, "Status", .windows_x64, &.{"Kai"});
    try offsets(kai, &.{ 0, 4, 0xC, 0x18 });
    const kuro = layOn(&c, "Status", .linux_x64, &.{"Kuro"});
    try offsets(kuro, &.{ 0, 0xC, 0x14 });
    // Fields only for other games aren't in Cs2's
    try offsets(layOn(&c, "Status", .windows_x86, &.{"Cs2"}), &.{0});
    try offsets(layOn(&c, "Fighter", .windows_x86, &.{"Cs1"}), &.{0x1C8});
    try offsets(layOn(&c, "Fighter", .windows_x86, &.{"Cs2"}), &.{0x280});
    try testing.expect(c.decl("Fighter").layout[c.unit.variant(.windows_x64, &.{"Kai"}).?] == null);
    // Kuro and later, in the order written
    const late = c.decl("late").only;
    try testing.expectEqual(7, late.count());
    try testing.expect(!late.contains(c.unit.variant(.windows_x64, &.{"Kai"}).?));
    try testing.expectEqual(10, c.decl("full").only.count());

    var demo = try okWith(trails, .{ .defines = &.{"Demo"} });
    defer demo.deinit();
    try testing.expectEqual(0, demo.decl("full").only.count());
    try testing.expectEqualStrings("Demo", demo.unit.defined[0]);
}

test "targets that don't fit" {
    try fails("targets G { A, B }\nstruct S { [Offset(A: 4, x64: 8)] a: u32 }", "bytes is given twice for the same platform or tag");
    try fails("targets G { A }\ntargets H { A }", "A is already a tag or define");
    try fails("targets G { A: nowhere }", "nowhere isn't a platform");
    try fails("define D;\n[Only(D..)] struct S {}", "a range like D.. only works with a target set's tags");
    try fails("targets G { A: x86, B }\n[Only(A)] struct W { x: u8 }\nstruct S { w: W }", "W isn't on windows-x86 B");
}

test "code: in blocks, as a function, with its namespace's attributes" {
    var c = try ok(
        \\[On(namespace)] attribute Group { name: string }
        \\[On(namespace)] attribute Tweak { name: string }
        \\[On(code)] attribute Patch { at: string }
        \\[On(static), Locates] attribute At { at: string }
        \\[Group("Kai")] namespace Kai;
        \\static rate: f32 = 1.5;
        \\code js { let a = { b: 1 }; }
        \\namespace Plain { struct S { x: u8 } }
        \\[Tweak("Max")] namespace Max {
        \\    /// Where it goes.
        \\    [Patch("48 8B")]
        \\    code asm {
        \\        mov eax, 1
        \\      }
        \\    }
        \\    [At("AA")] static spot;
        \\    fn cheer(times: i32 = 3, loud: bool) bool js {
        \\        return { }
        \\    }
        \\    [Export("a.dll")] fn hit(a: i32) void lua { original(a) }
        \\}
    );
    defer c.deinit();
    const n = c.unit.namespaces;
    try testing.expectEqual(3, n.len);
    const kai = n[0];
    try testing.expectEqualStrings("Kai", kai.name);
    try testing.expectEqualStrings("Kai", kai.attributes[0].args[0].value.string);
    try testing.expectEqualStrings("js", kai.code[0].language);
    try testing.expectEqualStrings(" let a = { b: 1 }; ", kai.code[0].text);
    const max = n[n.len - 1];
    try testing.expectEqualStrings("Kai", n[max.parent.?].name);
    try testing.expectEqual(3, max.decls.len);
    try testing.expectEqualStrings("\n        mov eax, 1\n      }\n    ", max.code[0].text);
    try testing.expectEqualStrings("Where it goes.", max.code[0].doc.?);
    try testing.expectEqual(1, max.code[0].attributes.len);

    const rate = c.decl("Kai.rate").kind.static;
    try testing.expect(rate.found == .made and rate.default.?.float == 1.5);
    const spot = c.decl("Kai.Max.spot").kind.static;
    try testing.expect(spot.found == .located and c.typeOf(spot.type) == .void);
    const cheer = c.decl("Kai.Max.cheer").kind.function;
    try testing.expect(cheer.found == .made);
    try testing.expectEqualStrings("\n        return { }\n    ", cheer.code.?.text);
    try testing.expectEqual(3, cheer.signature.params[0].default.?.int);
    try testing.expectEqual(null, cheer.signature.params[1].default);
    const hit = c.decl("Kai.Max.hit").kind.function;
    try testing.expect(hit.found == .@"export" and hit.code != null);
}

test "a namespace whose only code's a function's, or that only has a static's value, is there" {
    for ([_][:0]const u8{ "namespace A;\nfn f() void js { }", "namespace A;\nstatic x: i32 = 1;\nnamespace B {\ncode js { }\n}" }) |source| {
        var c = try ok(source);
        defer c.deinit();
        try testing.expectEqualStrings("A", c.unit.namespaces[0].name);
        try testing.expectEqual(1, c.unit.namespaces[0].decls.len);
        if (c.unit.namespaces.len > 1) try testing.expectEqual(0, c.unit.namespaces[1].parent);
    }
    var none = try ok("namespace A;\nstruct S { x: u8 }");
    defer none.deinit();
    try testing.expectEqual(0, none.unit.namespaces.len);
}

test "code that's nothing's, or doesn't end" {
    try fails("fn f(a: i32 = 1) void;", "only functions with code can have default values");
    try fails("[Export(\"a.dll\")] static x: i32 = 1;", "a static with a location can't have a value");
    try fails("static x: i32;", "needs to say where it is");
    try fails("    code js {\n        a\n  }\n", "the js code's '}' needs the same indent as the line it starts on");
    try fails("code js {\n    a\n", "there's no '}' indented like the line this starts on");
    try fails("code js { a", "js code has to start on the next line, or end on this one");
    try fails("code js;", "expected '{' and js code");
}

/// Checks several files. Gives the first problem with its file's number.
fn several(arena: std.mem.Allocator, inputs: []const check.Input) !Several {
    return severalWith(arena, inputs, .{});
}

const Several = union(enum) { unit: Unit, problem: []const u8 };

fn severalWith(arena: std.mem.Allocator, inputs: []const check.Input, options: check.Options) !Several {
    var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
    return .{ .unit = check.check(arena, inputs, options, &diagnostics) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .problem = try std.fmt.allocPrint(arena, "{d}: {s}", .{ diagnostics.items[0].file, diagnostics.items[0].message }) };
    } };
}

test "what's private is its file's, and two files can each have one of a name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one: check.Input = .{ .path = "one.skry", .source = "namespace A;\nprivate struct S { const N: u32 = 2, x: u8 }\nprivate struct Uses { s: [S.N]S }\nstruct Open { x: u32 }" };
    const two: check.Input = .{ .path = "two.skry", .source = "namespace A;\nstruct S { y: u64 }\nstruct Uses2 { s: S, o: Open }" };
    for ([_][2]check.Input{ .{ one, two }, .{ two, one } }) |inputs| {
        const unit = (try several(a, &inputs)).unit;
        for (unit.decls) |d| {
            if (std.mem.eql(u8, d.name, "A.Uses")) try testing.expectEqual(2, d.layout[0].?.size);
            if (std.mem.eql(u8, d.name, "A.Uses2")) try testing.expectEqual(16, d.layout[0].?.size);
            if (std.mem.eql(u8, d.name, "A.S")) try testing.expectEqual(std.mem.eql(u8, unit.files[d.source.file].path, "one.skry"), d.visibility == .private);
        }
    }
    const other: check.Input = .{ .path = "other.skry", .source = "use A;\nstruct T { u: *Uses }" };
    try testing.expectEqualStrings("1: A.Uses is private to one.skry", (try several(a, &.{ one, other })).problem);
}

test "the nearest public or private is what counts, and else the file's" {
    var c = try ok(
        \\private namespace In {
        \\    struct Hidden { x: u8 }
        \\    public struct Seen { x: u8 }
        \\    public namespace Out { struct Too { x: u8 } private type Id: u32; }
        \\}
        \\struct Plain { s: In.Seen }
        \\private namespace Rest;
        \\struct Last { h: *In.Hidden }
    );
    defer c.deinit();
    for ([_][]const u8{ "In.Hidden", "In.Out.Id", "Rest.Last" }) |name| try testing.expectEqual(.private, c.decl(name).visibility);
    for ([_][]const u8{ "In.Seen", "In.Out.Too", "Plain" }) |name| try testing.expectEqual(.public, c.decl(name).visibility);

    try fails("private struct S { x: u8 }\nstruct T { s: *S }", "S is private, but something public uses it");
    try fails("private struct S { x: u8 }\nstruct S { y: u8 }", "S is declared twice");
    try fails("struct S { y: u8 }\nprivate struct S { x: u8 }", "S is declared twice");
    try fails("private use A;", "public, internal and private can only go on a declaration or a namespace");
}

test "what's internal is its library's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lib: check.Input = .{ .path = "lib/a.skry", .source = "namespace L;\ninternal struct S { x: u8 }\nstruct Open { x: u32 }" };
    const also: check.Input = .{ .path = "lib/b.skry", .source = "namespace L;\ninternal struct Uses { s: S }" };
    const theirs = try a.create(Unit);
    theirs.* = (try severalWith(a, &.{ lib, also }, .{ .name = "L" })).unit;
    const options: check.Options = .{ .libraries = &.{.{ .name = "L", .unit = theirs }} };
    const user: check.Input = .{ .path = "user.skry", .source = "namespace U;\nstruct T { o: L.Open }" };
    const unit = (try severalWith(a, &.{user}, options)).unit;
    try testing.expectEqual(.internal, unit.decl(unit.find("L.S").?).visibility);
    try testing.expectEqual(1, unit.decl(unit.find("L.Uses").?).layout[0].?.size);

    // Another library's
    const uses: check.Input = .{ .path = "user.skry", .source = "namespace U;\nstruct T { s: L.S }" };
    try testing.expectEqualStrings("0: L.S is internal to L", (try severalWith(a, &.{uses}, options)).problem);

    // The unit's own, given only for what they give, still give it to each other
    const first: check.Input = .{ .path = "a.skry", .outside = true, .source = "namespace L;\ninternal struct S { x: u8 }" };
    const second: check.Input = .{ .path = "b.skry", .outside = true, .source = "namespace L;\ninternal struct Uses { s: S }" };
    try testing.expect((try several(a, &.{ first, second })).unit.find("L.Uses") != null);

    // Each library can have one of a name
    const mine: check.Input = .{ .path = "user.skry", .source = "namespace L;\ninternal struct S { y: u64 }\ninternal struct T { s: S }" };
    const both = (try severalWith(a, &.{mine}, options)).unit;
    try testing.expectEqual(8, both.decl(both.find("L.T").?).layout[0].?.size);

    try fails("internal struct S { x: u8 }\nstruct T { s: *S }", "S is internal, but something public uses it");
    try fails("private struct S { x: u8 }\ninternal struct T { s: *S }", "S is private, but something internal uses it");
    try fails("internal struct S { x: u8 }\nstruct S { y: u8 }", "S is declared twice");
    try fails("struct S { x: u8 }\ninternal struct S { y: u8 }", "S is declared twice");
    var nested = try ok("internal namespace N { struct S { x: u8 } private struct P { s: S } }");
    nested.deinit();
}

test "a declaration through two libraries is the same" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try a.create(Unit);
    base.* = (try severalWith(a, &.{.{ .path = "base.skry", .source = "namespace B;\nunion X { a: u8, b: u32 }\nstruct Cpu { x: X, [Only(x64)] r: u64, [Only(x86)] e: u32 }" }}, .{ .name = "B" })).unit;
    const mid = try a.create(Unit);
    mid.* = (try severalWith(a, &.{.{ .path = "mid.skry", .source = "namespace M;\nstruct Uses { c: *B.Cpu }" }}, .{ .name = "M", .libraries = &.{.{ .name = "B", .unit = base }} })).unit;
    try testing.expectEqual(base.decl(base.find("B.Cpu").?).hash, mid.decl(mid.find("B.Cpu").?).hash);
    const top = try severalWith(a, &.{.{ .path = "top.skry", .source = "namespace T;\nstruct S { c: *B.Cpu, u: *M.Uses }" }}, .{ .name = "T", .libraries = &.{ .{ .name = "B", .unit = base }, .{ .name = "M", .unit = mid } } });
    try testing.expect(top.unit.find("T.S") != null);
}

/// `T` with a library `P` built with `B` from `old`, and `B` from `new`, whichever is given first.
fn withNewer(a: std.mem.Allocator, old: []const u8, new: []const u8, plugin: []const u8, top: []const u8) !Several {
    var bases: [2]*Unit = undefined;
    for (&bases, [_][]const u8{ old, new }) |*b, source| {
        b.* = try a.create(Unit);
        b.*.* = (try severalWith(a, &.{.{ .path = "base.skry", .source = source }}, .{ .name = "B" })).unit;
    }
    const p = try a.create(Unit);
    p.* = (try severalWith(a, &.{.{ .path = "p.skry", .source = plugin }}, .{ .name = "P", .libraries = &.{.{ .name = "B", .unit = bases[0] }} })).unit;
    const base: check.Library = .{ .name = "B", .unit = bases[1] };
    const other: check.Library = .{ .name = "P", .unit = p };
    var out: [2]Several = undefined;
    for (&out, [_][2]check.Library{ .{ base, other }, .{ other, base } }) |*o, libraries| o.* = try severalWith(a, &.{.{ .path = "top.skry", .source = top }}, .{ .name = "T", .libraries = &libraries });
    try testing.expectEqual(std.meta.activeTag(out[0]), std.meta.activeTag(out[1]));
    if (out[0] == .problem) try testing.expectEqualStrings(out[0].problem, out[1].problem) else for (out[0].unit.decls) |d| {
        const other_way = out[1].unit.decl(out[1].unit.find(d.name) orelse continue);
        if (d.kind == .attribute) continue;
        try testing.expectEqual(d.hash, other_way.hash);
    }
    return out[1];
}

test "a library built with an older one is used with the newer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\namespace B;
        \\struct Options { a: u32 }
        \\struct Still { a: u8 }
        \\struct Box<X> { x: X }
        \\trait Code { fn run() void; fn last() void; }
    ;
    const new =
        \\namespace B;
        \\struct Added { x: u64 }
        \\struct Options { a: u32, b: u64 = 1 }
        \\struct Still { a: u8 }
        \\struct Box<X> { x: X, more: u32 = 0 }
        \\trait Code { fn run() void; fn between(x: Added) void; fn last() void; }
    ;
    const plugin =
        \\namespace P;
        \\struct Holds { o: B.Options, after: u32 }
        \\struct Deep { h: [2]Holds }
        \\struct Points { o: *B.Options, s: B.Still }
        \\struct Boxed { x: B.Box<u32>, after: u32 }
        \\struct Boxes { x: B.Box<B.Options> }
        \\trait Reads { fn read(o: B.Options, c: B.Code) void; }
    ;
    const u = (try withNewer(a, old, new, plugin, "namespace T;\nstruct S { d: P.Deep, b: P.Boxed, c: P.Boxes, mine: B.Box<u32>, p: P.Points }")).unit;
    const x64 = for (u.variants, 0..) |v, i| {
        if (v.platform == .windows_x64) break i;
    } else unreachable;
    for ([_]struct { []const u8, u64 }{
        .{ "B.Options", 16 },
        .{ "P.Holds", 24 },
        .{ "P.Deep", 48 },
        .{ "P.Points", 16 },
        .{ "P.Boxed", 12 },
        .{ "P.Boxes", 24 },
        .{ "T.S", 48 + 12 + 4 + 24 + 8 + 16 },
    }) |want| try testing.expectEqual(want[1], u.decl(u.find(want[0]).?).layout[x64].?.size);
    try testing.expectEqual(3, u.decl(u.find("B.Code").?).kind.trait.functions.len);

    // As if it had been built with the newer one
    const built = (try withNewer(a, new, new, plugin, "namespace T;\nstruct S { d: P.Deep }")).unit;
    for ([_][]const u8{ "P.Holds", "P.Deep", "P.Points", "P.Boxed", "P.Boxes", "P.Reads", "B.Code", "B.Box<u32>" }) |name|
        try testing.expectEqual(built.decl(built.find(name).?).hash, u.decl(u.find(name).?).hash);
}

test "a library built with one that's changed says what has" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = "namespace B;\nstruct Options { a: u32 }\nstruct Gone { a: u8 }\ntrait Code { fn run() void; }";
    const plugin = "namespace P;\nstruct Uses { o: *B.Options, c: B.Code }";
    const top = "namespace T;\nstruct S { u: *P.Uses }";
    try testing.expectEqualStrings(
        "4294967295: P was built with another B: `B.Options.a` is another type, `B.Code.run` takes other arguments",
        (try withNewer(a, old, "namespace B;\nstruct Options { a: u64 }\nstruct Gone { a: u8 }\ntrait Code { fn run(x: u32) void; }", plugin, top)).problem,
    );
    // Gone, and used
    try testing.expectEqualStrings(
        "4294967295: P was built with another B: `B.Gone` is gone",
        (try withNewer(a, old, "namespace B;\nstruct Options { a: u32 }\ntrait Code { fn run() void; }", "namespace P;\nstruct Uses { g: *B.Gone }", top)).problem,
    );
    // Newer than the one here
    try testing.expectEqualStrings(
        "4294967295: P was built with another B: `B.Options.b` is gone",
        (try withNewer(a, "namespace B;\nstruct Options { a: u32, b: u32 = 1 }", "namespace B;\nstruct Options { a: u32 }", "namespace P;\nstruct Uses { o: *B.Options }", top)).problem,
    );
}

test "two libraries built with different versions of one that isn't here use the newer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var libraries: [2]check.Library = undefined;
    for (&libraries, [_][]const u8{ "P", "Q" }, [_][]const u8{ "namespace B;\nstruct O { a: u32 }", "namespace B;\nstruct O { a: u32, b: u32 = 1 }" }) |*l, name, source| {
        const b = try a.create(Unit);
        b.* = (try severalWith(a, &.{.{ .path = "base.skry", .source = source }}, .{ .name = "B" })).unit;
        const u = try a.create(Unit);
        u.* = (try severalWith(a, &.{.{ .path = "l.skry", .source = try std.fmt.allocPrint(a, "namespace {s};\nstruct Has {{ o: B.O }}", .{name}) }}, .{ .name = name, .libraries = &.{.{ .name = "B", .unit = b }} })).unit;
        l.* = .{ .name = name, .unit = u };
    }
    for (0..2) |_| {
        const u = (try severalWith(a, &.{.{ .path = "top.skry", .source = "namespace T;\nstruct S { p: P.Has, q: Q.Has }" }}, .{ .name = "T", .libraries = &libraries })).unit;
        try testing.expectEqual(8, u.decl(u.find("P.Has").?).layout[0].?.size);
        try testing.expectEqual(16, u.decl(u.find("T.S").?).layout[0].?.size);
        std.mem.swap(check.Library, &libraries[0], &libraries[1]);
    }
}

test "a library declares only in its namespace" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const inside: check.Input = .{ .path = "a.skry", .source = "namespace Acme.Game.Sub;\nstruct S { x: u8 }" };
    try testing.expect((try severalWith(a, &.{inside}, .{ .name = "Acme.Game" })).unit.find("Acme.Game.Sub.S") != null);
    const elsewhere: check.Input = .{ .path = "a.skry", .source = "namespace Acme;\nstruct S { x: u8 }" };
    try testing.expectEqualStrings("0: S is outside namespace Acme.Game, its library's", (try severalWith(a, &.{elsewhere}, .{ .name = "Acme.Game" })).problem);
    const lib: check.Input = .{ .path = "lib.skry", .source = "namespace Other;\nstruct T { x: u8 }" };
    try testing.expectEqualStrings("0: T is outside namespace L, its library's", (try severalWith(a, &.{lib}, .{ .name = "L" })).problem);
}

test "a file that's outside gives what's public, without its code or values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tool: check.Input = .{ .path = "tool.skry", .source = "[Locates, On(fn, static)] attribute At { where: string } [On(namespace)] attribute Group { name: string } targets Seen { One }" };
    const file =
        \\targets Seen { One }
        \\targets More { Two }
        \\namespace Mine {
        \\    static hits: i32 = 3;
        \\    code js { let x = "}"; }
        \\    [Group("All"), Only(x64 | x86)] namespace Inner {
        \\        struct Hidden { a: u8 }
        \\        public namespace Types {
        \\            /// One of them.
        \\            struct Mob { hp: i32 }
        \\            static made: i32 = 1;
        \\            [At("game.exe+0x10")] static first: *Mob;
        \\            [At("game.exe+0x20")] fn hurt(m: *Mob) i32 js { return original(m); }
        \\            fn mine() void lua { print(1) }
        \\            code lua {
        \\                print(2)
        \\            }
        \\        }
        \\    }
        \\}
        \\public namespace Rest;
        \\type Id: u32;
        \\code js { }
    ;
    const outside: check.Input = .{ .path = "a.wrs", .source = file, .private = true, .outside = true };
    try testing.expect(try check.hasShared(a, outside));
    const unit = (try several(a, &.{ outside, tool })).unit;
    try testing.expectEqual(0, unit.namespaces.len);
    for ([_][]const u8{ "Mine.Inner.Types.Mob", "Mine.Inner.Types.first", "Mine.Inner.Types.made", "Mine.Inner.Types.mine", "Rest.Id" }) |name| try testing.expect(unit.find(name) != null);
    for ([_][]const u8{ "Mine.hits", "Mine.Inner.Hidden" }) |name| try testing.expectEqual(null, unit.find(name));
    const hurt = unit.decl(unit.find("Mine.Inner.Types.hurt").?);
    try testing.expectEqual(null, hurt.kind.function.code);
    try testing.expect(hurt.only.count() < unit.variants.len);
    const made = unit.decl(unit.find("Mine.Inner.Types.made").?).kind.static;
    try testing.expect(made.found == .made and made.default == null);
    const mine = unit.decl(unit.find("Mine.Inner.Types.mine").?).kind.function;
    try testing.expect(mine.found == .made and mine.code == null);
    try testing.expectEqual(2, unit.targets.len);
    try testing.expectEqualStrings("tool.skry", unit.files[unit.targets[0].source.file].path);

    for ([_][:0]const u8{ "struct S { x: u8 }", "use A; code js { }", "public namespace Mine {", "public namespace A { code js { } }" }) |source|
        try testing.expect(!try check.hasShared(a, .{ .path = "b.wrs", .source = source, .private = true }));
}

test "half typed text is refused, not crashed on" {
    const source =
        \\/// Its doc.
        \\namespace G;
        \\use Skry;
        \\targets Game { V1, V2 }
        \\const n: u32 = 0x4 + 2;
        \\const p: V = { x: 1, y: 2 };
        \\const names: []const string = { "a", "b" };
        \\[On(static, fn, struct)]
        \\attribute At { address: u64, kind: ?K, all: []K }
        \\attribute One { v: u32 }
        \\enum K: u8 { a, b = 4, c }
        \\error E { gone, lost = 3 }
        \\struct V { x: f32 = 1, y: f32 }
        \\[Size(0x40)]
        \\struct S: V { const top: u32 = 3, k: K = K.b, inside: struct { u: u8 }, either: union { i: u32, f: f32 }, len: u32, more: *S, [Offset(0x30)] items: [len]V }
        \\union T: K { a: u32, b: V, c }
        \\bitfield B: u32 { on: bool, level: u8: 3, [Bit(12)] k: K: 3 }
        \\extend struct S { [Offset(0x38)] added: u32, fn g() void; }
        \\opaque O;
        \\type Id: u32;
        \\type F = fn(a: u32, b: ?*O) bool;
        \\struct Pair<A, B> { a: A, b: B }
        \\struct Uses { p: Pair<u8, Id>, l: [n]B, f: F, t: T }
        \\trait Base: Skry.Owned { fn one() void; }
        \\[Iid("00000000-0000-0000-C000-000000000046")]
        \\trait Com { [Slot(3)] fn get(out: *u32) E!void; }
        \\trait More: Base { async fn two(a: string) u32; [Parks] fn three() u8; fn four() u8 = 4; }
        \\[Export("a.dll"), Only(windows)]
        \\fn f(a: u32, ...) void;
        \\fn g(a: u32 = 2) void js { a }
        \\[Export("a.dll!b")]
        \\static s: u32;
        \\private namespace In { public struct Z { v: V } }
    ;
    var whole = try ok(source);
    whole.deinit();
    var at: usize = 0;
    while (at < source.len) {
        var end = at + 1;
        while (end < source.len and std.ascii.isAlphanumeric(source[end - 1]) and std.ascii.isAlphanumeric(source[end])) end += 1;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const changed = [_][]const u8{
            source[0..at],
            try std.mem.concat(a, u8, &.{ source[0..at], source[end..] }),
            try std.mem.concat(a, u8, &.{ source[0..at], "u", source[end..] }),
            try std.mem.concat(a, u8, &.{ source[0..at], " u ", source[at..] }),
        };
        for (changed) |text| for ([_]bool{ false, true }) |outside| {
            errdefer std.debug.print("{s}\n", .{text});
            var diagnostics: std.ArrayList(check.Diagnostic) = .empty;
            _ = check.check(a, &.{
                .{ .path = "test.skry", .source = text, .private = outside, .outside = outside },
                .{ .path = "user.skry", .source = "namespace User;\nstruct Mine { v: G.V, z: *G.In.Z }" },
            }, .{}, &diagnostics) catch |err| switch (err) {
                error.CheckFailed => try testing.expect(diagnostics.items.len > 0),
                else => return err,
            };
        }
        at = end;
    }
}
