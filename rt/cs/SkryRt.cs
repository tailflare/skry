// skry_rt for C#: make promises, await them, and use owners.

using System;
using System.Runtime.CompilerServices;
using System.Text;
using System.Threading;
using Skry;

namespace SkryRt;

/// <summary>Why an awaited promise failed.</summary>
public sealed class FailedException : Exception
{
    public Failure Failure { get; }

    public FailedException(Failure failure) : base($"failed: {failure}") => Failure = failure;
}

public static unsafe class Promises
{
    /// <summary>Makes a pending promise and its resolver. Null if memory's out.</summary>
    public static Promise<T> Make<T>(Runtime rt, out Resolver resolver) where T : unmanaged
    {
        Resolver r = default;
        var p = rt.promise((nuint)sizeof(T), &r);
        resolver = r;
        return Unsafe.BitCast<Promise<byte>, Promise<T>>(p);
    }

    /// <summary>Makes a pending `Done` and its resolver. Null if memory's out.</summary>
    public static Done MakeDone(Runtime rt, out Resolver resolver)
    {
        Resolver r = default;
        var d = rt.done(&r);
        resolver = r;
        return d;
    }

    /// <summary>Settles with a copy of `value`.</summary>
    public static void Resolve<T>(Resolver r, T value) where T : unmanaged => r.resolve(&value);

    /// <summary>Settles a `Done`.</summary>
    public static void Resolve(Resolver r)
    {
        byte none = 0;
        r.resolve(&none);
    }

    /// <summary>Awaits any promise. Throws a `FailedException` if it fails.</summary>
    public static PromiseAwaiter<T> GetAwaiter<T>(this Promise<T> p) where T : unmanaged => new(p);

    public static DoneAwaiter GetAwaiter(this Done d) => new(d);

    /// <summary>Says why this task's call fails with error `name`. The next promise it settles passes it on.</summary>
    public static void Explain(Runtime rt, string name, string message)
    {
        fixed (byte* n = Encoding.UTF8.GetBytes(name), m = Encoding.UTF8.GetBytes(message))
        {
            rt.explain(Str.Of(new ReadOnlySpan<byte>(n, Encoding.UTF8.GetByteCount(name))), Str.Of(new ReadOnlySpan<byte>(m, Encoding.UTF8.GetByteCount(message))));
        }
    }

    /// <summary>Why error `name` happened, or empty. Clears it.</summary>
    public static string Explanation(Runtime rt, string name)
    {
        fixed (byte* n = Encoding.UTF8.GetBytes(name))
        {
            return rt.explanation(Str.Of(new ReadOnlySpan<byte>(n, Encoding.UTF8.GetByteCount(name)))).ToString();
        }
    }
}

public readonly unsafe struct PromiseAwaiter<T> : ICriticalNotifyCompletion where T : unmanaged
{
    readonly Promise<T> p;

    internal PromiseAwaiter(Promise<T> p) => this.p = p;

    public bool IsCompleted => p.settled();

    public void OnCompleted(Action continuation) => p.then(Fn_0void.Owned(new Fn_0void.Body(continuation)), default);

    public void UnsafeOnCompleted(Action continuation) => OnCompleted(continuation);

    public T GetResult()
    {
        T value;
        var f = p.take(&value);
        p.drop();
        if (f != 0) throw new FailedException(f);
        return value;
    }
}

public readonly unsafe struct DoneAwaiter : ICriticalNotifyCompletion
{
    readonly Done d;

    internal DoneAwaiter(Done d) => this.d = d;

    public bool IsCompleted => d.settled();

    public void OnCompleted(Action continuation) => d.then(Fn_0void.Owned(new Fn_0void.Body(continuation)), default);

    public void UnsafeOnCompleted(Action continuation) => OnCompleted(continuation);

    public void GetResult()
    {
        var f = d.take();
        d.drop();
        if (f != 0) throw new FailedException(f);
    }
}

public static unsafe class Owners
{
    const uint Closed = 1u << 31;

    /// <summary>False if `o` or a parent is closed. Call `Leave` after each true.</summary>
    public static bool Enter(Owner* o)
    {
        if (o->parent != null && !Enter(o->parent)) return false;
        if (((Interlocked.Increment(ref o->calls) - 1) & Closed) == 0) return true;
        Interlocked.Decrement(ref o->calls);
        if (o->parent != null) Leave(o->parent);
        return false;
    }

    public static void Leave(Owner* o)
    {
        for (; o != null; o = o->parent) Interlocked.Decrement(ref o->calls);
    }
}
