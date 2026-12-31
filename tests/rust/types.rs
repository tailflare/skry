//! Compiles the generated crate and tries each kind of type.

#![no_std]

use types::Example;

const _: () = assert!(Example::Flags_busy.0 == 0x101B && Example::Flags_enabled.on() && Example::Flags_top.0 == 0xF000);

// A big-endian struct's constant, read as usual
const _: () = assert!(Example::header.magic.get() == 5 && Example::header.order.get().0 == 0x304 && Example::header.wide.get() == 7);

// A type parameter no field uses takes no room
const _: () = assert!(size_of::<Example::Link<Example::Category, u8>>() == 1);

const _: () = assert!(Example::half.0 == 0xBE00 && Example::halves.big.get().0 == 0x3E00 && Example::tile.0.0 == 0x4200);

pub fn example_use() -> i64 {
    let mut flags = Example::Flags::default();
    flags.set_level(5);
    flags.set_job(Example::Job::b);
    let tagged: Example::Tagged = Example::Tagged_Value::float(1.0).into();
    let held = match tagged.get() {
        Some(Example::Tagged_Value::float(f)) => f,
        _ => 0.0,
    };
    static THREE: [u32; 3] = [1, 2, 3];
    let builtins = Example::Builtins {
        items: (&THREE).into(),
        name: skry::Str::NULL,
        hp: Some(3).into(),
        wide: None.into(),
        done: Example::Fail::default(),
        got: Err(Example::Fail::busy).into(),
    };
    let text = Example::Text { s: "hi".into(), n: 0 };
    let window = Example::none;
    let mut generics: Example::UsesGenerics = unsafe { core::mem::zeroed() };
    generics.ring.items[7] = 1;
    let sum: u32 = builtins.items.iter().sum();
    let got = match builtins.got.get() {
        Ok(_) => 0,
        Err(e) => e.0 as i64,
    };
    let joined = Example::Flags_top | Example::Flags_enabled;
    flags.level() as i64
        + joined.0 as i64
        + f32::from(Example::half) as i64
        + skry::Half::from(65520.0).0 as i64
        + flags.job().0 as i64
        + held as i64
        + got
        + Example::count as i64
        + Example::primes.len() as i64
        + Example::shelf.books[1].pages as i64
        + sum as i64
        + builtins.hp.get().unwrap_or(0) as i64
        + text.s.len() as i64
        + window.0 as i64
        + Example::origin.y as i64
        + Example::IID_Example.data4[7] as i64
        + Example::greeting.len() as i64
        + generics.ring.items[7] as i64
        + unsafe { Example::picked.payload.int } as i64
        + (Example::unset.tag == Example::Kind::none) as i64
}
