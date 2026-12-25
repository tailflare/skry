/* Checks targets.skry's layouts and functions for each game on the platform. arm64 has none. */

#include <stdio.h>

#include "targets.h"

static int failed;

#define CHECK(c) \
    do { \
        if (!(c)) { \
            fprintf(stderr, "failed: %s, line %d\n", #c, __LINE__); \
            failed = 1; \
        } \
    } while (0)

#ifdef Trails_EACH

static uint64_t asked;

static void heal_any(uint32_t *hp, uint32_t amount) { *hp += amount; }

static uintptr_t locate(void *context, const char *name, const Game_At *where, uintptr_t *slot) {
    (void)context;
    (void)name;
    asked = where->address;
    return *slot = (uintptr_t)heal_any;
}

/* Code for each game, stamped out by the X-macro. */
#define TRY(T) \
    static void try_##T(uint64_t address) { \
        Game_Fighter_##T fighter = { .level = 1 }; \
        Game_Party_##T party = { .leader = &fighter, .size = 1 }; \
        Game_heal_##T(party.leader, 3); \
        CHECK(fighter.status.hp == 3 && asked == address); \
        Game_Status_rest_##T(&fighter.status, 2); \
        CHECK(fighter.status.hp == 5 && asked == address + (address >= 0x1000 ? 0x100 : 0x10)); \
        Game_Healer_treat_##T((Game_Healer *)&fighter.status, 1); \
        CHECK(fighter.status.hp == 6 && asked == address + (address >= 0x1000 ? 0x200 : 0x20)); \
    }
Trails_EACH(TRY)

#endif

int main(void) {
#ifdef Trails_EACH
    Game_At_set_locator(NULL, locate);
#endif
    Game_Plain plain = { 1 };
    CHECK(plain.a == 1);
#if defined(SKRY_WINDOWS_X64) || defined(SKRY_LINUX_X64) || defined(SKRY_MACOS_X64)
    SKRY_ASSERT(offsetof(Game_Status_Kai, mp) == 8, "Kai's mp");
    SKRY_ASSERT(offsetof(Game_Status_KaiJp, mp) == 16, "KaiJp's mp");
    SKRY_ASSERT(offsetof(Game_Status_Kuro, mp) == 12, "Kuro's mp");
    Game_New only_kuro = { 2 };
    CHECK(only_kuro.x == 2 && Game_Element_Kuro_wind == 2);
    try_Kai(0x1000);
    try_KaiJp(0x1000);
    try_Kuro(0x2000);
#elif defined(SKRY_WINDOWS_X86) || defined(SKRY_LINUX_X86)
    SKRY_ASSERT(offsetof(Game_Status_Cs2, mp) == 4, "Cs2's mp");
    try_Cs2(0x300);
    try_Cs1(0x300);
#endif
    if (!failed) puts("ok");
    return failed;
}
