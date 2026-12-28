// Implements objects.skry's traits in C# and calls them.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Objects;
using Skry;

sealed unsafe class Cube : ISolid
{
    public float side = 2;

    public byte* name() => Skry.Native.Pin("box\0"u8);

    float IShape.area() => side * side;

    public void scale(float by) => side *= by;

    public float volume(float depth) => side * side * depth;

    public float area() => 6 * side * side;
}

/// <summary>Leaves out all it can.</summary>
sealed class Leaves : IQuiet
{
    public uint needed() => 1;
}

/// <summary>Has some of what it could leave out.</summary>
sealed class Has : IQuiet
{
    public uint needed() => 1;
    public uint count() => 70;
    public uint tried(uint by) => throw new Skry.SkryException<Gone>(Gone.Missing);
}

sealed class Starts : IQuieter<Cell>
{
    public ulong wide;

    public Gone start(Cell value)
    {
        wide = value.wide;
        return default;
    }
}

/// A bus that holds one handler at a time. It's also its streams.
sealed class Hub : IBus, IStream
{
    public Fn_1u32bool handler;
    public uint streamsDropped;

    public void subscribe(Fn_1u32bool h)
    {
        handler.Drop();
        handler = h;
    }

    public uint emit(uint code) => handler.Call(code) ? 1u : 0u;

    public Stream open() => Stream.From(this);

    public void Dispose() => streamsDropped++;

    public nuint read(Span<byte> into)
    {
        into.Fill((byte)'v');
        return (nuint)into.Length;
    }
}

/// Counts down, for an instance of a generic trait.
sealed unsafe class Countdown : ISource<uint>
{
    public uint at = 3;
    public bool dropped;

    public bool next(uint* @out)
    {
        if (at == 0) return false;
        *@out = --at;
        return true;
    }

    public uint left() => at;

    public uint each(Source_fn1pc_Tbool<uint> visit)
    {
        uint seen = 0, n = 0;
        while (next(&n))
        {
            seen++;
            if (!visit.Call(n)) break;
        }
        return seen;
    }

    public uint eachFor(Skry.TypeId K, Source_fn1pc_Tbool<uint> visit) => visit.IsNull ? 100 : each(visit);

    public void Dispose() => dropped = true;
}

/// Holds one object of any trait.
sealed class Keeps : IShelf
{
    public Skry.TypeId of;
    public Skry.Any it;

    public bool put(Skry.TypeId T, Skry.Any x, uint at)
    {
        of = T;
        it = x;
        return at == 4;
    }

    public Skry.Any get(Skry.TypeId T) => T.hash == of.hash ? it : default;

    public Skry.Result<Gone, Skry.Any> find(Skry.TypeId T, uint at) =>
        T.hash == of.hash && at == 4 ? new() { value = it } : new() { error = Gone.Missing };
}

/// Has four of each, by value.
sealed unsafe class Four<T> : ICells<T> where T : unmanaged
{
    public T* all_ = (T*)NativeMemory.AllocZeroed(4 * (nuint)sizeof(T));
    public Opt<T> read;

    public Gone set(uint at, T value)
    {
        if (at >= 4) return Gone.Missing;
        all_[at] = value;
        return 0;
    }

    public Opt<T> raw(uint at) => at < 4 ? all_[at] : Opt<T>.None;

    public Result<Gone, T> take(uint at) => at < 4 ? Result<Gone, T>.Ok(all_[at]) : Result<Gone, T>.Fail(Gone.Missing);

    public Result<Gone, Opt<T>> find(uint at) => at > 4 ? Result<Gone, Opt<T>>.Fail(Gone.Missing) : Result<Gone, Opt<T>>.Ok(raw(at));

    public T first(Opt<T> other) => other.Get() ?? all_[0];

    public uint each(Cells_fn2u32opc_Tbool<T> visit)
    {
        for (uint i = 0; i < 4; i++) if (!visit.Call(i, all_[i])) return i;
        return visit.Call(4, Opt<T>.None) ? 5u : 4;
    }

    public void map(Cells_fn2u32p_Tbool<T> read_, Cells_fn2u32pc_TrGone_void<T> write)
    {
        read = Opt<T>.From(read_.Call(2));
        if (write.IsNull) return;
        try { write.Call(2, all_[2]); } catch (SkryException<Gone>) { read = default; }
    }

    public Slice<T> all() => Slice<T>.Of(all_, 4);
}

/// Remembers the last value, whatever the key.
sealed unsafe class Last<K, V> : IBoth<K, V> where K : unmanaged where V : unmanaged
{
    K key;
    Opt<V> last;

    public Opt<V> swap(K key_, Opt<V> value)
    {
        var was = last;
        (key, last) = (key_, value);
        return was;
    }

    public void each(Both_fn2pc_Ofopc_Vvoid<K, V> visit) => visit.Call(key, last);
}

/// Sees every function as `fn() void`, and calls it as its shape says.
sealed unsafe class Hooked : IDetours
{
    public bool gave;

    public Result<Gone, Detour_fn0void> add(FnShape* F, delegate* unmanaged[Cdecl]<void> at_, Skry.Fn_0void detour)
    {
        var p = F->@params.ptr;
        if (F->convention != Convention.c || F->@params.len != 1 || p[0].kind != ValueKind.@int || p[0].size != 4 || F->result.kind != ValueKind.@int || F->result.size != 1) return Result<Gone, Detour_fn0void>.Fail(Gone.Missing);
        var call = (delegate* unmanaged[Cdecl]<void*, uint, bool>)detour.table->call;
        gave = call(detour.@this, 7);
        if (at_ == null) return Result<Gone, Detour_fn0void>.Fail(Gone.Missing);
        return Result<Gone, Detour_fn0void>.Ok(new Detour_fn0void { original = at_, on = true });
    }

    public Gone fill(FnShape* F, delegate* unmanaged[Cdecl]<void> at_, Detour_fn0void* into)
    {
        if (at_ == null) return Gone.Missing;
        *into = new Detour_fn0void { original = at_, on = true };
        return 0;
    }

    public uint shaped(FnShape* F) => (uint)F->@params.len;
}

sealed class Sized : IGrower
{
    public uint size() => 5;

    public Grower grown(uint by) => throw new SkryException<Gone>(Gone.Missing);
}

sealed class Until(Action drop) : IOwned
{
    public void Dispose() => drop();
}

sealed unsafe class Borrower : IBorrows
{
    public bool refuses;
    public uint dropped;
    public string name = "";
    public Grower it;

    public Owned use(Grower it, string name, Grower other)
    {
        this.it = it;
        this.name = name;
        return refuses || !other.IsNull ? default : Owned.From(new Until(() => dropped++));
    }

    public Owned tryUse(Grower it) => throw new SkryException<Gone>(Gone.Missing);
}

sealed unsafe class CellBorrower : IBorrow<Cell>
{
    public Owned use(Quieter<Cell> it)
    {
        it.start(new Cell { wide = 4 });
        return Owned.From(new Until(() => { }));
    }

    public void heard(Borrow_fn1pc_Tvoid<Cell> by)
    {
        by.Call(new Cell { wide = 6 });
        by.Drop();
    }
}

/// Only gets the type.
sealed unsafe class Sells : IStore
{
    public Skry.TypeId asked;
    public Four<Cell> of = new();
    public Last<Cell, Suit> last = new();

    public Cells<AnyValue> cells(Skry.TypeId T)
    {
        asked = T;
        return T.hash == TypeOf<Cell>.Id.hash ? Unsafe.BitCast<Cells<Cell>, Cells<AnyValue>>(Cells<Cell>.From(of)) : default;
    }

    public void same(Skry.TypeId T, AnyValue* value, AnyValue* again, AnyValue* @out)
    {
        var n = T.hash == TypeOf<Cell>.Id.hash ? sizeof(Cell) : sizeof(Suit);
        new ReadOnlySpan<byte>(again != null ? again : value, n).CopyTo(new Span<byte>(@out, n));
    }

    public Str called(Skry.TypeId T, AnyValue* value) => T.name;

    public Both<AnyValue, AnyValue> pairs(Skry.TypeId K, Skry.TypeId V) =>
        K.hash == TypeOf<Cell>.Id.hash && V.hash == TypeOf<Suit>.Id.hash ? Unsafe.BitCast<Both<Cell, Suit>, Both<AnyValue, AnyValue>>(Both<Cell, Suit>.From(last)) : default;

    public void both(Skry.TypeId K, Skry.TypeId V, AnyValue* key, AnyValue* value, AnyValue* again, AnyValue* @out)
    {
        if (V.hash == TypeOf<Suit>.Id.hash) same(K, key, again, @out);
    }
}

sealed class Numbers : IFeed
{
    public Countdown countdown = new();

    public Source<uint> numbers() => Source<uint>.From(countdown);

    public Source<Pair> pairs() => default;
}

/// A promise that's already done, written by hand.
unsafe sealed class Counting : Skry.IPromise<uint>
{
    public bool dropped;
    public bool fails;

    public bool settled() => true;

    public Skry.Failure take(uint* @out)
    {
        if (fails) return Skry.Failure.gone;
        *@out = 5;
        return 0;
    }

    public void then(Skry.Fn_0void task, Skry.Queue where)
    {
        task.Call();
        task.Drop();
    }

    public bool cancel() => dropped = true;

    public void Dispose() => dropped = true;
}

sealed class Finishing : Skry.IDone
{
    public bool dropped;

    public bool settled() => true;

    public void take() { }

    public void then(Skry.Fn_0void task, Skry.Queue where)
    {
        task.Call();
        task.Drop();
    }

    public bool cancel() => dropped = true;

    public void Dispose() => dropped = true;
}

/// Settles on a thread of its own, once it's awaited.
sealed class Hopping : Skry.IDone
{
    public volatile int thread;

    public bool settled() => thread != 0;

    public void take() { }

    public void then(Skry.Fn_0void task, Skry.Queue where)
    {
        var there = new Thread(() =>
        {
            thread = Environment.CurrentManagedThreadId;
            task.Call();
            task.Drop();
        });
        there.Start();
        there.Join();
    }

    public bool cancel() => false;

    public void Dispose() { }
}

/// Sends what's awaited to other threads.
sealed class Elsewhere : SynchronizationContext
{
    public override void Post(SendOrPostCallback d, object? state) => ThreadPool.QueueUserWorkItem(_ => d(state));
}

/// A promise that's already done, of `value`.
sealed unsafe class Given<T> : Skry.IPromise<T> where T : unmanaged
{
    public T value;

    public bool settled() => true;

    public Skry.Failure take(T* @out)
    {
        *@out = value;
        return 0;
    }

    public void then(Skry.Fn_0void task, Skry.Queue where)
    {
        task.Call();
        task.Drop();
    }

    public bool cancel() => true;

    public void Dispose() { }
}

sealed class Moved : IMovers
{
    public void hopSync() { }

    public Task hop() => Task.CompletedTask;

    public uint stepSync(uint by) => by == 0 ? throw new SkryException<Gone>(Gone.Missing) : by + 1;

    public async Task<uint> step(uint by)
    {
        await Task.Yield();
        return stepSync(by);
    }

    public Gone reachSync(Skry.TypeId T) => Gone.Missing;

    public Skry.Promise<Gone> reach(Skry.TypeId T) => Skry.Promise<Gone>.From(new Given<Gone> { value = Gone.Missing });

    public Gone restSync(Skry.TypeId T) => Gone.Missing;

    public Skry.Promise<Gone> rest(Skry.TypeId T) => reach(T);
}

/// Async methods, as tasks.
sealed class Working : IJobs
{
    public async Task<uint> count()
    {
        await Task.Yield();
        return 4;
    }

    public Task finish() => Task.FromException(new SkryException<Failure>(Failure.cancelled));

    public Task<Pair> pair() => Task.FromResult(new Pair { value = 6 });
}

/// Calls that carry on where they end up.
static class Moves
{
    static async Task<bool> Hops()
    {
        SynchronizationContext.SetSynchronizationContext(new Elsewhere());
        var hopping = new Hopping();
        var moving = new Skry.Moving(Skry.Done.From(hopping));
        await Task.Yield();
        if (hopping.settled()) return false;
        await moving;
        return Environment.CurrentManagedThreadId == hopping.thread;
    }

    static async Task<bool> Fails(Func<Task> call)
    {
        try { await call(); } catch (SkryException<Gone> e) { return e.Error == Gone.Missing; }
        return false;
    }

    public static async Task Run()
    {
        Test.Check(await Hops(), "moved");
        var movers = Movers.From(new Moved());
        await movers.hop();
        Test.Check(await movers.step(3) == 4, "a move's result");
        Test.Check(await Fails(async () => await movers.step(0)), "a move's error");
        Test.Check(await Fails(async () => await movers.reach<Cell>()), "a generic move's error");
        Test.Check(await Fails(() => movers.rest<Cell>()), "a generic task's error");
        movers.Free();
    }
}

/// Stages keeping what they're given.
sealed unsafe class Acts : IStages
{
    public string said = "";

    public void mark(Skry.TypeId T, uint at_) { }

    public uint marks(Skry.TypeId T) => 0;

    public Made run(Skry.TypeId T, Skry.Fn_0void work)
    {
        work.Call();
        work.Drop();
        return default;
    }

    public uint named(Skry.TypeId T, Skry.Str name, Skry.Str again, Skry.Slice<uint> many, Skry.Opt<uint> at_)
    {
        said = $"{T.name} {name} {(again.IsNull ? "null" : again.ToString())}";
        return (uint)many.len + (at_.has ? at_.value : 100);
    }

    public Skry.Result<Gone, uint> tried(Skry.TypeId T, Skry.Str name, Skry.Fn_0void work)
        => name.len == 0 ? Skry.Result<Gone, uint>.Fail(Gone.Missing) : Skry.Result<Gone, uint>.Ok((uint)name.len);

    public Skry.Promise<Gone> reach(Skry.TypeId T) => default;
}

static unsafe class Typed
{
    /// A call that takes a type takes text, lambdas, lists and nulls as others do.
    public static void Run()
    {
        var acts = new Acts();
        var stages = Stages.From(acts);
        var ran = 0;
        stages.run<Cell>(() => ran++);
        Test.Check(ran == 1, "a typed call's lambda");
        Test.Check(stages.named<Cell>("one"u8, default, new uint[] { 1, 2 }, null) == 102 && acts.said == "Objects.Cell one null", "a typed call's text");
        Test.Check(stages.named<Cell>("two", "three", default, 5) == 5 && acts.said == "Objects.Cell two three", "a typed call's string");
        Test.Check(stages.tried<Cell>("four", default) == 4 && Test.Misses(() => stages.tried<Cell>("", default)), "a typed call's error");
        stages.Free();
    }
}

static unsafe class Promises
{
    public static void Run()
    {
        // A promise's task, result and drop
        var counting = new Counting();
        var count = Skry.Promise<uint>.From(counting);
        var ran = 0;
        count.then(() => ran++, default);
        uint got = 0;
        count.take(&got);
        Test.Check(count.settled() && got == 5 && ran == 1, "take");
        count.drop();
        Test.Check(counting.dropped, "dropped");
        count.Free();
        var finishing = new Finishing();
        var finished = Skry.Done.From(finishing);
        finished.take();
        Test.Check(finished.cancel() && finishing.dropped, "cancel");
        finished.Free();
        // Failing
        var failing = new Counting { fails = true };
        var failed = Skry.Promise<uint>.From(failing);
        var why = default(Skry.Failure);
        try { failed.take(&got); } catch (SkryException<Skry.Failure> e) { why = e.Error; }
        Test.Check(why == Skry.Failure.gone, "failure");
        failed.Free();
        // Tasks made into promises and back
        var jobs = Jobs.From(new Working());
        Test.Check(jobs.count().Result == 4 && jobs.pair().Result.value == 6, "tasks");
        var threw = false;
        try { jobs.finish().Wait(); } catch (AggregateException e) { threw = e.InnerException is SkryException<Failure> { Error: Failure.cancelled }; }
        Test.Check(threw, "a task's failure");
        jobs.Free();
    }
}

static unsafe class Test
{
    static Shape shared;

    internal static void Check(bool holds, string what)
    {
        if (!holds) throw new Exception($"failed: {what}");
    }

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static uint Version() => 3;

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static Shape ApiShape(void* self) => shared;

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static Shape ApiFind(void* self, byte* name) => new ReadOnlySpan<byte>(name, 4).SequenceEqual("box\0"u8) ? shared : default;

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static bool IsSeven(uint code) => code == 7;

    /// Subscribes two handlers and gives back the first, to see it get freed.
    [MethodImpl(MethodImplOptions.NoInlining)]
    static WeakReference First(Bus bus, uint[] seen)
    {
        Fn_1u32bool.Body body = code => (seen[0] += code) > 10;
        bus.subscribe(body);
        Check(bus.emit(4) == 0 && bus.emit(8) == 1 && seen[0] == 12, "owned handler");
        return new WeakReference(body);
    }

    static void Defaults()
    {
        var q = Quiet.From(new Leaves());
        q.nothing(1);
        q.@checked(1);
        Check(q.needed() == 1 && q.count() == 7 && q.share() == -0.5f && q.ready() && q.suit() == Suit.hearts, "defaults");
        Check(q.tried(1) == 4 && q.maybe() == null && q.some() == 3 && q.taken<Cell>(1), "more defaults");
        Check(q.made().IsNull && q.stream().IsNull && q.at() == null, "null defaults");
        q.Free();
        var has = Quiet.From(new Has());
        var failed = Gone.Missing + 1;
        try { has.tried(1); }
        catch (Skry.SkryException<Gone> e) { failed = e.Error; }
        Check(has.count() == 70 && has.ready() && failed == Gone.Missing, "what isn't left out");
        has.Free();
        var starts = new Starts();
        var quieter = Quieter<Cell>.From(starts);
        quieter.start(new Cell { wide = 5 });
        quieter.changed(new Cell { wide = 6 });
        Check(starts.wide == 5 && quieter.left() == 5, "a generic's defaults");
        quieter.stop();
        quieter.Free();
    }

    static void Generics()
    {
        var sells = new Sells();
        for (uint i = 0; i < 4; i++) sells.of.set(i, new Cell { wide = i + 1, narrow = 3 });
        var store = Store.From(sells);
        var cells = store.cells<Cell>();
        Check(sells.asked.name.ToString() == "Objects.Cell" && store.cells<Pair>().IsNull, "cells");
        cells.set(1, new Cell { wide = 1ul << 40, narrow = 5 });
        Check(Misses(() => cells.set(4, default)), "set");
        Check(cells.raw(1)?.wide == 1ul << 40 && cells.raw(1)?.narrow == 5 && cells.raw(4) == null, "raw");
        Check(cells.take(3).wide == 4 && Misses(() => cells.take(4)), "take");
        Check(cells.find(0)?.wide == 1 && cells.find(4) == null && Misses(() => cells.find(5)), "find");
        Check(cells.first(default).wide == 1 && cells.first(new Cell { wide = 8 }).wide == 8, "first");
        ulong sum = 0, written = 0;
        Check(cells.each((at, x) =>
        {
            sum += x.value.wide;
            return at != 4;
        }) == 4 && sum == 8 + (1ul << 40), "each");
        cells.map(at => new Cell { wide = at, narrow = 9 }, (at, x) =>
        {
            written = at + x.wide;
            return 0;
        });
        Check(sells.of.read.value.narrow == 9 && written == 5, "map");
        cells.map(at => new Cell { wide = at, narrow = 9 }, null);
        Check(cells.all().AsSpan()[1].narrow == 5, "all");
        Check(store.same(Suit.hearts, default) == Suit.hearts && store.same(new Cell { wide = 1 }, new Cell { wide = 2 }).wide == 2, "same");
        Check(store.called(Suit.clubs) == "Objects.Suit", "called");
        Check(store.both(new Cell { wide = 6 }, Suit.clubs, default).wide == 6, "both");
        var pairs = store.pairs<Cell, Suit>();
        Check(store.pairs<Pair, Cell>().IsNull && pairs.swap(new Cell { wide = 7 }, Suit.hearts) == null, "pairs");
        ulong at = 0;
        pairs.each((key, value) => at = value.value == Suit.hearts ? key.wide : 0);
        Check(at == 7 && pairs.swap(default, default) == Suit.hearts, "pair");
        Both<Cell, Suit>.From(sells.last).Free();
        Cells<Cell>.From(sells.of).Free();
        store.Free();
    }

    static void Hooks()
    {
        var hooked = new Hooked();
        var detours = Detours.From(hooked);
        uint seen = 0;
        Handler detour = code =>
        {
            seen = code;
            return code == 7;
        };
        var at = (delegate* unmanaged[Cdecl]<uint, bool>)&IsNine;
        var got = detours.add(at, detour);
        Check(got.original(9) && !got.original(8) && got.on && hooked.gave && seen == 7, "add");
        Check(ReferenceEquals(got.original, got.original), "original made once");
        Check(Misses(() => detours.add(null, detour)), "missing");
        var filled = new Detour<Handler>();
        detours.fill(at, filled);
        GC.Collect();
        Check(filled.original(9) && filled.on, "fill");
        filled.on = false;
        Check(!filled.on, "a field's set in place");
        Check(Misses(() => detours.fill<Handler>(null, null!)), "fill missing");
        Check(detours.shaped<Handler>() == 1 && detours.shaped<Nothing>() == 0 && detours.shaped<Sum>() == 3, "shaped");
        detours.Free();
    }

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    static bool IsNine(uint code) => code == 9;

    /// Objects given for as long as what's given back.
    static void Lent()
    {
        var borrower = new Borrower();
        var borrows = Borrows.From(borrower);
        var first = Lend(borrows);
        GC.Collect();
        Check(first.what.IsAlive && borrower.name == "it's" && borrower.it.size() == 5, "lent");
        first.until.Dispose();
        Collect();
        Check(!first.what.IsAlive && borrower.dropped == 1, "let go once it's dropped");

        borrower.refuses = true;
        var refused = Lend(borrows);
        Collect();
        Check(refused.until.IsNull && !refused.what.IsAlive, "let go as it's refused");
        var thrown = LendFailing(borrows);
        Collect();
        Check(!thrown.IsAlive, "let go as it fails");
        borrows.Free();

        var cells = Borrow<Cell>.From(new CellBorrower());
        var starts = new Starts();
        var until = cells.use(starts);
        until.Dispose();
        ulong heard = 0;
        cells.heard(x => heard = x.wide);
        Check(starts.wide == 4 && heard == 6, "generic ones");
        cells.Free();
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static (WeakReference what, Owned until) Lend(Borrows borrows)
    {
        var it = new Sized();
        return (new WeakReference(it), borrows.use(it, "it's", null));
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static WeakReference LendFailing(Borrows borrows)
    {
        var it = new Sized();
        Check(Misses(() => borrows.tryUse(it)), "tryUse");
        return new WeakReference(it);
    }

    static void Collect()
    {
        GC.Collect();
        GC.WaitForPendingFinalizers();
        GC.Collect();
    }

    static void Texts()
    {
        Str a = "héllo", b = string.Concat("hé", "llo"), none = (string?)null, empty = "";
        Check(a.ToString() == "héllo" && a.len == 6 && a.ptr == b.ptr, "text from a string");
        Check(none.IsNull && !empty.IsNull && empty.len == 0, "no text and empty text");
    }

    /// Whether `call` throws `Gone.Missing`.
    internal static bool Misses(Action call)
    {
        try { call(); } catch (Skry.SkryException<Gone> e) { return e.Error == Gone.Missing; }
        return false;
    }

    static int Main()
    {
        Objects.Globals.CheckLayouts();

        var cube = new Cube();
        var solid = Solid.From(cube);
        Check(new string((sbyte*)solid.name()) == "box", "name");
        Check(solid.area() == 24, "solid's area");
        solid.scale(1.5f);
        Check(solid.volume(2) == 18, "volume");
        Shape shape = solid;
        Check(shape.area() == 9, "shape's area");
        Marker marker = solid;
        Check(marker.@this == solid.@this, "marker");

        // A static function, so it needs its own table
        shared = Solid.From(new Cube { side = 1 });
        var table = new Api_Table { version = &Version, shape = &ApiShape, find = &ApiFind };
        var api = new Api { table = &table };
        Check(api.version() == 3 && api.shape().area() == 1, "api");
        Check(!api.find(Skry.Native.Pin("box\0"u8)).IsNull && api.find(Skry.Native.Pin("nothing\0"u8)).IsNull, "find");

        var holder = new Holder { shape = shape };
        Check(holder.maybe.IsNull && holder.shape.area() == 9, "holder");

        var hub = new Hub();
        var bus = Bus.From(hub);
        var firstSeen = new uint[1];
        var first = First(bus, firstSeen);
        var secondSeen = 0u;
        bus.subscribe(code => { secondSeen += code; return false; });
        GC.Collect();
        GC.WaitForPendingFinalizers();
        Check(!first.IsAlive, "owned handler dropped");
        bus.subscribe(null);
        Check(secondSeen == 0, "second handler");

        var numbers = new Numbers();
        var feed = Feed.From(numbers);
        var source = feed.numbers();
        var n = 0u;
        Check(source.next(&n) && n == 2 && source.left() == 2, "generic trait");
        Check(source.each(code => code == 7) == 1 && source.left() == 1, "generic trait's fn value");
        Check(source.eachFor<Pair>(code => code == 7) == 1 && source.eachFor<Pair>(default) == 100, "generic function's fn value on a generic trait");
        source.drop();
        Check(numbers.countdown.dropped && feed.pairs().IsNull, "generic trait dropped");
        feed.Free();
        default(Source<uint>).drop();
        default(Stream).drop();
        default(Skry.Owned).drop();

        Fn_3Tagu32oTagoTag.Body mark = (_, number, maybe) => number == 7 ? maybe : default;
        var marks = new Marks { mark = Fn_3Tagu32oTagoTag.To(mark) };
        Check(marks.mark.Call(new Tag(), 7, new Tag()).HasValue && !marks.mark.Call(default, 7, null).HasValue, "a struct with nothing in it");
        marks.mark.Free();

        var stream = bus.open();
        var buffer = new byte[3];
        fixed (byte* at = buffer)
        {
            Check(stream.read(buffer) == 3 && buffer[2] == 'v', "read");
            stream.drop();
            Check(hub.streamsDropped == 1, "stream dropped");
            var events = new Events { raw = &IsSeven, data = new Skry.Blob { bytes = Skry.Slice<byte>.Of(at, 3), owner = bus.open() } };
            Check(events.raw(7) && !events.raw(8), "raw");
            Check(events.maybe.IsNull && events.data.bytes.len == 3, "events");
            events.data.owner.drop();
            Check(hub.streamsDropped == 2, "blob's owner dropped");
        }

        var pair = new Pair();
        Check(pair.kind == Kind.keyed && pair.key == 7, "defaults");
        var grid = new Grid();
        Check(grid.cells[3] == 4, "an array's defaults");
        // Counted arrays come right after the struct
        var memory = (byte*)NativeMemory.AllocZeroed(128);
        var list = (List*)memory;
        list->count = 2;
        list->items()[1].value = 9;
        // Aligned to the items, which is 4 on x86 Linux
        var items = sizeof(nint) == 4 && OperatingSystem.IsLinux() ? 4 : 8;
        Check(*(ulong*)(memory + items + sizeof(Pair) + 8) == 9, "items");
        var counted = (Objects.Table*)memory;
        Check(Unsafe.AsPointer(ref counted->pairs()[0]) == memory + 0x40, "pairs");
        NativeMemory.Free(memory);

        Typed.Run();
        Promises.Run();
        var was = SynchronizationContext.Current;
        Moves.Run().Wait();
        SynchronizationContext.SetSynchronizationContext(was);

        Defaults();

        // Generic functions with a trait
        var keeps = new Keeps();
        Generics();
        Hooks();
        Lent();
        Texts();
        var shelf = Shelf.From(keeps);
        var one = Solid.From(new Cube());
        Check(shelf.put(one, 4) && keeps.of.name.ToString() == "Objects.Solid", "put");
        Check(shelf.get<Solid>().volume(3) == 12 && shelf.get<Bus>().IsNull, "get");
        Check(shelf.find<Solid>(4).volume(3) == 12 && Misses(() => shelf.find<Bus>(4)), "find");
        one.Free();
        shelf.Free();
        Check(Objects.Jobs.SkryHash == "a7aed566a15dd5a2", "hash");

        bus.Free();
        solid.Free();
        return 0;
    }
}

namespace Objects
{
    public static partial class Entry
    {
        public static partial Api api() => default;
        public static partial float turned(float at_, byte turns) => at_ + turns;
    }
}
