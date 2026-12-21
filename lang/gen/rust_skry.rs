extern crate alloc;

use alloc::boxed::Box;
use alloc::sync::Arc;
use core::cell::UnsafeCell;
use core::future::{Future, IntoFuture};
use core::pin::Pin;
use core::sync::atomic::{AtomicBool, AtomicU8};
use core::task::{Context, Poll, RawWaker, RawWakerVTable, Waker};

impl Str {
    /// The text, for as long as whoever gave it says. It has to be UTF-8.
    pub fn text<'a>(self) -> &'a str {
        if self.len == 0 {
            return "";
        }
        unsafe { core::str::from_utf8_unchecked(core::slice::from_raw_parts(self.ptr, self.len)) }
    }

    /// The text, or none if it's null.
    pub fn maybe<'a>(self) -> Option<&'a str> {
        if self.ptr.is_null() { None } else { Some(self.text()) }
    }
}

impl<T> Slice<T> {
    /// The items, for as long as whoever gave them says.
    pub fn items<'a>(self) -> &'a [T] {
        if self.len == 0 {
            return &[];
        }
        unsafe { core::slice::from_raw_parts(self.ptr, self.len) }
    }

    /// The items, or none if it's null.
    pub fn maybe<'a>(self) -> Option<&'a [T]> {
        if self.ptr.is_null() { None } else { Some(self.items()) }
    }
}

impl<T> SliceMut<T> {
    /// The items, for as long as whoever gave them says.
    pub fn items<'a>(self) -> &'a mut [T] {
        if self.len == 0 {
            return &mut [];
        }
        unsafe { core::slice::from_raw_parts_mut(self.ptr, self.len) }
    }

    /// The items, or none if it's null.
    pub fn maybe<'a>(self) -> Option<&'a mut [T]> {
        if self.ptr.is_null() { None } else { Some(self.items()) }
    }
}

/// Error `e`, or nothing.
pub fn checked<E: ErrorCode>(e: E) -> core::result::Result<(), E> {
    if e == E::default() { Ok(()) } else { Err(e) }
}

/// The error, or none.
pub fn code<E: ErrorCode>(r: core::result::Result<(), E>) -> E {
    match r {
        Ok(()) => E::default(),
        Err(e) => e,
    }
}

/// An error set. Its default is no error.
pub unsafe trait ErrorCode: Copy + PartialEq + Default {}

/// Why awaiting failed: the promise's own failure, or the result's error.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Error<E> {
    Failure(Failure),
    Error(E),
}

/// A trait object that can be handed over.
pub unsafe trait Ownable: Copy {
    fn is_null(&self) -> bool;

    /// Drops the object, unless it's null.
    fn drop_owned(self);
}

/// A trait object that's handed over, dropped when this goes.
#[must_use]
pub struct Own<T: Ownable>(T);

impl<T: Ownable> Own<T> {
    pub fn new(x: T) -> Own<T> {
        Own(x)
    }

    /// One if `x` isn't null.
    pub fn maybe(x: T) -> Option<Own<T>> {
        if x.is_null() { None } else { Some(Own(x)) }
    }

    /// Gives it up without dropping it.
    pub fn release(self) -> T {
        let x = self.0;
        core::mem::forget(self);
        x
    }
}

impl<T: Ownable> core::ops::Deref for Own<T> {
    type Target = T;
    fn deref(&self) -> &T {
        &self.0
    }
}

impl<T: Ownable> Drop for Own<T> {
    fn drop(&mut self) {
        self.0.drop_owned()
    }
}

/// How a promise's `T` is made and awaited, as Rust's own types.
pub trait Idiom: Copy {
    /// What an `async fn` gives to make one.
    type Value;

    /// What awaiting one gives.
    type Awaited;

    fn value(self) -> Self::Value;
    fn from_value(v: Self::Value) -> Self;
    fn awaited(r: core::result::Result<Self, Failure>) -> Self::Awaited;
}

/// A type that's its own idiom.
pub trait Plain: Copy {}

impl<T: Plain> Idiom for T {
    type Value = T;
    type Awaited = core::result::Result<T, Failure>;

    fn value(self) -> T {
        self
    }

    fn from_value(v: T) -> T {
        v
    }

    fn awaited(r: core::result::Result<T, Failure>) -> Self::Awaited {
        r
    }
}

macro_rules! plains {
    ($($t:ty),*) => {
        $(impl Plain for $t {})*
    };
}

plains!((), bool, u8, u16, u32, u64, usize, i8, i16, i32, i64, isize, f32, f64);

impl<T> Plain for *const T {}
impl<T> Plain for *mut T {}
impl<F> Plain for Fn<F> {}
impl<T: Plain, const N: usize> Plain for [T; N] {}

impl Idiom for Str {
    type Value = &'static str;
    type Awaited = core::result::Result<&'static str, Failure>;

    fn value(self) -> &'static str {
        self.text()
    }

    fn from_value(v: &'static str) -> Str {
        Str::new(v)
    }

    fn awaited(r: core::result::Result<Str, Failure>) -> Self::Awaited {
        r.map(Str::text)
    }
}

impl<T: 'static> Idiom for Slice<T> {
    type Value = &'static [T];
    type Awaited = core::result::Result<&'static [T], Failure>;

    fn value(self) -> &'static [T] {
        self.items()
    }

    fn from_value(v: &'static [T]) -> Slice<T> {
        Slice::new(v)
    }

    fn awaited(r: core::result::Result<Slice<T>, Failure>) -> Self::Awaited {
        r.map(Slice::items)
    }
}

impl<T: 'static> Idiom for SliceMut<T> {
    type Value = &'static mut [T];
    type Awaited = core::result::Result<&'static mut [T], Failure>;

    fn value(self) -> &'static mut [T] {
        self.items()
    }

    fn from_value(v: &'static mut [T]) -> SliceMut<T> {
        SliceMut::new(v)
    }

    fn awaited(r: core::result::Result<SliceMut<T>, Failure>) -> Self::Awaited {
        r.map(SliceMut::items)
    }
}

impl<T: Idiom> Idiom for Opt<T> {
    type Value = Option<T::Value>;
    type Awaited = core::result::Result<Option<T::Value>, Failure>;

    fn value(self) -> Option<T::Value> {
        self.get().map(T::value)
    }

    fn from_value(v: Option<T::Value>) -> Opt<T> {
        Opt::from(v.map(T::from_value))
    }

    fn awaited(r: core::result::Result<Opt<T>, Failure>) -> Self::Awaited {
        r.map(Opt::value)
    }
}

impl<E: ErrorCode, T: Idiom> Idiom for Result<E, T> {
    type Value = core::result::Result<T::Value, E>;
    type Awaited = core::result::Result<T::Value, Error<E>>;

    fn value(self) -> Self::Value {
        self.get().map(T::value)
    }

    fn from_value(v: Self::Value) -> Self {
        Result::from(v.map(T::from_value))
    }

    fn awaited(r: core::result::Result<Self, Failure>) -> Self::Awaited {
        match r {
            Err(f) => Err(Error::Failure(f)),
            Ok(x) => x.value().map_err(Error::Error),
        }
    }
}

/// Runs `task` when it's called, and drops it once.
struct Task(Fn<unsafe extern "C" fn(*mut core::ffi::c_void)>);

// Whoever made it says it can go to any thread
unsafe impl Send for Task {}
unsafe impl Sync for Task {}

impl Task {
    fn call(&self) {
        self.0.call()
    }
}

impl Drop for Task {
    fn drop(&mut self) {
        unsafe { self.0.drop() }
    }
}

/// Runs `task` on `queue`, or here if it's null.
fn run(task: Fn<unsafe extern "C" fn(*mut core::ffi::c_void)>, queue: Queue) {
    let t = Task(task);
    if queue.is_null() {
        t.call();
        return;
    }
    queue.post(move || t.call());
}

/// What a promise or a `Done` can do, for awaiting.
pub trait Settles: Copy {
    type Output;
    fn settled(&self) -> bool;
    fn take_now(&self) -> Self::Output;
    fn then_wake(&self, slot: Arc<WakeSlot>);
    fn cancel_now(&self);
    fn drop_now(&self);
}

impl<T: Idiom> Settles for Promise<T> {
    type Output = T::Awaited;

    fn settled(&self) -> bool {
        Promise::settled(self)
    }

    fn take_now(&self) -> T::Awaited {
        let mut out = core::mem::MaybeUninit::<T>::uninit();
        T::awaited(self.take(out.as_mut_ptr()).map(|()| unsafe { out.assume_init() }))
    }

    fn then_wake(&self, slot: Arc<WakeSlot>) {
        self.then(move || slot.wake(), Queue::NULL)
    }

    fn cancel_now(&self) {
        self.cancel();
    }

    fn drop_now(&self) {
        self.drop()
    }
}

impl Settles for Done {
    type Output = core::result::Result<(), Failure>;

    fn settled(&self) -> bool {
        Done::settled(self)
    }

    fn take_now(&self) -> core::result::Result<(), Failure> {
        self.take()
    }

    fn then_wake(&self, slot: Arc<WakeSlot>) {
        self.then(move || slot.wake(), Queue::NULL)
    }

    fn cancel_now(&self) {
        self.cancel();
    }

    fn drop_now(&self) {
        self.drop()
    }
}

/// The waker a promise's task wakes.
pub struct WakeSlot {
    lock: AtomicBool,
    waker: UnsafeCell<Option<Waker>>,
}

// The lock guards the waker
unsafe impl Send for WakeSlot {}
unsafe impl Sync for WakeSlot {}

impl WakeSlot {
    fn with<R>(&self, f: impl FnOnce(&mut Option<Waker>) -> R) -> R {
        while self.lock.compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed).is_err() {
            core::hint::spin_loop();
        }
        let r = f(unsafe { &mut *self.waker.get() });
        self.lock.store(false, Ordering::Release);
        r
    }

    fn wake(&self) {
        if let Some(w) = self.with(Option::take) {
            w.wake();
        }
    }
}

/// A promise or a `Done` being awaited. Dropping it early cancels it.
pub struct Awaiting<P: Settles> {
    p: Option<P>,
    slot: Option<Arc<WakeSlot>>,
}

impl<P: Settles> Unpin for Awaiting<P> {}

impl<P: Settles> Awaiting<P> {
    fn finish(&mut self, p: P) -> Poll<P::Output> {
        let out = p.take_now();
        p.drop_now();
        self.p = None;
        Poll::Ready(out)
    }
}

impl<P: Settles> Future for Awaiting<P> {
    type Output = P::Output;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<P::Output> {
        let a = self.get_mut();
        let p = a.p.expect("polled after it finished");
        if p.settled() {
            return a.finish(p);
        }
        match &a.slot {
            Some(s) => s.with(|w| *w = Some(cx.waker().clone())),
            None => {
                let s = Arc::new(WakeSlot { lock: AtomicBool::new(false), waker: UnsafeCell::new(Some(cx.waker().clone())) });
                a.slot = Some(s.clone());
                p.then_wake(s);
            }
        }
        // It may have settled before the waker was saved
        if p.settled() {
            return a.finish(p);
        }
        Poll::Pending
    }
}

impl<P: Settles> Drop for Awaiting<P> {
    fn drop(&mut self) {
        if let Some(p) = self.p {
            p.cancel_now();
        }
    }
}

impl<T: Idiom> IntoFuture for Promise<T> {
    type Output = T::Awaited;
    type IntoFuture = Awaiting<Promise<T>>;

    fn into_future(self) -> Awaiting<Promise<T>> {
        Awaiting { p: Some(self), slot: None }
    }
}

impl IntoFuture for Done {
    type Output = core::result::Result<(), Failure>;
    type IntoFuture = Awaiting<Done>;

    fn into_future(self) -> Awaiting<Done> {
        Awaiting { p: Some(self), slot: None }
    }
}

const SETTLED: u8 = 1;
const WAITER: u8 = 2;
const CANCELLED: u8 = 4;

const IDLE: u8 = 0;
const RUNNING: u8 = 1;
const NOTIFIED: u8 = 2;
const FINISHED: u8 = 3;

/// A future as a promise. It's polled again on whatever thread wakes it.
struct Frame<T, F> {
    /// Its holder's, its runner's and each waker's.
    refs: AtomicUsize,
    flags: AtomicU8,
    run: AtomicU8,
    future: UnsafeCell<Option<F>>,
    value: UnsafeCell<core::mem::MaybeUninit<T>>,
    failure: UnsafeCell<Failure>,
    task: UnsafeCell<Option<(Fn<unsafe extern "C" fn(*mut core::ffi::c_void)>, Queue)>>,
}

impl<T: Idiom, F: Future<Output = T::Value>> Frame<T, F> {
    const WAKER: RawWakerVTable = RawWakerVTable::new(Self::clone_waker, Self::wake_waker, Self::wake_by_ref, Self::drop_waker);

    fn start(f: F) -> *const Self {
        let frame = Box::into_raw(Box::new(Frame {
            refs: AtomicUsize::new(2),
            flags: AtomicU8::new(0),
            run: AtomicU8::new(IDLE),
            future: UnsafeCell::new(Some(f)),
            value: UnsafeCell::new(core::mem::MaybeUninit::uninit()),
            failure: UnsafeCell::new(Failure::default()),
            task: UnsafeCell::new(None),
        }));
        unsafe { (*frame).wake() };
        frame
    }

    fn release(&self) {
        if self.refs.fetch_sub(1, Ordering::AcqRel) == 1 {
            drop(unsafe { Box::from_raw(self as *const Self as *mut Self) });
        }
    }

    /// Polls it, or has whoever's polling poll it again.
    fn wake(&self) {
        loop {
            match self.run.load(Ordering::Acquire) {
                IDLE => {
                    if self.run.compare_exchange(IDLE, RUNNING, Ordering::AcqRel, Ordering::Acquire).is_ok() {
                        return self.drive();
                    }
                }
                RUNNING => {
                    if self.run.compare_exchange(RUNNING, NOTIFIED, Ordering::AcqRel, Ordering::Acquire).is_ok() {
                        return;
                    }
                }
                _ => return,
            }
        }
    }

    fn drive(&self) {
        loop {
            self.run.store(RUNNING, Ordering::Release);
            let future = unsafe { &mut *self.future.get() };
            if self.flags.load(Ordering::Acquire) & CANCELLED != 0 {
                *future = None;
                return self.settle(Failure::cancelled, None);
            }
            self.refs.fetch_add(1, Ordering::Relaxed);
            let waker = unsafe { Waker::from_raw(RawWaker::new((self as *const Self).cast(), &Self::WAKER)) };
            let polled = unsafe { Pin::new_unchecked(future.as_mut().unwrap()) }.poll(&mut Context::from_waker(&waker));
            drop(waker);
            if let Poll::Ready(v) = polled {
                *future = None;
                return self.settle(Failure::default(), Some(T::from_value(v)));
            }
            if self.run.compare_exchange(RUNNING, IDLE, Ordering::AcqRel, Ordering::Acquire).is_ok() {
                return;
            }
        }
    }

    fn settle(&self, failure: Failure, value: Option<T>) {
        unsafe {
            *self.failure.get() = failure;
            if let Some(v) = value {
                (*self.value.get()).write(v);
            }
        }
        self.run.store(FINISHED, Ordering::Release);
        let flags = self.flags.fetch_or(SETTLED, Ordering::AcqRel);
        if flags & WAITER != 0 {
            self.fire(flags & CANCELLED != 0);
        }
        self.release();
    }

    /// Runs the task, or drops it if it was cancelled.
    fn fire(&self, cancelled: bool) {
        let Some((task, queue)) = (unsafe { (*self.task.get()).take() }) else { return };
        if cancelled {
            unsafe { task.drop() };
        } else {
            run(task, queue);
        }
    }

    fn settled_now(&self) -> bool {
        self.flags.load(Ordering::Acquire) & SETTLED != 0
    }

    fn failure_now(&self) -> core::result::Result<(), Failure> {
        checked(unsafe { *self.failure.get() })
    }

    fn then_now(&self, task: Fn<unsafe extern "C" fn(*mut core::ffi::c_void)>, queue: Queue) {
        unsafe { *self.task.get() = Some((task, queue)) };
        let flags = self.flags.fetch_or(WAITER, Ordering::AcqRel);
        if flags & SETTLED != 0 {
            self.fire(flags & CANCELLED != 0);
        }
    }

    fn cancel_now(&self) -> bool {
        let flags = self.flags.fetch_or(CANCELLED, Ordering::AcqRel);
        self.wake();
        self.release();
        flags & SETTLED != 0
    }

    unsafe fn clone_waker(p: *const ()) -> RawWaker {
        unsafe { (*(p as *const Self)).refs.fetch_add(1, Ordering::Relaxed) };
        RawWaker::new(p, &Self::WAKER)
    }

    unsafe fn wake_waker(p: *const ()) {
        unsafe {
            Self::wake_by_ref(p);
            Self::drop_waker(p);
        }
    }

    unsafe fn wake_by_ref(p: *const ()) {
        unsafe { (*(p as *const Self)).wake() }
    }

    unsafe fn drop_waker(p: *const ()) {
        unsafe { (*(p as *const Self)).release() }
    }
}

impl<T, F> Drop for Frame<T, F> {
    fn drop(&mut self) {
        if let Some((task, _)) = self.task.get_mut().take() {
            unsafe { task.drop() };
        }
    }
}

impl<T: Idiom, F: Future<Output = T::Value>> OwnedInterface for Frame<T, F> {
    fn drop(&self) {
        self.release()
    }
}

impl<T: Idiom, F: Future<Output = T::Value>> PromiseInterface<T> for Frame<T, F> {
    fn settled(&self) -> bool {
        self.settled_now()
    }

    fn take(&self, out: *mut T) -> core::result::Result<(), Failure> {
        self.failure_now()?;
        unsafe { out.write((*self.value.get()).assume_init()) };
        Ok(())
    }

    fn then(&self, task: Fn<unsafe extern "C" fn(*mut core::ffi::c_void)>, where_: Queue) {
        self.then_now(task, where_)
    }

    fn cancel(&self) -> bool {
        self.cancel_now()
    }
}

impl<F: Future<Output = ()>> DoneInterface for Frame<(), F> {
    fn settled(&self) -> bool {
        self.settled_now()
    }

    fn take(&self) -> core::result::Result<(), Failure> {
        self.failure_now()
    }

    fn then(&self, task: Fn<unsafe extern "C" fn(*mut core::ffi::c_void)>, where_: Queue) {
        self.then_now(task, where_)
    }

    fn cancel(&self) -> bool {
        self.cancel_now()
    }
}

/// A promise of what `f` gives. It starts now, and goes on on whatever thread wakes it.
pub fn promise<T: Idiom + 'static, F: Future<Output = T::Value> + 'static>(f: F) -> Promise<T> {
    unsafe { Promise::from_raw(Frame::<T, F>::start(f)) }
}

/// A `Done` for `f`. It starts now, and goes on on whatever thread wakes it.
pub fn done<F: Future<Output = ()> + 'static>(f: F) -> Done {
    unsafe { Done::from_raw(Frame::<(), F>::start(f)) }
}
