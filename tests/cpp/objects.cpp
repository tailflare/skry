// Implements objects.skry's traits in C++ and calls them.

#include <cstring>

#include "check.hpp"
#include "objects.hpp"

using Handler = Skry::Fn<bool (*)(void *, uint32_t)>;

struct Box {
    float side;
    const char *name() { return "box"; }
    float area() { return side * side; }
    void scale(float by) { side *= by; }
    float volume(float depth) { return area() * depth; }
};

static Box shared_box = { 1 };

struct Api : Objects::Api::Interface {
    static uint32_t version() { return 3; }
    Objects::Shape shape() override { return Objects::Solid::from(&shared_box); }
    Objects::Shape find(const char *name) override { return std::strcmp(name, "box") ? Objects::Shape{} : shape(); }
};

static Api exported_api;
OBJECTS_API(exported_api);
OBJECTS_TURNED([](float at, uint8_t turns) { return at + turns; })

static int streams_dropped;

struct Stream {
    size_t read(std::span<uint8_t> into) {
        for (uint8_t &b : into) b = 'v';
        return into.size();
    }
    void drop() { streams_dropped++; }
};

static Stream shared_stream;

/// Leaves out all it can.
struct Leaves {
    uint32_t needed() { return 1; }
};

/// The same, deriving.
struct Derives : Objects::Quiet::Interface {
    uint32_t needed() override { return 1; }
};

/// Has some of what it could leave out.
struct Has {
    uint32_t needed() { return 1; }
    uint32_t count() { return 70; }
    std::expected<uint32_t, Objects::Gone> tried(uint32_t) { return std::unexpected(Objects::Gone::Missing); }
    static uint32_t level() { return 20; }
};

struct Starts : Objects::Quieter<Objects::Cell>::Interface {
    uint64_t wide = 0;
    std::expected<void, Objects::Gone> start(const Objects::Cell &value) override {
        wide = value.wide;
        return {};
    }
};

static bool gives_defaults(Objects::Quiet q) {
    q.nothing(1);
    return q.needed() == 1 && q.checked(1) && q.count() == 7 && q.share() == -0.5f && q.ready() && q.suit() == Objects::Suit::hearts && q.tried(1) == 4u && !q.maybe()
        && q.some() == 3u && !q.made() && !q.stream() && !q.at() && q.taken<Objects::Cell>(1);
}

// A bus that holds one handler at a time
struct Bus {
    Handler handler{};
    void subscribe(Handler h) {
        handler.drop();
        handler = h;
    }
    uint32_t emit(uint32_t code) { return handler(code) ? 1 : 0; }
    Skry::Own<Objects::Stream> open() { return Skry::own(Objects::Stream::from(&shared_stream)); }
};

struct Lender {
    Objects::Stream stream() { return Objects::Stream::from(&shared_stream); }
};

bool points_at_seven(const uint32_t *code) { return *code == 7; }

// Gives back whatever it gets, by type name
struct Shop {
    Objects::Cells<Skry::AnyValue> cells(Skry::TypeId) { return {}; }
    void same(Skry::TypeId t, const Skry::AnyValue *value, const Skry::AnyValue *again, Skry::AnyValue *out) {
        size_t size = t.hash == Skry::Named<Objects::Cell>::id.hash ? sizeof(Objects::Cell) : sizeof(Objects::Suit);
        std::memcpy(out, again ? again : value, size);
    }
    Skry::String called(Skry::TypeId t, const Skry::AnyValue *) { return t.name; }
    Objects::Both<Skry::AnyValue, Skry::AnyValue> pairs(Skry::TypeId, Skry::TypeId) { return {}; }
    void both(Skry::TypeId k, Skry::TypeId v, const Skry::AnyValue *key, const Skry::AnyValue *, const Skry::AnyValue *again, Skry::AnyValue *out) {
        if (v.hash == Skry::Named<Objects::Suit>::id.hash) same(k, key, again, out);
    }
};

// Sees every function as `void()`, and calls it as its shape says
struct Hooked {
    using Got = Skry::Result<Objects::Gone, Objects::Detour<void()>>;
    uint64_t gave = 0;
    Got add(const Skry::FnShape *f, void (*at)(), Skry::Fn<void (*)(void *)> detour) {
        const Skry::ValueShape *p = f->params.ptr;
        if (f->convention != Skry::Convention::c || f->params.len != 3 || p[0].kind != Skry::ValueKind::int_ || p[0].size != 4 || p[1].kind != Skry::ValueKind::float_ || p[2].kind != Skry::ValueKind::aggregate || p[2].size != sizeof(Objects::Pair) || f->result.size != 8) return Got::fail(Objects::Gone::Missing);
        auto call = reinterpret_cast<uint64_t (*)(void *, uint32_t, double, Objects::Pair)>(reinterpret_cast<void (*)()>(detour.table->call));
        Objects::Pair pair{};
        pair.value = 3;
        gave = call(detour.self, 2, 0.5, pair);
        if (!at) return Got::fail(Objects::Gone::Missing);
        return Got::of({ at, true });
    }
    Objects::Gone fill(const Skry::FnShape *, void (*at)(), Objects::Detour<void()> *into) {
        if (!at) return Objects::Gone::Missing;
        *into = { at, true };
        return {};
    }
    uint32_t shaped(const Skry::FnShape *f) { return static_cast<uint32_t>(f->params.len); }
};

static uint64_t sum(uint32_t a, double b, Objects::Pair pair) { return a + static_cast<uint64_t>(b * 10) + pair.value; }

struct Adds {
    uint64_t base;
    uint64_t operator()(uint32_t a, double b, Objects::Pair pair) { return base + sum(a, b, pair); }
};

// Counts down, for an instance of a generic trait
struct Countdown {
    uint32_t at = 3;
    bool dropped = false;
    bool next(uint32_t *out) {
        if (at == 0) return false;
        *out = --at;
        return true;
    }
    uint32_t left() { return at; }
    uint32_t each(Skry::Fn<bool (*)(void *, const uint32_t *)> visit) {
        uint32_t seen = 0, n = 0;
        while (next(&n)) {
            seen++;
            if (!visit(&n)) break;
        }
        return seen;
    }
    uint32_t eachFor(Skry::TypeId, Skry::Fn<bool (*)(void *, const uint32_t *)> visit) { return visit ? each(visit) : 100; }
    void drop() { dropped = true; }
};

// Holds one object of any trait
struct Shelf {
    Skry::TypeId of{};
    Skry::Any it{};
    bool put(Skry::TypeId t, Skry::Any x, uint32_t at) {
        of = t;
        it = x;
        return at == 4;
    }
    Skry::Any get(Skry::TypeId t) { return t.hash == of.hash ? it : Skry::Any{}; }
    Skry::Result<Objects::Gone, Skry::Any> find(Skry::TypeId t, uint32_t at) {
        if (t.hash != of.hash || at != 4) return { {}, Objects::Gone::Missing };
        return { it, {} };
    }
};

struct Feed {
    Countdown countdown;
    Objects::Source<uint32_t> numbers() { return Objects::Source<uint32_t>::from(&countdown); }
    Objects::Source<Objects::Pair> pairs() { return {}; }
};

// A handler that counts codes
struct Counting {
    uint32_t seen = 0;
    int dropped = 0;
    bool operator()(uint32_t code) { return (seen += code) > 10; }
};

static void drop_counting(Counting *c) { c->dropped++; }
static bool is_seven(uint32_t code) { return code == 7; }

// A table by hand, with its own `area`
static const char *box_name(void *) { return "box"; }
static float box_area(void *self) { return static_cast<Box *>(self)->area(); }
static void box_scale(void *self, float by) { static_cast<Box *>(self)->scale(by); }
static float box_volume(void *self, float depth) { return static_cast<Box *>(self)->volume(depth); }
static float box_solid_area(void *self) { return 6 * box_area(self); }
static const Objects::Solid::Table box_table = { { box_name }, { box_area, box_scale }, box_volume, box_solid_area };

// A promise that's already done, written by hand
template <class T> struct Ready {
    T value;
    bool fails = false;
    bool dropped = false;
    bool settled() { return true; }
    Skry::Failure take(T *out) {
        if (fails) return Skry::Failure::gone;
        *out = value;
        return Skry::Failure{};
    }
    void then(Skry::Fn<void (*)(void *)> task, Skry::Queue) {
        task();
        task.drop();
    }
    bool cancel() { return dropped = true; }
    void drop() { dropped = true; }
};

struct Finishing {
    bool dropped = false;
    bool settled() { return true; }
    Skry::Failure take() { return Skry::Failure{}; }
    void then(Skry::Fn<void (*)(void *)> task, Skry::Queue) {
        task();
        task.drop();
    }
    bool cancel() { return dropped = true; }
    void drop() { dropped = true; }
};

struct Jobs {
    Ready<uint32_t> counting{5};
    Finishing finishing;
    Skry::Promise<uint32_t> count() { return Skry::Promise<uint32_t>::from(&counting); }
    Skry::Done finish() { return Skry::Done::from(&finishing); }
    Skry::Promise<Objects::Pair> pair() { return {}; }
};

struct Grower {
    uint32_t n = 1;
    uint32_t size() { return n; }
    std::expected<Objects::Grower, Objects::Gone> grown(uint32_t by) {
        if (by == 0) return std::unexpected(Objects::Gone::Missing);
        n += by;
        return Objects::Grower::from(this);
    }
};

// The plain names are the async versions
struct Parkers {
    Finishing finishing;
    Ready<Skry::Result<Objects::Gone, uint32_t>> stepping{Skry::abi<Skry::Result<Objects::Gone, uint32_t>>(std::expected<uint32_t, Objects::Gone>(4))};
    Ready<Objects::Gone> reaching{Objects::Gone::Missing};
    void hopSync() {}
    Skry::Done hop() { return Skry::Done::from(&finishing); }
    std::expected<uint32_t, Objects::Gone> stepSync(uint32_t by) { return by + 1; }
    Skry::Promise<Skry::Result<Objects::Gone, uint32_t>> step(uint32_t) { return Skry::Promise<Skry::Result<Objects::Gone, uint32_t>>::from(&stepping); }
    Objects::Gone reachSync(Skry::TypeId) { return Objects::Gone::Missing; }
    Skry::Promise<Objects::Gone> reach(Skry::TypeId) { return Skry::Promise<Objects::Gone>::from(&reaching); }
    Objects::Gone restSync(Skry::TypeId) { return Objects::Gone{}; }
    Skry::Promise<Objects::Gone> rest(Skry::TypeId) { return Skry::Promise<Objects::Gone>::from(&reaching); }
};

struct Ran {
    int n = 0;
    void operator()() { n++; }
};

struct Maker {
    uint32_t total;
    uint32_t add(uint32_t by) { return total += by; }
    Objects::Made make(Objects::State state) { return state.made; }
};

struct Made {
    uint32_t start(Objects::Root root) { return root.add(2); }
    uint32_t again(Objects::State state) { return state.root.add(state.seed); }
    Objects::Root other(Objects::Part) { return {}; }
};

int main() {
    Box box = { 2 };
    Objects::Solid solid = Objects::Solid::from(&box);
    CHECK(std::strcmp(solid.name(), "box") == 0);
    CHECK(solid.area() == 4);
    solid.scale(1.5f);
    CHECK(solid.volume(2) == 18);
    Objects::Shape shape = solid;
    CHECK(shape.area() == 9);
    Objects::Marker marker = solid;
    CHECK(marker.self == &box);

    Objects::Solid by_hand = { &box, &box_table };
    CHECK(by_hand.area() == 54 && Objects::Shape(by_hand).area() == 9);

    Api api_state;
    Objects::Api api = Objects::Api::from(&api_state);
    CHECK(api.version() == 3);
    CHECK(api.shape().area() == 1);
    CHECK(api.find("box") && !api.find("nothing"));
    CHECK(Objects_turned(2, 3) == 5);
    CHECK(objects_api().self == &exported_api && objects_api().shape().area() == 1);

    Objects::Holder holder = { shape, {} };
    CHECK(!holder.maybe && holder.shape.area() == 9);

    Bus bus_state;
    Objects::Bus bus = Objects::Bus::from(&bus_state);
    Counting first;
    bus.subscribe(Handler::owned<drop_counting>(&first));
    CHECK(bus.emit(4) == 0);
    CHECK(bus.emit(8) == 1);
    Counting second;
    bus.subscribe(Handler::to(&second));
    CHECK(first.dropped == 1 && first.seen == 12);
    bus.subscribe(is_seven);
    CHECK(second.dropped == 0 && bus.emit(7) == 1);
    // A lambda that captures is copied, and dropped when the next comes
    uint32_t wanted = 5;
    bus.subscribe([wanted](uint32_t code) { return code == wanted; });
    CHECK(bus.emit(5) == 1 && bus.emit(7) == 0);
    bus.subscribe([](uint32_t code) { return code == 6; });
    CHECK(bus.emit(6) == 1);
    bus.subscribe({});

    auto stream = bus.open();
    uint8_t buffer[3];
    CHECK(stream->read(buffer) == 3 && buffer[2] == 'v');
    Objects::Stream copy = *stream;
    stream.reset();
    CHECK(streams_dropped == 1 && !stream);
    // One handed on as its base
    Skry::Own<Skry::Owned> base = bus.open();
    base.reset();
    CHECK(streams_dropped == 2);
    // Dropping nothing does nothing
    Objects::Stream{}.drop();
    Skry::Owned{}.drop();
    // A lent one isn't dropped
    Lender lender_state;
    auto lent = Objects::Lender::from(&lender_state).stream();
    static_assert(std::is_same_v<decltype(lent), Objects::Stream>);
    CHECK(lent.read(buffer) == 3 && streams_dropped == 2);

    Feed feed_state;
    Objects::Feed feed = Objects::Feed::from(&feed_state);
    auto source = feed.numbers();
    uint32_t n = 0;
    CHECK(source->next(&n) && n == 2 && source->left() == 2);
    CHECK(source->each(points_at_seven) == 1 && source->left() == 1);
    source.reset();
    CHECK(feed_state.countdown.dropped && !feed.pairs());

    Objects::Events events = { Handler(is_seven), is_seven, {}, { { buffer, 3 }, copy } };
    CHECK(events.handler(7) && events.raw(7) && !(*events.raw)(8));
    CHECK(!events.maybe && events.data.bytes.len == 3);
    events.data.owner.drop();
    CHECK(streams_dropped == 3);

    {
        // Traits that use each other
        Maker maker{1};
        Made made;
        auto root = Objects::Root::from(&maker);
        Objects::State state = {root, Objects::Made::from(&made), 4};
        auto got = root.make(state);
        CHECK(got.start(root) == 3 && got.again(state) == 7 && !got.other(got));
    }

    // Uses the defaults
    Objects::Pair pair{};
    CHECK(pair.kind == Objects::Kind::keyed && pair.key == 7 && pair.value == 0);
    Objects::Grid grid{};
    CHECK(grid.cells[0] == 1 && grid.cells[3] == 4);

    // Counted arrays come right after the struct
    alignas(8) uint8_t memory[128] = {};
    auto *list = reinterpret_cast<Objects::List *>(memory);
    list->count = 2;
    list->items()[1].value = 9;
    // Aligned to the items, which is 4 on x86 Linux
    size_t items = (4 + alignof(Objects::Pair) - 1) / alignof(Objects::Pair) * alignof(Objects::Pair);
    uint64_t value;
    std::memcpy(&value, memory + items + sizeof(Objects::Pair) + offsetof(Objects::Pair, value), sizeof value);
    CHECK(sizeof(Objects::List) == 4 && value == 9);
    auto *table = reinterpret_cast<Objects::Table *>(memory);
    CHECK(sizeof(Objects::Table) == 8 && reinterpret_cast<uint8_t *>(table->pairs()) == memory + 0x40);
    {
        // Generic functions with a trait
        Shelf keeps;
        auto shelf = Objects::Shelf::from(&keeps);
        Box box = { 2 };
        CHECK(shelf.put(Objects::Solid::from(&box), 4) && keeps.of.name.view() == "Objects.Solid");
        CHECK(shelf.get<Objects::Solid>().volume(3) == 12 && !shelf.get<Objects::Bus>());
        CHECK(shelf.find<Objects::Solid>(4)->volume(3) == 12 && shelf.find<Objects::Bus>(4).error() == Objects::Gone::Missing);
    }
    {
        // Generic functions with any type
        Shop shop;
        auto store = Objects::Store::from(&shop);
        Objects::Cell cell{ 9, 4 }, other{ 10, 5 }, back{};
        store.same(&cell, static_cast<const Objects::Cell *>(nullptr), &back);
        CHECK(back.wide == 9 && back.narrow == 4);
        store.same(&cell, &other, &back);
        CHECK(back.wide == 10 && !store.cells<Objects::Cell>());
        auto suit = Objects::Suit::hearts;
        CHECK(store.called(&suit) == "Objects.Suit");
        store.both(&cell, &suit, static_cast<const Objects::Cell *>(nullptr), &back);
        CHECK((back.wide == 9 && !store.pairs<Objects::Cell, Objects::Suit>()));
    }
    {
        // Generic functions over function types
        Hooked hooked;
        auto detours = Objects::Detours::from(&hooked);
        Adds adds{ 100 };
        auto got = detours.add(&sum, Skry::FnOf<Objects::Sum>::to(&adds));
        CHECK(got && got->original == &sum && got->on && hooked.gave == 110);
        CHECK(detours.add(&sum, sum) && hooked.gave == 10);
        CHECK(detours.add(static_cast<Objects::Sum *>(nullptr), sum).error() == Objects::Gone::Missing);
        Objects::Detour<Objects::Sum> filled{};
        CHECK(detours.fill(&sum, &filled) && filled.original == &sum && filled.on);
        CHECK(detours.fill(static_cast<Objects::Sum *>(nullptr), &filled).error() == Objects::Gone::Missing);
        CHECK(detours.shaped<Objects::Sum>() == 3 && detours.shaped<void()>() == 0);
    }
    CHECK(std::strcmp(Objects::Jobs::skry_hash, "a7aed566a15dd5a2") == 0);

    {
        // What's left out gives its default
        Leaves leaves;
        Derives derives;
        CHECK(gives_defaults(Objects::Quiet::from(&leaves)) && gives_defaults(Objects::Quiet::from(&derives)));
        Has has;
        auto some = Objects::Quiet::from(&has);
        CHECK(some.count() == 70 && Objects::Level::from(&has).level() == 20 && Objects::Level::from(&leaves).level() == 2 && some.ready() && some.tried(1).error() == Objects::Gone::Missing);
        Starts starts;
        auto quieter = Objects::Quieter<Objects::Cell>::from(&starts);
        CHECK(quieter.start({ 5 }) && quieter.changed({ 6 }) && starts.wide == 5 && quieter.left() == 5u);
        quieter.stop();
    }

    {
        // A promise's task, result and drop
        Jobs jobs;
        auto api = Objects::Jobs::from(&jobs);
        Ran ran;
        auto counted = api.count();
        counted.then(Skry::Fn<void (*)(void *)>::to(&ran), {});
        uint32_t got = 0;
        CHECK(counted.settled() && counted.take(&got) && got == 5 && ran.n == 1);
        counted.drop();
        auto finished = api.finish();
        CHECK(finished.take() && finished.cancel());
        CHECK(jobs.counting.dropped && jobs.finishing.dropped);
        Grower grower;
        auto growing = Objects::Grower::from(&grower);
        CHECK(growing.grown(2)->size() == 3 && !growing.grown(0));
        Parkers parkers;
        auto parking = Objects::Parkers::from(&parkers);
        parking.hopSync();
        CHECK(parking.stepSync(4) == 5u && parking.hop().take() && !parking.reachSync<Objects::Cell>() && parking.restSync<Objects::Cell>());
        auto stepped = Skry::abi<Skry::Result<Objects::Gone, uint32_t>>(std::expected<uint32_t, Objects::Gone>(0));
        CHECK(parking.step(1).take(&stepped) && Skry::idiom(stepped) == 4u);
        // Any struct
        Objects::TwoBone bends{ .bend = 2 };
        Objects::Chain chain{};
        CHECK(!chain.solver.as<Objects::TwoBone>() && chain.bones == 3);
        chain.solver = Skry::AnyStruct::from(bends);
        CHECK(chain.solver.as<Objects::TwoBone>()->bend == 2 && !chain.solver.as<Objects::Ccd>());
        // Failing
        jobs.counting.fails = true;
        CHECK(api.count().take(&got).error() == Skry::Failure::gone);
    }

    return done();
}
