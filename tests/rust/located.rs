//! Finds located.skry's declarations with its own locators, and checks when they're asked.

use core::ffi::{CStr, c_char, c_void};
use core::sync::atomic::{AtomicPtr, AtomicU32, Ordering};

use located::Located;

unsafe extern "C" fn twice(n: i32) -> i32 {
    2 * n
}

/// `narrow`, whose callers have to pass whole registers.
unsafe extern "C" fn narrow(a: u32, b: i32, c: u32, d: u32, e: u32, f: i32) -> i32 {
    (a == 0xFFFE && b == -2 && c == 200 && d == 1 && e == 255 && f == -3) as i32
}

unsafe extern "C" fn bump(manager: *mut Located::Manager, by: u32) -> u32 {
    unsafe {
        (*manager).id += by;
        (*manager).id
    }
}

/// `Manager.range`, as MSVC makes it.
#[cfg(all(windows, target_arch = "x86"))]
unsafe extern "thiscall" fn range(manager: *mut Located::Manager, out: *mut Located::Range, by: u32) -> *mut Located::Range {
    unsafe { *out = Located::Range { lo: (*manager).id, hi: (*manager).id + by } };
    out
}

#[cfg(all(windows, not(target_arch = "x86")))]
unsafe extern "C" fn range(manager: *mut Located::Manager, out: *mut Located::Range, by: u32) -> *mut Located::Range {
    unsafe { *out = Located::Range { lo: (*manager).id, hi: (*manager).id + by } };
    out
}

/// `Manager.range`, as other compilers make it.
#[cfg(all(not(windows), target_arch = "x86"))]
unsafe extern "thiscall" fn range(manager: *mut Located::Manager, by: u32) -> Located::Range {
    unsafe { Located::Range { lo: (*manager).id, hi: (*manager).id + by } }
}

#[cfg(all(not(windows), not(target_arch = "x86")))]
unsafe extern "C" fn range(manager: *mut Located::Manager, by: u32) -> Located::Range {
    unsafe { Located::Range { lo: (*manager).id, hi: (*manager).id + by } }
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
        "narrow" => {
            let found = narrow as *const () as usize;
            unsafe { *slot = found };
            found
        }
        "bump" => {
            assert!(name == c"Located.Manager.bump");
            let found = bump as *const () as usize;
            unsafe { *slot = found };
            found
        }
        "range" => {
            assert!(name == c"Located.Manager.range");
            let found = range as *const () as usize;
            unsafe { *slot = found };
            found
        }
        "manager" => {
            assert!(name == c"Located.Manager.instance");
            unsafe { CURRENT as usize }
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

/// What's at the start of a widget, as a game would have it.
#[repr(C)]
struct Raw {
    before: [u32; 2],
    scale: f32,
    shown: bool,
    bits: u8,
    parent: *mut Raw,
}

unsafe extern "C" fn by_prop(_: *mut c_void, _: *const c_char, at: *const Located::Prop, slot: *mut usize) -> usize {
    use skry::FieldPlace;
    use core::mem::offset_of;
    static SCALE: FieldPlace = FieldPlace { offset: offset_of!(Raw, scale) as u32, mask: 0 };
    static SHOWN: FieldPlace = FieldPlace { offset: offset_of!(Raw, shown) as u32, mask: 0 };
    static BIT: FieldPlace = FieldPlace { offset: offset_of!(Raw, bits) as u32, mask: 4 };
    static PARENT: FieldPlace = FieldPlace { offset: offset_of!(Raw, parent) as u32, mask: 0 };
    static INNER: FieldPlace = FieldPlace { offset: offset_of!(Raw, bits) as u32, mask: 0 };
    let found = match &*unsafe { &*at }.name {
        "scale" => &raw const SCALE as usize,
        "shown" => &raw const SHOWN as usize,
        "bit" => &raw const BIT as usize,
        "inner" => &raw const INNER as usize,
        "parent" => &raw const PARENT as usize,
        _ => 0,
    };
    unsafe { *slot = found.max(1) };
    found
}

fn fields() {
    unsafe { Located::Prop_set_locator(core::ptr::null_mut(), by_prop) };
    let mut parent = Raw { before: [0; 2], scale: 1.5, shown: true, bits: 10, parent: core::ptr::null_mut() };
    let mut child = Raw { before: [0; 2], scale: 1.5, shown: true, bits: 10, parent: core::ptr::null_mut() };
    let widget = &raw mut child as *mut Located::Widget;
    let widget = unsafe { &mut *widget };
    assert!(widget.scale() == 1.5 && widget.shown() && !widget.solid());
    widget.scale_set(4.0);
    widget.shown_set(false);
    widget.solid_set(true);
    assert!(child.scale == 4.0 && !child.shown && child.bits == 14);
    let widget = unsafe { &mut *(&raw mut child as *mut Located::Widget) };
    widget.solid_set(false);
    widget.parent_set(&raw mut parent as *mut Located::Thing);
    assert!(child.bits == 10 && child.parent == &raw mut parent);
    let widget = unsafe { &mut *(&raw mut child as *mut Located::Widget) };
    assert!(widget.inner() as usize == &raw const child.bits as usize);
    assert!(widget.lost().is_null() && Located::Widget::lost_place().is_none());
}

fn main() {
    fields();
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

        // With junk above each
        let junk = core::hint::black_box(0xDEADBEEFCAFE0000u64);
        let small = Located::Small((junk | 200) as u8);
        assert!(Located::narrow((junk | 0xFFFE) as u16, (junk | 0xFE) as i8, small, junk | 1 != 0, (junk | 255) as u8, (junk | 0xFFFD) as i16) == 1);
        LOOKED.store(6, Ordering::Relaxed);

        CURRENT = &raw mut MANAGER;
        assert!(Located::Manager::instance().is_some_and(|m| m.id == 7));
        assert!(Located::Manager::instance().is_some_and(|m| m.id == 7));
        assert!(LOOKED.load(Ordering::Relaxed) == 8);
        assert!(Located::Manager::instance().is_some_and(|m| m.bump(2) == 9) && MANAGER.id == 9);
        let manager = &mut *&raw mut MANAGER;
        assert!(manager.range(3).lo == 9 && manager.range(3).hi == 12);
        let mut lead = Located::Lead { base: Located::Manager { id: 2 }, rank: 1 };
        assert!(lead.range(3).hi == 5);
        // A big-endian file
        #[repr(align(4))]
        struct File([u8; 10]);
        let file = File([0x3F, 0xC0, 0, 0, 0, 2, 1, 0, 0, 7]);
        let records = &*(&raw const file as *const Located::Records);
        assert!(records.scale.get() == 1.5 && records.items().len() == 2 && records.items()[0].get() == 256 && records.items()[1].get() == 7);
        let written = Located::written;
        assert!(core::slice::from_raw_parts(&raw const written as *const u8, 6) == &file.0[..6]);
        assert!(Located::Manager::bump_find().map(|f| f as usize) == Some(bump as *const () as usize));
        CURRENT = core::ptr::null_mut();
        assert!(Located::Manager::instance().is_none());
        assert!(Located::Missing::instance_find().is_null() && Located::Missing::instance().is_none());
    }
    assert!(Located::sum_find().map(|f| f as usize) == Some(sum_stand_in as *const () as usize));
    println!("ok");
}
