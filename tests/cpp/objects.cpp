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

struct Api {
    static uint32_t version() { return 3; }
    Objects::Shape shape() { return Objects::Solid::from(&shared_box); }
    Objects::Shape find(const char *name) { return std::strcmp(name, "box") ? Objects::Shape{} : shape(); }
};

static int streams_dropped;

struct Stream {
    size_t read(Skry::Slice<uint8_t> into) {
        for (uint8_t &b : into) b = 'v';
        return into.len;
    }
    void drop() { streams_dropped++; }
};

static Stream shared_stream;

// A bus that holds one handler at a time
struct Bus {
    Handler handler{};
    void subscribe(Handler h) {
        handler.drop();
        handler = h;
    }
    uint32_t emit(uint32_t code) { return handler(code) ? 1 : 0; }
    Objects::Stream open() { return Objects::Stream::from(&shared_stream); }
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
    bus.subscribe(Handler::of<is_seven>());
    CHECK(second.dropped == 0 && bus.emit(7) == 1);
    bus.subscribe({});

    Objects::Stream stream = bus.open();
    uint8_t buffer[3];
    CHECK(stream.read(Skry::Slice<uint8_t>::from(buffer)) == 3 && buffer[2] == 'v');
    stream.drop();
    CHECK(streams_dropped == 1);

    Feed feed_state;
    Objects::Feed feed = Objects::Feed::from(&feed_state);
    Objects::Source<uint32_t> source = feed.numbers();
    uint32_t n = 0;
    CHECK(source.next(&n) && n == 2 && source.left() == 2);
    CHECK(source.each(Skry::Fn<bool (*)(void *, const uint32_t *)>::of<points_at_seven>()) == 1 && source.left() == 1);
    source.drop();
    CHECK(feed_state.countdown.dropped && !feed.pairs());

    Objects::Events events = { Handler::of<is_seven>(), is_seven, {}, { { buffer, 3 }, stream } };
    CHECK(events.handler(7) && events.raw(7) && !(*events.raw)(8));
    CHECK(!events.maybe && events.data.bytes.len == 3);
    events.data.owner.drop();
    CHECK(streams_dropped == 2);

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
        CHECK(shelf.find<Objects::Solid>(4).value.volume(3) == 12 && shelf.find<Objects::Bus>(4).error == Objects::Gone::Missing);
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
        CHECK(store.called(&suit).view() == "Objects.Suit");
        store.both(&cell, &suit, static_cast<const Objects::Cell *>(nullptr), &back);
        CHECK((back.wide == 9 && !store.pairs<Objects::Cell, Objects::Suit>()));
    }
    CHECK(std::strcmp(Objects::Jobs::skry_hash, "a7aed566a15dd5a2") == 0);

    {
        // A promise's task, result and drop
        Jobs jobs;
        auto api = Objects::Jobs::from(&jobs);
        Ran ran;
        auto counted = api.count();
        counted.then(Skry::Fn<void (*)(void *)>::to(&ran), {});
        uint32_t got = 0;
        CHECK(counted.settled() && counted.take(&got) == Skry::Failure{} && got == 5 && ran.n == 1);
        counted.drop();
        auto finished = api.finish();
        CHECK(finished.take() == Skry::Failure{} && finished.cancel());
        CHECK(jobs.counting.dropped && jobs.finishing.dropped);
        // Failing
        jobs.counting.fails = true;
        CHECK(api.count().take(&got) == Skry::Failure::gone);
    }

    return done();
}
