//! Other libraries' declarations, from their units, copied into the one being checked or read.

const std = @import("std");

const Unit = @import("../Unit.zig");
const check = @import("check.zig");
const compat = @import("../compat.zig");
const hash = @import("../hash.zig");

const Allocator = std.mem.Allocator;
const Checker = check.Checker;
const Error = check.Error;

/// A library the unit uses, as its own unit says it.
pub const Library = struct { name: []const u8, unit: *const Unit };

/// What names a declaration or file in every unit that has it.
pub const Keys = struct {
    decls: []const []const u8,
    files: []const []const u8,

    /// `own` is the name of the unit's own library.
    pub fn of(a: Allocator, u: *const Unit, own: []const u8) Allocator.Error!Keys {
        var counts: std.StringHashMapUnmanaged(u32) = .empty;
        const files = try a.alloc([]const u8, u.files.len);
        for (files, 0..) |*k, i| k.* = try numbered(a, &counts, libraryName(u, own, @intCast(i)));
        counts.clearRetainingCapacity();
        const decls = try a.alloc([]const u8, u.decls.len);
        for (u.decls, decls) |d, *k| k.* = try numbered(a, &counts, try std.mem.join(a, "\x00", &.{ libraryName(u, own, d.source.file), d.name }));
        return .{ .decls = decls, .files = files };
    }

    fn numbered(a: Allocator, counts: *std.StringHashMapUnmanaged(u32), base: []const u8) Allocator.Error![]const u8 {
        const got = try counts.getOrPut(a, base);
        if (!got.found_existing) got.value_ptr.* = 0;
        defer got.value_ptr.* += 1;
        return std.fmt.allocPrint(a, "{s}\x00{d}", .{ base, got.value_ptr.* });
    }

    /// Each key's index.
    pub fn index(k: []const []const u8, a: Allocator) Allocator.Error!std.StringHashMapUnmanaged(u32) {
        var out: std.StringHashMapUnmanaged(u32) = .empty;
        for (k, 0..) |x, i| try out.put(a, x, @intCast(i));
        return out;
    }
};

/// The name of the library `file` is in. `own` is the unit's own.
pub fn libraryName(u: *const Unit, own: []const u8, file: u32) []const u8 {
    return if (u.files[file].library) |l| u.libraries[l].name else own;
}

/// Each of `to`'s variants as one of `from`'s, by platform and tags.
pub fn variantMap(a: Allocator, from: *const Unit, to_targets: []const Unit.Targets, to_variants: []const Unit.Variant) Allocator.Error![]const ?u32 {
    const out = try a.alloc(?u32, to_variants.len);
    for (to_variants, out) |v, *o| {
        o.* = for (from.variants, 0..) |w, i| {
            if (w.platform != v.platform) continue;
            const same = for (from.targets, w.tags) |set, tag| {
                const in_to = for (to_targets, 0..) |t, j| {
                    if (std.mem.eql(u8, t.name, set.name)) break j;
                } else break false;
                if (!std.mem.eql(u8, to_targets[in_to].tags[v.tags[in_to]].name, set.tags[tag].name)) break false;
            } else true;
            if (same) break @intCast(i);
        } else null;
    }
    return out;
}

/// Copies values of one unit into another, through `Target`.
pub fn Copy(comptime Target: type) type {
    return struct {
        const C = @This();

        a: Allocator,
        from: *const Unit,
        into: Target,
        keys: Keys,
        variants: []const ?u32,
        types: []?Unit.TypeId,

        pub fn init(a: Allocator, from: *const Unit, keys: Keys, into: Target, variants: []const ?u32) Allocator.Error!C {
            const types = try a.alloc(?Unit.TypeId, from.types.len);
            @memset(types, null);
            return .{ .a = a, .from = from, .into = into, .keys = keys, .variants = variants, .types = types };
        }

        fn typeOf(c: *C, id: Unit.TypeId) Target.Failure!Unit.TypeId {
            if (c.types[@backingInt(id)]) |t| return t;
            const t = try c.into.intern(try c.value(Unit.Type, c.from.typeOf(id)));
            c.types[@backingInt(id)] = t;
            return t;
        }

        pub fn value(c: *C, comptime T: type, v: T) Target.Failure!T {
            if (T == Unit.DeclId) return c.into.decl(c.keys.decls[@backingInt(v)]);
            if (T == Unit.TypeId) return c.typeOf(v);
            if (T == Unit.Source) return .{ .file = try c.into.file(c.keys.files[v.file]), .at = v.at };
            if (T == Unit.Variants) {
                const words = try c.a.alloc(u64, (c.variants.len + 63) / 64);
                @memset(words, 0);
                for (c.variants, 0..) |from, i| if (from != null and v.contains(from.?)) {
                    words[i / 64] |= @as(u64, 1) << @intCast(i % 64);
                };
                return .{ .words = words, .written = v.written };
            }
            if (T == []const ?Unit.Layout) {
                if (v.len == 0) return v;
                const out = try c.a.alloc(?Unit.Layout, c.variants.len);
                for (c.variants, out) |from, *o| o.* = if (from) |i| v[i] else null;
                return out;
            }
            switch (@typeInfo(T)) {
                .@"struct" => |info| {
                    var out: T = undefined;
                    inline for (info.field_names) |name| @field(out, name) = try c.value(@TypeOf(@field(v, name)), @field(v, name));
                    return out;
                },
                .@"union" => switch (v) {
                    inline else => |payload, tag| return @unionInit(T, @tagName(tag), try c.value(@TypeOf(payload), payload)),
                },
                .optional => return if (v) |x| try c.value(@TypeOf(x), x) else null,
                .pointer => |info| {
                    if (info.size == .one) {
                        const out = try c.a.create(info.child);
                        out.* = try c.value(info.child, v.*);
                        return out;
                    }
                    if (info.child == u8) return v;
                    const out = try c.a.alloc(info.child, v.len);
                    for (v, out) |x, *o| o.* = try c.value(info.child, x);
                    return out;
                },
                .array => |info| {
                    var out: T = undefined;
                    for (v, &out) |x, *o| o.* = try c.value(info.child, x);
                    return out;
                },
                else => return v,
            }
        }
    };
}

/// Where the libraries' files and declarations go in the unit being checked.
pub const Imports = struct {
    libraries: []const Library,
    keys: []const Keys,

    /// Every library's name but the unit's own, Skry's last.
    names: []const []const u8,

    /// Where each went, by its key.
    decls: std.StringHashMapUnmanaged(Unit.DeclId) = .empty,
    files: std.StringHashMapUnmanaged(u32) = .empty,

    /// Which library and declaration each imported one is from, in order.
    from: []const At = &.{},

    /// Some library was built with an older one than is here.
    mixed: bool = false,

    /// Their target sets, by name, the first of each.
    targets: std.ArrayList(struct { library: u32, set: u32 }) = .empty,

    /// Defines that were set in any of them.
    defined: std.ArrayList([]const u8) = .empty,
};

/// A declaration in one of the libraries.
const At = struct { library: u32, decl: u32 };

/// `library` was built with a `with` that this one can't take the place of.
pub const Conflict = struct {
    library: u32,
    with: u32,
    breaks: []const []const u8,

    fn message(x: Conflict, a: Allocator, libraries: []const Library) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s} was built with another {s}: {s}", .{ libraries[x.library].name, libraries[x.with].name, try std.mem.join(a, ", ", x.breaks) });
    }
};

/// Each name's declaration: its own library's if that's here, else the newest of those that others have.
const Chosen = struct {
    decls: std.array_hash_map.String(At) = .empty,
    conflicts: std.ArrayList(Conflict) = .empty,
    mixed: bool = false,

    fn of(a: Allocator, libraries: []const Library, keys: []const Keys) Allocator.Error!Chosen {
        var out: Chosen = .{};
        for (libraries, keys, 0..) |l, k, li| for (l.unit.decls, k.decls, 0..) |d, key, i| {
            const got = try out.decls.getOrPut(a, key);
            if (!got.found_existing or l.unit.files[d.source.file].library == null) got.value_ptr.* = .{ .library = @intCast(li), .decl = @intCast(i) };
        };
        for (libraries, keys, 0..) |l, k, li| for (l.unit.decls, k.decls, 0..) |d, key, i| {
            const at = out.decls.getPtr(key).?;
            const u = libraries[at.library].unit;
            const x = &u.decls[at.decl];
            const is_owners = u.files[x.source.file].library == null;
            // An instance is as its generic is
            if (d.instance != null) {
                out.mixed = out.mixed or x.hash != d.hash;
                continue;
            }
            if (!is_owners and d.visibility == .public) if (indexIn(libraries, libraryName(l.unit, l.name, d.source.file))) |owner| {
                try out.conflict(a, @intCast(li), owner, &.{try std.fmt.allocPrint(a, "`{s}` is gone", .{d.name})});
                continue;
            };
            if (x.hash == d.hash) continue;
            out.mixed = true;
            const changes = try compat.compareDecl(a, l.unit, i, u, at.decl);
            if (changes.breaks.len == 0) continue;
            if (!is_owners and (try compat.compareDecl(a, u, at.decl, l.unit, i)).breaks.len == 0) {
                at.* = .{ .library = @intCast(li), .decl = @intCast(i) };
                continue;
            }
            try out.conflict(a, @intCast(li), at.library, changes.breaks);
        };
        return out;
    }

    fn conflict(c: *Chosen, a: Allocator, library: u32, with: u32, breaks: []const []const u8) Allocator.Error!void {
        for (c.conflicts.items) |*x| if (x.library == library and x.with == with) {
            x.breaks = try std.mem.concat(a, []const u8, &.{ x.breaks, breaks });
            return;
        };
        try c.conflicts.append(a, .{ .library = library, .with = with, .breaks = try a.dupe([]const u8, breaks) });
    }
};

/// Which of `libraries` can't be used together, in `a`.
pub fn conflicts(a: Allocator, libraries: []const Library) Allocator.Error![]const Conflict {
    return (try Chosen.of(a, libraries, try keysOf(a, libraries))).conflicts.items;
}

/// Library `name` as it'd be if `unit` was built with `libraries`, or itself if it was. Null if they break it, with the problems.
pub fn rebuilt(a: Allocator, name: []const u8, unit: *const Unit, libraries: []const Library, diagnostics: *std.ArrayList(check.Diagnostic)) check.Error!?*const Unit {
    const all = try std.mem.concat(a, Library, &.{ libraries, &.{.{ .name = name, .unit = unit }} });
    const chosen: Chosen = try .of(a, all, try keysOf(a, all));
    for (chosen.conflicts.items) |x| try diagnostics.append(a, .{ .file = check.no_file, .at = 0, .message = try x.message(a, all) });
    if (chosen.conflicts.items.len > 0) return null;
    if (!chosen.mixed) return unit;
    var inputs: std.ArrayList(check.Input) = .empty;
    for (unit.files) |f| if (f.library == null) try inputs.append(a, .{ .path = f.path, .source = f.source });
    const out = try a.create(Unit);
    out.* = check.check(a, inputs.items, .{ .name = name, .libraries = libraries, .defines = unit.defined }, diagnostics) catch |err| return if (err == error.CheckFailed) null else err;
    return out;
}

fn keysOf(a: Allocator, libraries: []const Library) Allocator.Error![]const Keys {
    const out = try a.alloc(Keys, libraries.len);
    for (libraries, out) |l, *k| k.* = try .of(a, l.unit, l.name);
    return out;
}

fn indexIn(libraries: []const Library, name: []const u8) ?u32 {
    for (libraries, 0..) |l, i| if (std.mem.eql(u8, l.name, name)) return @intCast(i);
    return null;
}

/// Adds the libraries' files and declarations, without values yet.
pub fn start(c: *Checker, libraries: []const Library, files: *std.ArrayList(Unit.File)) Error!Imports {
    const a = c.a;
    var names: std.ArrayList([]const u8) = .empty;
    for (libraries) |l| {
        if (!std.mem.eql(u8, l.name, Unit.skry_library) and !among(names.items, l.name)) try names.append(a, l.name);
        for (l.unit.libraries) |n| if (!std.mem.eql(u8, n.name, Unit.skry_library) and !among(names.items, n.name)) try names.append(a, n.name);
    }
    try names.append(a, Unit.skry_library);
    const keys = try keysOf(a, libraries);
    const chosen: Chosen = try .of(a, libraries, keys);
    for (chosen.conflicts.items) |x| try c.fail(check.no_file, 0, "{s}", .{try x.message(a, libraries)});
    var out: Imports = .{ .libraries = libraries, .keys = keys, .names = names.items, .from = chosen.decls.values(), .mixed = chosen.mixed };
    for (chosen.decls.keys(), out.from) |key, at| {
        try out.decls.put(a, key, @fromBackingInt(@intCast(c.decls.items.len)));
        try c.pending.append(a, .{ .item = .imported, .file = 0, .scope = .{ .path = &.{}, .uses = &.{}, .only = undefined }, .state = .done });
        try c.decls.append(a, libraries[at.library].unit.decls[at.decl]);
    }
    for (libraries, keys, 0..) |l, k, li| {
        const u = l.unit;
        for (u.files, k.files, 0..) |f, key, i| {
            const got = try out.files.getOrPut(a, key);
            if (got.found_existing) {
                // Its own library's is the one its declarations are in
                if (f.library == null) {
                    files.items[got.value_ptr.*].path = f.path;
                    files.items[got.value_ptr.*].source = f.source;
                }
                continue;
            }
            got.value_ptr.* = @intCast(files.items.len);
            const library = libraryName(u, l.name, @intCast(i));
            try files.append(a, .{ .path = f.path, .source = f.source, .library = @intCast(indexOf(names.items, library).?) });
        }
        for (u.targets, 0..) |set, si| {
            for (out.targets.items) |t| {
                if (std.mem.eql(u8, libraries[t.library].unit.targets[t.set].name, set.name)) break;
            } else try out.targets.append(a, .{ .library = @intCast(li), .set = @intCast(si) });
        }
        for (u.defined) |d| if (!among(out.defined.items, d)) try out.defined.append(a, d);
    }
    return out;
}

/// The libraries' target sets. Their attributes come with `fill`.
pub fn targetSets(c: *Checker, im: *const Imports) Error![]const Unit.Targets {
    const out = try c.a.alloc(Unit.Targets, im.targets.items.len);
    for (im.targets.items, out) |t, *o| {
        const set = im.libraries[t.library].unit.targets[t.set];
        o.* = set;
        o.source = try sourceOf(im, t.library, set.source);
        const tags = try c.a.dupe(Unit.Tag, set.tags);
        for (tags) |*tag| {
            tag.source = try sourceOf(im, t.library, tag.source);
            tag.attributes = &.{};
        }
        o.tags = tags;
    }
    return out;
}

fn sourceOf(im: *const Imports, library: u32, s: Unit.Source) Error!Unit.Source {
    return .{ .file = im.files.get(im.keys[library].files[s.file]) orelse unreachable, .at = s.at };
}

const Into = struct {
    pub const Failure = check.Error;

    c: *Checker,
    im: *const Imports,

    pub fn intern(i: Into, t: Unit.Type) Error!Unit.TypeId {
        return i.c.intern(t);
    }

    pub fn decl(i: Into, key: []const u8) Error!Unit.DeclId {
        return i.im.decls.get(key) orelse unreachable;
    }

    pub fn file(i: Into, key: []const u8) Error!u32 {
        return i.im.files.get(key) orelse unreachable;
    }
};

/// Copies in the libraries' declarations, now that variants are known.
pub fn fill(c: *Checker, im: *const Imports) Error!void {
    const a = c.a;
    const copies = try a.alloc(Copy(Into), im.libraries.len);
    for (im.libraries, im.keys, copies) |l, k, *copy| copy.* = try .init(a, l.unit, k, .{ .c = c, .im = im }, try variantMap(a, l.unit, c.targets, c.variants));
    for (im.from, 0..) |f, i| {
        const u = im.libraries[f.library].unit;
        const d = try copies[f.library].value(Unit.Decl, u.decls[f.decl]);
        c.decls.items[i] = d;
        c.pending.items[i].file = d.source.file;
        c.pending.items[i].scope = .{ .path = &.{}, .uses = &.{}, .only = d.only, .visibility = d.visibility };
        // Made again from its generic, if that has changed
        const generic = (u.decls[f.decl].instance orelse continue).of;
        const now = im.from[@backingInt(d.instance.?.of)];
        if (im.libraries[now.library].unit.decls[now.decl].hash == u.decl(generic).hash) continue;
        c.pending.items[i].item = .{ .substitute = d.source.at };
        c.pending.items[i].state = .waiting;
        c.decls.items[i].layout = &.{};
    }
    for (c.decls.items[0..im.from.len], 0..) |d, i| try c.seen(@fromBackingInt(@intCast(i)), d);
    // Tags' attributes, now that what they name is here
    const sets = try a.dupe(Unit.Targets, c.targets);
    for (sets) |*set| for (im.targets.items) |t| {
        const from = im.libraries[t.library].unit.targets[t.set];
        if (set.source.file != (try sourceOf(im, t.library, from.source)).file or !std.mem.eql(u8, set.name, from.name)) continue;
        const tags = try a.dupe(Unit.Tag, set.tags);
        for (tags, from.tags) |*tag, given| tag.attributes = try copies[t.library].value([]const Unit.Attribute, given.attributes);
        set.tags = tags;
    };
    c.targets = sets;
}

/// Hashes what holds a declaration that's changed again, and leaves its layout to be done again.
pub fn renew(c: *Checker, im: *const Imports) Error!void {
    if (!im.mixed) return;
    const decls = c.decls.items[0..im.from.len];
    const was = try c.a.alloc(u64, decls.len);
    for (decls, was) |d, *h| h.* = d.hash;
    const unit: Unit = .{ .files = c.files, .decls = c.decls.items, .types = c.types.items, .namespaces = &.{}, .targets = c.targets, .variants = c.variants, .defined = c.defined, .libraries = &.{} };
    try hash.fill(c.a, &unit, decls, 0);
    for (decls, was) |*d, h| if (d.hash != h) {
        d.layout = &.{};
    };
}

fn among(names: []const []const u8, name: []const u8) bool {
    return indexOf(names, name) != null;
}

fn indexOf(names: []const []const u8, name: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}
