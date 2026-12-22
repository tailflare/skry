//! Checks that clash.zig compiles.

const unit = @import("unit");
const Clash = unit.Clash;

comptime {
    @import("refall.zig").refAll(unit);
    for (.{
        &Clash.apply,      &Clash.apply_find,               &Clash.echo,       &Clash.lookup,
        &Clash.Point.move, &Clash.Thing.poke,               &Clash.Empty.load, &Clash.Full.load,
        &Clash.Full.has,   &Clash.Thing.Impl(Poker).vtable, &Clash.Mob.echo,   &Clash.Mob.apply,
    }) |f| _ = f;
}

const Poker = extern struct {
    base: Clash.Thing,

    pub fn poke(_: *Poker, self: u32, vtbl: u32) u32 {
        return self + vtbl;
    }
};

pub fn main() void {}
