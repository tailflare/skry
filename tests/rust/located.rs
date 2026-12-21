//! Finds located.skry's declarations with its own locators, and checks when they're asked.

use core::ffi::{CStr, c_char, c_void};
use core::sync::atomic::{AtomicPtr, AtomicU32, Ordering};

use located::Located;

unsafe extern "C" fn twice(n: i32) -> i32 {
    2 * n
}

unsafe extern "C" fn bump(manager: *mut Located::Manager, by: u32) -> u32 {
    unsafe {
        (*manager).id += by;
        (*manager).id
    }
}

/// Rust can't define variadics, so `sum` is only found, not called.
unsafe extern "C" fn sum_stand_in() {}

static mut DATA: [u32; 4] = [0, 7, 0, 0];
static mut MANAGER: Located::Manager = Located::Manager { id: 7 };
static mut CURRENT: *mut Located::Manager = core::ptr::null_mut();
static LOOKED: AtomicU32 = AtomicU32::new(0);
static TWICE_SLOT: AtomicPtr<usize> = AtomicPtr::new(core::ptr::null_mut());

unsafe extern "C" fn by_sig(context: *mut c_void, name: *const c_char, at: *const Located::Sig, slot: *mut usize) -> usize {
    unsafe { &*(context as *const AtomicU32) }.fetch_add(1, Ordering::Relaxed);
    let (name, at) = unsafe { (CStr::from_ptr(name), &*at) };
    match &*at.pattern {
        "twice" => {
            assert!(name == c"Located.twice" && at.offset.get().is_none());
            TWICE_SLOT.store(slot, Ordering::Relaxed);
            let found = twice as *const () as usize;
            unsafe { *slot = found };
            found
        }
        "counter" => {
            assert!(at.offset.get() == Some(4));
            (&raw mut DATA as usize) + 4
        }
        "bump" => {
            assert!(name == c"Located.Manager.bump");
            let found = bump as *const () as usize;
            unsafe { *slot = found };
            found
        }
        "manager" => {
            assert!(name == c"Located.Manager.instance");
            let found = &raw mut CURRENT as usize;
            unsafe { *slot = found };
            found
        }
        _ => {
            unsafe { *slot = 1 };
            0
        }
    }
}

unsafe extern "C" fn by_rva(context: *mut c_void, name: *const c_char, at: *const Located::Rva, slot: *mut usize) -> usize {
    unsafe {
        assert!(context.is_null() && CStr::from_ptr(name) == c"Located.sum");
        assert!((*at).at == if size_of::<usize>() == 4 { 0x10 } else { 0x20 });
        *slot = sum_stand_in as *const () as usize;
        *slot
    }
}

fn main() {
    unsafe {
        Located::Sig_set_locator(&raw const LOOKED as *mut c_void, by_sig);
        Located::Rva_set_locator(core::ptr::null_mut(), by_rva);

        assert!(Located::twice(21) == 42);
        assert!(Located::twice(5) == 10);
        assert!(LOOKED.load(Ordering::Relaxed) == 1);
        *TWICE_SLOT.load(Ordering::Relaxed) = 0;
        assert!(Located::twice(1) == 2);
        assert!(LOOKED.load(Ordering::Relaxed) == 2);

        assert!(*Located::counter() == 7);
        assert!(*Located::counter() == 7);
        assert!(LOOKED.load(Ordering::Relaxed) == 4);

        assert!(Located::nowhere().is_null());
        assert!(Located::nowhere().is_null());
        assert!(Located::gone_find().is_none());
        assert!(LOOKED.load(Ordering::Relaxed) == 6);

        CURRENT = &raw mut MANAGER;
        assert!(Located::Manager::instance().is_some_and(|m| m.id == 7));
        assert!(Located::Manager::instance().is_some_and(|m| m.id == 7));
        assert!(LOOKED.load(Ordering::Relaxed) == 7);
        assert!(Located::Manager::instance().is_some_and(|m| m.bump(2) == 9) && MANAGER.id == 9);
        assert!(Located::Manager::bump_find().map(|f| f as usize) == Some(bump as *const () as usize));
        CURRENT = core::ptr::null_mut();
        assert!(Located::Manager::instance().is_none());
        assert!(Located::Missing::instance_find().is_null() && Located::Missing::instance().is_none());
    }
    assert!(Located::sum_find().map(|f| f as usize) == Some(sum_stand_in as *const () as usize));
    println!("ok");
}
