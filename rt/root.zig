//! skry_rt, the runtime in `rt.skry`. Its one export gives a `Runtime`, and the rest goes through traits.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

const lang = @import("skry_lang");
const dyn = @import("skry_dyn");
const api = @import("api");
const skry = api.skry;
const R = api.SkryRt;
const Owned = api.Skry.Owned;
const Status = R.Status;
const root = @This();

/// Promises, resolvers and queues.
pub const promises = @import("promise.zig");

/// State per task. It's fiber-local on Windows.
pub const task_local = @import("task_local.zig");

/// Guards objects from an owner's code.
pub const Guards = @import("guards.zig");

/// Passes objects between an old unit and a newer one.
pub const Bridge = @import("Bridge.zig");

/// Handles that run their end once.
pub const handles = @import("handles.zig");

/// Why calls failed.
pub const explain = @import("explain.zig");

/// Frees what this task last took and was told.
pub fn letGo() void {
    promises.letGo();
    explain.letGo();
}

/// Frees what this binary still holds, before unloading it. Only once none of its code runs.
pub fn releaseAll() void {
    task_local.releaseAll();
    handles.releaseAll();
}

const blobs = @import("blob.zig");
const Pool = @import("pool.zig");
const Lending = @import("lending.zig");

/// Closes `o`, waits for its other calls, and settles what it owes with `gone`.
pub fn close(o: *R.Owner) void {
    const closed_bit: u32 = 1 << 31;
    _ = @atomicRmw(u32, &o.calls, .Or, closed_bit, .acq_rel);
    const mine = Guards.insideOf(o);
    while (@atomicLoad(u32, &o.calls, .acquire) & ~closed_bit > mine) std.Thread.yield() catch {};
    promises.settleOwed(o);
    handles.letGo(o);
}

const U = lang.Unit;
const DValue = dyn.Value;

/// The platform we're on.
pub const platform: ?U.Platform = switch (builtin.os.tag) {
    .windows => switch (builtin.cpu.arch) {
        .x86 => .windows_x86,
        .x86_64 => .windows_x64,
        .aarch64 => .windows_arm64,
        else => null,
    },
    .linux => switch (builtin.cpu.arch) {
        .x86 => .linux_x86,
        .x86_64 => .linux_x64,
        .aarch64 => .linux_arm64,
        else => null,
    },
    .macos => switch (builtin.cpu.arch) {
        .x86_64 => .macos_x64,
        .aarch64 => .macos_arm64,
        else => null,
    },
    else => null,
};

/// The one export. Makes a runtime.
pub export fn skry_rt() callconv(.c) R.Runtime {
    const rt = Runtime.create(std.heap.smp_allocator) catch return .none;
    return .from(rt);
}

pub const Runtime = struct {
    gpa: Allocator,

    /// For short-lived things, like promises.
    pool: *Pool,

    stubs: dyn.Stubs = .{},
    readable: ?R.Readable = null,
    locators: std.hash_map.String(R.Locator) = .empty,
    units: std.ArrayList(*Unit) = .empty,
    problems: std.ArrayList(u8) = .empty,

    /// Makes a runtime for Zig, using `gpa`.
    pub fn create(gpa: Allocator) Allocator.Error!*Runtime {
        const rt = try gpa.create(Runtime);
        errdefer gpa.destroy(rt);
        rt.* = .{ .gpa = gpa, .pool = try .create(gpa) };
        return rt;
    }

    pub fn drop(rt: *Runtime) void {
        while (rt.units.items.len > 0) rt.units.items[rt.units.items.len - 1].drop();
        rt.units.deinit(rt.gpa);
        var it = rt.locators.keyIterator();
        while (it.next()) |k| rt.gpa.free(k.*);
        rt.locators.deinit(rt.gpa);
        rt.problems.deinit(rt.gpa);
        rt.stubs.deinit(rt.gpa);
        rt.pool.close();
        rt.gpa.destroy(rt);
    }

    pub fn set_readable(rt: *Runtime, readable: R.Readable) void {
        rt.readable = if (readable.table == null) null else readable;
    }

    pub fn set_locator(rt: *Runtime, scheme: []const u8, locator: R.Locator) Status {
        if (locator.table == null) {
            if (rt.locators.fetchRemove(scheme)) |kv| rt.gpa.free(kv.key);
            return .ok;
        }
        const got = rt.locators.getOrPut(rt.gpa, scheme) catch return .out_of_memory;
        if (!got.found_existing) got.key_ptr.* = rt.gpa.dupe(u8, scheme) catch {
            rt.locators.removeByPtr(got.key_ptr);
            return .out_of_memory;
        };
        got.value_ptr.* = locator;
        return .ok;
    }

    pub fn promise(rt: *Runtime, size: usize, resolver: *R.Resolver) api.Skry.Promise(u8) {
        return promises.Future.promise(rt.pool.allocator(), size, resolver);
    }

    pub fn done(rt: *Runtime, resolver: *R.Resolver) api.Skry.Done {
        return promises.Future.done(rt.pool.allocator(), resolver);
    }

    pub fn queue(rt: *Runtime) api.Skry.Queue {
        return promises.Local.make(rt.pool.allocator());
    }

    pub fn close(_: *Runtime, owner: *R.Owner) void {
        root.close(owner);
    }

    pub fn blob(rt: *Runtime, size: usize) api.Skry.Blob {
        return blobs.make(rt.pool.allocator(), size);
    }

    pub fn share(rt: *Runtime, b: api.Skry.Blob) api.Skry.Blob {
        return blobs.share(rt.pool.allocator(), b);
    }

    pub fn hold(_: *Runtime, owner: ?*R.Owner, end_task: promises.Task) usize {
        return handles.hold(owner, end_task);
    }

    pub fn end(_: *Runtime, handle: usize) bool {
        return handles.end(handle);
    }

    pub fn explain(_: *Runtime, name: []const u8, message: []const u8) void {
        root.explain.explain(name, message);
    }

    pub fn explanation(_: *Runtime, name: []const u8) []const u8 {
        return root.explain.explanation(name);
    }

    pub fn let_go(_: *Runtime) void {
        root.letGo();
    }

    pub fn load(rt: *Runtime, sources: []const R.Source, libraries: []const R.Library, tags: []const skry.String, problems: *skry.String) R.Unit {
        rt.problems.clearRetainingCapacity();
        problems.* = .empty;
        const u = rt.loadUnit(sources, libraries, tags) catch |err| {
            if (rt.problems.items.len == 0) rt.problems.appendSlice(rt.gpa, @errorName(err)) catch {};
            problems.* = .from(rt.problems.items);
            return .none;
        };
        return .from(u);
    }

    fn loadUnit(rt: *Runtime, sources: []const R.Source, libraries: []const R.Library, tags: []const skry.String) !*Unit {
        const here = platform orelse return error.Unsupported;
        const u = try rt.gpa.create(Unit);
        errdefer rt.gpa.destroy(u);
        u.* = .{ .rt = rt, .arena = .init(rt.gpa), .unit = undefined, .variant = 0 };
        errdefer u.arena.deinit();
        const a = u.arena.allocator();
        const inputs = try a.alloc(lang.CheckInput, sources.len);
        for (sources, inputs) |s, *in| in.* = .{ .path = try a.dupe(u8, s.path.slice()), .source = try a.dupe(u8, s.text.slice()), .private = s.is_private, .outside = s.is_outside };
        const skbs = try a.alloc(lang.skb.Library, libraries.len);
        for (libraries, skbs) |l, *to| to.* = .{ .name = try a.dupe(u8, l.name.slice()), .text = l.skb.slice() };
        const used = try a.alloc(lang.CheckLibrary, libraries.len);
        for (skbs, used) |l, *to| {
            var problem: []const u8 = "";
            const read = try a.create(lang.Unit);
            read.* = lang.skb.read(a, rt.gpa, l.text, skbs, &problem) catch |err| {
                try rt.problems.print(rt.gpa, "{s}: {s}\n", .{ l.name, if (err == error.Failed) problem else @errorName(err) });
                return err;
            };
            to.* = .{ .name = l.name, .unit = read };
        }
        var diagnostics: std.ArrayList(lang.CheckDiagnostic) = .empty;
        u.unit = lang.check(a, inputs, .{ .libraries = used }, &diagnostics) catch |err| {
            if (err == error.CheckFailed) for (diagnostics.items) |d| {
                if (d.file == lang.no_file) {
                    try rt.problems.print(rt.gpa, "{s}\n", .{d.message});
                } else {
                    const f = if (d.file < inputs.len) inputs[d.file] else lang.CheckInput{ .path = "", .source = "" };
                    const at = lang.location(f.source, d.at);
                    try rt.problems.print(rt.gpa, "{s}:{d}:{d}: {s}\n", .{ f.path, at.line, at.column, d.message });
                }
            };
            return err;
        };
        const names = try a.alloc([]const u8, tags.len);
        for (tags, names) |t, *n| n.* = t.slice();
        u.variant = u.unit.variant(here, names) orelse {
            try rt.problems.appendSlice(rt.gpa, "no variant has this platform and those tags");
            return error.Missing;
        };
        for (u.unit.decls, 0..) |d, i| try u.names.put(a, d.name, @fromBackingInt(@intCast(i)));
        try rt.units.append(rt.gpa, u);
        return u;
    }

    fn canRead(rt: *Runtime, address: u64, len: u64) bool {
        if (len == 0) return true;
        const r = rt.readable orelse return true;
        return r.check(@intCast(address), @intCast(len));
    }
};

pub const Unit = struct {
    rt: *Runtime,
    arena: std.heap.ArenaAllocator,
    unit: U,
    variant: usize,
    names: std.hash_map.String(U.DeclId) = .empty,
    functions: std.hash_map.String(*Function) = .empty,
    constants: std.hash_map.String(usize) = .empty,
    arguments: std.hash_map.Auto(struct { decl: U.DeclId, index: u32, field: u32 }, usize) = .empty,

    /// Why the last `from_json` failed.
    problem: std.ArrayList(u8) = .empty,

    pub fn drop(u: *Unit) void {
        const rt = u.rt;
        u.problem.deinit(rt.gpa);
        for (rt.units.items, 0..) |x, i| if (x == u) {
            _ = rt.units.orderedRemove(i);
            break;
        };
        var arena = u.arena;
        rt.gpa.destroy(u);
        arena.deinit();
    }

    // Types

    pub fn type_named(u: *Unit, name: []const u8, out: *R.Type) Status {
        const d = u.names.get(name) orelse return .missing;
        out.* = typeId(u.unit.decl(d).type orelse return .wrong_kind);
        return .ok;
    }

    pub fn kind(u: *Unit, t: R.Type) R.Kind {
        return switch (u.typeView(typeOf(t)).kind()) {
            inline else => |x| @field(R.Kind, @tagName(x)),
        };
    }

    pub fn type_name(u: *Unit, t: R.Type) []const u8 {
        return switch (u.unit.typeOf(typeOf(t))) {
            .decl => |d| u.unit.decl(d).name,
            else => "",
        };
    }

    pub fn size_of(u: *Unit, t: R.Type) usize {
        return @intCast(u.typeView(typeOf(t)).size());
    }

    pub fn field_count(u: *Unit, t: R.Type) u32 {
        return @intCast((u.typeView(typeOf(t)).fields() catch return 0).len);
    }

    pub fn field_name(u: *Unit, t: R.Type, index: u32) []const u8 {
        const fields = u.typeView(typeOf(t)).fields() catch return "";
        if (index >= fields.len or !fields[index].only.contains(u.variant)) return "";
        return fields[index].name;
    }

    pub fn member_count(u: *Unit, t: R.Type) u32 {
        const e = u.enumOf(t) orelse return 0;
        return @intCast(e.members.len);
    }

    pub fn member_name(u: *Unit, t: R.Type, index: u32) []const u8 {
        const e = u.enumOf(t) orelse return "";
        if (index >= e.members.len or !e.members[index].only.contains(u.variant)) return "";
        return e.members[index].name;
    }

    fn enumOf(u: *Unit, t: R.Type) ?U.Enum {
        const d = u.typeView(typeOf(t)).decl() orelse return null;
        return switch (u.unit.decl(d).kind) {
            .@"enum", .error_set => |e| e,
            else => null,
        };
    }

    // Declarations

    pub fn constant(u: *Unit, name: []const u8, out: *R.Value) Status {
        const d = u.names.get(name) orelse return .missing;
        const c = switch (u.unit.decl(d).kind) {
            .constant => |c| c,
            else => return .wrong_kind,
        };
        const got = u.constants.getOrPut(u.arena.allocator(), u.unit.decl(d).name) catch return .out_of_memory;
        if (!got.found_existing) {
            got.value_ptr.* = materialize(u, c.type, c.value) catch |err| {
                u.constants.removeByPtr(got.key_ptr);
                return statusOf(err);
            };
        }
        out.* = .{ .type = typeId(c.type), .address = got.value_ptr.*, .count = .none };
        return .ok;
    }

    pub fn attribute_count(u: *Unit, decl: []const u8) u32 {
        const d = u.names.get(decl) orelse return 0;
        return @intCast(u.unit.decl(d).attributes.len);
    }

    pub fn attribute_name(u: *Unit, decl: []const u8, index: u32) []const u8 {
        const attr = u.attributeOf(decl, index) orelse return "";
        return u.unit.decl(attr.decl).name;
    }

    pub fn argument(u: *Unit, decl: []const u8, index: u32, named: []const u8, out: *R.Value) Status {
        const d = u.names.get(decl) orelse return .missing;
        const attr = u.attributeOf(decl, index) orelse return .missing;
        const fields = u.unit.decl(attr.decl).kind.attribute.fields;
        const f: u32 = for (fields, 0..) |x, i| {
            if (std.mem.eql(u8, x.name, named)) break @intCast(i);
        } else return .missing;
        const t = fields[f].type orelse return .wrong_kind;
        const got = u.arguments.getOrPut(u.arena.allocator(), .{ .decl = d, .index = index, .field = f }) catch return .out_of_memory;
        if (!got.found_existing) {
            const val: U.Value = if (argOf(u, attr, f)) |arg| arg.value else .null;
            got.value_ptr.* = materialize(u, t, val) catch |err| {
                u.arguments.removeByPtr(got.key_ptr);
                return statusOf(err);
            };
        }
        out.* = .{ .type = typeId(t), .address = got.value_ptr.*, .count = .none };
        return .ok;
    }

    /// Attribute `index` of `decl`, if it's on this platform.
    fn attributeOf(u: *Unit, decl: []const u8, index: u32) ?U.Attribute {
        const d = u.names.get(decl) orelse return null;
        const attrs = u.unit.decl(d).attributes;
        if (index >= attrs.len) return null;
        const attr = attrs[index];
        // A field that's only given for other platforms isn't here
        for (attr.args) |arg| if (argOf(u, attr, arg.field) == null) return null;
        return attr;
    }

    pub fn static_named(u: *Unit, name: []const u8, out: *R.Value) Status {
        const d = u.names.get(name) orelse return .missing;
        const s = switch (u.unit.decl(d).kind) {
            .static => |s| s,
            else => return .wrong_kind,
        };
        const at = resolve(u, d, s.found) catch |err| return statusOf(err);
        out.* = .{ .type = typeId(s.type), .address = at, .count = .none };
        return .ok;
    }

    pub fn function(u: *Unit, name: []const u8, out: *R.Function) Status {
        out.* = .none;
        if (u.functions.get(name)) |f| {
            out.* = .from(f);
            return .ok;
        }
        const d = u.names.get(name) orelse return .missing;
        const fd = switch (u.unit.decl(d).kind) {
            .function => |f| f,
            else => return .wrong_kind,
        };
        if (fd.found == .table) return .wrong_kind;
        const f = u.functionOf(d) catch |err| return statusOf(err);
        out.* = .from(f);
        return .ok;
    }

    /// Finds function `d`. The unit holds it.
    fn functionOf(u: *Unit, d: U.DeclId) !*Function {
        if (u.functions.get(u.unit.decl(d).name)) |f| return f;
        if (dyn.platform == null) return error.Unsupported;
        const fd = u.unit.decl(d).kind.function;
        const a = u.arena.allocator();
        const f = try a.create(Function);
        if (fd.found == .slot) {
            var rest = fd.signature;
            rest.params = rest.params[1..];
            f.* = .{ .plan = try dyn.Plan.method(a, &u.unit, rest, u.variant), .slot = fd.found.slot.on(u.unit.decl(d).*, u.variant) orelse return error.Missing };
            try u.functions.put(a, u.unit.decl(d).name, f);
            return f;
        }
        const at = try resolve(u, d, fd.found);
        f.* = .{ .plan = try dyn.Plan.make(a, &u.unit, fd.signature, u.variant, &.{}), .address = at };
        try u.functions.put(a, u.unit.decl(d).name, f);
        return f;
    }

    pub fn load_table(u: *Unit, name: []const u8, args: [*]const *anyopaque, out: *R.Table) Status {
        out.* = .none;
        const d = u.names.get(name) orelse return .missing;
        const t = switch (u.unit.decl(d).kind) {
            .table => |t| t,
            else => return .wrong_kind,
        };
        const table = Table.load(u, t, args) catch |err| return statusOf(err);
        out.* = .from(table);
        return .ok;
    }

    // Values

    pub fn field(u: *Unit, value: R.Value, name: []const u8, out: *R.Value) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        return give(v.get(name), out);
    }

    pub fn base(u: *Unit, value: R.Value, out: *R.Value) Status {
        const b = (u.viewOf(value) catch |err| return statusOf(err)).base() catch |err| return statusOf(err);
        return give(b orelse return .missing, out);
    }

    pub fn inner(u: *Unit, value: R.Value, out: *R.Value) Status {
        return give((u.viewOf(value) catch |err| return statusOf(err)).inner(), out);
    }

    pub fn deref(u: *Unit, value: R.Value, out: *R.Value) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        const d = v.deref() catch |err| return statusOf(err);
        return give(d orelse return .missing, out);
    }

    pub fn element(u: *Unit, value: R.Value, index: u64, out: *R.Value) Status {
        const v = u.viewOf(value) catch |err| return statusOf(err);
        if (v.kind() != .array) u.guard(v) catch |err| return statusOf(err);
        return give(v.element(index), out);
    }

    pub fn len(u: *Unit, value: R.Value, out: *u64) Status {
        const v = u.viewOf(value) catch |err| return statusOf(err);
        if (v.kind() != .array) u.guard(v) catch |err| return statusOf(err);
        out.* = v.len() catch |err| return statusOf(err);
        return .ok;
    }

    pub fn some(u: *Unit, value: R.Value, out: *R.Value) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        const s = v.some() catch |err| return statusOf(err);
        return give(s orelse return .missing, out);
    }

    pub fn set_some(u: *Unit, value: R.Value, out: *R.Value) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        return give(v.setSome(), out);
    }

    pub fn set_none(u: *Unit, value: R.Value) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        v.setNone() catch |err| return statusOf(err);
        return .ok;
    }

    pub fn payload(u: *Unit, value: R.Value, out: *R.Value) Status {
        return give((u.viewOf(value) catch |err| return statusOf(err)).payload(), out);
    }

    pub fn failure(u: *Unit, value: R.Value, out: *R.Value) Status {
        return give((u.viewOf(value) catch |err| return statusOf(err)).failure(), out);
    }

    pub fn int(u: *Unit, value: R.Value, out: *i64) Status {
        const n = u.readInt(value) catch |err| return statusOf(err);
        out.* = std.math.cast(i64, n) orelse return .out_of_range;
        return .ok;
    }

    pub fn uint(u: *Unit, value: R.Value, out: *u64) Status {
        const n = u.readInt(value) catch |err| return statusOf(err);
        out.* = std.math.cast(u64, n) orelse return .out_of_range;
        return .ok;
    }

    fn readInt(u: *Unit, value: R.Value) !i128 {
        return (try u.read(value)).int();
    }

    pub fn set_int(u: *Unit, value: R.Value, to: i64) Status {
        return u.writeInt(value, to);
    }

    pub fn set_uint(u: *Unit, value: R.Value, to: u64) Status {
        return u.writeInt(value, to);
    }

    fn writeInt(u: *Unit, value: R.Value, to: i128) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        v.setInt(to) catch |err| return statusOf(err);
        return .ok;
    }

    pub fn float(u: *Unit, value: R.Value, out: *f64) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        out.* = v.float() catch |err| return statusOf(err);
        return .ok;
    }

    pub fn set_float(u: *Unit, value: R.Value, to: f64) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        v.setFloat(to) catch |err| return statusOf(err);
        return .ok;
    }

    pub fn boolean(u: *Unit, value: R.Value, out: *bool) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        out.* = v.boolean() catch |err| return statusOf(err);
        return .ok;
    }

    pub fn set_boolean(u: *Unit, value: R.Value, to: bool) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        v.setBool(to) catch |err| return statusOf(err);
        return .ok;
    }

    pub fn member(u: *Unit, value: R.Value, out: *skry.String) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        const m = v.member() catch |err| return statusOf(err);
        out.* = .from(m orelse return .missing);
        return .ok;
    }

    pub fn set_member(u: *Unit, value: R.Value, name: []const u8) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        v.setMember(name) catch |err| return statusOf(err);
        return .ok;
    }

    pub fn bits(u: *Unit, value: R.Value, name: []const u8, out: *i64) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        const i = (v.fieldIndex(name) catch |err| return statusOf(err)) orelse return .missing;
        out.* = std.math.cast(i64, v.bits(i) catch |err| return statusOf(err)) orelse return .out_of_range;
        return .ok;
    }

    pub fn set_bits(u: *Unit, value: R.Value, name: []const u8, to: i64) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        const i = (v.fieldIndex(name) catch |err| return statusOf(err)) orelse return .missing;
        v.setBits(i, to) catch |err| return statusOf(err);
        return .ok;
    }

    pub fn address(u: *Unit, value: R.Value, out: *usize) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        out.* = @intCast(v.address() catch |err| return statusOf(err));
        return .ok;
    }

    pub fn set_address(u: *Unit, value: R.Value, to: usize) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        v.setAddress(to) catch |err| return statusOf(err);
        return .ok;
    }

    pub fn set_slice(u: *Unit, value: R.Value, items: usize, count: u64) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        v.setSlice(items, count) catch |err| return statusOf(err);
        return .ok;
    }

    pub fn text(u: *Unit, value: R.Value, out: *skry.String) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        const windows = u.unit.variants[u.variant].platform.os() == .windows;
        const at = v.word(0);
        switch (v.kind()) {
            .string => {
                if (at == 0) return .missing;
                if (!u.rt.canRead(at, v.word(v.wordSize()))) return .unreadable;
            },
            .cstring => if (at != 0) u.scan(at, 1) catch |err| return statusOf(err),
            .osstring => if (windows) return .wrong_kind else if (at != 0) u.scan(at, 1) catch |err| return statusOf(err),
            else => return .wrong_kind,
        }
        out.* = .from((v.text() catch |err| return statusOf(err)) orelse return .missing);
        return .ok;
    }

    pub fn text16(u: *Unit, value: R.Value, out: *skry.ConstSlice(u16)) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        if (v.kind() == .osstring and v.word(0) != 0) u.scan(v.word(0), 2) catch |err| return statusOf(err);
        out.* = .from((v.text16() catch |err| return statusOf(err)) orelse return .missing);
        return .ok;
    }

    /// Checks that a zero-ended string can be read, a page at a time.
    fn scan(u: *Unit, start: u64, size: u8) !void {
        var at = start;
        while (true) {
            const page_end = std.mem.alignForward(u64, at + 1, 4096);
            if (!u.rt.canRead(at, page_end - at)) return error.Unreadable;
            while (at < page_end) : (at += size) {
                const p: [*]const u8 = @ptrFromInt(@as(usize, @intCast(at)));
                if (std.mem.allEqual(u8, p[0..size], 0)) return;
            }
        }
    }

    pub fn pair(u: *Unit, value: R.Value, data: *usize, table: *usize) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        const p = v.pair() catch |err| return statusOf(err);
        data.* = @intCast(p.self);
        table.* = @intCast(p.table);
        return .ok;
    }

    pub fn set_pair(u: *Unit, value: R.Value, data: usize, table: usize) Status {
        const v = u.read(value) catch |err| return statusOf(err);
        v.setPair(.{ .self = data, .table = table }) catch |err| return statusOf(err);
        return .ok;
    }

    // Copies and wrappers

    pub fn copy(u: *Unit, value: R.Value, out: *R.Value) Owned {
        const c = Copy.make(u, value) catch return .none;
        out.* = .{ .type = value.type, .address = @intFromPtr(c.copy.value.ptr), .count = value.count };
        return .from(c);
    }

    pub fn to_json(u: *Unit, value: R.Value, out: *skry.String) Owned {
        out.* = .empty;
        const j = Json.write(u, value) catch return .none;
        out.* = .from(j.text);
        return .from(j);
    }

    pub fn from_json(u: *Unit, t: R.Type, json: []const u8, out: *R.Value, problem: *skry.String) Owned {
        u.problem.clearRetainingCapacity();
        problem.* = .empty;
        var p: dyn.json.Problem = .{};
        const j = Json.read(u, typeOf(t), json, &p, out) catch |err| {
            if (p.line != 0) {
                u.problem.print(u.rt.gpa, "line {d}: not JSON", .{p.line}) catch {};
            } else {
                u.problem.print(u.rt.gpa, "{s}: {s}", .{ if (p.path.len == 0) "." else p.path, @errorName(err) }) catch {};
            }
            problem.* = .from(u.problem.items);
            return .none;
        };
        return .from(j);
    }

    pub fn guards(u: *Unit, owner: *R.Owner) R.Guards {
        if (dyn.platform == null) return .none;
        return .from(Guards.create(u.rt.gpa, &u.unit, u.variant, owner) catch return .none);
    }

    pub fn lending(u: *Unit, t: R.Type) R.Lending {
        return .from(Lending.create(u.rt.gpa, u, t));
    }

    pub fn wrap(u: *Unit, t: R.Type, handler: R.Handler, out: *R.Value) Owned {
        const w = Wrapper.make(u, typeOf(t), handler) catch return .none;
        out.* = .{ .type = t, .address = w.address(), .count = .none };
        return .from(w);
    }

    // Views

    fn view(u: *Unit, t: U.TypeId, at: usize) DValue {
        return .at(&u.unit, u.variant, t, @ptrFromInt(at));
    }

    /// A view for asking about `t`. Doesn't read anything.
    fn typeView(u: *Unit, t: U.TypeId) DValue {
        return u.view(t, @intFromPtr(&placeholder));
    }

    /// A value's view, or `missing` if it's at 0.
    fn viewOf(u: *Unit, value: R.Value) error{Missing}!DValue {
        if (value.address == 0) return error.Missing;
        var v = u.view(typeOf(value.type), value.address);
        v.count = value.count.get();
        return v;
    }

    /// A value's view, once its bytes are known to be readable.
    fn read(u: *Unit, value: R.Value) error{ Missing, Unreadable }!DValue {
        const v = try u.viewOf(value);
        try u.guard(v);
        return v;
    }

    fn guard(u: *Unit, v: DValue) error{Unreadable}!void {
        if (!u.rt.canRead(@intFromPtr(v.ptr), v.size())) return error.Unreadable;
    }
};

const Table = struct {
    arena: std.heap.ArenaAllocator,

    /// The functions the loader found, by name.
    functions: std.hash_map.String(*Function) = .empty,

    fn load(u: *Unit, t: U.Table, args: [*]const *anyopaque) !*Table {
        const loader = try u.functionOf(t.loader);
        const sig = u.unit.decl(t.loader).kind.function.signature;
        // The name goes last, as a cstring
        if (sig.params.len == 0 or u.unit.resolved(sig.params[sig.params.len - 1].type) != .cstring) return error.Unsupported;
        const table = try u.rt.gpa.create(Table);
        table.* = .{ .arena = .init(u.rt.gpa) };
        errdefer table.drop();
        const a = table.arena.allocator();
        const lead = sig.params.len - 1;
        const passed = try a.alloc(*const anyopaque, sig.params.len);
        for (passed[0..lead], 0..) |*p, i| p.* = args[i];
        for (t.functions) |f| {
            const fd = u.unit.decl(f);
            if (!fd.only.contains(u.variant)) continue;
            const short = fd.name[if (std.mem.lastIndexOfScalar(u8, fd.name, '.')) |dot| dot + 1 else 0..];
            const symbol: [*:0]const u8 = try a.dupeSentinel(u8, short, 0);
            passed[lead] = @ptrCast(&symbol);
            var found: usize = 0;
            dyn.call(&loader.plan, loader.address, passed, &found);
            if (found == 0) continue;
            const fun = try a.create(Function);
            fun.* = .{ .plan = try dyn.Plan.make(a, &u.unit, fd.kind.function.signature, u.variant, &.{}), .address = found };
            try table.functions.put(a, short, fun);
        }
        return table;
    }

    pub fn function(t: *Table, name: []const u8, out: *R.Function) Status {
        const n = name;
        const short = n[if (std.mem.lastIndexOfScalar(u8, n, '.')) |dot| dot + 1 else 0..];
        out.* = .from(t.functions.get(short) orelse {
            out.* = .none;
            return .missing;
        });
        return .ok;
    }

    pub fn drop(t: *Table) void {
        var arena = t.arena;
        arena.child_allocator.destroy(t);
        arena.deinit();
    }
};

pub const Function = struct {
    plan: dyn.Plan,
    address: usize = 0,

    /// Where it is in its object's table, in place of an address.
    slot: ?u32 = null,

    pub fn call(f: *Function, args: [*]const *anyopaque, result: *anyopaque) Status {
        const address = if (f.slot) |slot| @as(*const *const [*]const usize, @ptrCast(@alignCast(args[0]))).*.*[slot] else f.address;
        dyn.call(&f.plan, address, args[0..f.plan.args.len], result);
        return .ok;
    }
};

pub const Copy = struct {
    gpa: Allocator,
    copy: dyn.copy.Copy,

    pub fn make(u: *Unit, value: R.Value) !*Copy {
        const v = try u.viewOf(value);
        const c = try u.rt.gpa.create(Copy);
        errdefer u.rt.gpa.destroy(c);
        const Check = struct {
            fn check(ctx: ?*anyopaque, at: u64, n: u64) bool {
                return @as(*Runtime, @ptrCast(@alignCast(ctx))).canRead(at, n);
            }
        };
        c.* = .{ .gpa = u.rt.gpa, .copy = try dyn.copy.copy(u.rt.gpa, v, .{ .readable = .{ .ctx = u.rt, .check = &Check.check } }) };
        return c;
    }

    pub fn drop(c: *Copy) void {
        c.copy.deinit();
        c.gpa.destroy(c);
    }
};

/// A value read from JSON, or the JSON of one.
const Json = struct {
    arena: std.heap.ArenaAllocator,
    gpa: Allocator,
    text: []const u8 = "",

    fn make(u: *Unit) !*Json {
        const j = try u.rt.gpa.create(Json);
        j.* = .{ .arena = .init(u.rt.gpa), .gpa = u.rt.gpa };
        return j;
    }

    /// Use a copy, so everything it points at gets checked first
    fn write(u: *Unit, value: R.Value) !*Json {
        const c = try Copy.make(u, value);
        defer c.drop();
        const j = try make(u);
        errdefer j.drop();
        var out: std.Io.Writer.Allocating = .init(j.arena.allocator());
        dyn.json.write(&out.writer, c.copy.value, .{}) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        j.text = out.written();
        return j;
    }

    fn read(u: *Unit, t: U.TypeId, text: []const u8, problem: *dyn.json.Problem, out: *R.Value) !*Json {
        const j = try make(u);
        errdefer j.drop();
        const v = try dyn.json.read(j.arena.allocator(), &u.unit, u.variant, t, text, problem);
        out.* = .{ .type = typeId(t), .address = @intFromPtr(v.ptr), .count = .none };
        return j;
    }

    pub fn drop(j: *Json) void {
        var arena = j.arena;
        j.gpa.destroy(j);
        arena.deinit();
    }
};

const Wrapper = struct {
    unit: *Unit,
    wrapper: *dyn.Wrapper,
    handler: R.Handler,

    /// A fn value or trait object to hand on.
    held: [2]usize = .{ 0, 0 },

    fn make(u: *Unit, t: U.TypeId, handler: R.Handler) !*Wrapper {
        if (dyn.platform == null) return error.Unsupported;
        const gpa = u.rt.gpa;
        const w = try gpa.create(Wrapper);
        errdefer gpa.destroy(w);
        w.* = .{ .unit = u, .wrapper = undefined, .handler = handler };
        const v = u.typeView(t);
        switch (v.kind()) {
            .function => {
                const sig = u.unit.resolved(t).function;
                w.wrapper = try dyn.Wrapper.fnValue(gpa, &u.rt.stubs, &u.unit, u.variant, sig, &handle, w, &dropped);
                w.held = w.wrapper.pair();
            },
            .trait => {
                const d = v.decl().?;
                w.wrapper = try dyn.Wrapper.trait(gpa, &u.rt.stubs, &u.unit, u.variant, d, &handle, w);
                if (u.unit.decl(d).kind.trait.dispatch == .object) w.held = w.wrapper.pair();
            },
            else => return error.WrongKind,
        }
        return w;
    }

    fn address(w: *Wrapper) usize {
        return if (w.held[1] != 0) @intFromPtr(&w.held) else w.wrapper.object();
    }

    fn handle(data: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
        const w: *Wrapper = @ptrCast(@alignCast(data));
        w.handler.call(slot, args.ptr, result);
    }

    fn dropped(data: ?*anyopaque) void {
        const w: *Wrapper = @ptrCast(@alignCast(data));
        w.handler.drop();
    }

    pub fn drop(w: *Wrapper) void {
        const gpa = w.unit.rt.gpa;
        w.wrapper.destroy(gpa, &w.unit.rt.stubs);
        gpa.destroy(w);
    }
};

// Helpers

/// Stands in for a value when asking about a type.
var placeholder: u64 align(16) = 0;

fn typeOf(t: R.Type) U.TypeId {
    return @fromBackingInt(@backingInt(t));
}

fn typeId(t: U.TypeId) R.Type {
    return @fromBackingInt(@backingInt(t));
}

/// Turns an inner value into the API's kind.
fn give(got: DValue.Error!DValue, out: *R.Value) Status {
    const v = got catch |err| return statusOf(err);
    out.* = .{ .type = typeId(v.type), .address = @intFromPtr(v.ptr), .count = .from(v.count) };
    return .ok;
}

fn statusOf(err: anyerror) Status {
    return switch (err) {
        error.WrongKind => .wrong_kind,
        error.OutOfRange => .out_of_range,
        error.Missing => .missing,
        error.Unreadable => .unreadable,
        error.OutOfMemory => .out_of_memory,
        else => .unsupported,
    };
}

/// Finds a function or static through its export or locator.
fn resolve(u: *Unit, d: U.DeclId, found: U.Found) !usize {
    const a = u.arena.allocator();
    switch (found) {
        .@"export" => |e| {
            const name = for (e.names) |n| {
                if (n.when) |w| if (w.contains(u.variant)) break n;
            } else for (e.names) |n| {
                if (n.when == null) break n;
            } else return error.Missing;
            const library = if (builtin.os.tag == .windows)
                try std.unicode.utf8ToUtf16LeAllocZ(a, name.library)
            else
                try a.dupeSentinel(u8, name.library, 0);
            var slot: usize = 0;
            const at = skry.find(&slot, library, try a.dupeSentinel(u8, name.symbol, 0));
            return if (at == 0) error.Missing else at;
        },
        .located => |i| {
            const attr = u.unit.decl(d).attributes[i];
            const scheme = u.unit.decl(attr.decl).name;
            const short = scheme[if (std.mem.lastIndexOfScalar(u8, scheme, '.')) |dot| dot + 1 else 0..];
            const locator = u.rt.locators.get(scheme) orelse u.rt.locators.get(short) orelse return error.Missing;
            const at = locator.locate(.from(u), u.unit.decl(d).name, i);
            return if (at == 0) error.Missing else at;
        },
        // A field has no code to call, only its `place`
        .table, .made, .entry, .given, .field, .slot => return error.Unsupported,
    }
}

/// The argument for `field` on this platform.
fn argOf(u: *Unit, attr: U.Attribute, field: u32) ?U.Attribute.Arg {
    for (attr.args) |arg| if (arg.field == field) if (arg.when) |w| if (w.contains(u.variant)) return arg;
    for (attr.args) |arg| if (arg.field == field and arg.when == null) return arg;
    return null;
}

/// Writes constant `val` into the unit's arena.
fn materialize(u: *Unit, t: U.TypeId, val: U.Value) !usize {
    const a = u.arena.allocator();
    const v = try dyn.fill.make(a, &u.unit, u.variant, t);
    try dyn.fill.fill(a, v, val);
    return @intFromPtr(v.ptr);
}

test {
    _ = @import("tests.zig");
    _ = task_local;
    _ = handles;
}
