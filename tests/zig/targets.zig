//! Checks targets.skry's layouts and functions for each game on the platform. arm64 has none.

const std = @import("std");
const unit = @import("unit");
const Game = unit.Game;
const Trails = unit.Trails;

var failed = false;

fn check(ok: bool, src: std.builtin.SourceLocation) void {
    if (ok) return;
    std.debug.print("failed: line {d}\n", .{src.line});
    failed = true;
}

var asked: u64 = 0;

fn healAny(hp: *u32, amount: u32) callconv(.c) void {
    hp.* += amount;
}

fn locate(_: ?*anyopaque, _: [*:0]const u8, where: *const Game.At, slot: *usize) callconv(.c) usize {
    asked = where.address;
    slot.* = @intFromPtr(&healAny);
    return slot.*;
}

fn address(t: Trails) u64 {
    return switch (t) {
        .Kai => 0x1000,
        .Kuro => 0x2000,
        .Cs2, .Cs1 => 0x300,
    };
}

pub fn main() void {
    Game.At.setLocator(null, locate);
    const plain: Game.Plain = .{ .a = 1 };
    check(plain.a == 1, @src());
    inline for (Trails.here) |t| {
        var fighter: Game.Fighter(t) = .{ .status = std.mem.zeroes(Game.Status(t)), .level = 1 };
        const party: Game.Party(t) = .{ .leader = &fighter, .size = 1 };
        Game.heal(t, party.leader, 3);
        check(fighter.status.hp == 3 and asked == address(t), @src());
    }
    if (Trails.here.len > 0 and Trails.here[0] == .Kai) {
        check(@offsetOf(Game.Status(.Kai), "mp") == 8, @src());
        check(@offsetOf(Game.Status(.Kuro), "mp") == 12, @src());
        const only_kuro: Game.New = .{ .x = 2 };
        check(only_kuro.x == 2 and @backingInt(Game.Element(.Kuro).wind) == 2, @src());
    }
    if (failed) std.process.exit(1);
}
