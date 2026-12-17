//! Uses skry_rt from Rust, through its generated crate and its Rust library. The argument is the library to load.

use core::ffi::c_void;

use skryrt::SkryRt::{self, Status, Value};
use skry::{Opt, Slice, Str};

#[repr(C)]
struct Point {
    x: i32,
    y: f32,
}

const SOURCE: &str = "namespace T;
[Locates, On(fn)] attribute At { n: u32 }
struct Point { x: i32, y: f32 }
const origin: Point = { x: 3, y: -1.5 };
[At(2)] fn add(a: i32, b: i32) i32;
";

extern "C" fn add(a: i32, b: i32) -> i32 {
    a + b
}

/// Finds `add` by its `At`'s number.
struct Finder;

impl SkryRt::Locator_Impl for Finder {
    fn locate(&mut self, unit: SkryRt::Unit, decl: Str, attribute: u32) -> usize {
        let mut v = Value { type_: SkryRt::Type(0), address: 0, count: Opt::none() };
        let mut n = 0u64;
        unsafe {
            if unit.argument(decl, attribute, Str::new("n"), &mut v) != Status::ok || unit.uint(v, &mut n) != Status::ok {
                return 0;
            }
        }
        if n == 2 { add as *const () as usize } else { 0 }
    }
}

#[cfg(windows)]
#[link(name = "kernel32")]
unsafe extern "system" {
    fn LoadLibraryW(name: *const u16) -> *mut c_void;
}

#[cfg(unix)]
unsafe extern "C" {
    fn dlopen(name: *const core::ffi::c_char, flags: i32) -> *mut c_void;
}

/// Loads the library at `path`, so `skry.find` can find it by name.
fn preload(path: &str) {
    #[cfg(windows)]
    let lib = {
        let wide: Vec<u16> = path.encode_utf16().chain([0]).collect();
        unsafe { LoadLibraryW(wide.as_ptr()) }
    };
    #[cfg(unix)]
    let lib = {
        let c = std::ffi::CString::new(path).unwrap();
        unsafe { dlopen(c.as_ptr(), 2) }
    };
    assert!(!lib.is_null(), "{path} loads");
}

/// Runs `f` on this thread, parking until it's woken.
fn block_on<F: core::future::Future>(f: F) -> F::Output {
    struct Unpark(std::thread::Thread);
    impl std::task::Wake for Unpark {
        fn wake(self: std::sync::Arc<Self>) {
            self.0.unpark();
        }
    }
    let waker = std::task::Waker::from(std::sync::Arc::new(Unpark(std::thread::current())));
    let mut cx = std::task::Context::from_waker(&waker);
    let mut f = core::pin::pin!(f);
    loop {
        if let std::task::Poll::Ready(out) = f.as_mut().poll(&mut cx) {
            return out;
        }
        std::thread::park();
    }
}

/// Tests the Rust library: promises settled by another thread, and owners.
fn library(rt: SkryRt::Runtime) {
    let (p, r) = skry_rt::make::<u32>(rt).unwrap();
    // A resolver can go to any thread
    struct Sending(SkryRt::Resolver);
    unsafe impl Send for Sending {}
    impl Sending {
        fn get(self) -> SkryRt::Resolver {
            self.0
        }
    }
    let sending = Sending(r);
    let settler = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(20));
        skry_rt::resolve(sending.get(), 7u32);
    });
    assert_eq!(block_on(skry_rt::wait(p)), Ok(7));
    settler.join().unwrap();

    let (d, r) = skry_rt::make_done(rt).unwrap();
    skry_rt::explain(rt, "NotFound", "no apple");
    unsafe { r.fail(skry::Failure::internal) };
    assert_eq!(block_on(skry_rt::wait(d)), Err(skry::Failure::internal));
    assert_eq!(skry_rt::explanation(rt, "NotFound"), "no apple");
    assert_eq!(skry_rt::explanation(rt, "NotFound"), "");

    // Dropping it early cancels its promise
    let (p, r) = skry_rt::make::<u32>(rt).unwrap();
    drop(skry_rt::wait(p));
    assert!(unsafe { r.cancelled() });
    skry_rt::resolve(r, 1u32);

    let mut owner = SkryRt::Owner { calls: 0, parent: core::ptr::null_mut() };
    let mut child = SkryRt::Owner { calls: 0, parent: &raw mut owner };
    {
        let entered = unsafe { skry_rt::Entered::new(&raw mut child) };
        assert!(entered.is_some() && owner.calls == 1);
    }
    unsafe { rt.close(&raw mut owner) };
    assert!(unsafe { skry_rt::Entered::new(&raw mut child) }.is_none() && child.calls == 0);
}

fn main() {
    preload(&std::env::args().nth(1).expect("skry_rt's path"));
    unsafe {
        let rt = SkryRt::runtime();
        assert!(!rt.is_null());
        let sources = [SkryRt::Source { path: Str::new("t.skry"), text: Str::new(SOURCE), library: Str::NULL, is_private: false, is_outside: false }];
        let mut problems = Str::NULL;
        let unit = rt.load(Slice::new(&sources), Slice::new(&[]), &mut problems);
        assert!(!unit.is_null(), "{}", &*problems);

        let mut point = SkryRt::Type(0);
        assert!(unit.type_named(Str::new("T.Point"), &mut point) == Status::ok);
        assert!(unit.size_of(point) == size_of::<Point>());

        let mut p = Point { x: 7, y: 2.5 };
        let v = Value { type_: point, address: &raw mut p as usize, count: Opt::none() };
        let mut field = v;
        let mut n = 0i64;
        assert!(unit.field(v, Str::new("x"), &mut field) == Status::ok);
        assert!(unit.int(field, &mut n) == Status::ok && n == 7);
        assert!(unit.set_int(field, 9) == Status::ok && p.x == 9);
        assert!(p.y == 2.5);

        let mut origin = v;
        let mut y = 0f64;
        assert!(unit.constant(Str::new("T.origin"), &mut origin) == Status::ok);
        assert!(unit.field(origin, Str::new("y"), &mut field) == Status::ok);
        assert!(unit.float(field, &mut y) == Status::ok && y == -1.5);

        let mut finder = Finder;
        assert!(rt.set_locator(Str::new("At"), SkryRt::Locator::from(&mut finder)) == Status::ok);
        let mut f = SkryRt::Function::NULL;
        let (mut a, mut b, mut sum) = (40i32, 2i32, 0i32);
        let args: [*mut c_void; 2] = [(&raw mut a).cast(), (&raw mut b).cast()];
        assert!(unit.function(Str::new("T.add"), &mut f) == Status::ok);
        assert!(f.call(args.as_ptr(), (&raw mut sum).cast()) == Status::ok && sum == 42);

        library(rt);
        rt.drop();
    }
    println!("ok");
}
