//! Checks targets.skry's layouts and functions for each game on the platform. arm64 has none.

use core::sync::atomic::{AtomicU64, Ordering};

use games::Game;

static ASKED: AtomicU64 = AtomicU64::new(0);

unsafe extern "C" fn heal_any(hp: *mut u32, amount: u32) {
    unsafe { *hp += amount };
}

unsafe extern "C" fn locate(_context: *mut core::ffi::c_void, _name: *const core::ffi::c_char, at: *const Game::At, slot: *mut usize) -> usize {
    unsafe {
        ASKED.store((*at).address, Ordering::Relaxed);
        *slot = heal_any as *const () as usize;
        *slot
    }
}

/// Code for each game, from the macro. Unused on arm64.
#[allow(unused_macros)]
macro_rules! try_game {
    ($g:ident) => {
        #[allow(non_snake_case)]
        mod $g {
            use super::*;
            use games::Game::Trails::$g as G;

            pub fn run(address: u64) {
                let mut fighter = G::Fighter { level: 1, ..unsafe { core::mem::zeroed() } };
                let party = G::Party { leader: &raw mut fighter, size: 1 };
                G::heal(party.leader, 3);
                assert!(fighter.status.hp == 3 && ASKED.load(Ordering::Relaxed) == address);
                fighter.status.rest(2);
                assert!(fighter.status.hp == 5 && ASKED.load(Ordering::Relaxed) == address + if address >= 0x1000 { 0x100 } else { 0x10 });
            }
        }
    };
}
games::Trails_each!(try_game);

fn main() {
    unsafe { Game::At_set_locator(core::ptr::null_mut(), locate) };
    let plain = Game::Plain { a: 1 };
    assert!(plain.a == 1);
    #[cfg(target_arch = "x86_64")]
    {
        const _: () = assert!(core::mem::offset_of!(Game::Status_Kai, mp) == 8);
        const _: () = assert!(core::mem::offset_of!(Game::Trails::Kuro::Status, mp) == 12);
        const _: () = assert!(core::mem::offset_of!(Game::Status_KaiJp, mp) == 16);
        let only_kuro = Game::New { x: 2 };
        assert!(only_kuro.x == 2 && Game::Element_Kuro::wind.0 == 2);
        Kai::run(0x1000);
        KaiJp::run(0x1000);
        Kuro::run(0x2000);
    }
    #[cfg(target_arch = "x86")]
    {
        const _: () = assert!(core::mem::offset_of!(Game::Status_Cs2, mp) == 4);
        Cs2::run(0x300);
        Cs1::run(0x300);
    }
    println!("ok");
}
