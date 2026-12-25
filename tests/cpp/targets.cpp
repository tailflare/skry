// Checks targets.skry's layouts and functions for each game on the platform. arm64 has none.

#include "check.hpp"
#include "targets.hpp"

#ifdef Trails_EACH

static uint64_t asked;

static void heal_any(uint32_t *hp, uint32_t amount) { *hp += amount; }

static uintptr_t locate(void *, const char *, const Game::At *where, uintptr_t *slot) {
    asked = where->address;
    return *slot = reinterpret_cast<uintptr_t>(heal_any);
}

// Code for each game, from the X-macro
#define TRY(T) \
    static void try_##T(uint64_t address) { \
        Game::Fighter_##T fighter{}; \
        fighter.level = 1; \
        Game::Party_##T party = { &fighter, 1 }; \
        Game::heal_##T(party.leader, 3); \
        CHECK(fighter.status.hp == 3 && asked == address); \
        fighter.status.rest(2); \
        CHECK(fighter.status.hp == 5 && asked == address + (address >= 0x1000 ? 0x100 : 0x10)); \
        reinterpret_cast<Game::Healer *>(&fighter.status)->treat_##T(1); \
        CHECK(fighter.status.hp == 6 && asked == address + (address >= 0x1000 ? 0x200 : 0x20)); \
    }
Trails_EACH(TRY)

#endif

int main() {
#ifdef Trails_EACH
    Game::At::set_locator(nullptr, locate);
#endif
    Game::Plain plain = { 1 };
    CHECK(plain.a == 1);
#if defined(SKRY_WINDOWS_X64) || defined(SKRY_LINUX_X64) || defined(SKRY_MACOS_X64)
    static_assert(offsetof(Game::Status_Kai, mp) == 8, "Kai's mp");
    static_assert(offsetof(Game::Status_KaiJp, mp) == 16, "KaiJp's mp");
    static_assert(offsetof(Game::Status_Kuro, mp) == 12, "Kuro's mp");
    Game::New only_kuro = { 2 };
    CHECK(only_kuro.x == 2 && int(Game::Element_Kuro::wind) == 2);
    try_Kai(0x1000);
    try_KaiJp(0x1000);
    try_Kuro(0x2000);
#elif defined(SKRY_WINDOWS_X86) || defined(SKRY_LINUX_X86)
    static_assert(offsetof(Game::Status_Cs2, mp) == 4, "Cs2's mp");
    try_Cs2(0x300);
    try_Cs1(0x300);
#endif
    return done();
}
