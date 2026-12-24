// Checks targets.skry's layouts and functions for each game on the platform. arm64 has none.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Game;

static unsafe class Test
{
    static ulong asked;

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static void HealAny(uint* hp, uint amount) => *hp += amount;

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static nint Find(void* context, byte* name, AtLocator* at, nint* slot)
    {
        asked = at->address;
        return *slot = (nint)(delegate* unmanaged[Cdecl]<uint*, uint, void>)&HealAny;
    }

    static void Check(bool holds, string what)
    {
        if (!holds) throw new Exception($"failed: {what}");
    }

    static int Main()
    {
        Game.Globals.CheckLayouts();
        AtLocator.SetLocator(null, &Find);
        var plain = new Plain { a = 1 };
        Check(plain.a == 1, "plain");
#if SKRY_X64
        Check(Game.Globals.unbounded == nuint.MaxValue, "unbounded");
        Status_Kai kaiStatus;
        Status_Kuro kuroStatus;
        Check((byte*)&kaiStatus.mp - (byte*)&kaiStatus == 8 && (byte*)&kuroStatus.mp - (byte*)&kuroStatus == 12, "mp");
        var onlyKuro = new New { x = 2 };
        Check(onlyKuro.x == 2 && (byte)Element_Kuro.wind == 2, "Kuro's own");
        var kai = new Fighter_Kai { level = 1 };
        var kaiParty = new Party_Kai { leader = &kai, size = 1 };
        Game.Globals.heal_Kai(kaiParty.leader, 3);
        Check(kai.status.hp == 3 && asked == 0x1000, "Kai");
        kai.status.rest(2);
        Check(kai.status.hp == 5 && asked == 0x1100, "Kai's rest");
        var kuro = new Fighter_Kuro { level = 1 };
        Game.Globals.heal_Kuro(&kuro, 4);
        Check(kuro.status.hp == 4 && asked == 0x2000, "Kuro");
#elif SKRY_X86
        Status_Cs2 status;
        Check((byte*)&status.mp - (byte*)&status == 4, "mp");
        var cs2 = new Fighter_Cs2 { level = 1 };
        var cs2Party = new Party_Cs2 { leader = &cs2, size = 1 };
        Game.Globals.heal_Cs2(cs2Party.leader, 3);
        Check(cs2.status.hp == 3 && asked == 0x300, "Cs2");
        cs2.status.rest(2);
        Check(cs2.status.hp == 5 && asked == 0x310, "Cs2's rest");
        var cs1 = new Fighter_Cs1 { level = 1 };
        Game.Globals.heal_Cs1(&cs1, 4);
        Check(cs1.status.hp == 4 && asked == 0x300, "Cs1");
#endif
        return 0;
    }
}
