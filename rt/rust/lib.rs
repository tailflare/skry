//! skry_rt for Rust: make promises, await them, and use owners.

use core::ffi::c_void;
use core::future::Future;
use core::pin::Pin;
use core::sync::atomic::{AtomicU32, Ordering};
use core::task::{Context, Poll, Waker};
use std::sync::{Arc, Mutex};

use skryrt::SkryRt::{Owner, Resolver, Runtime};
use skry::{Done, Failure, Fn, FnTable, Promise, Queue, Str};

const NO_RESOLVER: Resolver = Resolver { this: core::ptr::null_mut(), table: core::ptr::null() };

/// Makes a pending `Promise<T>` and its resolver. None if memory's out.
pub fn make<T>(rt: Runtime) -> Option<(Promise<T>, Resolver)> {
    let mut r = NO_RESOLVER;
    let p = unsafe { rt.promise(size_of::<T>(), &mut r) };
    if p.is_null() {
        return None;
    }
    Some((Promise { this: p.this, table: p.table.cast() }, r))
}

/// Makes a pending `Done` and its resolver. None if memory's out.
pub fn make_done(rt: Runtime) -> Option<(Done, Resolver)> {
    let mut r = NO_RESOLVER;
    let d = unsafe { rt.done(&mut r) };
    if d.is_null() { None } else { Some((d, r)) }
}

/// Settles with a copy of `value`.
pub fn resolve<T: Copy>(r: Resolver, value: T) {
    unsafe { r.resolve((&value as *const T).cast()) }
}

/// Settles a `Done`.
pub fn resolve_done(r: Resolver) {
    let none = 0u8;
    unsafe { r.resolve((&none as *const u8).cast()) }
}

/// Says why this task's call fails with error `name`. The next promise it settles passes it on.
pub fn explain(rt: Runtime, name: &str, message: &str) {
    unsafe { rt.explain(Str::new(name), Str::new(message)) }
}

/// Why error `name` happened, or empty. Clears it.
pub fn explanation(rt: Runtime, name: &str) -> String {
    let s = unsafe { rt.explanation(Str::new(name)) };
    String::from(&*s)
}

const CLOSED: u32 = 1 << 31;

fn calls<'a>(o: *mut Owner) -> &'a AtomicU32 {
    unsafe { AtomicU32::from_ptr(&raw mut (*o).calls) }
}

/// Call it after each `enter` that gave true.
pub unsafe fn leave(mut o: *mut Owner) {
    while !o.is_null() {
        calls(o).fetch_sub(1, Ordering::Release);
        o = unsafe { (*o).parent };
    }
}

/// False if `o` or a parent is closed. Call `leave` after each true.
pub unsafe fn enter(o: *mut Owner) -> bool {
    let parent = unsafe { (*o).parent };
    if !parent.is_null() && !unsafe { enter(parent) } {
        return false;
    }
    if calls(o).fetch_add(1, Ordering::Acquire) & CLOSED == 0 {
        return true;
    }
    calls(o).fetch_sub(1, Ordering::Release);
    unsafe { leave(parent) };
    false
}

/// Enters an owner until it's dropped, if it's open.
pub struct Entered(*mut Owner);

impl Entered {
    pub unsafe fn new(o: *mut Owner) -> Option<Entered> {
        if unsafe { enter(o) } { Some(Entered(o)) } else { None }
    }
}

impl Drop for Entered {
    fn drop(&mut self) {
        unsafe { leave(self.0) }
    }
}

/// What `wait` takes: any promise or a `Done`.
pub trait Awaitable {
    type Output;
    unsafe fn settled(&self) -> bool;
    unsafe fn take_now(&self) -> Self::Output;
    unsafe fn then(&self, task: Fn<unsafe extern "C" fn(*mut c_void)>);
    unsafe fn cancel(&self);
    unsafe fn drop(&self);
}

impl<T> Awaitable for Promise<T> {
    type Output = Result<T, Failure>;

    unsafe fn settled(&self) -> bool {
        unsafe { Promise::settled(self) }
    }

    unsafe fn take_now(&self) -> Result<T, Failure> {
        let mut out = core::mem::MaybeUninit::<T>::uninit();
        let f = unsafe { self.take(out.as_mut_ptr()) };
        if f == Failure(0) { Ok(unsafe { out.assume_init() }) } else { Err(f) }
    }

    unsafe fn then(&self, task: Fn<unsafe extern "C" fn(*mut c_void)>) {
        unsafe { Promise::then(self, task, Queue { this: core::ptr::null_mut(), table: core::ptr::null() }) }
    }

    unsafe fn cancel(&self) {
        unsafe { Promise::cancel(self) };
    }

    unsafe fn drop(&self) {
        unsafe { Promise::drop(self) }
    }
}

impl Awaitable for Done {
    type Output = Result<(), Failure>;

    unsafe fn settled(&self) -> bool {
        unsafe { Done::settled(self) }
    }

    unsafe fn take_now(&self) -> Result<(), Failure> {
        let f = unsafe { self.take() };
        if f == Failure(0) { Ok(()) } else { Err(f) }
    }

    unsafe fn then(&self, task: Fn<unsafe extern "C" fn(*mut c_void)>) {
        unsafe { Done::then(self, task, Queue { this: core::ptr::null_mut(), table: core::ptr::null() }) }
    }

    unsafe fn cancel(&self) {
        unsafe { Done::cancel(self) };
    }

    unsafe fn drop(&self) {
        unsafe { Done::drop(self) }
    }
}

/// Who to wake once it's done.
struct Shared {
    waker: Mutex<Option<Waker>>,
}

/// The task for `then`. Wakes the waiter.
struct Wake(Arc<Shared>);

unsafe extern "C" fn wake_call(this: *mut c_void) {
    let w = unsafe { &*(this as *const Wake) };
    let waker = w.0.waker.lock().unwrap().take();
    if let Some(k) = waker {
        k.wake();
    }
}

unsafe extern "C" fn wake_drop(this: *mut c_void) {
    drop(unsafe { Box::from_raw(this as *mut Wake) });
}

static WAKE: FnTable<unsafe extern "C" fn(*mut c_void)> = FnTable { drop: Some(wake_drop), call: wake_call };

/// `p` as a `Future`. Dropping it early cancels `p`. What the result points at lasts until the task's next take.
pub fn wait<P: Awaitable>(p: P) -> Wait<P> {
    Wait { p, shared: None, finished: false }
}

pub struct Wait<P: Awaitable> {
    p: P,
    shared: Option<Arc<Shared>>,
    finished: bool,
}

impl<P: Awaitable> Unpin for Wait<P> {}

impl<P: Awaitable> Future for Wait<P> {
    type Output = P::Output;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<P::Output> {
        let w = &mut *self;
        assert!(!w.finished, "polled after it finished");
        if unsafe { w.p.settled() } {
            let out = unsafe { w.p.take_now() };
            unsafe { w.p.drop() };
            w.finished = true;
            return Poll::Ready(out);
        }
        match &w.shared {
            Some(s) => *s.waker.lock().unwrap() = Some(cx.waker().clone()),
            None => {
                let s = Arc::new(Shared { waker: Mutex::new(Some(cx.waker().clone())) });
                w.shared = Some(s.clone());
                let task = Box::into_raw(Box::new(Wake(s)));
                unsafe { w.p.then(Fn { this: task.cast(), table: &WAKE }) };
            }
        }
        Poll::Pending
    }
}

impl<P: Awaitable> Drop for Wait<P> {
    fn drop(&mut self) {
        if !self.finished {
            unsafe { self.p.cancel() };
        }
    }
}
