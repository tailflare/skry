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
    Clash.degrees.give(degrees);
    Clash.radians.give(radians);
}

fn degrees(angle: f32) f32 {
    return angle * 180;
}

fn radians(angle: f32, by: f32) f32 {
    return angle * by;
}

const Poker = extern struct {
    base: Clash.Thing,

    pub fn poke(_: *Poker, self: u32, vtbl: u32) u32 {
        return self + vtbl;
    }
};

pub fn main() void {}
