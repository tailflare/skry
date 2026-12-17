//! One end of a connection. It serves Skry objects, and makes objects whose calls go to the other end.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Unit = @import("skry_lang").Unit;
const dyn = @import("skry_dyn");
const Value = dyn.Value;
const Plan = dyn.Plan;
const Wrapper = dyn.Wrapper;
const checks = @import("check.zig");
const rtz = @import("skry_rt_zig");
const Resolver = rtz.Resolver;
const Task = @typeInfo(@TypeOf(rtz.Skry.Queue.post)).@"fn".param_types[1].?;

const Peer = @This();

gpa: Allocator,
io: std.Io,

/// Makes our calls' promises.
rt: rtz.Runtime,
unit: *const Unit,

/// This platform's variant of `unit`.
variant: usize,
out: *std.Io.Writer,

/// Held while writing a line to `out`.
sending: std.Io.Mutex = .init,

/// Held for everything below.
lock: std.Io.Mutex = .init,
stubs: dyn.Stubs = .{},
said_hello: bool = false,
closed: bool = false,
served: std.array_hash_map.String(*Served) = .empty,

/// The other end's traits and hashes, once it's said hello.
remote: ?std.hash_map.String(u64) = null,
names: std.heap.ArenaAllocator,

/// Spare arenas, so messages don't need new ones.
rooms: std.ArrayList(*Room) = .empty,

/// For `rooms`. Take it after `lock` if you need both.
rooms_lock: std.Io.Mutex = .init,
next_id: u64 = 1,
next_fn: u64 = 1,
calls: std.array_hash_map.Auto(u64, *Call) = .empty,
callbacks: std.hash_map.Auto(u64, Callback) = .empty,
incoming: std.array_hash_map.Auto(u64, *Incoming) = .empty,
callees: std.array_hash_map.Auto(*Callee, void) = .empty,
promises: std.hash_map.Auto(Unit.DeclId, *PromiseKind) = .empty,
fns: std.hash_map.Auto(Unit.TypeId, *FnKind) = .empty,
clients: std.ArrayList(*Client) = .empty,

/// How many replies are being sent. `close` waits for them.
replying: usize = 0,
replied: std.Io.Condition = .init,

/// How many of the other end's calls aren't freed yet.
live: usize = 0,

/// Set by `destroy` if calls are still finishing. The last one frees the peer.
destroying: bool = false,

/// Why `serve` or `client` refused a trait.
note: []const u8 = "",

const Room = std.heap.ArenaAllocator;

/// The most memory a spare room holds on to.
const spare_size = 1 << 20;

pub const Error = Allocator.Error || std.Io.Writer.Error || Plan.Error || Wrapper.Error || error{
    /// The trait can't be used remotely. `note` says why.
    NotRemote,

    /// The hello was already sent, so it's too late to serve more.
    TooLate,

    /// The other end broke the protocol. Close the connection.
    Refused,
};

/// Makes a peer that writes to `out`.
pub fn create(gpa: Allocator, io: std.Io, rt: rtz.Runtime, unit: *const Unit, variant: usize, out: *std.Io.Writer) Allocator.Error!*Peer {
    const p = try gpa.create(Peer);
    p.* = .{ .gpa = gpa, .io = io, .rt = rt, .unit = unit, .variant = variant, .out = out, .names = .init(gpa) };
    return p;
}

/// Call it after `close`, once nothing uses its objects.
pub fn destroy(p: *Peer) void {
    p.lock.lockUncancelable(p.io);
    const later = p.live > 0;
    p.destroying = later;
    p.lock.unlock(p.io);
    if (!later) p.free();
}

fn free(p: *Peer) void {
    const a = p.gpa;
    for (p.calls.values()) |c| c.free();
    p.calls.deinit(a);
    p.callbacks.deinit(a);
    p.incoming.deinit(a);
    for (p.callees.keys()) |c| a.destroy(c);
    p.callees.deinit(a);
    for (p.served.values()) |s| s.free(p);
    p.served.deinit(a);
    for (p.clients.items) |c| c.free(p);
    p.clients.deinit(a);
    var promises = p.promises.valueIterator();
    while (promises.next()) |k| k.*.free(p);
    p.promises.deinit(a);
    var fns = p.fns.valueIterator();
    while (fns.next()) |k| k.*.free(p);
    p.fns.deinit(a);
    p.stubs.deinit(a);
    p.names.deinit();
    for (p.rooms.items) |x| p.end(x);
    p.rooms.deinit(a);
    a.destroy(p);
}

/// An empty room. Return it with `giveBack`.
fn borrow(p: *Peer) Allocator.Error!*Room {
    {
        p.rooms_lock.lockUncancelable(p.io);
        defer p.rooms_lock.unlock(p.io);
        if (p.rooms.pop()) |x| return x;
    }
    const x = try p.gpa.create(Room);
    x.* = .init(p.gpa);
    return x;
}

fn giveBack(p: *Peer, x: *Room) void {
    _ = x.reset(.{ .retain_with_limit = spare_size });
    p.rooms_lock.lockUncancelable(p.io);
    defer p.rooms_lock.unlock(p.io);
    p.rooms.append(p.gpa, x) catch p.end(x);
}

fn end(p: *Peer, x: *Room) void {
    x.deinit();
    p.gpa.destroy(x);
}

/// Serves `object` to the other end. Has to be before the hello.
pub fn serve(p: *Peer, d: Unit.DeclId, object: Value.Pair) Error!void {
    p.lock.lockUncancelable(p.io);
    defer p.lock.unlock(p.io);
    if (p.said_hello) return error.TooLate;
    if (checks.check(p.unit, d)) |why| {
        p.note = why;
        return error.NotRemote;
    }
    const s = try p.gpa.create(Served);
    errdefer p.gpa.destroy(s);
    s.* = .{ .decl = d, .object = object, .methods = try p.methods(d, true) };
    try p.served.put(p.gpa, p.unit.decl(d).name, s);
}

/// An object whose calls go to the other end. Lasts as long as the peer.
pub fn client(p: *Peer, d: Unit.DeclId) Error!Value.Pair {
    p.lock.lockUncancelable(p.io);
    defer p.lock.unlock(p.io);
    if (checks.check(p.unit, d)) |why| {
        p.note = why;
        return error.NotRemote;
    }
    const c = try p.gpa.create(Client);
    errdefer p.gpa.destroy(c);
    c.* = .{ .peer = p, .decl = d, .methods = try p.methods(d, false), .wrapper = undefined };
    c.wrapper = try Wrapper.trait(p.gpa, &p.stubs, p.unit, p.variant, d, &Client.call, c);
    try p.clients.append(p.gpa, c);
    const self, const table = c.wrapper.pair();
    return .{ .self = self, .table = table };
}

/// Reads lines from `in` until it ends or the protocol breaks, then closes.
pub fn run(p: *Peer, in: *std.Io.Reader) void {
    defer p.close();
    p.hello() catch return;
    var buffer: std.Io.Writer.Allocating = .init(p.gpa);
    defer buffer.deinit();
    while (true) {
        buffer.clearRetainingCapacity();
        _ = in.streamDelimiter(&buffer.writer, '\n') catch return;
        in.toss(1);
        p.receive(buffer.written()) catch return;
    }
}

/// Fails every unfinished call with `gone`. Sends nothing after it returns.
pub fn close(p: *Peer) void {
    p.lock.lockUncancelable(p.io);
    if (p.closed) return p.lock.unlock(p.io);
    p.closed = true;
    var settle: std.ArrayList(*Call) = .empty;
    defer settle.deinit(p.gpa);
    settle.appendSlice(p.gpa, p.calls.values()) catch {};
    p.calls.clearRetainingCapacity();
    var drop: std.ArrayList(*Incoming) = .empty;
    defer drop.deinit(p.gpa);
    for (p.incoming.values()) |i| if (!i.finished) {
        i.finish();
        drop.append(p.gpa, i) catch {};
    };
    p.lock.unlock(p.io);
    for (settle.items) |c| c.settle(.{ .failed = .gone });
    for (drop.items) |i| i.giveUp();
    p.lock.lockUncancelable(p.io);
    while (p.replying > 0) p.replied.waitUncancelable(p.io, &p.lock);
    p.lock.unlock(p.io);
}

/// Sends the hello if it hasn't been sent yet.
pub fn hello(p: *Peer) Error!void {
    const room = try p.borrow();
    defer p.giveBack(room);
    var text: std.Io.Writer.Allocating = .init(room.allocator());
    {
        p.lock.lockUncancelable(p.io);
        defer p.lock.unlock(p.io);
        if (p.said_hello) return;
        p.said_hello = true;
        const w = &text.writer;
        try w.writeAll("{\"jsonrpc\":\"2.0\",\"method\":\"$/hello\",\"params\":{\"version\":1,\"traits\":{");
        for (p.served.keys(), p.served.values(), 0..) |name, s, i| {
            if (i > 0) try w.writeByte(',');
            try std.json.Stringify.encodeJsonString(name, .{}, w);
            try w.print(":\"{x:0>16}\"", .{p.unit.decl(s.decl).hash});
        }
        try w.writeAll("}}}");
    }
    try p.line(text.written());
}

/// Handles one line from the other end. Close the connection on `error.Refused`.
pub fn receive(p: *Peer, text: []const u8) Error!void {
    try p.hello();
    const room = try p.borrow();
    defer p.giveBack(room);
    const a = room.allocator();
    const msg = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch {
        try p.replyError(null, -32700, "ParseError", null);
        return error.Refused;
    };
    const obj = switch (msg) {
        .object => |o| o,
        else => return p.replyError(null, -32600, "InvalidRequest", null),
    };
    const id: ?u64 = if (obj.get("id")) |j| switch (j) {
        .integer => |n| std.math.cast(u64, n),
        else => null,
    } else null;
    const method = if (obj.get("method")) |j| switch (j) {
        .string => |s| s,
        else => return p.replyError(id, -32600, "InvalidRequest", null),
    } else null;
    const params = obj.get("params") orelse .null;
    if (method) |m| {
        if (std.mem.eql(u8, m, "$/hello")) return p.onHello(params);
        if (std.mem.eql(u8, m, "$/call")) return p.onCallback(a, params);
        if (std.mem.eql(u8, m, "$/cancel")) return p.onCancel(params);
        const at = id orelse return;
        return p.onRequest(a, at, m, params);
    }
    if (id) |at| return p.onReply(at, obj);
}

fn onHello(p: *Peer, params: std.json.Value) Error!void {
    const obj = switch (params) {
        .object => |o| o,
        else => return error.Refused,
    };
    const version = obj.get("version") orelse return error.Refused;
    if (version != .integer or version.integer > 1) return error.Refused;
    const traits = switch (obj.get("traits") orelse return error.Refused) {
        .object => |o| o,
        else => return error.Refused,
    };
    p.lock.lockUncancelable(p.io);
    defer p.lock.unlock(p.io);
    const ka = p.names.allocator();
    var remote: std.hash_map.String(u64) = .empty;
    for (traits.keys(), traits.values()) |name, h| {
        const hex = switch (h) {
            .string => |s| s,
            else => return error.Refused,
        };
        try remote.put(ka, try ka.dupe(u8, name), std.fmt.parseInt(u64, hex, 16) catch return error.Refused);
    }
    p.remote = remote;
}

// Serving

const Served = struct {
    decl: Unit.DeclId,
    object: Value.Pair,
    methods: []Method,

    fn free(s: *Served, p: *Peer) void {
        freeMethods(p, s.methods);
        p.gpa.destroy(s);
    }
};

/// A call the other end made to us.
const Incoming = struct {
    peer: *Peer,
    id: u64,

    /// Our own number for it, as the other end's ids can repeat.
    seq: u64,
    kind: *PromiseKind,

    /// The arena it's in, with its arguments and result.
    room: *Room,
    promise: [2]usize = .{ 0, 0 },

    /// Whoever sets it sends the reply. Needs the lock.
    finished: bool = false,

    fn finish(i: *Incoming) void {
        i.finished = true;
    }

    /// Its promise is done. If we already gave up on it, just free it.
    fn ready(i: *Incoming) void {
        const p = i.peer;
        p.lock.lockUncancelable(p.io);
        const first = !i.finished;
        i.finish();
        if (first) p.replying += 1;
        p.lock.unlock(p.io);
        if (first) {
            i.reply();
            p.lock.lockUncancelable(p.io);
            p.replying -= 1;
            if (p.replying == 0) p.replied.broadcast(p.io);
            p.lock.unlock(p.io);
        }
        i.free();
    }

    fn reply(i: *Incoming) void {
        const p = i.peer;
        const k = i.kind;
        var self = i.promise[0];
        var code: i32 = 0;
        if (k.value) |t| {
            const x = dyn.fill.make(i.room.allocator(), p.unit, p.variant, t) catch return p.replyError(i.id, -32603, "Internal", null) catch {};
            var out: *anyopaque = x.ptr;
            dyn.call(&k.take_plan, k.slot(i.promise, k.take), &.{ @ptrCast(&self), @ptrCast(&out) }, &code);
            if (code == 0) p.replyValue(i.id, x) catch {};
        } else {
            dyn.call(&k.take_plan, k.slot(i.promise, k.take), &.{@ptrCast(&self)}, &code);
            if (code == 0) p.replyResult(i.id, null) catch {};
        }
        if (code != 0) p.replyFailure(i.id, code) catch {};
        k.drop(i.promise);
        // Clear why it failed, as this thread may outlive the peer
        p.rt.let_go();
    }

    /// Cancels its promise. Its task still runs if the promise was already done.
    fn giveUp(i: *Incoming) void {
        const k = i.kind;
        var self = i.promise[0];
        var runs = false;
        dyn.call(&k.cancel_plan, k.slot(i.promise, k.cancel), &.{@ptrCast(&self)}, &runs);
        if (!runs) i.free();
    }

    fn free(i: *Incoming) void {
        const p = i.peer;
        p.lock.lockUncancelable(p.io);
        if (p.incoming.get(i.id) == i) _ = p.incoming.swapRemove(i.id);
        p.giveBack(i.room);
        p.live -= 1;
        const last = p.destroying and p.live == 0;
        p.lock.unlock(p.io);
        if (last) p.free();
    }
};

/// A `fn` from the other end. It works until its call is over.
const Callee = struct {
    peer: *Peer,
    id: u64,
    kind: *FnKind,

    /// The other end's id for the call, and our `seq`.
    call: u64,
    seq: u64,

    /// Needs the lock.
    fn alive(c: *const Callee) bool {
        const i = c.peer.incoming.get(c.call) orelse return false;
        return i.seq == c.seq and !i.finished and !c.peer.closed;
    }
};

fn onRequest(p: *Peer, a: Allocator, id: u64, name: []const u8, params: std.json.Value) Error!void {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return p.replyError(id, -32601, "Unsupported", null);
    p.lock.lockUncancelable(p.io);
    const s = p.served.get(name[0..dot]) orelse {
        p.lock.unlock(p.io);
        return p.replyError(id, -32601, "Unsupported", null);
    };
    const m = for (s.methods) |*m| {
        if (std.mem.eql(u8, m.method.name, name[dot + 1 ..])) break m;
    } else {
        p.lock.unlock(p.io);
        return p.replyError(id, -32601, "Unsupported", null);
    };
    p.lock.unlock(p.io);
    const room = try p.borrow();
    const i = room.allocator().create(Incoming) catch |err| {
        p.giveBack(room);
        return err;
    };
    p.lock.lockUncancelable(p.io);
    i.* = .{ .peer = p, .id = id, .seq = p.next_id, .kind = m.kind, .room = room };
    p.next_id += 1;
    p.live += 1;
    p.lock.unlock(p.io);
    var made: std.ArrayList(*Callee) = .empty;
    const began = p.start(a, i, s, m, params, &made) catch |err| blk: {
        p.replyError(id, -32603, "Internal", null) catch {};
        break :blk if (err == error.OutOfMemory) false else return err;
    };
    if (began) return;
    // Nothing got its callbacks, so free them here
    p.lock.lockUncancelable(p.io);
    for (made.items) |c| _ = p.callees.swapRemove(c);
    p.lock.unlock(p.io);
    for (made.items) |c| p.gpa.destroy(c);
    i.free();
}

/// Calls the function and waits for its promise. False if the arguments were wrong. `i` may be gone after.
fn start(p: *Peer, given: Allocator, i: *Incoming, s: *Served, m: *Method, params: std.json.Value, made: *std.ArrayList(*Callee)) Error!bool {
    const a = i.room.allocator();
    const sig = m.method.signature;
    const obj = switch (params) {
        .object => |o| o,
        .null => std.json.ObjectMap.empty,
        else => return p.invalid(i.id, ""),
    };
    const args = try a.alloc(*anyopaque, sig.params.len + 1);
    var self: usize = @intCast(s.object.self);
    args[0] = &self;
    for (sig.params, 0..) |param, n| {
        if (m.fns[n]) |kind| {
            const fid = if (obj.get(param.name)) |j| fnId(j) else null;
            const f = try a.create([2]usize);
            f.* = .{ 0, 0 };
            if (fid) |at| {
                const c = try p.gpa.create(Callee);
                c.* = .{ .peer = p, .id = at, .kind = kind, .call = i.id, .seq = i.seq };
                made.append(given, c) catch |err| {
                    p.gpa.destroy(c);
                    return err;
                };
                p.lock.lockUncancelable(p.io);
                defer p.lock.unlock(p.io);
                try p.callees.put(p.gpa, c, {});
                f.* = .{ @intFromPtr(c), kind.wrapper.?.tableAddress() };
            } else if (p.unit.resolved(param.type) != .optional) return p.invalid(i.id, param.name);
            args[n + 1] = f;
            continue;
        }
        const x = try dyn.fill.make(a, p.unit, p.variant, param.type);
        args[n + 1] = x.ptr;
        if (obj.get(param.name)) |j| {
            var problem: dyn.json.Problem = .{};
            dyn.json.readValue(a, x, j, &problem) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return p.invalid(i.id, try std.fmt.allocPrint(a, "{s}{s}", .{ param.name, problem.path })),
            };
        } else if (p.unit.resolved(param.type) != .optional) return p.invalid(i.id, param.name);
    }
    const table: [*]const usize = @ptrFromInt(@as(usize, @intCast(s.object.table)));
    // Add it first, so cancels and callbacks can find it
    p.lock.lockUncancelable(p.io);
    p.incoming.put(p.gpa, i.id, i) catch |err| {
        p.lock.unlock(p.io);
        return err;
    };
    p.lock.unlock(p.io);
    dyn.call(&m.plan.?, table[m.index], args, &i.promise);
    if (i.promise[1] == 0) {
        p.lock.lockUncancelable(p.io);
        i.finish();
        _ = p.incoming.swapRemove(i.id);
        p.lock.unlock(p.io);
        try p.replyError(i.id, -32603, "Internal", null);
        return false;
    }
    // `i` lasts until its task runs or we give up on it
    var task: Task = .init(i, Incoming.ready);
    var where: [2]usize = .{ 0, 0 };
    var pself = i.promise[0];
    var ignored: [2]usize = undefined;
    dyn.call(&i.kind.then_plan, i.kind.slot(i.promise, i.kind.then), &.{ @ptrCast(&pself), @ptrCast(&task), @ptrCast(&where) }, &ignored);
    return true;
}

fn invalid(p: *Peer, id: u64, path: []const u8) Error!bool {
    try p.replyError(id, -32602, "InvalidParams", path);
    return false;
}

fn fnId(j: std.json.Value) ?u64 {
    const o = switch (j) {
        .object => |o| o,
        else => return null,
    };
    const n = o.get("$fn") orelse return null;
    return if (n == .integer) std.math.cast(u64, n.integer) else null;
}

fn replyValue(p: *Peer, id: u64, x: Value) Error!void {
    var given = x;
    if (x.kind() == .error_union) {
        const e = x.failure() catch unreachable;
        if ((e.int() catch 0) != 0) {
            const name = (e.member() catch null) orelse "Unexpected";
            // Why it failed, set when we took the promise
            const why = p.rt.explanation(.from(name)).slice();
            return p.replyError(id, -32000, name, if (why.len > 0) why else null);
        }
        given = x.payload() catch unreachable;
    }
    return p.replyResult(id, if (given.kind() == .void) null else given);
}

/// Replies with `x`, or null if there's no result.
fn replyResult(p: *Peer, id: u64, x: ?Value) Error!void {
    const room = try p.borrow();
    defer p.giveBack(room);
    var text: std.Io.Writer.Allocating = .init(room.allocator());
    const w = &text.writer;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":", .{id});
    if (x) |v| dyn.json.write(w, v, .{}) catch |err| return switch (err) {
        error.WriteFailed => error.WriteFailed,
        else => error.OutOfMemory,
    } else try w.writeAll("null");
    try w.writeByte('}');
    try p.line(text.written());
}

/// Replies with a promise's failure as an error.
fn replyFailure(p: *Peer, id: u64, f: i32) Error!void {
    return switch (f) {
        2 => p.replyError(id, -32800, "Cancelled", null),
        3 => p.replyError(id, -32601, "Unsupported", null),
        4 => p.replyError(id, -32602, "InvalidParams", ""),
        else => p.replyError(id, -32603, "Internal", null),
    };
}

/// Replies with an error. `detail` is the reason for -32000, and the path for -32602.
fn replyError(p: *Peer, id: ?u64, code: i32, message: []const u8, detail: ?[]const u8) Error!void {
    const room = try p.borrow();
    defer p.giveBack(room);
    var text: std.Io.Writer.Allocating = .init(room.allocator());
    const w = &text.writer;
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    if (id) |at| try w.print("{d}", .{at}) else try w.writeAll("null");
    try w.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try std.json.Stringify.encodeJsonString(message, .{}, w);
    if (code == -32000) {
        try w.writeAll(",\"data\":{\"error\":");
        try std.json.Stringify.encodeJsonString(message, .{}, w);
        if (detail) |why| {
            try w.writeAll(",\"explanation\":");
            try std.json.Stringify.encodeJsonString(why, .{}, w);
        }
        try w.writeByte('}');
    } else if (detail) |path| if (code == -32602) {
        try w.writeAll(",\"data\":{\"path\":");
        try std.json.Stringify.encodeJsonString(path, .{}, w);
        try w.writeByte('}');
    };
    try w.writeAll("}}");
    try p.line(text.written());
}

fn onCancel(p: *Peer, params: std.json.Value) Error!void {
    const obj = switch (params) {
        .object => |o| o,
        else => return,
    };
    const j = obj.get("id") orelse return;
    const id = if (j == .integer) std.math.cast(u64, j.integer) orelse return else return;
    p.lock.lockUncancelable(p.io);
    const i = p.incoming.get(id) orelse return p.lock.unlock(p.io);
    const first = !i.finished;
    if (first) i.finish();
    p.lock.unlock(p.io);
    if (!first) return;
    try p.replyError(id, -32800, "Cancelled", null);
    i.giveUp();
}

/// Sends a callback's call or drop to the other end.
fn calledBack(c: *Callee, slot: u32, args: []const *anyopaque) void {
    const p = c.peer;
    if (slot == 0) {
        p.lock.lockUncancelable(p.io);
        _ = p.callees.swapRemove(c);
        p.lock.unlock(p.io);
        p.gpa.destroy(c);
        return;
    }
    p.lock.lockUncancelable(p.io);
    const alive = c.alive();
    p.lock.unlock(p.io);
    if (!alive) return;
    const room = p.borrow() catch return;
    defer p.giveBack(room);
    var text: std.Io.Writer.Allocating = .init(room.allocator());
    const w = &text.writer;
    w.print("{{\"jsonrpc\":\"2.0\",\"method\":\"$/call\",\"params\":{{\"fn\":{d},\"args\":{{", .{c.id}) catch return;
    for (c.kind.sig.params, 0..) |param, n| {
        if (n > 0) w.writeByte(',') catch return;
        std.json.Stringify.encodeJsonString(param.name, .{}, w) catch return;
        w.writeByte(':') catch return;
        dyn.json.write(w, Value.at(p.unit, p.variant, param.type, args[n + 1]), .{}) catch return;
    }
    w.writeAll("}}}") catch return;
    p.line(text.written()) catch {};
}

// Calling

const Client = struct {
    peer: *Peer,
    decl: Unit.DeclId,
    methods: []Method,
    wrapper: *Wrapper,

    fn free(c: *Client, p: *Peer) void {
        c.wrapper.destroy(p.gpa, &p.stubs);
        freeMethods(p, c.methods);
        p.gpa.destroy(c);
    }

    fn call(data: ?*anyopaque, slot: u32, args: []const *anyopaque, result: *anyopaque) void {
        const c: *Client = @ptrCast(@alignCast(data));
        const m = for (c.methods) |*m| {
            if (m.index == slot) break m;
        } else unreachable;
        const out: *[2]usize = @ptrCast(@alignCast(result));
        out.* = c.peer.request(c, m, args) catch .{ 0, 0 };
    }
};

/// A call we made, until its reply comes or the peer closes.
const Call = struct {
    peer: *Peer,
    id: u64,
    kind: *PromiseKind,
    resolver: Resolver,
    callbacks: std.ArrayList(u64) = .empty,

    const Outcome = union(enum) { value: Value, done, failed: rtz.Skry.Failure };

    /// Settles it and ends its callbacks. Take it out of `calls` first.
    fn settle(c: *Call, outcome: Outcome) void {
        const p = c.peer;
        var ends: std.ArrayList([2]usize) = .empty;
        defer ends.deinit(p.gpa);
        p.lock.lockUncancelable(p.io);
        for (c.callbacks.items) |f| if (p.callbacks.fetchRemove(f)) |kv| ends.append(p.gpa, kv.value.pair) catch {};
        p.lock.unlock(p.io);
        for (ends.items) |f| dropFn(f);
        switch (outcome) {
            .value => |x| c.resolver.resolve(x.ptr),
            .done => rtz.resolve(c.resolver, {}),
            .failed => |f| c.resolver.fail(f),
        }
        c.free();
    }

    fn free(c: *Call) void {
        c.callbacks.deinit(c.peer.gpa);
        c.peer.gpa.destroy(c);
    }
};

/// Tells the other end that a call was cancelled.
const Cancel = struct {
    peer: *Peer,
    id: u64,

    fn run(x: *Cancel) void {
        const p = x.peer;
        p.lock.lockUncancelable(p.io);
        const waiting = p.calls.contains(x.id) and !p.closed;
        p.lock.unlock(p.io);
        if (!waiting) return;
        const room = p.borrow() catch return;
        defer p.giveBack(room);
        var text: std.Io.Writer.Allocating = .init(room.allocator());
        text.writer.print("{{\"jsonrpc\":\"2.0\",\"method\":\"$/cancel\",\"params\":{{\"id\":{d}}}}}", .{x.id}) catch return;
        p.line(text.written()) catch {};
    }

    fn drop(x: *Cancel) void {
        x.peer.gpa.destroy(x);
    }
};

const Callback = struct { call: *Call, kind: *FnKind, pair: [2]usize };

/// Sends a call and gives its promise. It fails right away if it can't be sent.
fn request(p: *Peer, c: *Client, m: *Method, args: []const *anyopaque) Allocator.Error![2]usize {
    const room = try p.borrow();
    defer p.giveBack(room);
    var resolver: Resolver = .none;
    const promise: [2]usize = if (m.kind.value != null) pairOf(p.rt.promise(m.kind.size, &resolver)) else pairOf(p.rt.done(&resolver));
    if (promise[1] == 0) return error.OutOfMemory;
    const call = p.gpa.create(Call) catch |err| {
        resolver.fail(.internal);
        return err;
    };
    call.* = .{ .peer = p, .id = 0, .kind = m.kind, .resolver = resolver };
    var text: std.Io.Writer.Allocating = .init(room.allocator());
    p.lock.lockUncancelable(p.io);
    call.id = p.next_id;
    p.next_id += 1;
    var failure: ?rtz.Skry.Failure = null;
    if (p.calls.put(p.gpa, call.id, call)) |_| {
        failure = p.compose(&text.writer, call, c, m, args) catch .internal;
        if (failure != null) _ = p.calls.swapRemove(call.id);
    } else |_| failure = .internal;
    p.lock.unlock(p.io);
    if (failure) |f| {
        call.settle(.{ .failed = f });
        return promise;
    }
    if (p.gpa.create(Cancel)) |x| {
        x.* = .{ .peer = p, .id = call.id };
        resolver.on_cancel(.owned(x, Cancel.run, Cancel.drop));
    } else |_| {}
    p.line(text.written()) catch p.claim(call.id, .{ .failed = .gone });
    return promise;
}

fn pairOf(x: anytype) [2]usize {
    return .{ @intFromPtr(x.self), @intFromPtr(x.table) };
}

/// Takes call `id` if it's still waiting.
fn claim(p: *Peer, id: u64, outcome: Call.Outcome) void {
    p.lock.lockUncancelable(p.io);
    const kv = p.calls.fetchSwapRemove(id);
    p.lock.unlock(p.io);
    if (kv) |x| x.value.settle(outcome);
}

/// Writes a call's request, or says why it can't. Needs the lock.
fn compose(p: *Peer, w: *std.Io.Writer, call: *Call, c: *Client, m: *Method, args: []const *anyopaque) !?rtz.Skry.Failure {
    const name = p.unit.decl(c.decl).name;
    if (p.closed) return .gone;
    // The other end doesn't have it, so fail here
    if (p.remote) |r| if (r.get(name) != p.unit.decl(c.decl).hash) return .unsupported;
    try w.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":", .{call.id});
    try w.writeByte('"');
    try std.json.Stringify.encodeJsonStringChars(name, .{}, w);
    try w.writeByte('.');
    try std.json.Stringify.encodeJsonStringChars(m.method.name, .{}, w);
    try w.writeByte('"');
    try w.writeAll(",\"params\":{");
    for (m.method.signature.params, 0..) |param, n| {
        if (n > 0) try w.writeByte(',');
        try std.json.Stringify.encodeJsonString(param.name, .{}, w);
        try w.writeByte(':');
        if (m.fns[n]) |kind| {
            const f = @as(*const [2]usize, @ptrCast(@alignCast(args[n]))).*;
            if (f[1] == 0) {
                try w.writeAll("null");
                continue;
            }
            const fid = p.next_fn;
            p.next_fn += 1;
            try p.callbacks.put(p.gpa, fid, .{ .call = call, .kind = kind, .pair = f });
            try call.callbacks.append(p.gpa, fid);
            try w.print("{{\"$fn\":{d}}}", .{fid});
        } else try dyn.json.write(w, Value.at(p.unit, p.variant, param.type, args[n]), .{});
    }
    try w.writeAll("}}");
    return null;
}

fn onReply(p: *Peer, id: u64, obj: std.json.ObjectMap) Error!void {
    p.lock.lockUncancelable(p.io);
    const kv = p.calls.fetchSwapRemove(id);
    p.lock.unlock(p.io);
    const call = (kv orelse return).value;
    // Keep what the value points at with it
    const a = rtz.holding(&call.resolver);
    var outcome: Call.Outcome = .{ .failed = .internal };
    if (obj.get("error")) |e| {
        const code: i64, const data = switch (e) {
            .object => |o| .{ if (o.get("code")) |c| (if (c == .integer) c.integer else 0) else 0, o.get("data") },
            else => .{ 0, null },
        };
        outcome = .{ .failed = switch (code) {
            -32700 => .gone,
            -32800 => .cancelled,
            -32601 => .unsupported,
            -32600, -32602 => .invalid,
            else => .internal,
        } };
        // The function's own error, from its `E!T`
        if (code == -32000) if (call.kind.value) |t| if (p.unit.resolved(t) == .error_union) {
            const fields: ?std.json.ObjectMap = if (data) |d| switch (d) {
                .object => |o| o,
                else => null,
            } else null;
            const name = stringField(fields, "error");
            if (name) |n| if (dyn.fill.make(a, p.unit, p.variant, t)) |x| {
                if ((x.failure() catch unreachable).setMember(n)) |_| {
                    outcome = .{ .value = x };
                    // Settling passes this on to whoever takes the result
                    if (stringField(fields, "explanation")) |why| p.rt.explain(.from(n), .from(why));
                } else |_| {}
            } else |_| {};
        };
    } else if (obj.get("result")) |r| {
        if (call.kind.value) |t| {
            if (dyn.fill.make(a, p.unit, p.variant, t)) |x| {
                const into = if (x.kind() == .error_union) x.payload() catch unreachable else x;
                if (into.kind() == .void) {
                    outcome = .{ .value = x };
                } else if (dyn.json.readValue(a, into, r, null)) |_| {
                    outcome = .{ .value = x };
                } else |_| {}
            } else |_| {}
        } else outcome = .done;
    }
    call.settle(outcome);
}

/// The string `name` in `o`, if it's there.
fn stringField(o: ?std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = (o orelse return null).get(name) orelse return null;
    return if (v == .string) v.string else null;
}

fn onCallback(p: *Peer, a: Allocator, params: std.json.Value) Error!void {
    const obj = switch (params) {
        .object => |o| o,
        else => return,
    };
    const j = obj.get("fn") orelse return;
    const fid = if (j == .integer) std.math.cast(u64, j.integer) orelse return else return;
    p.lock.lockUncancelable(p.io);
    const cb = p.callbacks.get(fid) orelse return p.lock.unlock(p.io);
    p.lock.unlock(p.io);
    const given = switch (obj.get("args") orelse .null) {
        .object => |o| o,
        else => std.json.ObjectMap.empty,
    };
    const sig = cb.kind.sig;
    const args = try a.alloc(*anyopaque, sig.params.len);
    for (sig.params, args) |param, *at| {
        const x = try dyn.fill.make(a, p.unit, p.variant, param.type);
        if (given.get(param.name)) |v| dyn.json.readValue(a, x, v, null) catch return;
        at.* = x.ptr;
    }
    callFn(cb.kind, cb.pair, args);
}

// Per type, shared by every call

/// A promise type: what its value is, and how to wait for one.
const PromiseKind = struct {
    value: ?Unit.TypeId,
    size: usize,

    /// Its slots in the table.
    drop_slot: u32,
    then: u32,
    take: u32,
    cancel: u32,
    then_plan: Plan,
    take_plan: Plan,
    cancel_plan: Plan,

    fn free(k: *PromiseKind, p: *Peer) void {
        k.then_plan.deinit(p.gpa);
        k.take_plan.deinit(p.gpa);
        k.cancel_plan.deinit(p.gpa);
        p.gpa.destroy(k);
    }

    fn slot(_: *const PromiseKind, promise: [2]usize, at: u32) usize {
        const table: [*]const usize = @ptrFromInt(promise[1]);
        return table[at];
    }

    fn drop(k: *const PromiseKind, promise: [2]usize) void {
        const f: *const fn (?*anyopaque) callconv(.c) void = @ptrFromInt(k.slot(promise, k.drop_slot));
        f(@ptrFromInt(promise[0]));
    }
};

/// A `fn` type: how to call one, and the table our own ones use.
const FnKind = struct {
    peer: *Peer,
    sig: Unit.Signature,
    plan: Plan,
    wrapper: ?*Wrapper = null,

    fn free(k: *FnKind, p: *Peer) void {
        if (k.wrapper) |w| w.destroy(p.gpa, &p.stubs);
        k.plan.deinit(p.gpa);
        p.gpa.destroy(k);
    }

    fn handle(_: ?*anyopaque, slot: u32, args: []const *anyopaque, _: *anyopaque) void {
        const self: usize = @as(*const usize, @ptrCast(@alignCast(args[0]))).*;
        calledBack(@ptrFromInt(self), slot, args);
    }
};

/// A trait's function, including its bases', with its slot.
const Method = struct {
    method: Unit.Trait.Method,
    index: u32,

    /// How to call it on an object we serve.
    plan: ?Plan = null,
    kind: *PromiseKind,

    /// Each parameter's kind, if it's a `fn`.
    fns: []?*FnKind,
};

fn freeMethods(p: *Peer, ms: []Method) void {
    for (ms) |*m| {
        if (m.plan) |plan| plan.deinit(p.gpa);
        p.gpa.free(m.fns);
    }
    p.gpa.free(ms);
}

/// Needs the lock.
fn methods(p: *Peer, d: Unit.DeclId, serving: bool) Error![]Method {
    var list: std.ArrayList(Method) = .empty;
    errdefer freeMethods(p, list.items);
    try p.collect(&list, d, 0, serving);
    return list.toOwnedSlice(p.gpa);
}

fn collect(p: *Peer, list: *std.ArrayList(Method), d: Unit.DeclId, at: u32, serving: bool) Error!void {
    const t = p.unit.decl(d).kind.trait;
    var next = at;
    for (t.bases) |b| {
        const bd = p.unit.resolved(b).decl;
        try p.collect(list, bd, next, serving);
        next += p.unit.decl(bd).kind.trait.slots;
    }
    for (t.functions) |m| {
        if (!m.only.contains(p.variant)) continue;
        const r = checks.resultOf(p.unit, m.signature.ret).?;
        const fns = try p.gpa.alloc(?*FnKind, m.signature.params.len);
        errdefer p.gpa.free(fns);
        for (m.signature.params, fns) |param, *f| f.* = switch (p.unit.resolved(param.type)) {
            .function => try p.fnKind(param.type, if (serving) .callee else .plain),
            else => null,
        };
        var plan: ?Plan = if (serving) try Plan.withData(p.gpa, p.unit, m.signature, p.variant) else null;
        errdefer if (plan) |*x| x.deinit(p.gpa);
        try list.append(p.gpa, .{ .method = m, .index = at + m.slot, .plan = plan, .kind = try p.promiseKind(r), .fns = fns });
    }
}

const Implementing = enum { plain, callee };

/// Needs the lock.
fn fnKind(p: *Peer, t: Unit.TypeId, implementing: Implementing) Error!*FnKind {
    const sig = p.unit.resolved(t).function;
    if (p.fns.get(t)) |k| {
        if (implementing == .callee and k.wrapper == null) k.wrapper = try Wrapper.sharedFn(p.gpa, &p.stubs, p.unit, p.variant, sig, &FnKind.handle, k);
        return k;
    }
    const k = try p.gpa.create(FnKind);
    errdefer p.gpa.destroy(k);
    k.* = .{ .peer = p, .sig = sig, .plan = try Plan.withData(p.gpa, p.unit, sig, p.variant) };
    errdefer k.plan.deinit(p.gpa);
    if (implementing == .callee) k.wrapper = try Wrapper.sharedFn(p.gpa, &p.stubs, p.unit, p.variant, sig, &FnKind.handle, k);
    try p.fns.put(p.gpa, t, k);
    return k;
}

/// Needs the lock.
fn promiseKind(p: *Peer, r: checks.Result) Error!*PromiseKind {
    if (p.promises.get(r.promise)) |k| return k;
    const u = p.unit;
    const t = u.decl(r.promise).kind.trait;
    const owned = u.resolved(t.bases[0]).decl;
    var then: Unit.Trait.Method = undefined;
    var take: Unit.Trait.Method = undefined;
    var cancel: Unit.Trait.Method = undefined;
    for (t.functions) |m| {
        if (std.mem.eql(u8, m.name, "then")) then = m;
        if (std.mem.eql(u8, m.name, "take")) take = m;
        if (std.mem.eql(u8, m.name, "cancel")) cancel = m;
    }
    var placeholder: u64 align(16) = 0;
    const k = try p.gpa.create(PromiseKind);
    errdefer p.gpa.destroy(k);
    k.* = .{
        .value = r.value,
        .size = if (r.value) |v| @intCast(Value.at(u, p.variant, v, &placeholder).size()) else 0,
        .drop_slot = u.decl(owned).kind.trait.functions[0].slot,
        .then = then.slot,
        .take = take.slot,
        .cancel = cancel.slot,
        .then_plan = try Plan.withData(p.gpa, u, then.signature, p.variant),
        .take_plan = undefined,
        .cancel_plan = undefined,
    };
    errdefer k.then_plan.deinit(p.gpa);
    k.take_plan = try Plan.withData(p.gpa, u, take.signature, p.variant);
    errdefer k.take_plan.deinit(p.gpa);
    k.cancel_plan = try Plan.withData(p.gpa, u, cancel.signature, p.variant);
    try p.promises.put(p.gpa, r.promise, k);
    return k;
}

// Values and fns

/// Calls `f` with pointers to its arguments.
fn callFn(kind: *FnKind, f: [2]usize, args: []const *anyopaque) void {
    if (f[1] == 0) return;
    const table: [*]const usize = @ptrFromInt(f[1]);
    var self = f[0];
    var all: [16]*anyopaque = undefined;
    all[0] = @ptrCast(&self);
    @memcpy(all[1..][0..args.len], args);
    var ignored: [4]usize = undefined;
    dyn.call(&kind.plan, table[1], all[0 .. args.len + 1], &ignored);
}

/// Drops `f`, if it's owned.
fn dropFn(f: [2]usize) void {
    if (f[1] == 0) return;
    const table: [*]const usize = @ptrFromInt(f[1]);
    if (table[0] == 0) return;
    const drop: *const fn (?*anyopaque) callconv(.c) void = @ptrFromInt(table[0]);
    drop(@ptrFromInt(f[0]));
}

/// Sends `text` as one line.
fn line(p: *Peer, text: []const u8) std.Io.Writer.Error!void {
    p.sending.lockUncancelable(p.io);
    defer p.sending.unlock(p.io);
    try p.out.writeAll(text);
    try p.out.writeByte('\n');
    try p.out.flush();
}
