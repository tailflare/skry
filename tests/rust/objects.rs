//! Implements objects.skry's traits in Rust and calls them.

use core::cell::Cell;
use core::ffi::{CStr, c_char};
use core::mem::{ManuallyDrop, align_of, offset_of, size_of};

use objects::Objects;
use objects::Objects::Shape_Impl;

struct Cube {
    side: f32,
}

impl Objects::Named_Impl for Cube {
    fn name(&mut self) -> *const c_char {
        c"box".as_ptr()
    }
}

impl Objects::Shape_Impl for Cube {
    fn area(&mut self) -> f32 {
        self.side * self.side
    }

    fn scale(&mut self, by: f32) {
        self.side *= by;
    }
}

impl Objects::Marker_Impl for Cube {}

impl Objects::Solid_Impl for Cube {
    fn volume(&mut self, depth: f32) -> f32 {
        Shape_Impl::area(self) * depth
    }

    fn area(&mut self) -> f32 {
        6.0 * Shape_Impl::area(self)
    }
}

static mut SHARED: Cube = Cube { side: 1.0 };

struct Service;

impl Objects::Api_Impl for Service {
    fn version() -> u32 {
        3
    }

    fn shape(&mut self) -> Objects::Shape {
        Objects::Solid::from(&raw mut SHARED).into()
    }

    fn find(&mut self, name: *const c_char) -> Objects::Shape {
        if unsafe { CStr::from_ptr(name) } == c"box" { Objects::Api_Impl::shape(self) } else { Objects::Shape { this: core::ptr::null_mut(), table: core::ptr::null() } }
    }
}

/// A bus that holds one handler at a time. It's also its streams.
struct Bus {
    handler: Objects::Handler,
    streams_dropped: u32,
}

impl Objects::Bus_Impl for Bus {
    fn subscribe(&mut self, handler: Objects::Handler) {
        unsafe { self.handler.drop() };
        self.handler = handler;
    }

    fn emit(&mut self, code: u32) -> u32 {
        unsafe { self.handler.call(code) as u32 }
    }

    fn open(&mut self) -> Objects::Stream {
        Objects::Stream::from(self as *mut Bus)
    }
}

impl skry::Owned_Impl for Bus {
    fn drop(&mut self) {
        self.streams_dropped += 1;
    }
}

impl Objects::Stream_Impl for Bus {
    fn read(&mut self, mut into: skry::SliceMut<u8>) -> usize {
        into.fill(b'v');
        into.len()
    }
}

/// Counts down, for an instance of a generic trait.
struct Countdown {
    at: u32,
    dropped: bool,
}

impl Objects::Source_Impl<u32> for Countdown {
    fn next(&mut self, out: *mut u32) -> bool {
        if self.at == 0 {
            return false;
        }
        self.at -= 1;
        unsafe { *out = self.at };
        true
    }

    fn left(&mut self) -> u32 {
        self.at
    }

    fn each(&mut self, visit: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, *const u32) -> bool>) -> u32 {
        let (mut seen, mut n) = (0, 0u32);
        while self.next(&mut n) {
            seen += 1;
            if !unsafe { visit.call(&n) } {
                break;
            }
        }
        seen
    }
}

impl skry::Owned_Impl for Countdown {
    fn drop(&mut self) {
        self.dropped = true;
    }
}

struct Numbers {
    countdown: Countdown,
}

impl Objects::Feed_Impl for Numbers {
    fn numbers(&mut self) -> Objects::Source<u32> {
        Objects::Source::from(&raw mut self.countdown)
    }

    fn pairs(&mut self) -> Objects::Source<Objects::Pair> {
        Objects::Source::NULL
    }
}

/// A promise that's already done, written by hand.
struct Ready {
    value: u32,
    fails: bool,
    dropped: bool,
}

impl skry::Promise_Impl<u32> for Ready {
    fn settled(&mut self) -> bool {
        true
    }

    fn take(&mut self, out: *mut u32) -> skry::Failure {
        if self.fails {
            return skry::Failure::gone;
        }
        unsafe { out.write(self.value) };
        skry::Failure(0)
    }

    fn then(&mut self, task: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void)>, _: skry::Queue) {
        unsafe {
            task.call();
            task.drop();
        }
    }

    fn cancel(&mut self) -> bool {
        self.dropped = true;
        true
    }
}

impl skry::Owned_Impl for Ready {
    fn drop(&mut self) {
        self.dropped = true;
    }
}

struct Finishing {
    dropped: bool,
}

impl skry::Done_Impl for Finishing {
    fn settled(&mut self) -> bool {
        true
    }

    fn take(&mut self) -> skry::Failure {
        skry::Failure(0)
    }

    fn then(&mut self, task: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void)>, _: skry::Queue) {
        unsafe {
            task.call();
            task.drop();
        }
    }

    fn cancel(&mut self) -> bool {
        self.dropped = true;
        true
    }
}

impl skry::Owned_Impl for Finishing {
    fn drop(&mut self) {
        self.dropped = true;
    }
}

struct Jobs {
    counting: Ready,
    finishing: Finishing,
}

impl Objects::Jobs_Impl for Jobs {
    fn count(&mut self) -> skry::Promise<u32> {
        skry::Promise::from(&raw mut self.counting)
    }

    fn finish(&mut self) -> skry::Done {
        skry::Done::from(&raw mut self.finishing)
    }

    fn pair(&mut self) -> skry::Promise<Objects::Pair> {
        skry::Promise::NULL
    }
}

/// Gives back whatever it gets, by type name.
struct Shop;

impl Objects::Store_Impl for Shop {
    fn cells(&mut self, _: skry::TypeId) -> Objects::Cells<skry::AnyValue> {
        Objects::Cells::NULL
    }

    fn same(&mut self, t: skry::TypeId, value: *const skry::AnyValue, again: *const skry::AnyValue, out: *mut skry::AnyValue) {
        let size = if t.hash == <Objects::Cell as skry::Named>::SKRY_TYPE.hash { size_of::<Objects::Cell>() } else { size_of::<Objects::Suit>() };
        let from = if again.is_null() { value } else { again };
        unsafe { core::ptr::copy_nonoverlapping(from as *const u8, out as *mut u8, size) };
    }

    fn called(&mut self, t: skry::TypeId, _: *const skry::AnyValue) -> skry::Str {
        t.name
    }

    fn pairs(&mut self, _: skry::TypeId, _: skry::TypeId) -> Objects::Both<skry::AnyValue, skry::AnyValue> {
        Objects::Both::NULL
    }

    fn both(&mut self, k: skry::TypeId, v: skry::TypeId, key: *const skry::AnyValue, _: *const skry::AnyValue, again: *const skry::AnyValue, out: *mut skry::AnyValue) {
        if v.hash == <Objects::Suit as skry::Named>::SKRY_TYPE.hash {
            self.same(k, key, again, out);
        }
    }
}

/// Holds one object of any trait.
struct Keeps {
    of: skry::TypeId,
    it: skry::Any,
}

impl Objects::Shelf_Impl for Keeps {
    fn put(&mut self, of: skry::TypeId, it: skry::Any, at: u32) -> bool {
        *self = Keeps { of, it };
        at == 4
    }

    fn get(&mut self, of: skry::TypeId) -> skry::Any {
        if of.hash == self.of.hash { self.it } else { skry::Any::NULL }
    }

    fn find(&mut self, of: skry::TypeId, at: u32) -> skry::Result<Objects::Gone, skry::Any> {
        if of.hash == self.of.hash && at == 4 { skry::Result::ok(self.it) } else { skry::Result::fail(Objects::Gone::Missing) }
    }
}

/// Counts drops, so we can see a handler get freed.
struct Guard<'a>(&'a Cell<u32>);

impl Drop for Guard<'_> {
    fn drop(&mut self) {
        self.0.set(self.0.get() + 1);
    }
}

extern "C" fn is_seven(code: u32) -> bool {
    code == 7
}

fn main() {
    unsafe {
        let mut cube = Cube { side: 2.0 };
        let solid = Objects::Solid::from(&raw mut cube);
        assert!(CStr::from_ptr(solid.name()) == c"box");
        assert!(solid.area() == 24.0);
        solid.scale(1.5);
        assert!(solid.volume(2.0) == 18.0);

        let shape: Objects::Shape = solid.into();
        assert!(shape.area() == 9.0);
        let marker: Objects::Marker = solid.into();
        assert!(marker.this == (&raw mut cube).cast());

        let mut service = Service;
        let api = Objects::Api::from(&raw mut service);
        assert!(api.version() == 3);
        assert!(api.shape().area() == 1.0);
        assert!(!api.find(c"box".as_ptr()).is_null());
        assert!(api.find(c"nothing".as_ptr()).is_null());

        let mut numbers = Numbers { countdown: Countdown { at: 3, dropped: false } };
        let feed = Objects::Feed::from(&raw mut numbers);
        let source = feed.numbers();
        let mut n = 0u32;
        assert!(source.next(&mut n) && n == 2 && source.left() == 2);
        let mut sevens = |code: *const u32| *code == 7;
        assert!(source.each(<skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, *const u32) -> bool>>::to(&raw mut sevens)) == 1 && source.left() == 1);
        source.drop();
        assert!(numbers.countdown.dropped && feed.pairs().is_null());

        let mut mark = |_: Objects::Tag, n: u32, maybe: skry::Opt<Objects::Tag>| if n == 7 { maybe } else { skry::Opt::none() };
        let marks = Objects::Marks { mark: <skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, Objects::Tag, u32, skry::Opt<Objects::Tag>) -> skry::Opt<Objects::Tag>>>::to(&raw mut mark) };
        assert!(marks.mark.call(Objects::Tag, 7, skry::Opt::some(Objects::Tag)).has);
        assert!(!marks.mark.call(Objects::Tag, 7, skry::Opt::none()).has);

        let holder = Objects::Holder { shape, maybe: Objects::Solid { this: core::ptr::null_mut(), table: core::ptr::null() } };
        assert!(holder.maybe.is_null() && holder.shape.area() == 9.0);

        let mut bus_state = Bus { handler: skry::Fn::NULL, streams_dropped: 0 };
        let bus_at = &raw mut bus_state;
        let bus = Objects::Bus::from(bus_at);
        let (first_seen, first_dropped) = (Cell::new(0), Cell::new(0));
        let mut first = ManuallyDrop::new({
            let guard = Guard(&first_dropped);
            let seen = &first_seen;
            move |code: u32| {
                let _ = &guard;
                seen.set(seen.get() + code);
                seen.get() > 10
            }
        });
        let handler = Objects::Handler::owned(&raw mut *first);
        bus.subscribe(handler);
        assert!(bus.emit(4) == 0);
        assert!(bus.emit(8) == 1);
        let (second_seen, second_dropped) = (Cell::new(0), Cell::new(0));
        let mut second = {
            let guard = Guard(&second_dropped);
            let seen = &second_seen;
            move |code: u32| {
                let _ = &guard;
                seen.set(seen.get() + code);
                false
            }
        };
        bus.subscribe(Objects::Handler::to(&raw mut second));
        assert!(first_dropped.get() == 1 && first_seen.get() == 12);
        bus.subscribe(skry::Fn::NULL);
        assert!(second_dropped.get() == 0 && second_seen.get() == 0);

        let stream = bus.open();
        let mut buffer = [0u8; 3];
        assert!(stream.read(skry::SliceMut::from(&mut buffer[..])) == 3 && buffer[2] == b'v');
        stream.drop();
        assert!((*bus_at).streams_dropped == 1);

        let events = Objects::Events { handler, raw: is_seven, maybe: skry::Fn::NULL, data: skry::Blob { bytes: skry::Slice::from(&buffer[..]), owner: stream.into() } };
        assert!((events.raw)(7) && !(events.raw)(8));
        assert!(events.maybe.is_null() && events.data.bytes.len() == 3);
        events.data.owner.drop();
        assert!((*bus_at).streams_dropped == 2);

        // Counted arrays come right after the struct
        let mut memory = [0u64; 16];
        let list = &mut *(memory.as_mut_ptr() as *mut Objects::List);
        list.count = 2;
        list.items_mut()[1].value = 9;
        // Aligned to the items, which is 4 on x86 Linux
        let align = align_of::<Objects::Pair>();
        let items = (4 + align - 1) / align * align;
        let value = (memory.as_ptr() as *const u8).add(items + size_of::<Objects::Pair>() + offset_of!(Objects::Pair, value)).cast::<u64>().read_unaligned();
        assert!(size_of::<Objects::List>() == 4 && value == 9);
        let table = &*(memory.as_ptr() as *const Objects::Table);
        assert!(size_of::<Objects::Table>() == 8 && table.pairs().as_ptr() as usize == memory.as_ptr() as usize + 0x40);
        drop(second);
    }
    // A promise's task, result and drop
    let mut jobs = Jobs { counting: Ready { value: 5, fails: false, dropped: false }, finishing: Finishing { dropped: false } };
    let api = Objects::Jobs::from(&raw mut jobs);
    unsafe {
        let mut ran = 0;
        let mut hit = || ran += 1;
        let counted = api.count();
        counted.then(skry::Fn::<unsafe extern "C" fn(*mut core::ffi::c_void)>::to(&raw mut hit), skry::Queue::NULL);
        let mut got = 0u32;
        assert!(counted.settled() && counted.take(&mut got) == skry::Failure(0) && got == 5 && ran == 1);
        counted.drop();
        let finished = api.finish();
        assert!(finished.take() == skry::Failure(0) && finished.cancel());
    }
    assert!(jobs.counting.dropped && jobs.finishing.dropped);
    // Read through the table's pointer, as rustc thinks `jobs` isn't read after this
    std::hint::black_box(&mut jobs).counting.fails = true;
    let mut got = 0u32;
    assert!(unsafe { api.count().take(&mut got) } == skry::Failure::gone);
    unsafe {
        // Generic functions with a trait
        let mut shop = Shop;
        let store = Objects::Store::from(&raw mut shop);
        let (cell, other) = (Objects::Cell { wide: 9, narrow: 4 }, Objects::Cell { wide: 10, narrow: 5 });
        let mut back = Objects::Cell { wide: 0, narrow: 0 };
        store.same(&cell, core::ptr::null(), &mut back);
        assert!(back.wide == 9 && back.narrow == 4);
        store.same(&cell, &other, &mut back);
        assert!(back.wide == 10 && store.cells::<Objects::Cell>().is_null());
        let called = store.called(&Objects::Suit::hearts);
        assert!(called.len() == 12);
        store.both(&cell, &Objects::Suit::hearts, core::ptr::null(), &mut back);
        assert!(back.wide == 9 && store.pairs::<Objects::Cell, Objects::Suit>().is_null());

        let mut keeps = Keeps { of: skry::TypeId { name: skry::Str::NULL, hash: 0 }, it: skry::Any::NULL };
        let shelf = Objects::Shelf::from(&raw mut keeps);
        let mut one = Cube { side: 2.0 };
        assert!(shelf.put(Objects::Solid::from(&raw mut one), 4));
        assert!(&*std::hint::black_box(&mut keeps).of.name == "Objects.Solid");
        assert!(shelf.get::<Objects::Solid>().volume(3.0) == 12.0 && shelf.get::<Objects::Bus>().is_null());
        assert!(shelf.find::<Objects::Solid>(4).get().unwrap().volume(3.0) == 12.0 && shelf.find::<Objects::Bus>(4).get().err() == Some(Objects::Gone::Missing));
    }
    assert!(Objects::Jobs::SKRY_HASH == "a7aed566a15dd5a2");
    println!("ok");
}
