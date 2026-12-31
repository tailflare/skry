/* Compiles the generated header, so its asserts hold, and uses a little of each kind of type. */

#include <stddef.h>
#include "types.h"

_Static_assert(Example_Flags_busy == 0x101B, "a bitfield's constant is its number");
_Static_assert(Example_Flags_enabled == 1, "an alias is its bit");
_Static_assert(Example_Flags_top == 0xF000, "a mask is its number");

// 32-bit Linux aligns a field of 8 bytes to 4
struct wide_after_byte { char byte; uint64_t wide; };
_Static_assert(sizeof(Example_Header) == (offsetof(struct wide_after_byte, wide) == 4 ? 44 : 48), "a big-endian struct is as big as another");

int example_use(void) {
    if (Skry_Half_get(Example_half) != -1.5f || Skry_Half_of(65520).bits != 0x7C00 || Skry_Big_f16_get(Example_halves.big).bits != 0x3E00) return -1;
    Example_Flags flags = 0;
    flags = Example_Flags_set_level(flags, 5);
    Example_Tagged tagged = { Example_Kind_float, { .float_ = 1.0 } };
    Example_Builtins builtins = { 0 };
    builtins.got.error = Example_Fail_busy;
    builtins.hp = (Skry_Opt_u32)SKRY_SOME(3);
    static const uint32_t three[] = { 1, 2, 3 };
    builtins.items = (Skry_Slice_cu32)SKRY_ITEMS(three);
    Example_Text text = { .s = SKRY_TEXT("hi") };
    Example_Work work = { .tag = Example_WorkKind_idle };
    text.s = Skry_String_from(text.s.len == 2 ? "abc" : NULL);
    return Example_Flags_level(flags) + (int)*Example_Tagged_as_float(&tagged) + (Example_Tagged_as_int(&tagged) != NULL) + (int)builtins.got.error + (int)Example_count + (int)Example_primes.len + (int)Example_shelf.books.ptr[1].pages + (int)builtins.items.len + (int)builtins.hp.value + (int)text.s.len + (int)Example_picked.int_ + (Example_unset.tag == Example_Kind_none) + (Example_Work_as_run(&work) == NULL) + (int)Skry_Big_u32_get(Example_header.magic) + (int)Skry_Big_Example_Order_get(Example_header.order);
}
