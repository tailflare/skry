//! skry_rt for Rust: make promises through a runtime, and use owners. Promises are awaited with `.await`.

use core::sync::atomic::{AtomicU32, Ordering};

use skryrt::SkryRt::{Owner, Resolver, Runtime};
use skry::{Done, Promise};

const NO_RESOLVER: Resolver = Resolver { this: core::ptr::null_mut(), table: core::ptr::null() };

/// Makes a pending `Promise<T>` and its resolver. None if memory's out.
pub fn make<T>(rt: Runtime) -> Option<(Promise<T>, Resolver)> {
    let mut r = NO_RESOLVER;
    let p = rt.promise(size_of::<T>(), &mut r);
    if p.is_null() {
        return None;
    }
    Some((Promise { this: p.this, table: p.table.cast() }, r))
}

/// Makes a pending `Done` and its resolver. None if memory's out.
pub fn make_done(rt: Runtime) -> Option<(Done, Resolver)> {
    let mut r = NO_RESOLVER;
    let d = rt.done(&mut r);
    if d.is_null() { None } else { Some((d, r)) }
}

/// Settles with a copy of `value`.
pub fn resolve<T: Copy>(r: Resolver, value: T) {
    r.resolve((&value as *const T).cast())
}

/// Settles a `Done`.
pub fn resolve_done(r: Resolver) {
    let none = 0u8;
    r.resolve((&none as *const u8).cast())
}

/// Says why this task's call fails with error `name`. The next promise it settles passes it on.
pub fn explain(rt: Runtime, name: &str, message: &str) {
    rt.explain(name, message)
}

/// Why error `name` happened, or empty. Clears it.
pub fn explanation(rt: Runtime, name: &str) -> String {
    String::from(rt.explanation(name))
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
