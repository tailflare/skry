//! Uses every declaration in a generated file, so its checks run.

const std = @import("std");

/// Uses every declaration in `T`, and everything inside those.
pub fn refAll(comptime T: type) void {
    inline for (@typeInfo(T).@"struct".decl_names) |n| {
        // A located attribute's, set at run time
        if (comptime std.mem.eql(u8, n, "by")) continue;
        const d = @field(T, n);
        if (@TypeOf(d) != type) continue;
        switch (@typeInfo(d)) {
            .@"struct" => |s| {
                if (s.layout != .auto) _ = @sizeOf(d);
                refAll(d);
            },
            .@"union", .@"enum" => _ = @sizeOf(d),
            else => {},
        }
    }
}
