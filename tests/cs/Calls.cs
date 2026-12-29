// Calls everything in calls.skry from C#. The first argument is the library with the C++ classes.

using System;
using System.Runtime.InteropServices;
using Calls;

sealed unsafe class Counter : ICounter_Impl
{
    public ICounter* self;
    public uint refs = 1, sum;

    public int QueryInterface(Skry.Guid* iid, byte** @out)
    {
        if (!Test.Same(*iid, ICounter.IID) && !Test.Same(*iid, IUnknown.IID))
        {
            *@out = null;
            return unchecked((int)0x80004002);
        }
        refs++;
        *@out = (byte*)self;
        return 0;
    }

    public uint AddRef() => ++refs;

    public uint Release() => --refs;

    public uint add(uint n) => sum += n;

    public uint total() => sum;

    public Span range() => new Span { lo = refs, hi = sum };

    public unsafe Span* span() => null;
}

sealed class Square : Shape_Impl
{
    public float side = 3;

    public void destroy() => side = 0;

    public float area(float scale) => side * side * scale;

    public Span bounds() => new Span { lo = 0, hi = (uint)side };
}

static unsafe class Test
{
    public static bool Same(Skry.Guid a, Skry.Guid b) => new ReadOnlySpan<byte>(&a, sizeof(Skry.Guid)).SequenceEqual(new ReadOnlySpan<byte>(&b, sizeof(Skry.Guid)));

    static void Check(bool holds, string what)
    {
        if (!holds) throw new Exception($"failed: {what}");
    }

    /// Calls C++ built for MSVC's ABI.
    static void AgainstMsvc(string path)
    {
        var lib = NativeLibrary.Load(path);
        var counter = (delegate* unmanaged[Cdecl]<void*, ICounter*>)NativeLibrary.GetExport(lib, "skry_oracle_counter");
        var square = (delegate* unmanaged[Cdecl]<void*, float, Shape*>)NativeLibrary.GetExport(lib, "skry_oracle_square");
        var at = stackalloc ulong[8];
        var c = counter(at);
        c->add(2);
        Check(c->add(3) == 5 && c->total() == 5, "MSVC add");
        var span = c->range();
        Check(span.lo == 1 && span.hi == 5, "MSVC range");
        Check(c->span()->hi == 5, "MSVC span");
        var s = square(at + 4, 3);
        Check(s->area(2) == 18 && s->bounds().hi == 3, "MSVC shape");
        var t = (Tile*)s;
        Check(t->area(2) == 18 && t->bounds().hi == 3, "MSVC tile");
    }

    static int Main(string[] args)
    {
        Calls.Globals.CheckLayouts();
        Check(Calls.Globals.processId() != 0 && Calls.Globals.processId_find() != null, "processId");
        Check(Calls.Globals.format_find() != 0, "format");
#if SKRY_WINDOWS
        Check(Calls.Globals.MulDiv(10, 6, 3) == 20, "MulDiv");
        Skry.FnOf<Calls.Globals.MulDiv_fn>.Called? made = null;
        Check(Skry.FnOf<Calls.Globals.MulDiv_fn>.At(Calls.Globals.MulDiv_find(), ref made)!(6, 7, 2) == 21, "a function as its delegate");
        Check(Calls.Globals.VerSetConditionMask(0, 1, 3) == 0x8000000000000003, "VerSetConditionMask");
        Check(*Calls.Globals.NlsAnsiCodePage() != 0, "NlsAnsiCodePage");
        var kernel = Kernel.Load(Calls.Globals.module(Skry.Native.Pin("kernel32.dll\0"u8)));
        Check(kernel.GetCurrentProcessId() == Calls.Globals.processId(), "Kernel");
        Check(kernel.GetTickCount() != 0 && kernel.has_GetTickCount, "GetTickCount");
        // This program, which has no exports
        Check(!Kernel.Load(null).has_GetTickCount, "nothing loaded");
#endif

        var counter = new Counter();
        var c = ICounter.Make(counter);
        counter.self = c;
        c->add(2);
        Check(c->add(3) == 5 && c->total() == 5, "add");
        var span = c->range();
        Check(span.lo == 1 && span.hi == 5, "range");
        Check(c->span() == null, "span");
        byte* again = null;
        var iid = IUnknown.IID;
        Check(c->QueryInterface(&iid, &again) == 0 && again == (byte*)c, "QueryInterface");
        Check(c->Release() == 1, "Release");
        var other = new Skry.Guid { data1 = 1, data2 = 2, data3 = 3 };
        Check(c->QueryInterface(&other, &again) != 0 && again == null, "no interface");
        ICounter.Free(c);

        var square = new Square();
        var s = Shape.Make(square);
        Check(s->area(2) == 18 && s->bounds().hi == 3, "shape");
        var tile = (Corner*)s;
        Check(tile->area(2) == 18 && tile->bounds().hi == 3 && tile->area_find()(tile, 1) == 9, "tile");
        s->destroy();
        Check(square.side == 0, "destroy");
        Shape.Free(s);

#if SKRY_WINDOWS
        if (args.Length > 0) AgainstMsvc(args[0]);
#endif

#if CALLS_LOADED
        Check(Missing.Globals.gone_find() == null, "gone");
        Check(Missing.Globals.maybe() == null, "maybe");
        Check(Missing.Globals.nothing_find() == null, "nothing");
        var threw = false;
        try { Missing.Globals.gone(); } catch (EntryPointNotFoundException) { threw = true; }
        Check(threw, "gone throws");
#endif
        return 0;
    }
}
