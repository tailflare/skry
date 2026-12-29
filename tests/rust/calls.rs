//! Calls everything in calls.skry through the generated crate. Only Windows has the C++ classes.

use calls::Calls;
use core::cell::Cell;
use skry::Guid;

#[repr(C)]
struct Counter {
    com: Calls::ICounter,
    refs: Cell<u32>,
    sum: Cell<u32>,
}

impl Calls::IUnknownInterface for Counter {
    fn QueryInterface(&self, iid: *const Guid, out: *mut *mut u8) -> i32 {
        let iid = unsafe { &*iid };
        if !same(iid, &Calls::ICounter::IID) && !same(iid, &Calls::IUnknown::IID) {
            unsafe { *out = core::ptr::null_mut() };
            return 0x80004002u32 as i32;
        }
        self.refs.set(self.refs.get() + 1);
        unsafe { *out = self as *const Self as *mut u8 };
        0
    }

    fn AddRef(&self) -> u32 {
        self.refs.set(self.refs.get() + 1);
        self.refs.get()
    }

    fn Release(&self) -> u32 {
        self.refs.set(self.refs.get() - 1);
        self.refs.get()
    }
}

impl Calls::ICounterInterface for Counter {
    fn add(&self, n: u32) -> u32 {
        self.sum.set(self.sum.get() + n);
        self.sum.get()
    }

    fn total(&self) -> u32 {
        self.sum.get()
    }

    fn range(&self) -> Calls::Span {
        Calls::Span { lo: self.refs.get(), hi: self.sum.get() }
    }

    fn span(&self) -> *mut Calls::Span {
        self.refs.as_ptr().cast()
    }
}

#[repr(C)]
struct Square {
    shape: Calls::Shape,
    side: Cell<f32>,
}

impl Calls::ShapeInterface for Square {
    fn destroy(&self) {
        self.side.set(0.0);
    }

    fn area(&self, scale: f32) -> f32 {
        self.side.get() * self.side.get() * scale
    }

    fn bounds(&self) -> Calls::Span {
        Calls::Span { lo: 0, hi: self.side.get() as u32 }
    }
}

fn same(a: &Guid, b: &Guid) -> bool {
    a.data1 == b.data1 && a.data2 == b.data2 && a.data3 == b.data3 && a.data4 == b.data4
}

#[cfg(all(windows, skry_oracle))]
unsafe extern "C" {
    fn skry_oracle_counter(at: *mut u8) -> *mut Calls::ICounter;
    fn skry_oracle_square(at: *mut u8, side: f32) -> *mut Calls::Shape;
}

/// Calls C++ built for MSVC's ABI.
#[cfg(all(windows, skry_oracle))]
fn against_msvc() {
    let mut counter_at = [0u128; 2];
    let c = unsafe { &*skry_oracle_counter(counter_at.as_mut_ptr().cast()) };
    unsafe {
        c.add(2);
        assert!(c.add(3) == 5 && c.total() == 5);
        let span = c.range();
        assert!(span.lo == 1 && span.hi == 5);
        assert!((*c.span()).hi == 5);
    }
    let mut square_at = [0u128; 2];
    let square = unsafe { skry_oracle_square(square_at.as_mut_ptr().cast(), 3.0) };
    let s = unsafe { &*square };
    assert!(s.area(2.0) == 18.0 && s.bounds().hi == 3);
    let t = unsafe { &mut *square.cast::<Calls::Tile>() };
    assert!(t.side == 3.0 && t.area(2.0) == 18.0 && t.bounds().hi == 3);
}

fn main() {
    unsafe {
        assert!(Calls::processId() != 0);
        assert!(Calls::processId_find().is_some());

        let mut text = [0u8; 32];
        Calls::format()(text.as_mut_ptr(), c"%d-%s".as_ptr(), 42, c"x".as_ptr());
        assert!(&text[..5] == b"42-x\0");

        #[cfg(windows)]
        {
            assert!(Calls::MulDiv(10, 6, 3) == 20);
            assert!(Calls::VerSetConditionMask(0, 1, 3) == 0x8000000000000003);
            assert!(*Calls::NlsAnsiCodePage() != 0);

            let kernel = Calls::Kernel::load(Calls::module(c"kernel32.dll".as_ptr()));
            assert!(kernel.GetCurrentProcessId() == Calls::processId());
            assert!(kernel.GetTickCount() != 0 && kernel.has_GetTickCount());
            // This program, which has no exports
            let none = Calls::Kernel::load(core::ptr::null_mut());
            assert!(!none.has_GetTickCount());
        }
    }

    let counter = Counter { com: Calls::ICounter::of::<Counter>(), refs: Cell::new(1), sum: Cell::new(0) };
    let c = &counter.com;
    unsafe {
        c.add(2);
        assert!(c.add(3) == 5 && c.total() == 5);
        let span = c.range();
        assert!(span.lo == 1 && span.hi == 5);
        assert!((*c.span()).hi == 5);
        let mut again: *mut u8 = core::ptr::null_mut();
        assert!(c.QueryInterface(&Calls::IUnknown::IID, &mut again) == 0 && again == c as *const _ as *mut u8);
        assert!(c.Release() == 1);
        let other = Guid { data1: 1, data2: 2, data3: 3, data4: [4, 0, 0, 0, 0, 0, 0, 0] };
        assert!(c.QueryInterface(&other, &mut again) != 0 && again.is_null());
    }

    let square = Square { shape: Calls::Shape::of::<Square>(), side: Cell::new(3.0) };
    let s = &square.shape;
    assert!(s.area(2.0) == 18.0 && s.bounds().hi == 3);
    let tile = unsafe { &mut *(&raw const square.shape as *mut Calls::Corner) };
    assert!(tile.area(2.0) == 18.0 && tile.bounds().hi == 3);
    assert!(unsafe { tile.area_find()(tile, 1.0) } == 9.0);
    s.destroy();
    assert!(square.side.get() == 0.0);

    #[cfg(all(windows, skry_oracle))]
    against_msvc();

    #[cfg(calls_loaded)]
    {
        assert!(missing::Missing::gone_find().is_none());
        assert!(missing::Missing::maybe().is_null());
        assert!(missing::Missing::nothing_find().is_null());
    }
}
