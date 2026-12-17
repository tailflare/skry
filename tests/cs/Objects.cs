// Implements objects.skry's traits in C# and calls them.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Objects;
using Skry;

sealed unsafe class Cube : Solid_Impl
{
    public float side = 2;

    public byte* name() => Skry.Native.Pin("box\0"u8);

    float Shape_Impl.area() => side * side;

    public void scale(float by) => side *= by;

    public float volume(float depth) => side * side * depth;

    public float area() => 6 * side * side;
}

/// A bus that holds one handler at a time. It's also its streams.
sealed class Hub : Bus_Impl, Stream_Impl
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

    public void drop() => streamsDropped++;

    public nuint read(Skry.Slice<byte> into)
    {
        into.AsSpan().Fill((byte)'v');
        return into.len;
    }
}

/// Counts down, for an instance of a generic trait.
sealed unsafe class Countdown : Source_Impl<uint>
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

    public void drop() => dropped = true;
}

/// Holds one object of any trait.
sealed class Keeps : Shelf_Impl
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
sealed unsafe class Four<T> : Cells_Impl<T> where T : unmanaged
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
        read = read_.Call(2);
        if (!write.IsNull && write.Call(2, all_[2]) != 0) read = default;
    }

    public Slice<T> all() => Slice<T>.Of(all_, 4);
}

/// Remembers the last value, whatever the key.
sealed unsafe class Last<K, V> : Both_Impl<K, V> where K : unmanaged where V : unmanaged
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

/// Only gets the type.
sealed unsafe class Sells : Store_Impl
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

sealed class Numbers : Feed_Impl
{
    public Countdown countdown = new();

    public Source<uint> numbers() => Source<uint>.From(countdown);

    public Source<Pair> pairs() => default;
}

/// A promise that's already done, written by hand.
unsafe sealed class Counting : Skry.Promise_Impl<uint>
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

    public void drop() => dropped = true;
}

sealed class Finishing : Skry.Done_Impl
{
    public bool dropped;

    public bool settled() => true;

    public Skry.Failure take() => 0;

    public void then(Skry.Fn_0void task, Skry.Queue where)
    {
        task.Call();
        task.Drop();
    }

    public bool cancel() => dropped = true;

    public void drop() => dropped = true;
}

static unsafe class Promises
{
    public static void Run()
    {
        // A promise's task, result and drop
        var counting = new Counting();
        var count = Skry.Promise<uint>.From(counting);
        var ran = 0;
        var task = Skry.Fn_0void.To(() => ran++);
        count.then(task, default);
        uint got = 0;
        Test.Check(count.settled() && count.take(&got) == 0 && got == 5 && ran == 1, "take");
        count.drop();
        Test.Check(counting.dropped, "dropped");
        task.Free();
        count.Free();
        var finishing = new Finishing();
        var finished = Skry.Done.From(finishing);
        Test.Check(finished.take() == 0 && finished.cancel() && finishing.dropped, "cancel");
        finished.Free();
        // Failing
        var failing = new Counting { fails = true };
        var failed = Skry.Promise<uint>.From(failing);
        Test.Check(failed.take(&got) == Skry.Failure.gone, "failure");
        failed.Free();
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
        bus.subscribe(Fn_1u32bool.Owned(body));
        Check(bus.emit(4) == 0 && bus.emit(8) == 1 && seen[0] == 12, "owned handler");
        return new WeakReference(body);
    }

    static void Generics()
    {
        var sells = new Sells();
        for (uint i = 0; i < 4; i++) sells.of.set(i, new Cell { wide = i + 1, narrow = 3 });
        var store = Store.From(sells);
        var cells = store.cells<Cell>();
        Check(sells.asked.name.ToString() == "Objects.Cell" && store.cells<Pair>().IsNull, "cells");
        Check(cells.set(1, new Cell { wide = 1ul << 40, narrow = 5 }) == 0 && cells.set(4, default) == Gone.Missing, "set");
        Check(cells.raw(1).value.wide == 1ul << 40 && cells.raw(1).value.narrow == 5 && !cells.raw(4).has, "raw");
        Check(cells.take(3).Get().wide == 4 && cells.take(4).error == Gone.Missing, "take");
        Check(cells.find(0).Get().value.wide == 1 && !cells.find(4).Get().has && cells.find(5).error == Gone.Missing, "find");
        Check(cells.first(default).wide == 1 && cells.first(new Cell { wide = 8 }).wide == 8, "first");
        ulong sum = 0, written = 0;
        var visit = Cells_fn2u32opc_Tbool<Cell>.To((at, x) =>
        {
            sum += x.value.wide;
            return at != 4;
        });
        Check(cells.each(visit) == 4 && sum == 8 + (1ul << 40), "each");
        visit.Free();
        var read = Cells_fn2u32p_Tbool<Cell>.To(at => new Cell { wide = at, narrow = 9 });
        var write = Cells_fn2u32pc_TrGone_void<Cell>.Owned((at, x) =>
        {
            written = at + x.wide;
            return 0;
        });
        cells.map(read, write);
        Check(sells.of.read.value.narrow == 9 && written == 5, "map");
        write.Drop();
        cells.map(read, default);
        read.Free();
        Check(cells.all().AsSpan()[1].narrow == 5, "all");
        Check(store.same(Suit.hearts, default) == Suit.hearts && store.same(new Cell { wide = 1 }, new Cell { wide = 2 }).wide == 2, "same");
        Check(store.called(Suit.clubs).ToString() == "Objects.Suit", "called");
        Check(store.both(new Cell { wide = 6 }, Suit.clubs, default).wide == 6, "both");
        var pairs = store.pairs<Cell, Suit>();
        Check(store.pairs<Pair, Cell>().IsNull && !pairs.swap(new Cell { wide = 7 }, Suit.hearts).has, "pairs");
        ulong at = 0;
        var pair = Both_fn2pc_Ofopc_Vvoid<Cell, Suit>.To((key, value) => at = value.value == Suit.hearts ? key.wide : 0);
        pairs.each(pair);
        pair.Free();
        Check(at == 7 && pairs.swap(default, default).value == Suit.hearts, "pair");
        Both<Cell, Suit>.From(sells.last).Free();
        Cells<Cell>.From(sells.of).Free();
        store.Free();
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
        Fn_1u32bool.Body body = code => { secondSeen += code; return false; };
        var second = Fn_1u32bool.To(body);
        bus.subscribe(second);
        GC.Collect();
        GC.WaitForPendingFinalizers();
        Check(!first.IsAlive, "owned handler dropped");
        bus.subscribe(default);
        Check(secondSeen == 0, "borrowed handler");
        second.Free();

        var numbers = new Numbers();
        var feed = Feed.From(numbers);
        var source = feed.numbers();
        var n = 0u;
        Check(source.next(&n) && n == 2 && source.left() == 2, "generic trait");
        Source_fn1pc_Tbool<uint>.Body sevens = code => code == 7;
        var visit = Source_fn1pc_Tbool<uint>.To(sevens);
        Check(source.each(visit) == 1 && source.left() == 1, "generic trait's fn value");
        visit.Free();
        source.drop();
        Check(numbers.countdown.dropped && feed.pairs().IsNull, "generic trait dropped");
        feed.Free();

        Fn_3Tagu32oTagoTag.Body mark = (_, number, maybe) => number == 7 ? maybe : default;
        var marks = new Marks { mark = Fn_3Tagu32oTagoTag.To(mark) };
        Check(marks.mark.Call(new Tag(), 7, new Tag()).has && !marks.mark.Call(default, 7, default).has, "a struct with nothing in it");
        marks.mark.Free();

        var stream = bus.open();
        var buffer = new byte[3];
        fixed (byte* at = buffer)
        {
            Check(stream.read(Skry.Slice<byte>.Of(at, 3)) == 3 && buffer[2] == 'v', "read");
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

        Promises.Run();

        // Generic functions with a trait
        var keeps = new Keeps();
        Generics();
        var shelf = Shelf.From(keeps);
        var one = Solid.From(new Cube());
        Check(shelf.put(one, 4) && keeps.of.name.ToString() == "Objects.Solid", "put");
        Check(shelf.get<Solid>().volume(3) == 12 && shelf.get<Bus>().IsNull, "get");
        Check(shelf.find<Solid>(4).value.volume(3) == 12 && shelf.find<Bus>(4).error == Gone.Missing, "find");
        one.Free();
        shelf.Free();
        Check(Objects.Jobs.SkryHash == "a7aed566a15dd5a2", "hash");

        bus.Free();
        solid.Free();
        return 0;
    }
}
