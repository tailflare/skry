//! Target sets, defines, variants, and the conditions that pick them.

const std = @import("std");

const Ast = @import("../syntax/Ast.zig");
const Unit = @import("../Unit.zig");
const check = @import("check.zig");

const Checker = check.Checker;
const Error = check.Error;

/// Collects every `targets` and `define`, the libraries' too. Runs first.
pub fn collect(c: *Checker, inputs: []const check.Input, asts: []const ?Ast, defined: []const []const u8, imported: []const Unit.Targets, imported_defines: []const []const u8) Error!void {
    var sets: std.ArrayList(Unit.Targets) = .empty;
    var defines: std.ArrayList([]const u8) = .empty;
    // Outside files go last, as sets the unit already has are skipped
    for ([_]bool{ false, true }) |outside| for (asts, inputs, 0..) |maybe, in, file| {
        const ast = maybe orelse continue;
        if (in.outside != outside) continue;
        for (ast.items) |item| switch (item.kind) {
            .targets => |t| {
                if (outside and for (sets.items) |s| {
                    if (std.mem.eql(u8, s.name, t.name)) break true;
                } else false) continue;
                const tags = try c.a.alloc(Unit.Tag, t.tags.len);
                for (t.tags, tags) |tag, *out| {
                    var platforms: Unit.Platforms = if (tag.platforms.len == 0) .full else .empty;
                    for (tag.platforms) |p| platforms.setUnion(platformsNamed(p.name) orelse blk: {
                        try c.fail(@intCast(file), p.at, "{s} isn't a platform, like x64, windows or windows-x64", .{p.name});
                        break :blk .empty;
                    });
                    if (taken(sets.items, defines.items, tag.name)) try c.fail(@intCast(file), tag.at, "{s} is already a tag or define", .{tag.name});
                    out.* = .{ .name = tag.name, .doc = tag.doc, .source = .{ .file = @intCast(file), .at = tag.at }, .platforms = platforms, .base = tag.base };
                }
                try sets.append(c.a, .{ .name = t.name, .doc = item.doc, .source = .{ .file = @intCast(file), .at = item.at }, .tags = tags });
            },
            .define => |name| {
                if (taken(sets.items, defines.items, name)) try c.fail(@intCast(file), item.at, "{s} is already a tag or define", .{name});
                try defines.append(c.a, name);
            },
            else => {},
        };
    };
    for (imported) |set| {
        for (sets.items) |s| {
            if (std.mem.eql(u8, s.name, set.name)) break;
        } else try sets.append(c.a, set);
    }
    for (imported_defines) |name| if (!among(defines.items, name)) try defines.append(c.a, name);
    for (defined) |name| if (!among(defines.items, name)) try c.fail(check.no_file, 0, "{s} is set, but no file has `define {s};`", .{ name, name });
    c.targets = sets.items;
    c.defines = defines.items;
    c.defined = defined;

    // Each platform, with each tag that's on it
    var variants: std.ArrayList(Unit.Variant) = .empty;
    for (Unit.Platform.all) |p| {
        const picked = try c.a.alloc(u32, sets.items.len);
        try combine(c, sets.items, &variants, p, picked, 0);
    }
    c.variants = variants.items;
    c.everywhere = try all(c);
}

fn combine(c: *Checker, sets: []const Unit.Targets, out: *std.ArrayList(Unit.Variant), p: Unit.Platform, picked: []u32, set: usize) Error!void {
    if (set == sets.len) return out.append(c.a, .{ .platform = p, .tags = try c.a.dupe(u32, picked) });
    for (sets[set].tags, 0..) |tag, i| if (tag.platforms.contains(p)) {
        picked[set] = @intCast(i);
        try combine(c, sets, out, p, picked, set + 1);
    };
}

fn among(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn taken(sets: []const Unit.Targets, defines: []const []const u8, name: []const u8) bool {
    for (sets) |set| for (set.tags) |t| if (std.mem.eql(u8, t.name, name)) return true;
    return among(defines, name);
}

pub fn platformsNamed(name: []const u8) ?Unit.Platforms {
    var out: Unit.Platforms = .empty;
    for (Unit.Platform.all) |p| {
        if (std.mem.eql(u8, name, @tagName(p.os())) or std.mem.eql(u8, name, @tagName(p.arch())) or std.mem.eql(u8, name, p.name()))
            out.insert(p);
    }
    return if (out.count() == 0) null else out;
}

// Sets of variants

fn words(c: *Checker) usize {
    return (c.variants.len + 63) / 64;
}

pub fn all(c: *Checker) Error!Unit.Variants {
    const w = try c.a.alloc(u64, words(c));
    @memset(w, ~@as(u64, 0));
    if (c.variants.len % 64 != 0) w[w.len - 1] = (@as(u64, 1) << @intCast(c.variants.len % 64)) - 1;
    return .{ .words = w };
}

pub fn none(c: *Checker) Error!Unit.Variants {
    const w = try c.a.alloc(u64, words(c));
    @memset(w, 0);
    return .{ .words = w };
}

pub fn both(c: *Checker, x: Unit.Variants, y: Unit.Variants) Error!Unit.Variants {
    const w = try c.a.alloc(u64, words(c));
    for (w, x.words, y.words) |*o, a, b| o.* = a & b;
    const written = if (x.written.len == 0 or std.mem.eql(u8, x.written, y.written)) y.written else if (y.written.len == 0) x.written else try std.fmt.allocPrint(c.a, "{s}, {s}", .{ x.written, y.written });
    return .{ .words = w, .written = written };
}

pub fn either(c: *Checker, x: Unit.Variants, y: Unit.Variants) Error!Unit.Variants {
    const w = try c.a.alloc(u64, words(c));
    for (w, x.words, y.words) |*o, a, b| o.* = a | b;
    return .{ .words = w };
}

fn not(c: *Checker, x: Unit.Variants) Error!Unit.Variants {
    const w = try c.a.alloc(u64, words(c));
    for (w, x.words, c.everywhere.words) |*o, a, e| o.* = ~a & e;
    return .{ .words = w };
}

pub fn meet(x: Unit.Variants, y: Unit.Variants) bool {
    for (x.words, y.words) |a, b| if (a & b != 0) return true;
    return false;
}

fn matching(c: *Checker, comptime f: anytype, ctx: anytype) Error!Unit.Variants {
    const w = try c.a.alloc(u64, words(c));
    @memset(w, 0);
    for (c.variants, 0..) |v, i| if (f(ctx, v)) {
        w[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    };
    return .{ .words = w };
}

// Conditions

/// A condition like `V1 | V3`, or null if it's wrong.
pub fn condition(c: *Checker, file: u32, at: u32, picks: []const Ast.Pick) Error!?Unit.Variants {
    var out = try none(c);
    var written: std.ArrayList(u8) = .empty;
    for (picks, 0..) |p, i| {
        out = try either(c, out, try pick(c, file, at, p) orelse return null);
        try written.print(c.a, "{s}{s}{s}{s}{s}", .{ if (i > 0) "|" else "", if (p.negated) "!" else "", if (p.range == .through) ".." else "", p.name, if (p.range == .onward) ".." else "" });
    }
    out.written = written.items;
    return out;
}

/// One platform, tag, range like `V2..` or define, maybe with `!`.
fn pick(c: *Checker, file: u32, at: u32, p: Ast.Pick) Error!?Unit.Variants {
    const picked = try named(c, file, at, p) orelse return null;
    return if (p.negated) try not(c, picked) else picked;
}

fn named(c: *Checker, file: u32, at: u32, p: Ast.Pick) Error!?Unit.Variants {
    for (c.targets, 0..) |set, s| for (set.tags, 0..) |tag, i| if (std.mem.eql(u8, tag.name, p.name)) {
        const lo: u32, const hi: u32 = reach(set, @intCast(i), p.range);
        return try matching(c, struct {
            fn f(ctx: struct { []const Unit.Tag, usize, u32, u32 }, v: Unit.Variant) bool {
                return stepsTo(ctx[0], v.tags[ctx[1]], ctx[2], ctx[3]) != null;
            }
        }.f, .{ set.tags, s, lo, hi });
    };
    if (p.range != .one) {
        try c.fail(file, at, "a range like {s}.. only works with a target set's tags", .{p.name});
        return null;
    }
    for (c.defines) |d| if (std.mem.eql(u8, d, p.name)) {
        return if (among(c.defined, d)) try all(c) else try none(c);
    };
    const platforms = platformsNamed(p.name) orelse {
        try c.fail(file, at, "{s} isn't a platform, tag or define", .{p.name});
        return null;
    };
    return try matching(c, struct {
        fn f(ps: Unit.Platforms, v: Unit.Variant) bool {
            return ps.contains(v.platform);
        }
    }.f, platforms);
}

/// How many bases down from `tag` the first from `lo` to `hi` is. Null if there's none.
fn stepsTo(tags: []const Unit.Tag, tag: u32, lo: u32, hi: u32) ?u32 {
    var at = tag;
    var steps: u32 = 0;
    while (at < lo or at > hi) : (steps += 1) at = tags[at].base orelse return null;
    return steps;
}

/// `when`, which `keys[mine]` holds on, without where another key names a nearer tag, as `V3Jp: 2` does by `V3: 1`.
pub fn nearest(c: *Checker, when: Unit.Variants, keys: []const []const Ast.Pick, mine: usize) Error!Unit.Variants {
    const w = try c.a.dupe(u64, when.words);
    for (c.variants, 0..) |v, i| if (when.contains(i)) {
        const steps = nearness(c, v, keys[mine]) orelse continue;
        for (keys) |other| if ((nearness(c, v, other) orelse continue) < steps) {
            w[i / 64] &= ~(@as(u64, 1) << @intCast(i % 64));
            break;
        };
    };
    return .{ .words = w, .written = when.written };
}

/// The fewest steps from `v`'s tags to one `picks` names.
fn nearness(c: *Checker, v: Unit.Variant, picks: []const Ast.Pick) ?u32 {
    var least: ?u32 = null;
    for (picks) |p| if (!p.negated) for (c.targets, v.tags) |set, tag| for (set.tags, 0..) |t, i| if (std.mem.eql(u8, t.name, p.name)) {
        const lo: u32, const hi: u32 = reach(set, @intCast(i), p.range);
        const steps = stepsTo(set.tags, tag, lo, hi) orelse continue;
        least = @min(least orelse steps, steps);
    };
    return least;
}

/// The first and last tag of a range from or to `at`.
fn reach(set: Unit.Targets, at: u32, range: @FieldType(Ast.Pick, "range")) struct { u32, u32 } {
    return switch (range) {
        .one => .{ at, at },
        .onward => .{ at, @intCast(set.tags.len - 1) },
        .through => .{ 0, at },
    };
}

/// Like `windows-x64`, or `windows-x64 Kai` with a tag.
pub fn variantName(c: *Checker, i: usize) Error![]const u8 {
    const v = c.variants[i];
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(c.a, v.platform.name());
    for (v.tags, c.targets) |t, set| {
        try out.append(c.a, ' ');
        try out.appendSlice(c.a, set.tags[t].name);
    }
    return out.items;
}

const tests = struct {
    test platformsNamed {
        try std.testing.expectEqual(3, platformsNamed("windows").?.count());
        try std.testing.expectEqual(2, platformsNamed("x86").?.count());
        try std.testing.expect(platformsNamed("linux-arm64").?.contains(.linux_arm64));
        try std.testing.expectEqual(null, platformsNamed("V2"));
    }
};

test {
    _ = tests;
}
