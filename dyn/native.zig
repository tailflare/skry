//! Registers as the assembly in `asm/` sees them. It hard-codes the offsets.

const std = @import("std");
const builtin = @import("builtin");

const Unit = @import("skry_lang").Unit;

/// The platform this runs on, or null if it isn't supported.
pub const platform: ?Unit.Platform = switch (builtin.cpu.arch) {
    .x86 => switch (builtin.os.tag) {
        .windows => .windows_x86,
        .linux => .linux_x86,
        else => null,
    },
    .x86_64 => switch (builtin.os.tag) {
        .windows => .windows_x64,
        .linux => .linux_x64,
        .macos => .macos_x64,
        else => null,
    },
    .aarch64 => switch (builtin.os.tag) {
        .windows => .windows_arm64,
        .linux => .linux_arm64,
        .macos => .macos_arm64,
        else => null,
    },
    else => null,
};

const Arch = enum { x86, win64, sysv, arm64 };

const arch: ?Arch = if (platform) |p| switch (p.arch()) {
    .x86 => .x86,
    .x64 => if (p.os() == .windows) .win64 else .sysv,
    .arm64 => .arm64,
} else null;

/// Argument registers. arm64's ninth int is X8, the hidden result pointer.
pub const ints = if (arch) |a| switch (a) {
    .x86 => 2,
    .win64 => 4,
    .sysv => 6,
    .arm64 => 9,
} else 0;
pub const floats = if (arch) |a| switch (a) {
    .x86 => 0,
    .win64 => 4,
    .sysv, .arm64 => 8,
} else 0;
const ret_floats = if (arch == .arm64) 4 else 2;

pub const Fill = *const fn (call: *Call, stack: [*]u8) callconv(.c) void;

/// One call for `skry_dyn_call` to make.
pub const Call = extern struct {
    target: usize,
    fill: Fill,
    size: usize,
    int: [ints]usize = @splat(0),
    float: [floats]u64 align(8) = @splat(0),
    ret_int: [2]usize = @splat(0),
    ret_float: [ret_floats]u64 align(8) = @splat(0),

    /// Set if the result's on x87. It ends up as an f64 in `ret_float[0]`.
    x87: usize = 0,
};

/// What `skry_dyn_entry` saves from a call to a closure. Results go back through it too.
pub const Frame = extern struct {
    int: [ints]usize,
    float: [floats]u64 align(8),
    stack: [*]u8,
    scratch: [*]u8,
    ctx: usize,
    ret_int: [2]usize = @splat(0),
    ret_float: [ret_floats]u64 align(8) = @splat(0),

    /// 1 for an f32 on x87, 2 for an f64.
    x87: usize = 0,
    pop: usize = 0,
};

comptime {
    if (arch) |a| {
        const at = [_]usize{ @offsetOf(Call, "int"), @offsetOf(Call, "ret_int"), @offsetOf(Call, "x87"), @offsetOf(Frame, "stack"), @offsetOf(Frame, "ret_int"), @offsetOf(Frame, "x87"), @sizeOf(Frame) };
        const expect: [at.len]usize = switch (a) {
            .x86 => .{ 12, 24, 48, 8, 20, 48, 56 },
            .win64 => .{ 24, 88, 120, 64, 88, 120, 136 },
            .sysv => .{ 24, 136, 168, 112, 136, 168, 184 },
            .arm64 => .{ 24, 160, 208, 136, 160, 208, 224 },
        };
        for (at, expect) |x, y| if (x != y) @compileError(std.fmt.comptimePrint("offsets {any} aren't the assembly's {any}", .{ at, expect }));
    }
}

pub extern fn skry_dyn_call(call: *Call) callconv(.c) void;

/// Where closure stubs jump to.
pub extern fn skry_dyn_entry() callconv(.c) void;
