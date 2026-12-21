// Uses skry_rt from C#. The argument is the library to load.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using Skry;
using SkryRt;

/// Awaits, which can't be in an unsafe context.
static class Awaits
{
    public static async Task<byte> Wait(Promise<byte> p) => await p;

    public static async Task WaitDone(Done d) => await d;
}

static unsafe class Test
{
    [StructLayout(LayoutKind.Sequential)]
    struct Point { public int x; public float y; }

    static ReadOnlySpan<byte> Source => "namespace T;\n[Locates, On(fn)] attribute At { n: u32 }\nstruct Point { x: i32, y: f32 }\nconst origin: Point = { x: 3, y: -1.5 };\n[At(2)] fn add(a: i32, b: i32) i32;\n"u8;

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static int Add(int a, int b) => a + b;

    /// Finds `add` by its `At`'s number.
    sealed class Finder : Locator_Impl
    {
        public nuint locate(Unit unit, Str decl, uint attribute)
        {
            Value v;
            ulong n = 0;
            if (unit.argument(decl, attribute, Str.Of("n"u8), &v) != Status.ok || unit.@uint(v, &n) != Status.ok) return 0;
            return n == 2 ? (nuint)(delegate* unmanaged[Cdecl]<int, int, int>)&Add : 0;
        }
    }

    static void Check(bool holds, string what)
    {
        if (!holds) throw new Exception($"failed: {what}");
    }

    static int Main(string[] args)
    {
        // Load it first so skry.find can find it by name
        NativeLibrary.Load(args[0]);
        var rt = SkryRt.Globals.runtime();
        Check(!rt.IsNull, "a runtime");
        var sources = stackalloc SkryRt.Source[1];
        sources[0] = new SkryRt.Source { path = Str.Of("t.skry"u8), text = Str.Of(Source) };
        Str problems = default;
        var unit = rt.load(Slice<SkryRt.Source>.Of(sources, 1), default, default, &problems);
        Check(!unit.IsNull, problems.ToString());

        SkryRt.Type point;
        Check(unit.type_named(Str.Of("T.Point"u8), &point) == Status.ok, "Point");
        Check(unit.size_of(point) == (nuint)sizeof(Point), "Point's size");

        var p = new Point { x = 7, y = 2.5f };
        var v = new Value { type = point, address = (nuint)(&p) };
        Value field;
        long n = 0;
        Check(unit.field(v, Str.Of("x"u8), &field) == Status.ok, "x");
        Check(unit.@int(field, &n) == Status.ok && n == 7, "x read");
        Check(unit.set_int(field, 9) == Status.ok && p.x == 9, "x set");

        Value origin;
        double y = 0;
        Check(unit.constant(Str.Of("T.origin"u8), &origin) == Status.ok, "origin");
        Check(unit.field(origin, Str.Of("y"u8), &field) == Status.ok, "origin's y");
        Check(unit.@float(field, &y) == Status.ok && y == -1.5, "origin's y read");

        var locator = Locator.From(new Finder());
        Check(rt.set_locator(Str.Of("At"u8), locator) == Status.ok, "locator");
        Function f;
        int a = 40, b = 2, sum = 0;
        var passed = stackalloc void*[2] { &a, &b };
        Check(unit.function(Str.Of("T.add"u8), &f) == Status.ok, "add");
        Check(f.call(passed, &sum) == Status.ok && sum == 42, "add called");

        // Awaits promises
        var p8 = Promises.Make<byte>(rt, out var resolver);
        var waiting = Awaits.Wait(p8);
        Check(!waiting.IsCompleted, "waiting");
        Promises.Resolve(resolver, (byte)7);
        Check(waiting.Result == 7, "awaited");

        var d = Promises.MakeDone(rt, out var failer);
        var failing = Awaits.WaitDone(d);
        Promises.Explain(rt, "NotFound", "no apple");
        failer.fail(Failure.@internal);
        try
        {
            failing.GetAwaiter().GetResult();
            Check(false, "failed");
        }
        catch (FailedException e)
        {
            Check(e.Failure == Failure.@internal, "its failure");
        }
        Check(Promises.Explanation(rt, "NotFound") == "no apple", "explained");
        Check(Promises.Explanation(rt, "NotFound") == "", "explained once");

        Owner owner = default;
        Owner child = new Owner { parent = &owner };
        Check(Owners.Enter(&child) && owner.calls == 1, "entered");
        Owners.Leave(&child);
        rt.close(&owner);
        Check(!Owners.Enter(&child) && child.calls == 0, "closed");

        rt.drop();
        locator.Free();
        Console.WriteLine("ok");
        return 0;
    }
}
