//! Native entry points made at run time. Each loads a context and jumps to a target.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

blocks: std.ArrayList([*]align(block) u8) = .empty,
free: std.ArrayList(usize) = .empty,

const Stubs = @This();

const block = 64 * 1024;
const stub = 16;

/// Writes stub `i`, which reads its context and target from its slot.
fn write(code: [*]u8, i: usize) void {
    const p = code + i * stub;
    @memset(p[0..stub], 0xcc);
    switch (builtin.cpu.arch) {
        .x86_64 => {
            p[0..3].* = .{ 0x4c, 0x8b, 0x1d };
            std.mem.writeInt(u32, p[3..7], block - 7, .little);
            p[7..9].* = .{ 0xff, 0x25 };
            std.mem.writeInt(u32, p[9..13], block - 5, .little);
        },
        .x86 => {
            const slot: u32 = @intCast(@intFromPtr(p) + block);
            p[0] = 0xa1;
            std.mem.writeInt(u32, p[1..5], slot, .little);
            p[5..7].* = .{ 0xff, 0x25 };
            std.mem.writeInt(u32, p[7..11], slot + 4, .little);
        },
        .aarch64 => {
            const ops = [_]u32{
                0x58000000 | ((block / 4) << 5) | 17,
                0x58000000 | (((block + 4) / 4) << 5) | 16,
                0xd61f0200,
                0xd503201f,
            };
            for (ops, 0..) |op, k| std.mem.writeInt(u32, p[k * 4 ..][0..4], op, .little);
        },
        else => @compileError("dyn's stubs are for x86, x64 and arm64"),
    }
}

/// Makes a stub that loads `ctx` and jumps to `target`. Gives its address.
pub fn make(s: *Stubs, a: Allocator, ctx: usize, target: usize) error{OutOfMemory}!usize {
    if (s.free.items.len == 0) try s.grow(a);
    const at = s.free.pop().?;
    const slot: [*]usize = @ptrFromInt(at + block);
    slot[0] = ctx;
    slot[1] = target;
    return at;
}

/// Only once nothing can call it.
pub fn release(s: *Stubs, a: Allocator, at: usize) void {
    s.free.append(a, at) catch {};
}

/// Only once nothing can call any of them.
pub fn deinit(s: *Stubs, a: Allocator) void {
    for (s.blocks.items) |b| exec.free(b);
    s.blocks.deinit(a);
    s.free.deinit(a);
    s.* = .{};
}

fn grow(s: *Stubs, a: Allocator) error{OutOfMemory}!void {
    try s.blocks.ensureUnusedCapacity(a, 1);
    try s.free.ensureUnusedCapacity(a, block / stub);
    const mem = try exec.alloc();
    for (0..block / stub) |i| write(mem, i);
    exec.seal(mem);
    s.blocks.appendAssumeCapacity(mem);
    var i: usize = block / stub;
    while (i > 0) {
        i -= 1;
        s.free.appendAssumeCapacity(@intFromPtr(mem) + i * stub);
    }
}

/// Maps two blocks. The first becomes executable once written.
const exec = switch (builtin.os.tag) {
    .windows => struct {
        const windows = std.os.windows;
        extern "kernel32" fn VirtualAlloc(at: ?*anyopaque, size: usize, kind: u32, protect: u32) callconv(.winapi) ?[*]align(block) u8;
        extern "kernel32" fn VirtualProtect(at: *anyopaque, size: usize, protect: u32, old: *u32) callconv(.winapi) i32;
        extern "kernel32" fn VirtualFree(at: *anyopaque, size: usize, kind: u32) callconv(.winapi) i32;
        extern "kernel32" fn FlushInstructionCache(process: windows.HANDLE, at: ?*const anyopaque, size: usize) callconv(.winapi) i32;
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) windows.HANDLE;

        fn alloc() error{OutOfMemory}![*]align(block) u8 {
            return VirtualAlloc(null, 2 * block, 0x3000, 0x04) orelse error.OutOfMemory;
        }

        fn seal(mem: [*]align(block) u8) void {
            var old: u32 = undefined;
            _ = VirtualProtect(mem, block, 0x20, &old);
            _ = FlushInstructionCache(GetCurrentProcess(), mem, block);
        }

        fn free(mem: [*]align(block) u8) void {
            _ = VirtualFree(mem, 0, 0x8000);
        }
    },
    else => struct {
        const posix = std.posix;

        fn alloc() error{OutOfMemory}![*]align(block) u8 {
            // Maps double, then trims to align
            const raw = posix.mmap(null, 4 * block, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0) catch return error.OutOfMemory;
            const start = std.mem.alignForward(usize, @intFromPtr(raw.ptr), block);
            const end = start + 2 * block;
            if (start > @intFromPtr(raw.ptr)) posix.munmap(raw[0 .. start - @intFromPtr(raw.ptr)]);
            const raw_end = @intFromPtr(raw.ptr) + raw.len;
            if (raw_end > end) posix.munmap(@as([*]align(std.heap.page_size_min) u8, @ptrFromInt(end))[0 .. raw_end - end]);
            return @ptrFromInt(start);
        }

        fn seal(mem: [*]align(block) u8) void {
            _ = posix.system.mprotect(mem, block, .{ .READ = true, .EXEC = true });
            if (builtin.cpu.arch == .aarch64) flush(@intFromPtr(mem), block);
        }

        fn free(mem: [*]align(block) u8) void {
            posix.munmap(mem[0 .. 2 * block]);
        }

        extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;

        /// arm64 needs its instruction cache flushed.
        fn flush(start: usize, len: usize) void {
            // macOS doesn't let programs read CTR_EL0
            if (builtin.os.tag.isDarwin()) return sys_icache_invalidate(@ptrFromInt(start), len);
            const ctr = asm volatile ("mrs %[ctr], ctr_el0"
                : [ctr] "=r" (-> u64),
            );
            const dline = @as(usize, 4) << @intCast((ctr >> 16) & 0xf);
            const iline = @as(usize, 4) << @intCast(ctr & 0xf);
            var at = start & ~(dline - 1);
            while (at < start + len) : (at += dline) asm volatile ("dc cvau, %[at]"
                :
                : [at] "r" (at),
                : .{ .memory = true });
            asm volatile ("dsb ish" ::: .{ .memory = true });
            at = start & ~(iline - 1);
            while (at < start + len) : (at += iline) asm volatile ("ic ivau, %[at]"
                :
                : [at] "r" (at),
                : .{ .memory = true });
            asm volatile ("dsb ish\nisb" ::: .{ .memory = true });
        }
    },
};
