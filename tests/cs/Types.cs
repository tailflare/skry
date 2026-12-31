// Checks types.skry's layouts and constants.

using System;
using Example;

static unsafe class Test
{
    static int Main()
    {
        Skry.Globals.CheckLayouts();
        Example.Globals.CheckLayouts();

        var pair = new Mixed { a = 1, b = 2, c = 3 };
        if (pair.b != 2) return 1;
        var flags = new Flags();
        flags.level = 5;
        flags.job = Job.b;
        flags.last = true;
        if (flags.level != 5 || flags.job != Job.b || !flags.last || flags.on) return 2;
        // Locals, as comparing constants folds away
        uint count = Example.Globals.count;
        Kind mode = Example.Globals.mode;
        ulong huge = Example.Globals.huge;
        if (count != 9 || mode != Kind.@float || huge != ulong.MaxValue) return 3;
        if (Example.Globals.origin.y != -2.5f || Example.Globals.corner.Value.x != 1) return 4;
        if (Example.Globals.primes.AsSpan()[2] != 5 || Example.Globals.greeting.ToString() != "hi") return 5;
        if (Example.Globals.shelf.books.AsSpan()[1].pages != 20) return 12;
        if (new ReadOnlySpan<byte>(Example.Globals.name, 3)[1] != (byte)'\t') return 6;
        if (Example.Globals.IID_Example.data4[7] != 0x46) return 7;
        if (Example.Globals.Flags_busy.Value != 0x101B || !Example.Globals.Flags_enabled.on || Example.Globals.Flags_top.Value != 0xF000) return 8;
        if ((Example.Globals.Flags_top | Example.Globals.Flags_enabled).Value != 0xF001) return 9;
        var tagged = Tagged.of_float(1.5);
        if (Tagged.of_none().tag != Kind.none || Tagged.of_int(3).as_int() != 3) return 14;
        if (tagged.as_float() is not 1.5 || tagged.as_int() != null || tagged.as_nums() != null) return 10;
        if (Example.Globals.picked.as_int() != 7 || Example.Globals.unset.tag != Kind.none) return 13;
        var leaves = stackalloc Tree[2];
        leaves[1].payload.leaf = 7;
        var tree = new Tree { tag = TreeKind.branches };
        tree.payload.branches = Skry.Slice<Tree>.Of(leaves, 2);
        var header = new Header();
        header.id.Set(new Id(3));
        header.sizes[1].Set(-2);
        if (header.magic.Get() != 0x01020304 || header.magic.swapped != 0x04030201 || header.id.Get().Value != 3 || header.sizes[1].Get() != -2) return 15;
        if (header.scale.Get() != 1.5f || header.order.Get() != Order.first || !header.flags.Get().last || header.bits.Get().low != 0) return 16;
        if (Example.Globals.header.magic.Get() != 5 || Example.Globals.header.order.Get() != Order.second || Example.Globals.header.wide.Get() != 7) return 17;
        if (Example.Globals.half != (System.Half)(-1.5f) || Example.Globals.halves.color[2] != System.Half.MaxValue || Example.Globals.halves.big.Get() != (System.Half)1.5f || Example.Globals.tile.Value != (System.Half)3) return 18;
        if (tree.as_branches() is not { } branches || branches.AsSpan()[1].as_leaf() != 7) return 11;
        return 0;
    }
}
