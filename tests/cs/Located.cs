// Finds located.skry's declarations with its own locators, and checks when they're asked.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Located;

static unsafe class Test
{
    static readonly uint* data = (uint*)NativeMemory.AllocZeroed(16);
    static readonly nint* current = (nint*)NativeMemory.AllocZeroed(8);
    static readonly int* looked = (int*)NativeMemory.AllocZeroed(sizeof(int));
    static nint* twiceSlot;

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static int Twice(int n) => 2 * n;

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static uint Bump(Manager* m, uint by) => m->id += by;

    /// C# can't define variadics, so `sum` is only found, not called.
    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static void SumStandIn() { }

    static void Check(bool holds, string what)
    {
        if (!holds) throw new Exception($"failed: {what}");
    }

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static nint BySig(void* context, byte* text, SigLocator* where, nint* slot)
    {
        var name = Marshal.PtrToStringUTF8((nint)text);
        ref var at = ref *where;
        ++*(int*)context;
        switch (at.pattern.ToString())
        {
            case "twice":
                Check(name == "Located.twice" && !at.offset.has, "twice's sig");
                twiceSlot = slot;
                return *slot = (nint)(delegate* unmanaged[Cdecl]<int, int>)&Twice;
            case "counter":
                Check(at.offset.has && at.offset.Get() == 4, "counter's offset");
                return (nint)data + 4;
            case "bump":
                Check(name == "Located.Manager.bump", "bump's name");
                return *slot = (nint)(delegate* unmanaged[Cdecl]<Manager*, uint, uint>)&Bump;
            case "manager":
                Check(name == "Located.Manager.instance", "the manager's name");
                return *slot = (nint)current;
            default:
                *slot = 1;
                return 0;
        }
    }

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static nint ByRva(void* context, byte* name, RvaLocator* where, nint* slot)
    {
        Check(context == null && Marshal.PtrToStringUTF8((nint)name) == "Located.sum" && where->at == (nuint)(sizeof(nint) == 4 ? 0x10 : 0x20), "sum's rva");
        return *slot = (nint)(delegate* unmanaged[Cdecl]<void>)&SumStandIn;
    }

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static nint ByNamed(void* context, byte* name, NamedLocator* where, nint* slot)
    {
        var names = where->names.AsSpan();
        Check(Marshal.PtrToStringUTF8((nint)name) == "Located.named" && names.Length == 2 && names[0].ToString() == "first" && names[1].ToString() == "second", "named's names");
        return *slot = (nint)(delegate* unmanaged[Cdecl]<int, int>)&Twice;
    }

    static int Main()
    {
        data[1] = 7;
        *current = (nint)data + 4;
        SigLocator.SetLocator(looked, &BySig);
        RvaLocator.SetLocator(null, &ByRva);
        NamedLocator.SetLocator(null, &ByNamed);

        Check(Located.Globals.twice(21) == 42 && Located.Globals.twice(5) == 10, "twice");
        Check(*looked == 1, "looked once");
        *twiceSlot = 0;
        Check(Located.Globals.twice(1) == 2 && *looked == 2, "looked again");

        Check(*Located.Globals.counter() == 7 && *Located.Globals.counter() == 7 && *looked == 4, "counter");

        Check(Located.Globals.nowhere() == null && Located.Globals.nowhere() == null, "nowhere");
        Check(Located.Globals.gone_find() == null, "gone");
        Check(*looked == 6, "looked for each once");
        Check(Manager.instance()->id == 7 && (nint)Manager.instance_find() == (nint)current && *looked == 7, "the manager");
        Check(Manager.instance()->bump(2) == 9 && data[1] == 9 && *looked == 8, "bump");
        *current = 0;
        Check(Manager.instance() == null, "the manager not there yet");
        Check(Located.Missing.instance_find() == null && Located.Missing.instance() == null, "no manager");
        Check(Located.Globals.sum_find() == (nint)(delegate* unmanaged[Cdecl]<void>)&SumStandIn, "sum");
        Check((nint)Located.Globals.named_find() == (nint)(delegate* unmanaged[Cdecl]<int, int>)&Twice, "named");
        return 0;
    }
}
