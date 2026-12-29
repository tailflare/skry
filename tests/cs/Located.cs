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

    /// `Manager.range`, as MSVC makes it.
    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvThiscall) })]
    static Located.Range* RangeAfter(Manager* m, Located.Range* made, uint by)
    {
        *made = new Located.Range { lo = m->id, hi = m->id + by };
        return made;
    }

    /// `Manager.range`, as other compilers make it.
    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static Located.Range RangeFound(Manager* m, uint by) => new Located.Range { lo = m->id, hi = m->id + by };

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
            case "range":
                Check(name == "Located.Manager.range", "range's name");
                return *slot = OperatingSystem.IsWindows() ? (nint)(delegate* unmanaged[Thiscall]<Manager*, Located.Range*, uint, Located.Range*>)&RangeAfter : (nint)(delegate* unmanaged[Cdecl]<Manager*, uint, Located.Range>)&RangeFound;
            case "manager":
                Check(name == "Located.Manager.instance", "the manager's name");
                return *current;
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

    /// What's at the start of a widget, as a game would have it.
    struct Raw
    {
        public ulong before;
        public float scale;
        public byte shown, bits;
        public Raw* parent;
    }

    static readonly Skry.FieldPlace* places = (Skry.FieldPlace*)NativeMemory.AllocZeroed((nuint)(5 * sizeof(Skry.FieldPlace)));

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static nint ByProp(void* context, byte* name, PropLocator* where, nint* slot)
    {
        var i = Array.IndexOf(new[] { "scale", "shown", "bit", "parent", "inner" }, where->name.ToString());
        if (i < 0)
        {
            *slot = 1;
            return 0;
        }
        return *slot = (nint)(places + i);
    }

    static void Fields()
    {
        var raw = (Raw*)NativeMemory.AllocZeroed((nuint)(2 * sizeof(Raw)));
        *raw = new Raw { before = 0, scale = 1.5f, shown = 1, bits = 10 };
        raw[1] = *raw;
        var at = (byte*)raw;
        places[0].offset = (uint)((byte*)&raw->scale - at);
        places[1].offset = (uint)(&raw->shown - at);
        places[2].offset = (uint)(&raw->bits - at);
        places[2].mask = 4;
        places[3].offset = (uint)((byte*)&raw->parent - at);
        places[4].offset = places[2].offset;
        PropLocator.SetLocator(null, &ByProp);
        var widget = (Widget*)raw;
        Check(widget->scale() == 1.5f && widget->shown() && !widget->solid(), "its fields");
        widget->scale_set(4);
        widget->shown_set(false);
        widget->solid_set(true);
        Check(raw->scale == 4 && raw->shown == 0 && raw->bits == 14, "its fields as set");
        widget->solid_set(false);
        Check(raw->bits == 10, "its other bits");
        widget->parent_set((Thing*)(raw + 1));
        Check(raw->parent == raw + 1 && widget->parent()->scale() == 1.5f, "its parent");
        Check((byte*)widget->inner() == &raw->bits, "what's in it");
        Check(widget->lost() == null && Widget.lost_place() == null, "a field that isn't there");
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
        Check(Manager.instance()->id == 7 && (nint)Manager.instance_find() == *current && *looked == 8, "the manager");
        Check(Manager.instance()->bump(2) == 9 && data[1] == 9 && *looked == 10, "bump");
        *current = 0;
        Check(Manager.instance() == null, "the manager not there yet");
        var ranged = ((Manager*)data)->range(3);
        Check(ranged.lo == data[0] && ranged.hi == data[0] + 3, "range");
        Lead lead = default;
        lead.@base.id = 2;
        Check((&lead)->range(3).hi == 5, "its base's range");
        Check(Located.Missing.instance_find() == null && Located.Missing.instance() == null, "no manager");
        Check(Located.Globals.sum_find() == (nint)(delegate* unmanaged[Cdecl]<void>)&SumStandIn, "sum");
        Check((nint)Located.Globals.named_find() == (nint)(delegate* unmanaged[Cdecl]<int, int>)&Twice, "named");
        Fields();
        return 0;
    }
}
