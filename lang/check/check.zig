//! Checks a unit's files and turns them into a `Unit`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Ast = @import("../syntax/Ast.zig");
const lex = @import("../syntax/lex.zig");
const parser = @import("../syntax/parse.zig");
const Unit = @import("../Unit.zig");
const values = @import("values.zig");
const attributes = @import("attributes.zig");
const layout = @import("layout.zig");
const calls = @import("calls.zig");
const generics = @import("generics.zig");
const hash = @import("../hash.zig");
const targets = @import("targets.zig");
const imports = @import("imports.zig");

pub const Library = imports.Library;
pub const conflicts = imports.conflicts;
pub const rebuilt = imports.rebuilt;

/// Skry's own declarations, part of every unit.
pub const prelude: Input = .{ .path = "prelude.skry", .source = @embedFile("../prelude.skry") };

pub const Error = error{ OutOfMemory, CheckFailed };

pub const Input = struct {
    path: []const u8,
    source: []const u8,

    /// Everything's private unless marked `public`, instead of the other way round.
    private: bool = false,

    /// Only its public declarations count, and internal ones in the unit's own.
    outside: bool = false,
};

pub const Diagnostic = struct {
    file: u32,
    at: u32,
    message: []const u8,
};

/// For problems that aren't in any file.
pub const no_file = std.math.maxInt(u32);

pub const Options = struct {
    /// The `define`s that are set.
    defines: []const []const u8 = &.{},

    /// The units of the libraries it uses, and of those they use.
    libraries: []const Library = &.{},

    /// The unit's library, whose namespace its files declare in.
    name: ?[]const u8 = null,
};

/// Skry's own declarations as a unit.
pub fn skryUnit(arena: Allocator, diagnostics: *std.ArrayList(Diagnostic)) Error!Unit {
    return check(arena, &.{prelude}, .{ .name = Unit.skry_library }, diagnostics);
}

/// Whether `in` parses and has anything other files can use.
pub fn hasShared(a: Allocator, in: Input) error{OutOfMemory}!bool {
    const ast = parser.parse(a, in.source, null) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
    return anyShared(ast.items, if (in.private) .private else .public);
}

fn anyShared(items: []const Ast.Item, around: Unit.Visibility) bool {
    var visibility = around;
    for (items) |item| switch (item.kind) {
        .namespace => |ns| {
            const its = item.visibility orelse visibility;
            if (ns.items) |inside| {
                if (anyShared(inside, its)) return true;
            } else visibility = its;
        },
        .use, .define, .targets, .code, .field => {},
        // Who sees it is up to its struct, which can be in another file
        .container => |x| if (x.extends or (item.visibility orelse visibility) != .private) return true,
        else => if ((item.visibility orelse visibility) != .private) return true,
    };
    return false;
}

/// The result is in `arena`, or points into the inputs.
pub fn check(arena: Allocator, inputs: []const Input, options: Options, diagnostics: *std.ArrayList(Diagnostic)) Error!Unit {
    const is_skry = if (options.name) |n| std.mem.eql(u8, n, Unit.skry_library) else false;
    var libraries = options.libraries;
    const has_skry = for (libraries) |l| {
        if (std.mem.eql(u8, l.name, Unit.skry_library)) break true;
    } else false;
    if (!is_skry and !has_skry) {
        const skry = try arena.create(Unit);
        skry.* = try skryUnit(arena, diagnostics);
        libraries = try std.mem.concat(arena, Library, &.{ libraries, &.{.{ .name = Unit.skry_library, .unit = skry }} });
    }
    var c: Checker = .{ .a = arena, .inputs = inputs, .name = options.name, .diagnostics = diagnostics };
    var files: std.ArrayList(Unit.File) = .empty;
    const asts = try arena.alloc(?Ast, inputs.len);
    for (inputs, asts, 0..) |in, *ast, i| {
        try files.append(arena, .{ .path = in.path, .source = in.source });
        var d: parser.Diagnostic = .{};
        ast.* = parser.parse(arena, in.source, &d) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseFailed => blk: {
                try diagnostics.append(arena, .{ .file = @intCast(i), .at = d.at, .message = d.message });
                break :blk null;
            },
        };
    }
    var im = try imports.start(&c, libraries, &files);
    c.files = files.items;
    c.libraries = if (is_skry) &.{} else im.names;
    if (diagnostics.items.len > 0) return error.CheckFailed;
    // Variants first, as every `Only` needs them
    try targets.collect(&c, inputs, asts, options.defines, try imports.targetSets(&c, &im), im.defined.items);
    if (diagnostics.items.len > 0) return error.CheckFailed;
    try imports.fill(&c, &im);
    // An arena can't free what a growing list leaves behind
    var count: usize = 0;
    for (asts) |ast| count += itemsIn(ast.?.items);
    try c.pending.ensureUnusedCapacity(arena, count);
    try c.decls.ensureUnusedCapacity(arena, count);
    for (asts, 0..) |ast, i| try c.collectFile(@intCast(i), ast.?);
    for (c.extends.items) |x| try c.extend(x);
    for (c.pending.items, c.decls.items) |p, d| if (Checker.isExtern(p.item)) try c.fail(p.file, d.source.at, "{s} is extern, and no declaration of its name fills it", .{d.name});
    if (diagnostics.items.len > 0) return error.CheckFailed;
    // Inline types get added while this runs
    var i: usize = 0;
    while (i < c.pending.items.len) : (i += 1) try c.lower(@fromBackingInt(@intCast(i)));
    const namespaces = try c.lowerNamespaces();
    try c.lowerTags();
    try values.checkNames(&c);
    try c.checkDefaults();
    try c.findOwners();
    if (diagnostics.items.len > 0) return error.CheckFailed;
    try imports.renew(&c, &im);
    try layout.run(&c);
    if (diagnostics.items.len > 0) return error.CheckFailed;
    // So a tool can use types nothing else names
    for (c.decls.items, 0..) |*d, at| {
        if (d.generics.len > 0 or (d.instance != null and d.instance.?.open)) continue;
        switch (d.kind) {
            .@"struct", .@"union", .bitfield, .@"enum", .error_set, .thin, .alias, .@"opaque", .trait => d.type = try c.intern(.{ .decl = @fromBackingInt(@intCast(at)) }),
            else => {},
        }
    }
    const unit: Unit = .{
        .files = c.files,
        .decls = c.decls.items,
        .types = c.types.items,
        .namespaces = namespaces,
        .targets = c.targets,
        .variants = c.variants,
        .defined = c.defined,
        .libraries = libraries: {
            const out = try arena.alloc(Unit.Library, c.libraries.len);
            for (c.libraries, out) |n, *l| l.* = .{ .name = n };
            break :libraries out;
        },
    };
    // Whether a result goes after `this` takes every type lowered
    for (c.decls.items) |*d| if (d.kind == .function and d.kind.function.after != null) {
        const after = for (0..c.variants.len) |v| {
            if (unit.resultAfterSelf(d.kind.function.signature.ret, v)) break true;
        } else false;
        if (!after) d.kind.function.after = null;
    }
    // Other libraries' come first, with their own hashes
    try hash.fill(arena, &unit, c.decls.items, im.from.len);
    return unit;
}

/// How many items there are, in namespaces too.
fn itemsIn(items: []const Ast.Item) usize {
    var n = items.len;
    for (items) |x| if (x.kind == .namespace) if (x.kind.namespace.items) |inside| {
        n += itemsIn(inside);
    }
    return n;
}

pub const ByValue = struct { type: Unit.TypeId, source: Unit.Source, only: Unit.Variants };

/// A declaration waiting to be lowered.
pub const Pending = struct {
    item: Item,
    file: u32,

    /// The namespaces it's in, with its own name last.
    scope: Scope,

    state: enum { waiting, lowering, done } = .waiting,

    const Item = union(enum) {
        item: *const Ast.Item,

        /// An inline struct or union in a field.
        inline_type: *const Ast.Type,

        /// A namespace's `[Loads(loader)]`.
        table: Ast.Attribute,

        /// The one instance of a struct that's found.
        instance: Unit.DeclId,

        /// The table of a Virtual trait that's found.
        trait_table: Unit.DeclId,

        /// An opaque's field, as the function that gets it.
        field: struct { item: *const Ast.Item, place: Unit.DeclId = undefined },

        /// Where the field a function gets is.
        field_place: Unit.DeclId,

        /// What sets the field a function gets.
        field_set: Unit.DeclId,

        /// A generic's instance, made from its template where it's first used.
        substitute: u32,

        /// Another library's, from its unit.
        imported,
    };
};

const Tagged = struct { item: *const Ast.Item, file: u32, scope: Scope };

/// An `extend`, and the scope of what's in it once its struct is found.
const Extend = struct { item: *const Ast.Item, file: u32, scope: Scope };

/// Where names are looked up: the namespaces around, then each `use`.
pub const Scope = struct {
    path: []const []const u8,
    uses: []const Ast.Path,

    /// From the `Only` of the namespaces around.
    only: Unit.Variants,

    visibility: Unit.Visibility = .public,

    /// The table it's in, from `Loads`.
    table: ?Unit.DeclId = null,

    /// What generic parameters stand for here.
    env: []const generics.Binding = &.{},

    /// The struct an `extend` is of, where names are looked up first.
    of: ?Ast.Path = null,
};

/// A namespace block, or a whole file.
const Namespace = struct {
    /// Null for a file.
    item: ?*const Ast.Item,

    file: u32,

    /// What's around it.
    scope: Scope,

    name: []const u8 = "",
    parent: ?u32 = null,
    decls: std.ArrayList(Unit.DeclId) = .empty,
    code: std.ArrayList(*const Ast.Item) = .empty,

    /// It has attributes or code, or something around it does.
    used: bool = false,
};

pub const Checker = struct {
    a: Allocator,

    /// The unit's own files.
    inputs: []const Input,

    /// Its own files, then other libraries'.
    files: []const Unit.File = &.{},

    /// Library names, Skry's last.
    libraries: []const []const u8 = &.{},

    name: ?[]const u8 = null,
    diagnostics: *std.ArrayList(Diagnostic),
    pending: std.ArrayList(Pending) = .empty,
    decls: std.ArrayList(Unit.Decl) = .empty,
    namespaces: std.ArrayList(Namespace) = .empty,

    /// By full name. Private and internal ones have their file or library first, see `nameKey`.
    by_name: std.hash_map.String(Unit.DeclId) = .empty,

    /// Attributes, which can share a name with a type.
    attributes: std.hash_map.String(Unit.DeclId) = .empty,

    /// Which file each private name is in.
    private_in: std.hash_map.String(u32) = .empty,

    /// Which library each internal name is in.
    internal_in: std.hash_map.String(?u32) = .empty,

    types: std.ArrayList(Unit.Type) = .empty,
    interned: std.hash_map.String(Unit.TypeId) = .empty,

    /// The key `intern` looks up, its memory used again each time.
    key: std.ArrayList(u8) = .empty,
    instances: std.hash_map.String(Unit.DeclId) = .empty,
    targets: []const Unit.Targets = &.{},

    /// Where each target set is written.
    tagged: std.ArrayList(Tagged) = .empty,

    extends: std.ArrayList(Extend) = .empty,

    /// Each extended struct's `extend`s.
    extended: std.AutoHashMapUnmanaged(Unit.DeclId, std.ArrayList(Extend)) = .empty,

    /// How many of an extended struct's fields it declares itself. They come first.
    declared: std.AutoHashMapUnmanaged(Unit.DeclId, usize) = .empty,

    variants: []const Unit.Variant = &.{},

    /// What functions take and return, checked once everything's laid out.
    by_value: std.ArrayList(ByValue) = .empty,
    defines: []const []const u8 = &.{},
    defined: []const []const u8 = &.{},

    /// Every variant.
    everywhere: Unit.Variants = undefined,

    /// Each function in a struct or opaque that takes it as `this`, by the type it's in.
    this_of: std.AutoHashMapUnmanaged(Unit.DeclId, Unit.DeclId) = .empty,

    /// Each struct's or opaque's functions that take `this`, its base's included once `inherit` runs.
    members: std.AutoHashMapUnmanaged(Unit.DeclId, std.ArrayList(Unit.DeclId)) = .empty,

    /// Names in attributes with a field to check later.
    names: std.ArrayList(struct { file: u32, at: u32, name: Unit.Named }) = .empty,

    /// What's being lowered, for errors with no better place.
    current: Unit.DeclId = undefined,

    /// Reports a problem, but only once.
    pub fn fail(c: *Checker, file: u32, at: u32, comptime fmt: []const u8, args: anytype) Error!void {
        const message = try std.fmt.allocPrint(c.a, fmt, args);
        for (c.diagnostics.items) |d| if (d.file == file and d.at == at and std.mem.eql(u8, d.message, message)) return;
        try c.diagnostics.append(c.a, .{ .file = file, .at = at, .message = message });
    }

    // Collecting

    fn collectFile(c: *Checker, file: u32, ast: Ast) Error!void {
        var uses: std.ArrayList(Ast.Path) = .empty;
        for (ast.items) |item| if (item.kind == .use) try uses.append(c.a, item.kind.use);
        // Skry's own are everywhere
        try uses.append(c.a, &.{"Skry"});
        var scope: Scope = .{ .path = &.{}, .uses = uses.items, .only = c.everywhere, .visibility = if (c.inputs[file].private) .private else .public };
        const at: u32 = @intCast(c.namespaces.items.len);
        try c.namespaces.append(c.a, .{ .item = null, .file = file, .scope = scope });
        try c.collectItems(file, &scope, ast.items, at);
    }

    fn collectItems(c: *Checker, file: u32, scope: *Scope, items: []const Ast.Item, in: u32) Error!void {
        var at = in;
        for (items) |*item| switch (item.kind) {
            .namespace => |ns| {
                const inner = try join(c.a, scope.path, ns.name);
                const lowered = try attributes.lower(c, file, scope.*, item.attributes, null, scope.only);
                const visibility = item.visibility orelse scope.visibility;
                var table = scope.table;
                for (item.attributes) |a| if (a.name.len == 1 and std.mem.eql(u8, a.name[0], "Loads")) {
                    if (ns.items == null) try c.fail(file, a.at, "a table needs braces, like namespace Device {{ ... }}", .{});
                    var at_ns = scope.*;
                    at_ns.only = lowered.only;
                    at_ns.visibility = visibility;
                    table = try c.add(.{ .table = a }, file, at_ns, ns.name, item.at);
                }
                const inside_at: u32 = @intCast(c.namespaces.items.len);
                try c.namespaces.append(c.a, .{ .item = item, .file = file, .scope = scope.*, .name = try std.mem.join(c.a, ".", inner), .parent = at });
                if (ns.items) |inside| {
                    var nested: Scope = .{ .path = inner, .uses = scope.uses, .only = lowered.only, .visibility = visibility, .table = table };
                    try c.collectItems(file, &nested, inside, inside_at);
                } else {
                    scope.path = inner;
                    scope.only = lowered.only;
                    scope.visibility = visibility;
                    at = inside_at;
                }
            },
            .targets => try c.tagged.append(c.a, .{ .item = item, .file = file, .scope = scope.* }),
            .use, .define => {},
            .code => if (!c.inputs[file].outside) try c.namespaces.items[at].code.append(c.a, item),
            .field => try c.fail(file, item.at, "fields can only go in a struct, union or bitfield", .{}),
            else => {
                if (item.kind == .container and item.kind.container.extends) {
                    try c.extends.append(c.a, .{ .item = item, .file = file, .scope = scope.* });
                    continue;
                }
                const name = itemName(item) orelse continue;
                try c.inLibrary(file, scope.path, name, item.at);
                var its = scope.*;
                its.visibility = item.visibility orelse scope.visibility;
                // What another library's file keeps to itself isn't given
                if (c.inputs[file].outside) switch (its.visibility) {
                    .public => {},
                    .internal => {},
                    .private => {
                        try c.private_in.put(c.a, try dotted(c.a, scope.path, name), file);
                        continue;
                    },
                };
                var filled: Filled = .fresh;
                const id = try c.addFilling(.{ .item = item }, file, its, name, item.at, &filled);
                if (filled == .fresh) try c.namespaces.items[at].decls.append(c.a, id);
                if (filled == .absorbed) continue;
                switch (item.kind) {
                    .container => |x| try c.collectMembers(file, its, item, name, id, x.members),
                    .opaque_ => |x| try c.collectMembers(file, its, item, name, id, x.members),
                    else => {},
                }
            },
        };
    }

    /// Fails a declaration outside its library's namespace, except in the prelude.
    fn inLibrary(c: *Checker, file: u32, path: Ast.Path, name: Ast.Path, at: u32) Error!void {
        const library = c.name orelse return;
        var parts = std.mem.splitScalar(u8, library, '.');
        var i: usize = 0;
        while (parts.next()) |part| : (i += 1) {
            const there = if (i < path.len) path[i] else if (i - path.len + 1 < name.len) name[i - path.len] else null;
            if (there) |p| if (std.mem.eql(u8, p, part)) continue;
            return c.fail(file, at, "{s} is outside namespace {s}, its library's", .{ name[name.len - 1], library });
        }
    }

    /// Finds the struct `x` extends, and collects what it adds.
    fn extend(c: *Checker, x: Extend) Error!void {
        const written = x.item.kind.container;
        const at = x.item.at;
        var scope = x.scope;
        // Any struct it sees will do
        scope.visibility = .private;
        const id = if (c.inputs[x.file].outside)
            // Its own check says what's wrong with it
            try values.quietly(c, x.file, scope, at, written.name) orelse return
        else
            try c.lookup(x.file, scope, at, written.name) orelse return;
        const d = c.decls.items[@backingInt(id)];
        const p = c.pending.items[@backingInt(id)];
        if (p.item == .imported) return c.fail(x.file, at, "{s} is another library's, so it can't be extended here", .{d.name});
        if (p.item != .item or p.item.item.kind != .container or p.item.item.kind.container.keyword != .struct_) return c.fail(x.file, at, "{s} isn't a struct, so it can't be extended", .{d.name});
        if (p.item.item.kind.container.generics.len > 0) return c.fail(x.file, at, "{s} is generic, so it can't be extended", .{d.name});
        scope.visibility = d.visibility;
        scope.of = p.scope.path;
        scope.only = try targets.both(c, p.scope.only, scope.only);
        const got = try c.extended.getOrPut(c.a, id);
        if (!got.found_existing) got.value_ptr.* = .empty;
        try got.value_ptr.append(c.a, .{ .item = x.item, .file = x.file, .scope = scope });
        try c.collectInside(x.file, scope, x.item, id, written.members);
    }

    /// A struct's or opaque's members as declarations.
    fn collectMembers(c: *Checker, file: u32, scope: Scope, item: *const Ast.Item, name: Ast.Path, of: Unit.DeclId, members: []const Ast.Item) Error!void {
        const inside: Scope = .{ .path = try join(c.a, scope.path, name), .uses = scope.uses, .only = scope.only, .visibility = scope.visibility, .table = scope.table };
        try c.collectInside(file, inside, item, of, members);
    }

    /// Its functions take it as `this`, unless they're static.
    fn collectInside(c: *Checker, file: u32, inside: Scope, item: *const Ast.Item, of: Unit.DeclId, members: []const Ast.Item) Error!void {
        const is_opaque = item.kind == .opaque_;
        const has_functions = is_opaque or item.kind.container.keyword == .struct_;
        const generic = !is_opaque and item.kind.container.generics.len > 0;
        for (members) |*m| switch (m.kind) {
            .field => if (is_opaque) try c.collectField(file, inside, m, of),
            .constant => _ = try c.add(.{ .item = m }, file, inside, &.{m.kind.constant.name}, m.at),
            .function, .static => {
                if (!has_functions) {
                    try c.fail(file, m.at, "only a struct or opaque can have functions and statics", .{});
                    continue;
                }
                if (generic) {
                    try c.fail(file, m.at, "a generic struct can't have functions or statics", .{});
                    continue;
                }
                if (m.kind == .function) if (m.kind.function.default) |e| try c.fail(file, e.at, "only a trait's functions can have defaults", .{});
                const id = try c.add(.{ .item = m }, file, inside, itemName(m).?, m.at);
                if (m.kind == .static or m.kind.function.is_static) continue;
                try c.addMember(of, id);
            },
            else => try c.fail(file, m.at, "only fields, constants, statics and functions can go in a struct", .{}),
        };
    }

    /// An opaque's field, as functions that get and set it and a static with where it is.
    fn collectField(c: *Checker, file: u32, inside: Scope, m: *const Ast.Item, of: Unit.DeclId) Error!void {
        const name = m.kind.field.name;
        const count = c.decls.items.len;
        const get = try c.add(.{ .field = .{ .item = m } }, file, inside, &.{name}, m.at);
        // Declared twice, which has failed already
        if (@backingInt(get) != count) return;
        const place_ = try c.add(.{ .field_place = get }, file, inside, &.{try std.fmt.allocPrint(c.a, "{s}_place", .{name})}, m.at);
        c.pending.items[@backingInt(get)].item.field.place = place_;
        try c.addMember(of, get);
    }

    /// Adds what sets the field that function `id` gets, unless it's an opaque in the opaque.
    fn addSet(c: *Checker, id: Unit.DeclId) Error!void {
        const d = c.decls.items[@backingInt(id)];
        const p = c.pending.items[@backingInt(id)];
        if (p.item != .field or d.kind.function.found.field.does != .gets) return;
        const m = p.item.field.item;
        var inside = p.scope;
        inside.path = inside.path[0 .. inside.path.len - 1];
        const set = try c.add(.{ .field_set = id }, p.file, inside, &.{try std.fmt.allocPrint(c.a, "{s}_set", .{m.kind.field.name})}, m.at);
        try c.addMember(c.this_of.get(id).?, set);
    }

    /// Makes `id` one of `of`'s functions that take `this`.
    fn addMember(c: *Checker, of: Unit.DeclId, id: Unit.DeclId) Error!void {
        try c.this_of.put(c.a, id, of);
        const got = try c.members.getOrPut(c.a, of);
        if (!got.found_existing) got.value_ptr.* = .empty;
        try got.value_ptr.append(c.a, id);
    }

    /// Gives each function and static the type it's in, by its name.
    fn findOwners(c: *Checker) Error!void {
        for (c.decls.items, 0..) |*d, i| {
            if (d.owner != null or (d.kind != .function and d.kind != .static)) continue;
            const dot = std.mem.lastIndexOfScalar(u8, d.name, '.') orelse continue;
            d.owner = c.this_of.get(@fromBackingInt(@intCast(i))) orelse for ([_]Unit.Visibility{ .private, .internal, .public }) |visibility| {
                const of = c.by_name.get(try c.nameKey(visibility, d.source.file, d.name[0..dot])) orelse continue;
                switch (c.decls.items[@backingInt(of)].kind) {
                    .@"struct", .@"union", .@"opaque" => break of,
                    else => {},
                }
            } else null;
        }
    }

    /// `sig` taking a pointer to `of` first, as `this`.
    fn withThis(c: *Checker, p: Pending, sig: Unit.Signature, of: Unit.DeclId) Error!Unit.Signature {
        for (sig.params) |x| if (std.mem.eql(u8, x.name, "this")) try c.fail(p.file, c.decls.items[@backingInt(c.current)].source.at, "a function in a type takes it as `this`, so a parameter can't have that name", .{});
        const params = try c.a.alloc(Unit.Param, sig.params.len + 1);
        params[0] = .{ .name = "this", .type = try c.pointerTo(try c.intern(.{ .decl = of }), false) };
        @memcpy(params[1..], sig.params);
        var out = sig;
        out.params = params;
        return out;
    }

    /// An opaque's base, which has to be an opaque too.
    fn opaqueBase(c: *Checker, p: Pending, written: *const Ast.Type) Error!Unit.TypeId {
        const t = try c.typeOf(p, written, null);
        const is_opaque = switch (c.types.items[@backingInt(t)]) {
            .decl => |d| blk: {
                try c.lower(d);
                break :blk c.decls.items[@backingInt(d)].kind == .@"opaque";
            },
            else => false,
        };
        if (!is_opaque) try c.fail(p.file, written.at, "an opaque's base has to be an opaque", .{});
        return t;
    }

    fn add(c: *Checker, item: Pending.Item, file: u32, scope: Scope, name: Ast.Path, at: u32) Error!Unit.DeclId {
        return c.addAs(try dotted(c.a, scope.of orelse scope.path, name), item, file, scope, name, at, null);
    }

    /// What `addFilling` did with a declaration whose name was taken.
    const Filled = enum {
        fresh,

        /// It filled an extern one, which is now it, so its members are collected.
        filled,

        /// It was extern and is filled by the one there, or it was declared twice.
        absorbed,
    };

    /// Like `add`, where an extern declaration and one with a body, in one library, are one.
    fn addFilling(c: *Checker, item: Pending.Item, file: u32, scope: Scope, name: Ast.Path, at: u32, filled: *Filled) Error!Unit.DeclId {
        return c.addAs(try std.mem.join(c.a, ".", try join(c.a, scope.path, name)), item, file, scope, name, at, filled);
    }

    fn isExtern(item: Pending.Item) bool {
        if (item != .item) return false;
        return switch (item.item.kind) {
            .container => |x| x.external,
            .enumeration => |x| x.external,
            else => false,
        };
    }

    /// One item of `external`'s doc and attributes and `full`'s body.
    fn joined(c: *Checker, external: *const Ast.Item, full: *const Ast.Item) Error!*const Ast.Item {
        const out = try c.a.create(Ast.Item);
        out.* = full.*;
        if (out.doc == null) out.doc = external.doc;
        out.attributes = try std.mem.concat(c.a, Ast.Attribute, &.{ external.attributes, full.attributes });
        return out;
    }

    /// Like `add`, with the full name given. With `filled`, an extern one and one with a body are one.
    fn addAs(c: *Checker, full: []const u8, item: Pending.Item, file: u32, scope: Scope, name: Ast.Path, at: u32, filled: ?*Filled) Error!Unit.DeclId {
        const id: Unit.DeclId = @fromBackingInt(@intCast(c.pending.items.len));
        try c.mark(scope.visibility, file, full);
        const is_attribute = item == .item and item.item.kind == .attribute;
        const locates = is_attribute and for (item.item.attributes) |a| {
            if (a.name.len == 1 and std.mem.eql(u8, a.name[0], "Locates")) break true;
        } else false;
        for ([_]*std.hash_map.String(Unit.DeclId){ &c.by_name, &c.attributes }, [_]bool{ !is_attribute or locates, is_attribute }) |names, has| if (has) {
            // In one file, a name can only be used once, and in one library, once outside a file
            const got = try names.getOrPut(c.a, try c.nameKey(scope.visibility, file, full));
            const other = try c.clash(names, scope.visibility, file, full);
            if (got.found_existing or other != null) {
                if (!got.found_existing) got.value_ptr.* = other.?;
                const was = got.value_ptr.*;
                if (filled) |f| {
                    f.* = .absorbed;
                    const p = &c.pending.items[@backingInt(was)];
                    const now_extern = isExtern(item);
                    const reaches = c.libraryOf(p.file) == c.libraryOf(file);
                    if (isExtern(p.item) != now_extern and p.item == .item and reaches) {
                        // It stays where the extern one is, with the full one's body
                        const d = &c.decls.items[@backingInt(was)];
                        if (now_extern) {
                            p.item = .{ .item = try c.joined(item.item, p.item.item) };
                            d.source = .{ .file = file, .at = at };
                            d.visibility = scope.visibility;
                            p.scope.visibility = scope.visibility;
                        } else {
                            var inner = scope;
                            inner.path = try join(c.a, scope.path, name);
                            inner.visibility = p.scope.visibility;
                            p.* = .{ .item = .{ .item = try c.joined(p.item.item, item.item) }, .file = file, .scope = inner };
                            f.* = .filled;
                        }
                        return was;
                    }
                }
                try c.fail(file, at, "{s} is declared twice", .{full});
                return was;
            }
            got.value_ptr.* = id;
        }
        // What's inside sees its own name first
        var inner = scope;
        inner.path = try join(c.a, scope.path, name);
        try c.pending.append(c.a, .{ .item = item, .file = file, .scope = inner });
        try c.decls.append(c.a, .{ .name = full, .source = .{ .file = file, .at = at }, .only = scope.only, .visibility = scope.visibility, .kind = .{ .@"opaque" = .{} } });
        return id;
    }

    /// The library `file` is in, or null for the unit's own.
    fn libraryOf(c: *const Checker, file: u32) ?u32 {
        return c.files[file].library;
    }

    /// Makes another library's declaration seen by name, as `addAs` does for one collected.
    pub fn seen(c: *Checker, id: Unit.DeclId, d: Unit.Decl) Error!void {
        if (d.instance) |i| {
            try c.by_name.put(c.a, d.name, id);
            try c.instances.put(c.a, try generics.instanceKey(c, i.of, i.args), id);
            return;
        }
        try c.mark(d.visibility, d.source.file, d.name);
        const key = try c.nameKey(d.visibility, d.source.file, d.name);
        const is_attribute = d.kind == .attribute;
        if (is_attribute) try c.attributes.put(c.a, key, id);
        if (!is_attribute or d.kind.attribute.locates) try c.by_name.put(c.a, key, id);
        // Its type's functions that take it, for those that inherit them
        if (d.kind != .function) return;
        const params = d.kind.function.signature.params;
        if (params.len == 0 or !std.mem.eql(u8, params[0].name, "this")) return;
        const of = switch (c.types.items[@backingInt(params[0].type)]) {
            .pointer => |ptr| switch (c.types.items[@backingInt(ptr.child)]) {
                .decl => |x| x,
                else => return,
            },
            else => return,
        };
        const owner = c.decls.items[@backingInt(of)].name;
        if (!(d.name.len > owner.len and std.mem.startsWith(u8, d.name, owner) and d.name[owner.len] == '.')) return;
        try c.this_of.put(c.a, id, of);
        const got = try c.members.getOrPut(c.a, of);
        if (!got.found_existing) got.value_ptr.* = .empty;
        try got.value_ptr.append(c.a, id);
    }

    /// The key for a name in `file`: a private one with its file first, an internal one with its library.
    fn nameKey(c: *const Checker, visibility: Unit.Visibility, file: u32, full: []const u8) Error![]const u8 {
        return switch (visibility) {
            .public => full,
            .internal => c.internally(c.libraryOf(file), full),
            .private => std.fmt.allocPrint(c.a, "{d}:{s}", .{ file, full }),
        };
    }

    fn internally(c: *const Checker, library: ?u32, full: []const u8) Error![]const u8 {
        return if (library) |l| std.fmt.allocPrint(c.a, "L{d}:{s}", .{ l, full }) else std.fmt.allocPrint(c.a, "L:{s}", .{full});
    }

    fn mark(c: *Checker, visibility: Unit.Visibility, file: u32, full: []const u8) Error!void {
        switch (visibility) {
            .public => {},
            .internal => try c.internal_in.put(c.a, full, c.libraryOf(file)),
            .private => try c.private_in.put(c.a, full, file),
        }
    }

    /// Another of `full` that `file` would see as well: in its own file, or in its library outside a file.
    fn clash(c: *const Checker, names: *const std.hash_map.String(Unit.DeclId), visibility: Unit.Visibility, file: u32, full: []const u8) Error!?Unit.DeclId {
        const library = c.libraryOf(file);
        for ([_]Unit.Visibility{ .public, .internal, .private }) |v| {
            if (v == visibility) continue;
            const id = names.get(try c.nameKey(v, file, full)) orelse continue;
            const d = c.decls.items[@backingInt(id)];
            const same = if (v == .private or visibility == .private) d.source.file == file else c.libraryOf(d.source.file) == library;
            if (same) return id;
        }
        return null;
    }

    fn itemName(item: *const Ast.Item) ?Ast.Path {
        return switch (item.kind) {
            .container => |x| x.name,
            .enumeration => |x| x.name,
            .thin => |x| x.name,
            .alias => |x| x.name,
            .opaque_ => |x| x.name,
            .function => |x| x.name,
            .interface => |x| x.name,
            .constant => |*x| (&x.name)[0..1],
            .static => |*x| (&x.name)[0..1],
            .attribute => |*x| (&x.name)[0..1],
            else => null,
        };
    }

    // Lowering

    /// Lowers `id` if it isn't done yet.
    pub fn lower(c: *Checker, id: Unit.DeclId) Error!void {
        const p = &c.pending.items[@backingInt(id)];
        switch (p.state) {
            .done => return,
            .lowering => {
                const d = &c.decls.items[@backingInt(id)];
                return c.fail(p.file, d.source.at, "{s} depends on itself", .{d.name});
            },
            .waiting => {},
        }
        p.state = .lowering;
        const saved = c.current;
        defer c.current = saved;
        c.current = id;
        const pending = p.*;
        if (pending.item == .substitute) {
            const made = try generics.substituted(c, id, pending.item.substitute);
            c.decls.items[@backingInt(id)] = made;
            c.pending.items[@backingInt(id)].state = .done;
            return;
        }
        // Attributes first, as they say where it is
        var lowered: attributes.Lowered = .{ .only = pending.scope.only };
        switch (pending.item) {
            .item => |item| {
                lowered = try attributes.lower(c, pending.file, pending.scope, item.attributes, place(item), pending.scope.only);
                c.decls.items[@backingInt(id)].doc = item.doc;
            },
            .instance, .trait_table => |of| {
                const d = c.decls.items[@backingInt(of)];
                const found = try calls.found(c, d, null, false);
                lowered.only = d.only;
                if (found) |f| lowered.list = d.attributes[f.located..][0..1];
                c.decls.items[@backingInt(id)].doc = if (pending.item == .instance) "The one there is." else "Its functions, by slot.";
            },
            .field => |f| {
                lowered = try attributes.lower(c, pending.file, pending.scope, f.item.attributes, .field, pending.scope.only);
                c.decls.items[@backingInt(id)].doc = f.item.doc;
            },
            .field_place, .field_set => |of| {
                try c.lower(of);
                const d = c.decls.items[@backingInt(of)];
                lowered.only = d.only;
                if (pending.item == .field_place) for (d.attributes, 0..) |a, i| if (c.finds(a)) {
                    lowered.list = d.attributes[i..][0..1];
                    break;
                }
            },
            .inline_type, .table => {},
            .substitute, .imported => unreachable,
        }
        c.decls.items[@backingInt(id)].only = lowered.only;
        c.decls.items[@backingInt(id)].attributes = lowered.list;
        var kind = try c.lowerKind(pending);
        if (kind == .attribute) {
            kind.attribute.on = lowered.on;
            kind.attribute.within = lowered.within;
            kind.attribute.locates = lowered.locates;
            // Finding things takes code, so a name makes no sense here
            if (lowered.locates) for (kind.attribute.fields) |f| if (c.isNamed(f.type.?))
                try c.fail(f.source.file, f.source.at, "an attribute that Locates can't have a name", .{});
        }
        c.decls.items[@backingInt(id)].kind = kind;
        c.pending.items[@backingInt(id)].state = .done;
        try c.addInstance(id);
        try c.addTable(id);
        try c.addSet(id);
    }

    /// Adds `S.instance` for a struct that's found.
    fn addInstance(c: *Checker, id: Unit.DeclId) Error!void {
        const d = c.decls.items[@backingInt(id)];
        if (d.kind != .@"struct" or d.instance != null) return;
        const a = for (d.attributes) |a| {
            if (c.finds(a)) break a;
        } else return;
        if (d.generics.len > 0) return c.fail(a.source.file, a.source.at, "{s} is generic, so it needs its arguments", .{d.name});
        for (d.kind.@"struct".fields) |f| if (std.mem.eql(u8, f.name, "instance")) return c.fail(f.source.file, f.source.at, "{s}.instance is where the one there is is found, so a field can't have its name", .{d.name});
        const p = c.pending.items[@backingInt(id)];
        _ = try c.add(.{ .instance = id }, p.file, p.scope, &.{"instance"}, a.source.at);
    }

    /// Adds `S_table` for a Virtual trait that's found.
    fn addTable(c: *Checker, id: Unit.DeclId) Error!void {
        const d = c.decls.items[@backingInt(id)];
        if (d.kind != .trait or d.instance != null) return;
        const a = for (d.attributes) |a| {
            if (c.finds(a)) break a;
        } else return;
        if (d.kind.trait.dispatch != .virtual) return c.fail(a.source.file, a.source.at, "only a Virtual trait's table can be found", .{});
        if (d.generics.len > 0) return c.fail(a.source.file, a.source.at, "{s} is generic, so its table can't be found", .{d.name});
        const p = c.pending.items[@backingInt(id)];
        const full = try std.fmt.allocPrint(c.a, "{s}_table", .{d.name});
        const last = full[if (std.mem.lastIndexOfScalar(u8, full, '.')) |i| i + 1 else 0..];
        _ = try c.addAs(full, .{ .trait_table = id }, p.file, p.scope, try c.a.dupe([]const u8, &.{last}), a.source.at, null);
    }

    /// Whether `a` finds what it's on.
    fn finds(c: *const Checker, a: Unit.Attribute) bool {
        return c.decls.items[@backingInt(a.decl)].kind.attribute.locates;
    }

    fn isOpaque(c: *Checker, t: Unit.TypeId) bool {
        return switch (c.resolved(t)) {
            .decl => |d| c.decls.items[@backingInt(d)].kind == .@"opaque",
            else => false,
        };
    }

    /// The function that gets or sets the opaque's field `m`, or the static with where it is.
    fn fieldKind(c: *Checker, p: Pending, m: *const Ast.Item, item: Pending.Item) Error!Unit.Decl.Kind {
        const f = m.kind.field;
        const place_ = switch (item) {
            .field => |x| x.place,
            .field_place => return .{ .static = .{ .type = try c.intern(.{ .decl = c.by_name.get("Skry.FieldPlace").? }), .found = .{ .located = 0 }, .instance = true } },
            .field_set => |of| c.pending.items[@backingInt(of)].item.field.place,
            else => unreachable,
        };
        const t = f.type orelse {
            try c.fail(p.file, m.at, "{s} needs a type, like {s}: u32", .{ f.name, f.name });
            return error.CheckFailed;
        };
        const sets = item == .field_set;
        if (!sets) {
            if (f.default) |e| try c.fail(p.file, e.at, "an opaque's field can't have a default", .{});
            if (f.width != null or f.bits != null) try c.fail(p.file, m.at, "an opaque's field can't have a width", .{});
            if (c.attributeNamed(c.declAttributes(), "Skry.BigEndian") != null) try c.fail(p.file, m.at, "only a struct's or union's field can be big endian", .{});
            for (c.declAttributes()) |a| {
                if (c.finds(a)) break;
            } else {
                try c.fail(p.file, m.at, "an opaque's field has to be found, by an attribute that Locates", .{});
                return error.CheckFailed;
            }
        }
        var sig = try c.signature(p, &.{}, false, t, .c);
        var does: @FieldType(Unit.Access, "does") = if (sets) .sets else .gets;
        if (c.isOpaque(sig.ret)) {
            sig.ret = try c.pointerTo(sig.ret, false);
            does = .points;
        }
        const plain = switch (c.resolved(sig.ret)) {
            .optional => |x| c.resolved(x),
            else => |x| x,
        };
        switch (plain) {
            .array => try c.fail(p.file, t.at, "an opaque's field can't be an array, only a struct with one", .{}),
            .void => try c.fail(p.file, t.at, "a field isn't void", .{}),
            .decl => |d| if (c.decls.items[@backingInt(d)].kind == .@"opaque") try c.fail(p.file, t.at, "an opaque in an opaque can't be optional", .{}),
            // Setting one would leave it pointing at what's only lent
            .string, .slice, .function, .error_union => try c.fail(p.file, t.at, "an opaque's field can't be a string, slice, fn or error, as those are laid out as Skry's own", .{}),
            else => {},
        }
        if (sets) sig = .{ .params = try c.a.dupe(Unit.Param, &.{.{ .name = "value", .type = sig.ret }}), .ret = try c.intern(.void) };
        return .{ .function = .{ .signature = try c.withThis(p, sig, c.this_of.get(c.current).?), .found = .{ .field = .{ .place = place_, .does = does } } } };
    }

    /// Whether `t` is a `name`, an optional one or a list.
    fn isNamed(c: *Checker, t: Unit.TypeId) bool {
        return switch (c.resolved(t)) {
            .name => true,
            .optional => |child| c.isNamed(child),
            .slice => |s| c.isNamed(s.child),
            else => false,
        };
    }

    /// Whether a tool has to make anything in `ns`.
    fn makes(c: *Checker, ns: *const Namespace) bool {
        for (ns.decls.items) |id| switch (c.pending.items[@backingInt(id)].item) {
            .item => |item| switch (item.kind) {
                .function => |f| if (f.code != null) return true,
                .static => |s| if (s.default != null) return true,
                else => {},
            },
            else => {},
        };
        return false;
    }

    /// Lowers the attributes on target tags.
    fn lowerTags(c: *Checker) Error!void {
        const sets = try c.a.dupe(Unit.Targets, c.targets);
        for (c.tagged.items) |t| for (sets) |*set| {
            if (set.source.file != t.file or set.source.at != t.item.at) continue;
            const tags = try c.a.dupe(Unit.Tag, set.tags);
            for (tags, t.item.kind.targets.tags) |*tag, written| {
                for (written.attributes) |a| if (a.name.len == 1 and std.mem.eql(u8, a.name[0], "Only")) try c.fail(t.file, a.at, "where a tag runs goes after it, like {s}: x64", .{written.name});
                tag.attributes = (try attributes.lower(c, t.file, t.scope, try std.mem.concat(c.a, Ast.Attribute, &.{ written.attributes, written.inherited }), .tag, t.scope.only)).list;
            }
            set.tags = tags;
        }
        c.targets = sets;
    }

    /// Lowers the namespaces a tool needs to see.
    fn lowerNamespaces(c: *Checker) Error![]const Unit.Namespace {
        var out: std.ArrayList(Unit.Namespace) = .empty;
        // Where each one ended up in `out`
        const places = try c.a.alloc(?u32, c.namespaces.items.len);
        for (c.namespaces.items, places) |*ns, *to| {
            const lowered: attributes.Lowered = if (ns.item) |item| try attributes.lower(c, ns.file, ns.scope, item.attributes, .namespace, ns.scope.only) else .{ .only = ns.scope.only };
            const parent = if (ns.parent) |p| places[p] else null;
            ns.used = !c.inputs[ns.file].outside and (ns.code.items.len > 0 or lowered.list.len > 0 or c.makes(ns) or if (ns.parent) |p| c.namespaces.items[p].used else false);
            to.* = null;
            if (!ns.used) continue;
            to.* = @intCast(out.items.len);
            const code = try c.a.alloc(Unit.Code, ns.code.items.len);
            for (ns.code.items, code) |item, *x| {
                const its = try attributes.lower(c, ns.file, ns.scope, item.attributes, .code, lowered.only);
                x.* = codeOf(item.kind.code, ns.file, its.only);
                x.doc = item.doc;
                x.attributes = its.list;
            }
            try out.append(c.a, .{
                .name = ns.name,
                .doc = if (ns.item) |item| item.doc else null,
                .source = .{ .file = ns.file, .at = if (ns.item) |item| item.at else 0 },
                .parent = parent,
                .only = lowered.only,
                .attributes = lowered.list,
                .decls = ns.decls.items,
                .code = code,
            });
        }
        return out.items;
    }

    fn codeOf(x: Ast.Code, file: u32, only: Unit.Variants) Unit.Code {
        return .{ .language = x.language, .text = x.text, .source = .{ .file = file, .at = x.at }, .only = only };
    }

    fn place(item: *const Ast.Item) Unit.Place {
        return switch (item.kind) {
            .container => |x| switch (x.keyword) {
                .struct_ => .@"struct",
                .union_ => .@"union",
                .bitfield => .bitfield,
            },
            .enumeration => |x| if (x.keyword == .enum_) .@"enum" else .@"error",
            .thin => .thin,
            .alias => .alias,
            .opaque_ => .@"opaque",
            .constant => .@"const",
            .function => .@"fn",
            .static => .static,
            .interface => .trait,
            .attribute => .attribute,
            else => unreachable,
        };
    }

    /// Which variants the current declaration is on.
    fn here(c: *Checker) Unit.Variants {
        return c.decls.items[@backingInt(c.current)].only;
    }

    fn lowerKind(c: *Checker, p: Pending) Error!Unit.Decl.Kind {
        const item = switch (p.item) {
            .item => |item| item,
            .inline_type => |t| return switch (t.kind) {
                .container => |x| c.container(p, x),
                .enumeration => |x| c.enumeration(p, x.*),
                else => unreachable,
            },
            .table => |a| return calls.table(c, p, a),
            .instance => |of| return .{ .static = .{ .type = try c.intern(.{ .decl = of }), .found = .{ .located = 0 }, .instance = true } },
            .trait_table => |of| return .{ .static = .{ .type = try c.intern(.{ .decl = of }), .found = .{ .located = 0 }, .instance = true, .table = true } },
            .field => |f| return c.fieldKind(p, f.item, p.item),
            .field_place, .field_set => |of| return c.fieldKind(p, c.pending.items[@backingInt(of)].item.field.item, p.item),
            .substitute, .imported => unreachable,
        };
        return switch (item.kind) {
            .container => |*x| c.container(p, x),
            .enumeration => |x| c.enumeration(p, x),
            .thin => |x| .{ .thin = .{ .backing = try c.thinBacking(p, x.backing) } },
            .alias => |x| .{ .alias = try c.aliased(p, x.type) },
            .opaque_ => |x| .{ .@"opaque" = .{ .base = if (x.base) |b| try c.opaqueBase(p, b) else null } },
            .constant => |x| blk: {
                const t = try c.typeOf(p, x.type, null);
                break :blk .{ .constant = .{ .type = t, .value = try values.of(c, p.file, p.scope, x.value, t) } };
            },
            .function => |x| if (x.generics.len > 0) {
                try c.fail(p.file, x.generics[0].at, "only a trait's functions can be generic", .{});
                return error.CheckFailed;
            } else blk: {
                const written = try c.signature(p, x.params, x.variadic, x.ret, try calls.convention(c, c.declAttributes()) orelse .c);
                const sig = if (c.this_of.get(c.current)) |of| try c.withThis(p, written, of) else written;
                const found: Unit.Found = found: {
                    const d = c.decls.items[@backingInt(c.current)];
                    if (x.code == null and p.scope.table == null and !calls.isFound(c, d)) {
                        const symbol = try c.a.dupe(u8, d.name);
                        std.mem.replaceScalar(u8, symbol, '.', '_');
                        if (x.variadic) try c.fail(p.file, d.source.at, "a function the code gives can't be variadic", .{});
                        break :found .{ .given = symbol };
                    }
                    const found = try calls.found(c, d, p.scope.table, x.code != null) orelse undefined;
                    if (found == .slot) {
                        const at = d.attributes[found.slot.attribute].source;
                        if (c.this_of.get(c.current) == null) try c.fail(at.file, at.at, "only a function that takes its object can have a Slot, in a type and not static", .{});
                        if (x.variadic) try c.fail(at.file, at.at, "a function with a Slot can't be variadic", .{});
                    }
                    if (found == .entry and (x.params.len > 0 or x.variadic)) try c.fail(p.file, c.decls.items[@backingInt(c.current)].source.at, "an entry takes nothing", .{});
                    break :found found;
                };
                break :blk .{ .function = .{
                    .signature = sig,
                    .found = found,
                    .after = if (c.this_of.get(c.current) != null and !x.variadic and calls.isMember(c, found) and c.types.items[@backingInt(sig.ret)] != .void) try calls.afterSelf(c, sig) else null,
                    .code = if (c.inputs[p.file].outside) null else if (x.code) |code| codeOf(code, p.file, c.here()) else null,
                } };
            },
            .static => |x| blk: {
                const found = try calls.found(c, c.decls.items[@backingInt(c.current)], null, x.default != null);
                if (x.default) |e| if (found != null and found.? != .made) try c.fail(p.file, e.at, "a static with a location can't have a value", .{});
                const t = if (x.type) |t| try c.typeOf(p, t, null) else try c.intern(.void);
                break :blk .{ .static = .{
                    .type = t,
                    .found = found orelse undefined,
                    .default = if (c.inputs[p.file].outside) null else if (x.default) |e| try values.of(c, p.file, p.scope, e, t) else null,
                } };
            },
            .interface => |x| c.trait(p, x),
            .attribute => |x| attributes.declaration(c, p, x),
            else => unreachable,
        };
    }

    /// The current declaration's attributes.
    pub fn declAttributes(c: *Checker) []const Unit.Attribute {
        return c.decls.items[@backingInt(c.current)].attributes;
    }

    /// An alias's type, with any calling convention it has.
    fn aliased(c: *Checker, p: Pending, written: *const Ast.Type) Error!Unit.TypeId {
        const t = try c.typeOf(p, written, null);
        const conv = try calls.convention(c, c.declAttributes()) orelse return t;
        var sig = switch (c.types.items[@backingInt(t)]) {
            .function => |s| s,
            .pointer => |ptr| switch (c.types.items[@backingInt(ptr.child)]) {
                .function => |s| s,
                else => null,
            },
            .optional => |o| switch (c.types.items[@backingInt(o)]) {
                .pointer => |ptr| switch (c.types.items[@backingInt(ptr.child)]) {
                    .function => |s| s,
                    else => null,
                },
                else => null,
            },
            else => null,
        } orelse {
            try c.fail(p.file, written.at, "conventions can only go on a function type, like *fn() void", .{});
            return t;
        };
        sig.convention = conv;
        const func = try c.intern(.{ .function = sig });
        return switch (c.types.items[@backingInt(t)]) {
            .function => func,
            .pointer => c.intern(.{ .pointer = .{ .child = func } }),
            .optional => c.intern(.{ .optional = try c.intern(.{ .pointer = .{ .child = func } }) }),
            else => unreachable,
        };
    }

    fn container(c: *Checker, outer: Pending, x: *const Ast.Container) Error!Unit.Decl.Kind {
        const p = try generics.enter(c, outer, x.generics);
        const base = if (x.base) |b| try c.typeOf(p, b, null) else null;
        const more: []const Extend = if (c.extended.get(c.current)) |list| list.items else &.{};
        var all: []const Ast.Item = x.members;
        for (more) |e| all = try std.mem.concat(c.a, Ast.Item, &.{ all, e.item.kind.container.members });
        const big = x.keyword != .bitfield and c.attributeNamed(c.declAttributes(), "Skry.BigEndian") != null;
        if (big and x.keyword == .union_ and base != null) try c.fail(p.file, c.decls.items[@backingInt(c.current)].source.at, "a tagged union can't be big endian", .{});
        var fields: std.ArrayList(Unit.Field) = .empty;
        try c.lowerFields(p, x, base, big, x.members, all, c.here(), &fields);
        if (more.len > 0) {
            const count = fields.items.len;
            try c.declared.put(c.a, c.current, count);
            for (more) |e| {
                var q = p;
                q.file = e.file;
                q.scope = e.scope;
                const around = try targets.both(c, c.here(), e.scope.only);
                if (e.item.attributes.len > 0) {
                    const d = c.decls.items[@backingInt(c.current)];
                    const its = try c.withAdded(q, e.item, d.name, .@"struct", around, d.attributes);
                    c.decls.items[@backingInt(c.current)].attributes = its;
                }
                var added: std.ArrayList(Ast.Item) = .empty;
                for (e.item.kind.container.members) |m| {
                    if (m.kind == .field and m.kind.field.type == null) try c.addToField(q, m, around, fields.items[0..count]) else try added.append(c.a, m);
                }
                try c.lowerFields(q, x, base, big, added.items, all, around, &fields);
            }
            try c.checkAdded(fields.items, count);
        }
        for (fields.items) |f| {
            const t = f.type orelse continue;
            const n = switch (c.types.items[@backingInt(t)]) {
                .array => |arr| arr.count orelse continue,
                else => continue,
            };
            for (fields.items) |s| if (std.mem.eql(u8, s.name, n)) switch (c.resolved(try c.littleOf(s.type orelse continue))) {
                .int, .usize => {},
                else => try c.fail(f.source.file, f.source.at, "{s} uses {s} as its length, but that isn't a whole number", .{ f.name, n }),
            };
        }
        const lowered: Unit.Container = .{ .base = base, .fields = fields.items };
        return switch (x.keyword) {
            .struct_ => .{ .@"struct" = lowered },
            .union_ => .{ .@"union" = lowered },
            .bitfield => .{ .bitfield = lowered },
        };
    }

    /// Puts what's on `m`, a field with no type, on the one of its name in `fields`.
    fn addToField(c: *Checker, p: Pending, m: Ast.Item, around: Unit.Variants, fields: []Unit.Field) Error!void {
        const name = m.kind.field.name;
        const d = c.decls.items[@backingInt(c.current)];
        const to = for (fields) |*x| {
            if (std.mem.eql(u8, x.name, name)) break x;
        } else return c.fail(p.file, m.at, "{s} has no {s}, so it needs a type and an Offset", .{ d.name, name });
        if (m.attributes.len == 0) return c.fail(p.file, m.at, "{s} has a {s} already, so this adds nothing", .{ d.name, name });
        to.attributes = try c.withAdded(p, &m, name, .field, around, to.attributes);
        if (m.doc) |doc| if (to.doc == null) {
            to.doc = doc;
        } else try c.fail(p.file, m.at, "{s} has a doc already", .{name});
    }

    /// `had`, what `name` has, and the attributes an `extend` puts on it with `m`.
    fn withAdded(c: *Checker, p: Pending, m: *const Ast.Item, name: []const u8, where: Unit.Place, around: Unit.Variants, had: []const Unit.Attribute) Error![]const Unit.Attribute {
        const lowered = try attributes.lower(c, p.file, p.scope, m.attributes, where, around);
        if (!std.mem.eql(u64, lowered.only.words, c.here().words)) {
            try c.fail(p.file, m.at, "Only can't be added to {s}, or attributes on only some of its targets", .{name});
            return had;
        }
        for (lowered.list) |a| {
            const its = c.decls.items[@backingInt(a.decl)].name;
            if (std.mem.startsWith(u8, its, "Skry.")) try c.fail(a.source.file, a.source.at, "{s} can't be added to {s}, only a tool's own attributes", .{ its["Skry.".len..], name });
            for (had) |b| if (a.decl == b.decl) try c.fail(a.source.file, a.source.at, "{s} has a {s} already", .{ name, its });
        }
        return std.mem.concat(c.a, Unit.Attribute, &.{ had, lowered.list });
    }

    /// Checks what `extend`s add to the current struct, whose own `count` fields come first.
    fn checkAdded(c: *Checker, fields: []const Unit.Field, count: usize) Error!void {
        const d = c.decls.items[@backingInt(c.current)];
        for (fields[count..], count..) |f, i| {
            if (c.attributeNamed(f.attributes, "Skry.Offset") == null) try c.fail(f.source.file, f.source.at, "{s} needs an Offset, as {s} is laid out already", .{ f.name, d.name });
            for (fields[0..i]) |g| if (std.mem.eql(u8, f.name, g.name) and targets.meet(f.only, g.only)) {
                try c.fail(f.source.file, f.source.at, "{s} has a {s} already", .{ d.name, f.name });
                break;
            }
        }
        for (fields, 0..) |f, i| {
            const full = try std.fmt.allocPrint(c.a, "{s}.{s}", .{ d.name, f.name });
            const id = c.by_name.get(try c.nameKey(d.visibility, d.source.file, full)) orelse continue;
            const p = c.pending.items[@backingInt(id)];
            if (p.item != .item or (i < count and p.scope.of == null)) continue;
            const at = if (i < count) c.decls.items[@backingInt(id)].source else f.source;
            try c.fail(at.file, at.at, "{s} has a {s} already", .{ d.name, f.name });
        }
    }

    /// Lowers `written`'s fields, which are on `around`. `all` has every member of the container.
    fn lowerFields(c: *Checker, p: Pending, x: *const Ast.Container, base: ?Unit.TypeId, big: bool, written_: []const Ast.Item, all: []const Ast.Item, around: Unit.Variants, fields: *std.ArrayList(Unit.Field)) Error!void {
        for (written_) |m| {
            if (m.kind != .field) continue;
            const f = m.kind.field;
            // Only a tag can say nothing's held
            if (f.type == null and (x.keyword != .union_ or base == null)) {
                try c.fail(p.file, m.at, "{s} needs a type, like {s}: u32", .{ f.name, f.name });
                continue;
            }
            if (f.bits != null) try c.fail(p.file, m.at, "write an inline bitfield like `name: bitfield: u32 {{ ... }}`", .{});
            const lowered = try attributes.lower(c, p.file, p.scope, m.attributes, .field, around);
            for (lowered.list) |a| if (c.finds(a)) try c.fail(a.source.file, a.source.at, "only an opaque's field can be found, as {s}'s size is known", .{c.decls.items[@backingInt(c.current)].name});
            var only = lowered.only;
            // With an offset on only some variants, the field's only on those
            if (c.attributeNamed(lowered.list, "Skry.Offset")) |a| {
                var keyed = try targets.none(c);
                for (a.args) |arg| keyed = try targets.either(c, keyed, arg.when orelse break) else only = try targets.both(c, only, keyed);
            }
            const written = if (f.type) |t| try c.fieldType(p, x.keyword, all, m.at, t, f.name) else null;
            const alone = c.attributeNamed(lowered.list, "Skry.BigEndian") != null;
            if (alone and x.keyword == .bitfield) try c.fail(p.file, m.at, "a bitfield's bits have no byte order, so put BigEndian on what has the bitfield", .{});
            const t = if (written != null and (alone or big)) try c.bigEndian(p.file, m.at, written.?, alone) else written;
            const any = if (f.type) |x_| try c.anyIn(p, x_) else null;
            try fields.append(c.a, .{
                .name = f.name,
                .doc = m.doc,
                .source = .{ .file = p.file, .at = m.at },
                .type = t,
                .any = any,
                .width = if (f.width) |w| try c.width(p, w) else null,
                .default = if (f.default) |e| if (t) |ft| try values.of(c, p.file, p.scope, e, ft) else null else if (f.type != null and f.type.?.kind == .any) .{ .fields = &.{} } else null,
                .only = only,
                .attributes = lowered.list,
            });
        }
    }

    /// The attribute of the `any` in `t`, a field's type.
    fn anyIn(c: *Checker, p: Pending, t: *const Ast.Type) Error!?Unit.DeclId {
        return switch (t.kind) {
            .any => |path| {
                const id = try c.lookupAttribute(p.file, p.scope, t.at, path) orelse return null;
                try c.lower(id);
                const d = &c.decls.items[@backingInt(id)];
                if (!d.kind.attribute.on.contains(.@"struct")) try c.fail(p.file, t.at, "{s} doesn't go on a struct", .{d.name});
                return id;
            },
            .optional => |x| c.anyIn(p, x),
            .pointer => |x| c.anyIn(p, x.child),
            .slice => |x| c.anyIn(p, x.child),
            .array => |x| c.anyIn(p, x.child),
            .name, .error_union, .function, .container, .enumeration => null,
        };
    }

    /// `t` as a big-endian file has it. `alone` if it's asked of just this field, so it has to change something.
    fn bigEndian(c: *Checker, file: u32, at: u32, t: Unit.TypeId, alone: bool) Error!Unit.TypeId {
        const bits: u16 = switch (c.resolved(t)) {
            .array => |arr| {
                var out = arr;
                out.child = try c.bigEndian(file, at, arr.child, alone);
                return c.intern(.{ .array = out });
            },
            .int => |i| i.bits,
            .float => |b| b,
            .bool, .utf8 => 8,
            .utf16 => 16,
            .decl => |d| switch (c.decls.items[@backingInt(d)].kind) {
                .@"enum" => |e| c.types.items[@backingInt(e.backing)].int.bits,
                .bitfield => |b| switch (c.resolved(b.base.?)) {
                    .int => |i| i.bits,
                    else => 0,
                },
                .thin => |th| switch (c.resolved(th.backing)) {
                    .int => |i| i.bits,
                    .float => |b| b,
                    else => 0,
                },
                // It says itself
                .@"struct", .@"union" => {
                    if (alone and !c.isBig(d)) try c.fail(file, at, "put BigEndian on {s}, as it's a type of its own", .{c.decls.items[@backingInt(d)].name});
                    return t;
                },
                else => 0,
            },
            .param => {
                try c.fail(file, at, "write it as Skry.Big<T>, as T could be anything", .{});
                return t;
            },
            .void => return t,
            else => 0,
        };
        if (bits == 0) {
            try c.fail(file, at, "only numbers of a fixed size, enums and bitfields can be big endian", .{});
            return t;
        }
        if (bits == 8) {
            if (alone) try c.fail(file, at, "one byte is the same big endian", .{});
            return t;
        }
        return c.bigOf(file, at, t);
    }

    fn isBig(c: *Checker, d: Unit.DeclId) bool {
        const i = c.decls.items[@backingInt(d)].instance orelse return false;
        return std.mem.eql(u8, c.decls.items[@backingInt(i.of)].name, "Skry.Big");
    }

    /// What a `Skry.Big` holds, or `t` itself.
    pub fn littleOf(c: *Checker, t: Unit.TypeId) Error!Unit.TypeId {
        return switch (c.resolved(t)) {
            .decl => |d| if (c.isBig(d)) c.decls.items[@backingInt(d)].instance.?.args[0].type else t,
            else => t,
        };
    }

    /// `Skry.Big<t>`.
    fn bigOf(c: *Checker, file: u32, at: u32, t: Unit.TypeId) Error!Unit.TypeId {
        const args = try c.a.dupe(Unit.Instance.Arg, &.{.{ .type = t }});
        return c.intern(.{ .decl = try generics.made(c, c.by_name.get("Skry.Big").?, args, file, at) });
    }

    /// A field's type. `[count]T` can name a sibling field.
    fn fieldType(c: *Checker, p: Pending, keyword: Ast.Container.Keyword, members: []const Ast.Item, at: u32, t: *const Ast.Type, field: []const u8) Error!Unit.TypeId {
        if (t.kind == .array and t.kind.array.len.kind == .path and t.kind.array.len.kind.path.len == 1) {
            const n = t.kind.array.len.kind.path[0];
            for (members) |m| if (m.kind == .field and std.mem.eql(u8, m.kind.field.name, n)) {
                if (keyword != .struct_) try c.fail(p.file, at, "only a struct's array can use a field as its length", .{});
                return c.intern(.{ .array = .{ .len = 0, .count = n, .child = try c.typeOf(p, t.kind.array.child, field) } });
            }
        }
        return c.typeOf(p, t, field);
    }

    fn width(c: *Checker, p: Pending, e: *const Ast.Expr) Error!?u16 {
        const v = try values.int(c, p.file, p.scope, e) orelse return null;
        if (v < 1 or v > 64) {
            try c.fail(p.file, e.at, "a field is 1 to 64 bits", .{});
            return null;
        }
        return @intCast(v);
    }

    fn enumeration(c: *Checker, p: Pending, x: Ast.Enumeration) Error!Unit.Decl.Kind {
        // Same as C's `int`
        const backing = if (x.backing) |b| try c.typeOf(p, b, null) else try c.intern(.{ .int = .{ .signed = true, .bits = 32 } });
        const whole = switch (c.types.items[@backingInt(backing)]) {
            .int => |i| i,
            else => blk: {
                try c.fail(p.file, x.backing.?.at, "an enum needs a whole number type, like u8", .{});
                break :blk Unit.Type.Int{ .signed = true, .bits = 32 };
            },
        };
        var members: std.ArrayList(Unit.Enum.Member) = .empty;
        const is_error = x.keyword == .error_;
        // 0 means no error
        var next: i128 = if (is_error) 1 else 0;
        for (x.members) |m| {
            const v = if (m.value) |e| try values.int(c, p.file, p.scope, e) orelse next else next;
            if (!fits(v, whole)) try c.fail(p.file, m.at, "{d} doesn't fit {s}{d}", .{ v, if (whole.signed) "i" else "u", whole.bits });
            if (is_error and v == 0) try c.fail(p.file, m.at, "an error can't be 0, as that means no error", .{});
            for (members.items) |o| if (std.mem.eql(u8, o.name, m.name)) try c.fail(p.file, m.at, "{s} is in it twice", .{m.name});
            const lowered = try attributes.lower(c, p.file, p.scope, m.attributes, .member, c.here());
            try members.append(c.a, .{ .name = m.name, .doc = m.doc, .source = .{ .file = p.file, .at = m.at }, .value = v, .only = lowered.only, .attributes = lowered.list });
            next = v + 1;
        }
        const e: Unit.Enum = .{ .backing = backing, .members = members.items };
        return if (x.keyword == .enum_) .{ .@"enum" = e } else .{ .error_set = e };
    }

    fn thinBacking(c: *Checker, p: Pending, t: *const Ast.Type) Error!Unit.TypeId {
        const id = try c.typeOf(p, t, null);
        const ok = switch (c.resolved(id)) {
            .int, .usize, .isize, .float => true,
            .decl => |d| c.decls.items[@backingInt(d)].kind == .@"struct",
            else => false,
        };
        if (!ok) try c.fail(p.file, t.at, "a thin type has to be a number or a struct", .{});
        return id;
    }

    fn trait(c: *Checker, outer: Pending, x: Ast.Interface) Error!Unit.Decl.Kind {
        const outer_ = try generics.enter(c, outer, x.generics);
        const declared = c.declAttributes();
        const at = c.decls.items[@backingInt(c.current)].source;
        var dispatch: Unit.Trait.Dispatch = .object;
        var iid: ?Unit.Guid = null;
        if (c.attributeNamed(declared, "Skry.Iid")) |a| {
            dispatch = .com;
            iid = Unit.Guid.parse(a.args[0].value.string) orelse blk: {
                try c.fail(a.source.file, a.source.at, "an Iid should look like \"00000000-0000-0000-C000-000000000046\"", .{});
                break :blk null;
            };
        }
        if (c.attributeNamed(declared, "Skry.Virtual")) |a| {
            if (dispatch == .com) try c.fail(a.source.file, a.source.at, "a COM interface doesn't need Virtual", .{});
            dispatch = .virtual;
        }
        var p = outer_;
        if (dispatch == .object) p.scope = try generics.lend(c, p.scope);
        var bases: std.ArrayList(Unit.TypeId) = .empty;
        // A table starts with its bases' slots, on each variant
        const next = try c.a.alloc(u32, c.variants.len);
        @memset(next, 0);
        for (x.bases) |b| {
            const id = try c.typeOf(p, b, null);
            const base: ?Unit.Trait = switch (c.types.items[@backingInt(id)]) {
                .decl => |d| blk: {
                    try c.lower(d);
                    break :blk switch (c.decls.items[@backingInt(d)].kind) {
                        .trait => |t| t,
                        else => null,
                    };
                },
                else => null,
            };
            const t = base orelse {
                try c.fail(p.file, b.at, "a trait can only extend traits", .{});
                continue;
            };
            if (t.dispatch != dispatch) try c.fail(p.file, b.at, "a trait's bases have to be {t} too", .{dispatch});
            try bases.append(c.a, id);
            for (next, 0..) |*n, v| n.* += t.slotsOn(v);
        }
        if (dispatch != .object and bases.items.len > 1) try c.fail(at.file, at.at, "a {t} trait can only have one base", .{dispatch});
        var functions: std.ArrayList(Unit.Trait.Method) = .empty;
        // The method's convention, else the trait's, else COM's own
        const conv: Unit.Convention = try calls.convention(c, declared) orelse if (dispatch == .com) .system else .c;
        for (x.members) |m| switch (m.kind) {
            .function => |f| {
                if (f.is_static and dispatch != .object) try c.fail(p.file, m.at, "a COM or Virtual trait can't have static functions", .{});
                const lowered = try attributes.lower(c, p.file, p.scope, m.attributes, .method, c.here());
                var only = lowered.only;
                if (c.attributeNamed(lowered.list, "Skry.Slot")) |a| {
                    if (dispatch == .object) try c.fail(a.source.file, a.source.at, "Slot only works in COM and Virtual traits", .{});
                    // With a slot on only some variants, the function's only on those
                    var keyed = try targets.none(c);
                    for (a.args) |arg| keyed = try targets.either(c, keyed, arg.when orelse break) else only = try targets.both(c, only, keyed);
                    var said: ?Unit.Value = null;
                    for (next, 0..) |*n, v| if (only.contains(v)) {
                        const slot = a.arg(0, v).?.int;
                        if (slot >= n.*) {
                            n.* = @intCast(slot);
                            continue;
                        }
                        if (said) |s| if (s.int == slot) continue;
                        said = .{ .int = slot };
                        try c.fail(a.source.file, a.source.at, "slot {d} is taken; the next is {d}", .{ slot, n.* });
                    }
                }
                const slot, const slot_on = try c.slotsOf(next, only);
                const in, const params, const asked, const types = if (f.generics.len > 0) try generics.function(c, p, f) else .{ p, f.params, p, &.{} };
                if (types.len > 0 and dispatch != .object) try c.fail(p.file, m.at, "a COM or Virtual trait can't have generic functions", .{});
                const convention = try calls.convention(c, lowered.list) orelse conv;
                const signature_ = try c.signature(in, params, f.variadic, f.ret, convention);
                const method: Unit.Trait.Method = .{
                    .name = f.name[f.name.len - 1],
                    .doc = m.doc,
                    .source = .{ .file = p.file, .at = m.at },
                    .signature = signature_,
                    .default = if (f.default) |e| try c.defaultResult(in, e, signature_, dispatch) else null,
                    .generics = types,
                    .asked = if (types.len > 0) try c.signature(asked, params, f.variadic, f.ret, convention) else null,
                    .only = only,
                    .attributes = lowered.list,
                    .slot = slot,
                    .slot_on = slot_on,
                    .static = f.is_static,
                };
                try functions.append(c.a, method);
                // One that's only there for its slot takes none elsewhere
                for (next, 0..) |*n, v| if (only.contains(v) or !lowered.only.contains(v)) {
                    n.* += 1;
                }
                const parks = c.attributeNamed(lowered.list, "Skry.Parks") orelse continue;
                if (dispatch != .object) try c.fail(parks.source.file, parks.source.at, "Parks doesn't work in COM and Virtual traits", .{});
                if (f.default) |e| try c.fail(p.file, e.at, "a function with Parks can't have a default", .{});
                if (c.isPromise(method.signature.ret)) try c.fail(parks.source.file, parks.source.at, "an async function can't have Parks. Without `async`, Parks adds its async version", .{});
                const at_index: u32 = @intCast(functions.items.len - 1);
                functions.items[at_index].async_version = at_index + 1;
                var version = functions.items[at_index];
                version.async_version = null;
                version.name = try std.fmt.allocPrint(c.a, "{s}Async", .{method.name});
                version.signature = try c.promised(in, method.signature, f.ret);
                if (method.asked) |x_| version.asked = try c.promised(asked, x_, f.ret);
                version.attributes = if (c.attributeNamed(lowered.list, "Skry.Deprecated")) |d| try c.a.dupe(Unit.Attribute, &.{d}) else &.{};
                version.slot = slot + 1;
                version.async_of = at_index;
                // What languages where the async one has the plain name call the other
                const waiting = try std.fmt.allocPrint(c.a, "{s}Sync", .{method.name});
                for (x.members) |o| if (o.kind == .function) {
                    const n = o.kind.function.name[o.kind.function.name.len - 1];
                    if (std.mem.eql(u8, n, version.name)) try c.fail(p.file, o.at, "{s} is already the async version of {s}", .{ n, method.name });
                    if (std.mem.eql(u8, n, waiting)) try c.fail(p.file, o.at, "{s} is already what waits for {s} in some languages", .{ n, method.name });
                }
                try functions.append(c.a, version);
                for (next) |*n| n.* += 1;
            },
            else => try c.fail(p.file, m.at, "a trait holds functions", .{}),
        };
        const slots, const slots_on = try c.slotsOf(next, c.everywhere);
        return .{ .trait = .{ .bases = bases.items, .functions = functions.items, .dispatch = dispatch, .iid = iid, .slots = slots, .slots_on = slots_on } };
    }

    /// The first of `slots`, one for each variant, and all those on `only` if they differ.
    fn slotsOf(c: *Checker, slots: []const u32, only: Unit.Variants) Error!struct { u32, []const Unit.Trait.SlotOn } {
        var out: std.ArrayList(Unit.Trait.SlotOn) = .empty;
        for (slots, 0..) |slot, v| if (only.contains(v)) {
            const words = @constCast(for (out.items) |x| {
                if (x.slot == slot) break x.when.words;
            } else blk: {
                const when = try targets.none(c);
                try out.append(c.a, .{ .when = when, .slot = slot });
                break :blk when.words;
            });
            words[v / 64] |= @as(u64, 1) << @intCast(v % 64);
        }
        return .{ if (out.items.len > 0) out.items[0].slot else 0, if (out.items.len > 1) out.items else &.{} };
    }

    /// What a trait's function gives if it's left out.
    fn defaultResult(c: *Checker, p: Pending, e: *const Ast.Expr, sig: Unit.Signature, dispatch: Unit.Trait.Dispatch) Error!?Unit.Value {
        if (dispatch != .object) {
            try c.fail(p.file, e.at, "a COM or Virtual trait's functions can't have defaults", .{});
            return null;
        }
        if (c.isPromise(sig.ret)) {
            try c.fail(p.file, e.at, "an async function can't have a default", .{});
            return null;
        }
        if (sig.result != null) {
            try c.fail(p.file, e.at, "a function that gives a generic's type can't have a default", .{});
            return null;
        }
        const gives = switch (c.resolved(sig.ret)) {
            .error_union => |eu| eu.payload,
            else => sig.ret,
        };
        if (c.resolved(gives) == .void) {
            if (e.kind == .literal and e.kind.literal.len == 0) return .{ .items = &.{} };
            try c.fail(p.file, e.at, "a function that gives nothing has {{}} as its default", .{});
            return null;
        }
        const problems = c.diagnostics.items.len;
        const value = try values.of(c, p.file, p.scope, e, gives);
        if (c.diagnostics.items.len > problems) return null;
        switch (value) {
            .int, .float, .bool, .member, .null => return value,
            else => try c.fail(p.file, e.at, "a default can only be a number, a bool, an enum's member or null", .{}),
        }
        return null;
    }

    /// A default can't drop what it's handed, so it can't take any that's owned.
    fn checkDefaults(c: *Checker) Error!void {
        for (c.decls.items) |d| if (d.kind == .trait) for (d.kind.trait.functions) |m| if (m.default != null) for (m.signature.params) |x| {
            const t = switch (c.resolved(x.type)) {
                .optional => |child| c.resolved(child),
                else => |t| t,
            };
            if (t == .function or (t == .decl and c.extendsOwned(t.decl)))
                try c.fail(m.source.file, m.source.at, "{s} can't have a default, as nothing would drop its {s}", .{ m.name, x.name });
        }
    }

    fn extendsOwned(c: *Checker, d: Unit.DeclId) bool {
        const x = c.decls.items[@backingInt(d)];
        if (x.kind != .trait) return false;
        if (std.mem.eql(u8, x.name, "Skry.Owned")) return true;
        for (x.kind.trait.bases) |b| switch (c.resolved(b)) {
            .decl => |bd| if (c.extendsOwned(bd)) return true,
            else => {},
        };
        return false;
    }

    fn isPromise(c: *Checker, t: Unit.TypeId) bool {
        const d = switch (c.resolved(t)) {
            .decl => |d| &c.decls.items[@backingInt(d)],
            else => return false,
        };
        const of = if (d.instance) |i| &c.decls.items[@backingInt(i.of)] else d;
        return std.mem.eql(u8, of.name, "Skry.Promise") or std.mem.eql(u8, of.name, "Skry.Done");
    }

    /// Finds an attribute by its full name.
    pub fn attributeNamed(c: *Checker, attrs: []const Unit.Attribute, name: []const u8) ?Unit.Attribute {
        for (attrs) |a| if (std.mem.eql(u8, c.decls.items[@backingInt(a.decl)].name, name)) return a;
        return null;
    }

    fn signature(c: *Checker, p: Pending, params: []const Ast.Param, variadic: bool, ret: *const Ast.Type, convention: Unit.Convention) Error!Unit.Signature {
        const payload = if (ret.kind == .error_union) ret.kind.error_union.payload else ret;
        const result = try generics.lent(c, p, payload);
        const out = try c.a.alloc(Unit.Param, params.len + @intFromBool(result != null));
        for (params, out[0..params.len]) |param, *o| {
            o.* = .{
                .name = param.name,
                .type = try c.typeOf(p, param.type, null),
                .attributes = (try attributes.lower(c, p.file, p.scope, param.attributes, .param, c.here())).list,
            };
            if (param.default) |e| {
                const has_code = p.item == .item and p.item.item.kind == .function and p.item.item.kind.function.code != null;
                if (has_code) o.default = try values.of(c, p.file, p.scope, e, o.type) else try c.fail(p.file, e.at, "only functions with code can have default values", .{});
            }
            try c.fnValue(p.file, param.type.at, o.type);
            // Also for instances, like `fn(value: T)` in `Promise<void>`
            if (c.throughAliases(o.type) == .void) try c.fail(p.file, param.type.at, "a parameter isn't void", .{});
            const by = try generics.lent(c, p, param.type) orelse {
                try c.by_value.append(c.a, .{ .type = o.type, .source = .{ .file = p.file, .at = param.type.at }, .only = c.here() });
                continue;
            };
            o.lent = true;
            o.type = try c.pointerTo(if (by == .optional) try c.typeOf(p, param.type.kind.optional, null) else o.type, true);
            if (by == .optional) o.type = try c.intern(.{ .optional = o.type });
        }
        if (result) |by| {
            if (variadic) try c.fail(p.file, ret.at, "a variadic function can't return this, as it goes by pointer", .{});
            const t = try c.typeOf(p, if (by == .optional) payload.kind.optional else payload, null);
            // Nothing to pass, like in `Promise<void>`
            if (c.throughAliases(t) == .void) try c.fail(p.file, ret.at, "a generic can't take void", .{});
            var name: []const u8 = "out";
            for (params) |x| if (std.mem.eql(u8, x.name, name)) {
                name = "result";
            }
            out[params.len] = .{ .name = name, .type = try c.pointerTo(t, false) };
            var r = try c.intern(if (by == .optional) .bool else .void);
            if (ret.kind == .error_union) r = try c.intern(.{ .error_union = .{ .set = try c.typeOf(p, ret.kind.error_union.set, null), .payload = r } });
            return .{ .params = out, .ret = r, .result = by, .variadic = variadic, .convention = convention };
        }
        const r = try c.typeOf(p, ret, null);
        try c.fnValue(p.file, ret.at, r);
        try c.by_value.append(c.a, .{ .type = r, .source = .{ .file = p.file, .at = ret.at }, .only = c.here() });
        return .{ .params = out, .ret = r, .variadic = variadic, .convention = convention };
    }

    pub fn pointerTo(c: *Checker, child: Unit.TypeId, constant: bool) Error!Unit.TypeId {
        return c.intern(.{ .pointer = .{ .child = child, .constant = constant } });
    }

    /// Fn values can't be variadic.
    fn fnValue(c: *Checker, file: u32, at: u32, t: Unit.TypeId) Error!void {
        const f = switch (c.throughAliases(t)) {
            .function => |f| f,
            .optional => |o| switch (c.throughAliases(o)) {
                .function => |f| f,
                else => return,
            },
            else => return,
        };
        if (f.variadic) try c.fail(file, at, "a fn value can't be variadic", .{});
    }

    // Types

    /// Lowers type `t`. `field` names any inline struct or union in it.
    pub fn typeOf(c: *Checker, p: Pending, t: *const Ast.Type, field: ?[]const u8) Error!Unit.TypeId {
        return switch (t.kind) {
            .name => |n| c.named(p, t.at, n.path, n.args),
            .pointer => |ptr| {
                const child = try c.typeOf(p, ptr.child, field);
                if (c.types.items[@backingInt(child)] == .function and (ptr.many or ptr.constant or ptr.@"volatile"))
                    try c.fail(p.file, t.at, "write a function pointer as `*fn`, without `[*]`, `const` or `volatile`", .{});
                return c.intern(.{ .pointer = .{ .child = child, .many = ptr.many, .constant = ptr.constant, .@"volatile" = ptr.@"volatile" } });
            },
            .optional => |inner| {
                if (inner.kind == .any) try c.fail(p.file, t.at, "it can already have none", .{});
                const child = try c.typeOf(p, inner, field);
                switch (c.throughAliases(child)) {
                    .optional => try c.fail(p.file, t.at, "it's already optional", .{}),
                    .void => try c.fail(p.file, t.at, "void can't be optional", .{}),
                    else => {},
                }
                return c.intern(.{ .optional = child });
            },
            .array => |arr| {
                if (arr.len.kind == .path and arr.len.kind.path.len == 1) if (generics.bound(p.scope, arr.len.kind.path[0])) |b| if (b.value == .param and b.value.param.number)
                    return c.intern(.{ .array = .{ .len = 0, .len_param = b.value.param.index, .child = try c.typeOf(p, arr.child, field) } });
                const len = try values.int(c, p.file, p.scope, arr.len) orelse 0;
                if (len < 0) try c.fail(p.file, arr.len.at, "an array's length can't be negative", .{});
                return c.intern(.{ .array = .{ .len = @intCast(@max(len, 0)), .child = try c.typeOf(p, arr.child, field) } });
            },
            .function => |f| c.intern(.{ .function = try c.signature(p, f.params, f.variadic, f.ret, .c) }),
            .container, .enumeration => {
                for (p.scope.env) |b| if (b.value == .param) {
                    try c.fail(p.file, t.at, "an inline type can't go in a generic", .{});
                    return c.intern(.void);
                }
                const name = field orelse {
                    try c.fail(p.file, t.at, "an inline type can only go in a field", .{});
                    return c.intern(.void);
                };
                const full = try std.fmt.allocPrint(c.a, "{s}.{s}", .{ c.decls.items[@backingInt(c.current)].name, name });
                const id = try c.addAs(full, .{ .inline_type = t }, p.file, p.scope, &.{name}, t.at, null);
                return c.intern(.{ .decl = id });
            },
            .slice => |sl| c.intern(.{ .slice = .{ .child = try c.typeOf(p, sl.child, field), .constant = sl.constant } }),
            .any => {
                if (field == null) try c.fail(p.file, t.at, "only a field can hold any struct with an attribute", .{});
                return c.typeOf(p, try generics.skrys(c, t.at, "AnyStruct"), null);
            },
            .error_union => |eu| {
                const set = try c.typeOf(p, eu.set, null);
                const is_set = switch (c.resolved(set)) {
                    .decl => |d| c.decls.items[@backingInt(d)].kind == .error_set,
                    else => false,
                };
                if (!is_set) try c.fail(p.file, eu.set.at, "expected an error set before '!'", .{});
                return c.intern(.{ .error_union = .{ .set = set, .payload = try c.typeOf(p, eu.payload, field) } });
            },
        };
    }

    fn named(c: *Checker, p: Pending, at: u32, path: Ast.Path, args: []const Ast.TypeArg) Error!Unit.TypeId {
        if (path.len == 1) if (generics.bound(p.scope, path[0])) |b| {
            if (args.len > 0) try c.fail(p.file, at, "{s} isn't generic", .{path[0]});
            switch (b.value) {
                .type => |t| return t,
                .param => |param| if (!param.number) return c.intern(.{ .param = .{ .decl = param.decl, .index = param.index } }),
                .number => {},
            }
            try c.fail(p.file, at, "{s} is a number", .{path[0]});
            return c.intern(.void);
        }
        if (path.len == 1) if (builtin(path[0])) |b| return c.intern(b);
        const id = try c.lookup(p.file, p.scope, at, path) orelse return c.intern(.void);
        const is_type = switch (c.pending.items[@backingInt(id)].item) {
            .inline_type, .substitute => true,
            .table, .instance, .trait_table, .field, .field_place, .field_set => false,
            .imported => switch (c.decls.items[@backingInt(id)].kind) {
                .constant, .function, .static, .attribute, .table => false,
                else => true,
            },
            .item => |item| switch (item.kind) {
                .constant, .function, .static, .attribute => false,
                else => true,
            },
        };
        if (!is_type) {
            try c.fail(p.file, at, "{s} isn't a type", .{c.decls.items[@backingInt(id)].name});
            return c.intern(.void);
        }
        return generics.instance(c, p, at, id, args);
    }

    pub fn builtin(name: []const u8) ?Unit.Type {
        const E = struct { []const u8, Unit.Type };
        const map = std.StaticStringMap(Unit.Type).initComptime([_]E{
            .{ "void", .void },           .{ "bool", .bool },
            .{ "u8", int(false, 8) },     .{ "u16", int(false, 16) },
            .{ "u32", int(false, 32) },   .{ "u64", int(false, 64) },
            .{ "i8", int(true, 8) },      .{ "i16", int(true, 16) },
            .{ "i32", int(true, 32) },    .{ "i64", int(true, 64) },
            .{ "f16", .{ .float = 16 } }, .{ "f32", .{ .float = 32 } },
            .{ "f64", .{ .float = 64 } }, .{ "usize", .usize },
            .{ "isize", .isize },         .{ "cstring", .cstring },
            .{ "osstring", .osstring },   .{ "utf8", .utf8 },
            .{ "utf16", .utf16 },         .{ "string", .string },
        });
        return map.get(name);
    }

    fn int(signed: bool, bits: u8) Unit.Type {
        return .{ .int = .{ .signed = signed, .bits = bits } };
    }

    /// Finds what `path` means: innermost namespace first, then each `use`.
    pub fn lookup(c: *Checker, file: u32, scope: Scope, at: u32, path: Ast.Path) Error!?Unit.DeclId {
        return c.lookupIn(&c.by_name, "nothing's", file, scope, at, path);
    }

    pub fn lookupAttribute(c: *Checker, file: u32, scope: Scope, at: u32, path: Ast.Path) Error!?Unit.DeclId {
        return c.lookupIn(&c.attributes, "no attribute's", file, scope, at, path);
    }

    /// Doesn't report it if there's none.
    pub fn lookupAttributeQuietly(c: *Checker, file: u32, scope: Scope, at: u32, path: Ast.Path) Error!?Unit.DeclId {
        var probe: std.ArrayList(Diagnostic) = .empty;
        const saved = c.diagnostics;
        c.diagnostics = &probe;
        defer c.diagnostics = saved;
        return c.lookupAttribute(file, scope, at, path);
    }

    fn lookupIn(c: *Checker, names: *const std.hash_map.String(Unit.DeclId), none: []const u8, file: u32, scope: Scope, at: u32, path: Ast.Path) Error!?Unit.DeclId {
        if (scope.of) |of| if (try c.inFile(names, file, try dotted(c.a, of, path))) |id| return try c.allowed(file, scope, at, id);
        var n = scope.path.len + 1;
        while (n > 0) {
            n -= 1;
            const id = try c.inFile(names, file, try dotted(c.a, scope.path[0..n], path)) orelse continue;
            return try c.allowed(file, scope, at, id);
        }
        var found: ?Unit.DeclId = null;
        for (scope.uses) |u| if (try c.inFile(names, file, try dotted(c.a, u, path))) |id| {
            if (found != null and found.? != id) {
                try c.fail(file, at, "{s} is in more than one namespace you use", .{try std.mem.join(c.a, ".", path)});
                return found;
            }
            found = id;
        }
        if (found) |id| return try c.allowed(file, scope, at, id);
        // A name private to one file
        n = scope.path.len + 1;
        while (n > 0) {
            n -= 1;
            if (try c.isOthers(file, at, try dotted(c.a, scope.path[0..n], path))) return null;
        }
        for (scope.uses) |u| if (try c.isOthers(file, at, try dotted(c.a, u, path))) return null;
        try c.fail(file, at, "{s} named {s}", .{ none, try std.mem.join(c.a, ".", path) });
        return null;
    }

    /// What `full` means in `file`. Its own private one wins, then its library's internal one.
    fn inFile(c: *Checker, names: *const std.hash_map.String(Unit.DeclId), file: u32, full: []const u8) Error!?Unit.DeclId {
        if (c.private_in.contains(full)) if (names.get(try c.nameKey(.private, file, full))) |id| return id;
        if (c.internal_in.contains(full)) if (names.get(try c.nameKey(.internal, file, full))) |id| return id;
        return names.get(full);
    }

    /// Checks that what's used is seen by at least as many as what uses it.
    fn allowed(c: *Checker, file: u32, scope: Scope, at: u32, id: Unit.DeclId) Error!Unit.DeclId {
        const d = &c.decls.items[@backingInt(id)];
        if (@backingInt(d.visibility) > @backingInt(scope.visibility)) try c.fail(file, at, used_by, .{ d.name, @tagName(d.visibility), @tagName(scope.visibility) });
        return id;
    }

    const used_by = "{s} is {s}, but something {s} uses it";

    fn isOthers(c: *Checker, file: u32, at: u32, full: []const u8) Error!bool {
        if (c.private_in.get(full)) |in| {
            // Nothing to check if it's left out anyway
            if (in == file) try c.fail(file, at, used_by, .{ full, "private", "public" }) else try c.fail(file, at, "{s} is private to {s}", .{ full, c.files[in].path });
            return true;
        }
        const library = c.internal_in.get(full) orelse return false;
        if (library == c.libraryOf(file)) {
            try c.fail(file, at, used_by, .{ full, "internal", "public" });
        } else if (library) |l| {
            try c.fail(file, at, "{s} is internal to {s}", .{ full, c.libraries[l] });
        } else try c.fail(file, at, "{s} is internal to the unit's own files", .{full});
        return true;
    }

    /// What `id` is under its aliases. Lowers nothing else, so traits can refer to each other.
    fn throughAliases(c: *Checker, id: Unit.TypeId) Unit.Type {
        var t = c.types.items[@backingInt(id)];
        while (t == .decl) {
            const is_alias = switch (c.pending.items[@backingInt(t.decl)].item) {
                .item => |item| item.kind == .alias,
                .imported => c.decls.items[@backingInt(t.decl)].kind == .alias,
                else => false,
            };
            if (!is_alias) return t;
            c.lower(t.decl) catch return t;
            switch (c.decls.items[@backingInt(t.decl)].kind) {
                .alias => |a| t = c.types.items[@backingInt(a)],
                else => return t,
            }
        }
        return t;
    }

    pub fn resolved(c: *Checker, id: Unit.TypeId) Unit.Type {
        var t = c.types.items[@backingInt(id)];
        while (t == .decl) {
            const d = t.decl;
            c.lower(d) catch return t;
            switch (c.decls.items[@backingInt(d)].kind) {
                .alias => |a| t = c.types.items[@backingInt(a)],
                else => return t,
            }
        }
        return t;
    }

    /// The async version of a `[Parks]` signature.
    fn promised(c: *Checker, p: Pending, sig: Unit.Signature, ret: *Ast.Type) Error!Unit.Signature {
        var out = sig;
        if (sig.result != null) {
            out.params = sig.params[0 .. sig.params.len - 1];
            out.result = null;
        }
        out.ret = try c.typeOf(p, try parser.promiseOf(c.a, ret), null);
        return out;
    }

    pub fn mentionsParam(c: *Checker, t: Unit.TypeId) bool {
        return switch (c.types.items[@backingInt(t)]) {
            .param, .of => true,
            .pointer => |ptr| c.mentionsParam(ptr.child),
            .optional => |child| c.mentionsParam(child),
            .array => |arr| arr.len_param != null or c.mentionsParam(arr.child),
            .slice => |sl| c.mentionsParam(sl.child),
            .error_union => |eu| c.mentionsParam(eu.set) or c.mentionsParam(eu.payload),
            .function => |f| for (f.params) |param| {
                if (c.mentionsParam(param.type)) break true;
            } else c.mentionsParam(f.ret),
            .decl => |d| if (c.decls.items[@backingInt(d)].instance) |i| i.open else false,
            else => false,
        };
    }

    /// Whether `?T` is just a null `T`.
    pub fn nullable(c: *Checker, id: Unit.TypeId) bool {
        return Unit.isNullable(c.decls.items, c.resolved(id));
    }

    /// The one `TypeId` for `t`.
    pub fn intern(c: *Checker, t: Unit.Type) Error!Unit.TypeId {
        c.key.clearRetainingCapacity();
        var key: std.Io.Writer.Allocating = .fromArrayList(c.a, &c.key);
        defer c.key = key.toArrayList();
        keyOf(&key.writer, t) catch return error.OutOfMemory;
        const got = try c.interned.getOrPut(c.a, key.written());
        if (!got.found_existing) {
            got.key_ptr.* = try c.a.dupe(u8, key.written());
            got.value_ptr.* = @fromBackingInt(@intCast(c.types.items.len));
            try c.types.append(c.a, t);
        }
        return got.value_ptr.*;
    }

    /// What makes two types the same, so each is interned once.
    pub fn keyOf(w: *std.Io.Writer, t: Unit.Type) std.Io.Writer.Error!void {
        try w.writeByte(@backingInt(std.meta.activeTag(t)));
        switch (t) {
            .int => |i| try w.print("{}{d}", .{ i.signed, i.bits }),
            .float => |bits| try w.print("{d}", .{bits}),
            .pointer => |ptr| try w.print("{d},{},{},{}", .{ @backingInt(ptr.child), ptr.many, ptr.constant, ptr.@"volatile" }),
            .optional => |child| try w.print("{d}", .{@backingInt(child)}),
            .array => |arr| try w.print("{d},{?d},{?s},{d}", .{ arr.len, arr.len_param, arr.count, @backingInt(arr.child) }),
            .of => |x| try w.print("{d}{t}", .{ x.index, x.can_be }),
            .param => |param| try w.print("{d},{d}", .{ @backingInt(param.decl), param.index }),
            .slice => |sl| try w.print("{d},{}", .{ @backingInt(sl.child), sl.constant }),
            .error_union => |eu| try w.print("{d},{d}", .{ @backingInt(eu.set), @backingInt(eu.payload) }),
            .function => |s| {
                try w.print("{d},{},{t},{?t}", .{ @backingInt(s.ret), s.variadic, s.convention, s.result });
                for (s.params) |param| try w.print(",{s}:{d}{s}", .{ param.name, @backingInt(param.type), if (param.lent) "&" else "" });
            },
            .decl => |d| try w.print("{d}", .{@backingInt(d)}),
            else => {},
        }
    }
};

fn fits(v: i128, int: Unit.Type.Int) bool {
    if (int.signed) {
        const half = @as(i128, 1) << @intCast(int.bits - 1);
        return v >= -half and v < half;
    }
    return v >= 0 and v < @as(i128, 1) << @intCast(int.bits);
}

fn join(a: Allocator, prefix: []const []const u8, more: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, prefix.len + more.len);
    @memcpy(out[0..prefix.len], prefix);
    @memcpy(out[prefix.len..], more);
    return out;
}

fn dotted(a: Allocator, prefix: []const []const u8, path: Ast.Path) Allocator.Error![]const u8 {
    return std.mem.join(a, ".", try join(a, prefix, path));
}
