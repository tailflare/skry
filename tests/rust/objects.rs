//! Implements objects.skry's traits in Rust and calls them.

use core::ffi::{CStr, c_char};
use core::future::{Future, IntoFuture};
use core::mem::{align_of, offset_of, size_of};
use core::task::{Context, Poll, Waker};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use objects::Objects;
use objects::Objects::{ApiInterface, ShapeInterface};

struct Cube {
    side: Mutex<f32>,
}

impl Cube {
    const fn new(side: f32) -> Cube {
        Cube { side: Mutex::new(side) }
    }
}

impl Objects::NamedInterface for Cube {
    fn name(&self) -> *const c_char {
        c"box".as_ptr()
    }
}

impl Objects::ShapeInterface for Cube {
    fn area(&self) -> f32 {
        let side = *self.side.lock().unwrap();
        side * side
    }

    fn scale(&self, by: f32) {
        *self.side.lock().unwrap() *= by;
    }
}

impl Objects::MarkerInterface for Cube {}

impl Objects::SolidInterface for Cube {
    fn volume(&self, depth: f32) -> f32 {
        ShapeInterface::area(self) * depth
    }

    fn area(&self) -> f32 {
        6.0 * ShapeInterface::area(self)
    }
}

static SHARED: Cube = Cube::new(1.0);

struct Service;

impl Objects::ApiInterface for Service {
    fn version() -> u32 {
        3
    }

    fn shape(&self) -> Objects::Shape {
        Objects::Solid::from(&SHARED).into()
    }

    fn find(&self, name: *const c_char) -> Objects::Shape {
        if unsafe { CStr::from_ptr(name) } == c"box" { ApiInterface::shape(self) } else { Objects::Shape::NULL }
    }
}

static SERVICE: Service = Service;

objects::api!(SERVICE);
objects::turned!((|at: f32, turns: u8| at + turns as f32));

/// A handler a bus holds.
struct Held(Objects::Handler);

// Handlers can be called from any thread
unsafe impl Send for Held {}

/// A bus that holds one handler at a time. It's also its streams.
struct Bus {
    handler: Mutex<Held>,
    streams_dropped: AtomicU32,
}

impl Objects::BusInterface for Bus {
    fn subscribe(&self, handler: Objects::Handler) {
        let mut held = self.handler.lock().unwrap();
        unsafe { held.0.drop() };
        held.0 = handler;
    }

    fn emit(&self, code: u32) -> u32 {
        self.handler.lock().unwrap().0.call(code) as u32
    }

    fn open(&self) -> skry::Own<Objects::Stream> {
        skry::Own::new(unsafe { Objects::Stream::from_raw(self) })
    }
}

impl skry::OwnedInterface for Bus {
    fn drop(&self) {
        self.streams_dropped.fetch_add(1, Ordering::Relaxed);
    }
}

impl Objects::StreamInterface for Bus {
    fn read(&self, into: &mut [u8]) -> usize {
        into.fill(b'v');
        into.len()
    }
}

/// Counts down, for an instance of a generic trait.
struct Countdown {
    at: AtomicU32,
    dropped: AtomicBool,
}

impl Objects::SourceInterface<u32> for Countdown {
    fn next(&self, out: *mut u32) -> bool {
        let at = self.at.load(Ordering::Relaxed);
        if at == 0 {
            return false;
        }
        self.at.store(at - 1, Ordering::Relaxed);
        unsafe { *out = at - 1 };
        true
    }

    fn left(&self) -> u32 {
        self.at.load(Ordering::Relaxed)
    }

    fn each(&self, visit: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, *const u32) -> bool>) -> u32 {
        let (mut seen, mut n) = (0, 0u32);
        while self.next(&mut n) {
            seen += 1;
            if !visit.call(&n) {
                break;
            }
        }
        seen
    }

    fn eachFor(&self, _: skry::TypeId, visit: skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, *const u32) -> bool>) -> u32 {
        if visit.is_null() { 100 } else { self.each(visit) }
    }
}

impl skry::OwnedInterface for Countdown {
    fn drop(&self) {
        self.dropped.store(true, Ordering::Relaxed);
    }
}

struct Numbers {
    countdown: Countdown,
}

impl Objects::FeedInterface for Numbers {
    fn numbers(&self) -> skry::Own<Objects::Source<u32>> {
        skry::Own::new(unsafe { Objects::Source::from_raw(&self.countdown) })
    }

    fn pairs(&self) -> skry::Own<Objects::Source<Objects::Pair>> {
        skry::Own::new(Objects::Source::NULL)
    }
}

/// Opens once, waking whoever waits.
struct Gate {
    open: AtomicBool,
    waker: Mutex<Option<Waker>>,
}

impl Gate {
    fn new() -> Gate {
        Gate { open: AtomicBool::new(false), waker: Mutex::new(None) }
    }

    fn open(&self) {
        self.open.store(true, Ordering::Release);
        if let Some(w) = self.waker.lock().unwrap().take() {
            w.wake();
        }
    }

    fn wait(&self) -> impl Future<Output = ()> + '_ {
        core::future::poll_fn(|cx: &mut Context<'_>| {
            if self.open.load(Ordering::Acquire) {
                return Poll::Ready(());
            }
            *self.waker.lock().unwrap() = Some(cx.waker().clone());
            if self.open.load(Ordering::Acquire) { Poll::Ready(()) } else { Poll::Pending }
        })
    }
}

/// Sets its flag when it's dropped.
struct Flag<'a>(&'a AtomicBool);

impl Drop for Flag<'_> {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Release);
    }
}

/// Async functions, made into promises.
struct Jobs {
    gate: Gate,
    dropped: AtomicBool,
}

impl Objects::JobsInterface for Jobs {
    async fn count(&self) -> u32 {
        let _flag = Flag(&self.dropped);
        self.gate.wait().await;
        5
    }

    async fn finish(&self) {}

    async fn pair(&self) -> Objects::Pair {
        Objects::Pair { value: 9, ..Default::default() }
    }
}

/// Settles on a thread of its own, whose task is over before `then` is back.
struct Hop {
    settled: AtomicBool,
    cancelled: AtomicBool,
}

struct Sent(Raw);

// A promise's task can go to any thread
unsafe impl Send for Sent {}

impl Sent {
    fn run(self) {
        self.0.call();
        unsafe { self.0.drop() };
    }
}

impl skry::OwnedInterface for Hop {
    fn drop(&self) {}
}

impl skry::DoneInterface for Hop {
    fn settled(&self) -> bool {
        self.settled.load(Ordering::Acquire)
    }

    fn take(&self) -> Result<(), skry::Failure> {
        Ok(())
    }

    fn then(&self, task: Raw, _: skry::Queue) {
        let sent = Sent(task);
        std::thread::scope(|s| {
            s.spawn(move || {
                self.settled.store(true, Ordering::Release);
                sent.run();
            });
        });
    }

    fn cancel(&self) -> bool {
        self.cancelled.store(true, Ordering::Release);
        false
    }
}

fn hop() -> (&'static Hop, skry::Moving<skry::Done>) {
    let h = leak(Hop { settled: AtomicBool::new(false), cancelled: AtomicBool::new(false) });
    (h, skry::Moving::new(skry::Done::from(h)))
}

struct Moved;

/// Leaves out all it can.
struct Leaves;

impl Objects::QuietInterface for Leaves {
    fn needed(&self) -> u32 {
        1
    }
}

/// Has some of what it could leave out.
struct Has;

impl Objects::QuietInterface for Has {
    fn needed(&self) -> u32 {
        1
    }

    fn count(&self) -> u32 {
        70
    }

    fn tried(&self, _: u32) -> Result<u32, Objects::Gone> {
        Err(Objects::Gone::Missing)
    }
}

impl Objects::LevelInterface for Leaves {}

impl Objects::LevelInterface for Has {
    fn level() -> u32 {
        20
    }
}

struct Starts(AtomicU64);

impl Objects::QuieterInterface<Objects::Cell> for Starts {
    fn start(&self, value: *const Objects::Cell) -> Result<(), Objects::Gone> {
        self.0.store(unsafe { (*value).wide }, Ordering::Relaxed);
        Ok(())
    }
}

fn defaults() {
    let q = Objects::Quiet::from(&Leaves);
    q.nothing(1);
    assert!(q.needed() == 1 && q.checked(1) == Ok(()) && q.count() == 7 && q.share() == -0.5 && q.ready());
    assert!(q.suit() == Objects::Suit::hearts && q.tried(1) == Ok(4) && q.maybe().is_none() && q.some() == Some(3));
    assert!(q.made().is_null() && q.stream().is_none() && q.at().is_null() && Objects::Level::from(&Leaves).level() == 2 && q.taken::<Objects::Cell>(1));
    let has = Objects::Quiet::from(&Has);
    assert!(has.count() == 70 && Objects::Level::from(&Has).level() == 20 && has.ready() && has.tried(1) == Err(Objects::Gone::Missing));
    let starts = leak(Starts(AtomicU64::new(0)));
    let quieter = Objects::Quieter::<Objects::Cell>::from(starts);
    let (first, second) = (Objects::Cell { wide: 5, narrow: 1 }, Objects::Cell { wide: 6, narrow: 1 });
    assert!(quieter.start(&first) == Ok(()) && quieter.changed(&second) == Ok(()) && quieter.left() == Ok(5));
    quieter.stop();
    assert!(starts.0.load(Ordering::Relaxed) == 5);
}

impl Objects::MoversInterface for Moved {
    fn hopSync(&self) {}

    async fn hop(&self) {}

    fn stepSync(&self, by: u32) -> Result<u32, Objects::Gone> {
        if by == 0 { Err(Objects::Gone::Missing) } else { Ok(by + 1) }
    }

    async fn step(&self, by: u32) -> Result<u32, Objects::Gone> {
        self.stepSync(by)
    }

    fn reachSync(&self, _: skry::TypeId) -> Result<(), Objects::Gone> {
        Err(Objects::Gone::Missing)
    }

    async fn reach(&self, t: skry::TypeId) -> Result<(), Objects::Gone> {
        self.reachSync(t)
    }

    fn restSync(&self, _: skry::TypeId) -> Result<(), Objects::Gone> {
        Ok(())
    }

    async fn rest(&self, t: skry::TypeId) -> Result<(), Objects::Gone> {
        self.restSync(t)
    }
}

/// Sees every function as `fn()`, and calls it as its shape says.
struct Hooked {
    gave: AtomicU64,
}

type Sum = unsafe extern "C" fn(u32, f64, Objects::Pair) -> u64;
type Raw = skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void)>;

impl Objects::DetoursInterface for Hooked {
    fn add(&self, f: *const skry::FnShape, at: Option<unsafe extern "C" fn()>, detour: Raw) -> Result<Objects::Detour<Raw>, Objects::Gone> {
        let f = unsafe { &*f };
        let p = f.params.items();
        if f.convention != skry::Convention::c || p.len() != 3 || p[0].kind != skry::ValueKind::int || p[0].size != 4 || p[1].kind != skry::ValueKind::float || p[2].kind != skry::ValueKind::aggregate || p[2].size as usize != size_of::<Objects::Pair>() || f.result.size != 8 {
            return Err(Objects::Gone::Missing);
        }
        let call: unsafe extern "C" fn(*mut core::ffi::c_void, u32, f64, Objects::Pair) -> u64 = unsafe { core::mem::transmute((*detour.table).call) };
        self.gave.store(unsafe { call(detour.this, 2, 0.5, Objects::Pair { value: 3, ..Default::default() }) }, Ordering::Relaxed);
        let original = at.ok_or(Objects::Gone::Missing)?;
        Ok(Objects::Detour { original, on: true })
    }

    fn fill(&self, _: *const skry::FnShape, at: Option<unsafe extern "C" fn()>, into: *mut Objects::Detour<Raw>) -> Result<(), Objects::Gone> {
        let original = at.ok_or(Objects::Gone::Missing)?;
        unsafe { *into = Objects::Detour { original, on: true } };
        Ok(())
    }

    fn shaped(&self, f: *const skry::FnShape) -> u32 {
        unsafe { (*f).params.len as u32 }
    }
}

unsafe extern "C" fn sum(a: u32, b: f64, pair: Objects::Pair) -> u64 {
    a as u64 + (b * 10.0) as u64 + pair.value
}

/// Gives back whatever it gets, by type name.
struct Shop;

impl Objects::StoreInterface for Shop {
    fn cells(&self, _: skry::TypeId) -> Objects::Cells<skry::AnyValue> {
        Objects::Cells::NULL
    }

    fn same(&self, t: skry::TypeId, value: *const skry::AnyValue, again: *const skry::AnyValue, out: *mut skry::AnyValue) {
        let size = if t.hash == <Objects::Cell as skry::Named>::SKRY_TYPE.hash { size_of::<Objects::Cell>() } else { size_of::<Objects::Suit>() };
        let from = if again.is_null() { value } else { again };
        unsafe { core::ptr::copy_nonoverlapping(from as *const u8, out as *mut u8, size) };
    }

    fn called(&self, t: skry::TypeId, _: *const skry::AnyValue) -> &str {
        t.name.text()
    }

    fn pairs(&self, _: skry::TypeId, _: skry::TypeId) -> Objects::Both<skry::AnyValue, skry::AnyValue> {
        Objects::Both::NULL
    }

    fn both(&self, k: skry::TypeId, v: skry::TypeId, key: *const skry::AnyValue, _: *const skry::AnyValue, again: *const skry::AnyValue, out: *mut skry::AnyValue) {
        if v.hash == <Objects::Suit as skry::Named>::SKRY_TYPE.hash {
            self.same(k, key, again, out);
        }
    }
}

/// Holds one object of any trait.
struct Keeps {
    held: Mutex<Option<(u64, skry::Any)>>,
}

impl Objects::ShelfInterface for Keeps {
    fn put(&self, of: skry::TypeId, it: skry::Any, at: u32) -> bool {
        *self.held.lock().unwrap() = Some((of.hash, it));
        at == 4
    }

    fn get(&self, of: skry::TypeId) -> skry::Any {
        match *self.held.lock().unwrap() {
            Some((hash, it)) if hash == of.hash => it,
            _ => skry::Any::NULL,
        }
    }

    fn find(&self, of: skry::TypeId, at: u32) -> Result<skry::Any, Objects::Gone> {
        let it = self.get(of);
        if it.is_null() || at != 4 { Err(Objects::Gone::Missing) } else { Ok(it) }
    }
}

// Keeps holds trait objects, which can go to any thread
unsafe impl Sync for Keeps {}

/// Counts drops, so we can see a handler get freed.
struct Guard(Arc<AtomicU32>);

impl Drop for Guard {
    fn drop(&mut self) {
        self.0.fetch_add(1, Ordering::Relaxed);
    }
}

extern "C" fn is_seven(code: u32) -> bool {
    code == 7
}

/// Runs `f` on this thread, parking until it's woken.
fn block_on<F: IntoFuture>(f: F) -> F::Output {
    struct Unpark(std::thread::Thread);
    impl std::task::Wake for Unpark {
        fn wake(self: Arc<Self>) {
            self.0.unpark();
        }
    }
    let waker = Waker::from(Arc::new(Unpark(std::thread::current())));
    let mut cx = Context::from_waker(&waker);
    let mut f = core::pin::pin!(f.into_future());
    loop {
        if let Poll::Ready(out) = f.as_mut().poll(&mut cx) {
            return out;
        }
        std::thread::park();
    }
}

/// Gives `x` a static address.
fn leak<T>(x: T) -> &'static T {
    Box::leak(Box::new(x))
}

fn main() {
    let cube = leak(Cube::new(2.0));
    let solid = Objects::Solid::from(cube);
    assert!(unsafe { CStr::from_ptr(solid.name()) } == c"box");
    assert!(solid.area() == 24.0);
    solid.scale(1.5);
    assert!(solid.volume(2.0) == 18.0);

    let shape: Objects::Shape = solid.into();
    assert!(shape.area() == 9.0);
    let marker: Objects::Marker = solid.into();
    assert!(marker.this == cube as *const Cube as *mut core::ffi::c_void);

    let api = Objects::Api::from(&SERVICE);
    assert!(api.version() == 3);
    assert!(api.shape().area() == 1.0);
    assert!(!api.find(c"box".as_ptr()).is_null());
    assert!(api.find(c"nothing".as_ptr()).is_null());
    // The entry gives the same object
    assert!(Objects_turned(2.0, 3) == 5.0);
    let entry = objects_api();
    assert!(entry.this == api.this && entry.version() == 3);

    let numbers = leak(Numbers { countdown: Countdown { at: AtomicU32::new(3), dropped: AtomicBool::new(false) } });
    let feed = Objects::Feed::from(numbers);
    {
        let source = feed.numbers();
        let mut n = 0u32;
        assert!(source.next(&mut n) && n == 2 && source.left() == 2);
        assert!(source.each(|code: *const u32| unsafe { *code } == 7) == 1 && source.left() == 1);
    }
    assert!(numbers.countdown.dropped.load(Ordering::Relaxed) && feed.pairs().is_null());

    let mut mark = |_: Objects::Tag, n: u32, maybe: skry::Opt<Objects::Tag>| if n == 7 { maybe } else { skry::Opt::none() };
    let marks = Objects::Marks { mark: <skry::Fn<unsafe extern "C" fn(*mut core::ffi::c_void, Objects::Tag, u32, skry::Opt<Objects::Tag>) -> skry::Opt<Objects::Tag>>>::to(&raw mut mark) };
    assert!(marks.mark.call(Objects::Tag, 7, skry::Opt::some(Objects::Tag)).has);
    assert!(!marks.mark.call(Objects::Tag, 7, skry::Opt::none()).has);

    let holder = Objects::Holder { shape, maybe: Objects::Solid::NULL };
    assert!(holder.maybe.is_null() && holder.shape.area() == 9.0);

    // A call takes a closure, and whoever has it drops it
    let bus_state = leak(Bus { handler: Mutex::new(Held(skry::Fn::NULL)), streams_dropped: AtomicU32::new(0) });
    let bus = Objects::Bus::from(bus_state);
    let (seen, dropped) = (Arc::new(AtomicU32::new(0)), Arc::new(AtomicU32::new(0)));
    {
        let guard = Guard(dropped.clone());
        let seen = seen.clone();
        bus.subscribe(move |code: u32| {
            let _ = &guard;
            seen.fetch_add(code, Ordering::Relaxed) + code > 10
        });
    }
    assert!(bus.emit(4) == 0);
    assert!(bus.emit(8) == 1);
    bus.subscribe(|_: u32| false);
    assert!(dropped.load(Ordering::Relaxed) == 1 && seen.load(Ordering::Relaxed) == 12);

    // What a call hands over is dropped with its `Own`
    let mut buffer = [0u8; 3];
    {
        let stream = bus.open();
        assert!(stream.read(&mut buffer) == 3 && buffer[2] == b'v');
    }
    assert!(bus_state.streams_dropped.load(Ordering::Relaxed) == 1);

    let events = Objects::Events { handler: Objects::Handler::NULL, raw: is_seven, maybe: skry::Fn::NULL, data: skry::Blob { bytes: skry::Slice::from(&buffer[..]), owner: bus.open().release().into() } };
    assert!(unsafe { (events.raw)(7) && !(events.raw)(8) });
    assert!(events.maybe.is_null() && events.data.bytes.len() == 3);
    events.data.owner.drop();
    assert!(bus_state.streams_dropped.load(Ordering::Relaxed) == 2);

    // Dropping nothing does nothing
    Objects::Stream::NULL.drop();
    skry::Owned::NULL.drop();

    // Counted arrays come right after the struct
    let mut memory = [0u64; 16];
    let list = unsafe { &mut *(memory.as_mut_ptr() as *mut Objects::List) };
    list.count = 2;
    unsafe { list.items_mut()[1].value = 9 };
    // Aligned to the items, which is 4 on x86 Linux
    let align = align_of::<Objects::Pair>();
    let items = (4 + align - 1) / align * align;
    let value = unsafe { (memory.as_ptr() as *const u8).add(items + size_of::<Objects::Pair>() + offset_of!(Objects::Pair, value)).cast::<u64>().read_unaligned() };
    assert!(size_of::<Objects::List>() == 4 && value == 9);
    let table = unsafe { &*(memory.as_ptr() as *const Objects::Table) };
    assert!(size_of::<Objects::Table>() == 8 && unsafe { table.pairs() }.as_ptr() as usize == memory.as_ptr() as usize + 0x40);

    // An async fn is a promise, awaited as Rust's own
    let jobs = leak(Jobs { gate: Gate::new(), dropped: AtomicBool::new(false) });
    let api = Objects::Jobs::from(jobs);
    assert!(block_on(api.pair()).map(|p| p.value) == Ok(9));
    assert!(block_on(api.finish()) == Ok(()));
    let paired = api.pair();
    let mut out = Objects::Pair::default();
    assert!(paired.settled() && paired.take(&mut out) == Ok(()) && out.value == 9);
    paired.drop();
    // Settled by another thread, which polls it again
    let counted = api.count();
    assert!(!counted.settled());
    let opener = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(20));
        jobs.gate.open();
    });
    assert!(block_on(counted) == Ok(5));
    opener.join().unwrap();
    // Dropping its awaiting early cancels it, dropping its future
    let waiting = leak(Jobs { gate: Gate::new(), dropped: AtomicBool::new(false) });
    let api = Objects::Jobs::from(waiting);
    let mut later = api.count().into_future();
    assert!(core::pin::Pin::new(&mut later).poll(&mut Context::from_waker(Waker::noop())).is_pending());
    drop(later);
    assert!(waiting.dropped.load(Ordering::Acquire));

    // What moves its caller starts once it's awaited, and carries on there however soon it's done
    let here = std::thread::current().id();
    let moved = skry::promise::<u32, _>(async move {
        let mut places = vec![here];
        for _ in 0..3 {
            let (h, moving) = hop();
            assert!(!h.settled.load(Ordering::Acquire));
            moving.await.unwrap();
            places.push(std::thread::current().id());
        }
        places.windows(2).filter(|w| w[0] != w[1]).count() as u32
    });
    assert!(block_on(moved) == Ok(3));
    let (h, moving) = hop();
    drop(moving);
    assert!(h.cancelled.load(Ordering::Acquire) && !h.settled.load(Ordering::Acquire));
    let movers = Objects::Movers::from(&Moved);
    assert!(block_on(movers.hop()) == Ok(()) && block_on(movers.step(3)) == Ok(4));
    assert!(block_on(movers.step(0)) == Err(skry::Error::Error(Objects::Gone::Missing)));
    assert!(block_on(movers.reach::<Objects::Cell>()).is_err() && block_on(movers.rest::<Objects::Cell>()).is_ok());

    defaults();

    // Generic functions with a trait
    let store = Objects::Store::from(&Shop);
    let (cell, other) = (Objects::Cell { wide: 9, narrow: 4 }, Objects::Cell { wide: 10, narrow: 5 });
    let mut back = Objects::Cell { wide: 0, narrow: 0 };
    store.same(&cell, core::ptr::null(), &mut back);
    assert!(back.wide == 9 && back.narrow == 4);
    store.same(&cell, &other, &mut back);
    assert!(back.wide == 10 && store.cells::<Objects::Cell>().is_null());
    assert!(store.called(&Objects::Suit::hearts).len() == 12);
    store.both(&cell, &Objects::Suit::hearts, core::ptr::null(), &mut back);
    assert!(back.wide == 9 && store.pairs::<Objects::Cell, Objects::Suit>().is_null());

    // Generic functions over function types
    let hooked = leak(Hooked { gave: AtomicU64::new(0) });
    let detours = Objects::Detours::from(hooked);
    let mut adds = |a: u32, b: f64, pair: Objects::Pair| 100 + unsafe { sum(a, b, pair) };
    let got = detours.add(Some(sum as Sum), Objects::Sum::to(&raw mut adds)).get().unwrap();
    assert!(got.original as usize == (sum as Sum) as usize && got.on && hooked.gave.load(Ordering::Relaxed) == 110);
    assert!(detours.add(None, Objects::Sum::to(&raw mut adds)).get().err() == Some(Objects::Gone::Missing));
    assert_eq!(skry::ErrorCode::name(Objects::Gone::Missing), "Missing");
    assert_eq!(format!("{} {:?} {:?}", Objects::Gone::Missing, Objects::Gone::Missing, Objects::Gone(99)), "Missing Missing 99");
    let mut filled = core::mem::MaybeUninit::<Objects::Detour<Objects::Sum>>::uninit();
    assert!(detours.fill::<Objects::Sum>(Some(sum as Sum), filled.as_mut_ptr()) == Ok(()));
    let filled = unsafe { filled.assume_init() };
    assert!(filled.original as usize == (sum as Sum) as usize && filled.on);
    assert!(detours.shaped::<Objects::Sum>() == 3 && detours.shaped::<Raw>() == 0);

    let keeps = leak(Keeps { held: Mutex::new(None) });
    let shelf = Objects::Shelf::from(keeps);
    let one = leak(Cube::new(2.0));
    assert!(shelf.put(Objects::Solid::from(one), 4));
    assert!(shelf.get::<Objects::Solid>().volume(3.0) == 12.0 && shelf.get::<Objects::Bus>().is_null());
    assert!(shelf.find::<Objects::Solid>(4).get().unwrap().volume(3.0) == 12.0 && shelf.find::<Objects::Bus>(4).get().err() == Some(Objects::Gone::Missing));
    assert!(Objects::Jobs::SKRY_HASH == "a7aed566a15dd5a2");
    println!("ok");
}
