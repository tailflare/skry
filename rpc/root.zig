//! skry_rpc, remote calls over `skry_dyn`. A `Peer` serves traits and calls the other end's. The docs have the wire format.

pub const Peer = @import("Peer.zig");

/// Why trait `d` can't be used remotely, or null if it can.
pub const check = @import("check.zig").check;

test {
    @import("std").testing.refAllDecls(Peer);
    _ = @import("check.zig");
}
