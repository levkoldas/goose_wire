/* The binding header selects the actual exported Token carrier discovered in
   the compiler's output; this file defines no replacement Token layout.
   C11 sizeof/_Alignof/offsetof measure the C implementation's actual type.
   Packing semantics: https://gcc.gnu.org/onlinedocs/gcc/Structure-Layout-Pragmas.html */
#include "token_layout_binding.h"
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

_Static_assert(CHAR_BIT == 8, "Goose native byte model");
_Static_assert(sizeof(TOKEN_LAYOUT_CARRIER) == TOKEN_LAYOUT_EXPECTED_SIZE, "actual Token size");
_Static_assert(_Alignof(TOKEN_LAYOUT_CARRIER) == TOKEN_LAYOUT_EXPECTED_ALIGNMENT, "actual Token alignment");
_Static_assert(offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_KIND) == 0, "kind offset");
_Static_assert(offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_FLAGS) == 1, "flags offset");
_Static_assert(offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_RESERVED) == 2, "reserved offset");
_Static_assert(offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_NEXT) == 4, "next offset");
_Static_assert(offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_A) == 8, "a offset");
_Static_assert(offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_B) == 16, "b offset");
_Static_assert(offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_C) == 24, "c offset");

/* Outside the generated header's pack region: the actual carrier itself must
   permit embedding at byte offset one. No fixture pragma changes its layout. */
struct token_layout_embedded { uint8_t prefix; TOKEN_LAYOUT_CARRIER token; };
_Static_assert(offsetof(struct token_layout_embedded, token) == 1, "packed carrier needs no leading padding");
_Static_assert(sizeof(struct token_layout_embedded) == 33, "embedded native image has no tail padding");

static void token_layout_check(int ok, const char *why) {
    if (!ok) { fprintf(stderr, "token layout conformance: %s\n", why); exit(2); }
}

int main(int argc, char **argv) {
    goose_init(argc, argv);
    struct token_layout_embedded holder = { 0 };
    holder.prefix = 0xA7;
    /* Arbitrary carrier bits exercise every native field; this is an ABI
       witness, not publication of a semantically validated tape record. */
    holder.token.TOKEN_LAYOUT_FIELD_KIND = 0x12;
    holder.token.TOKEN_LAYOUT_FIELD_FLAGS = 0xA5;
    holder.token.TOKEN_LAYOUT_FIELD_RESERVED = 0x4567;
    holder.token.TOKEN_LAYOUT_FIELD_NEXT = 0x01234567;
    holder.token.TOKEN_LAYOUT_FIELD_A = UINT64_C(0x1122334455667788);
    holder.token.TOKEN_LAYOUT_FIELD_B = UINT64_C(0x8877665544332211);
    holder.token.TOKEN_LAYOUT_FIELD_C = UINT64_C(0xFEDCBA9876543210);
    TOKEN_LAYOUT_CARRIER result = TOKEN_LAYOUT_ROUNDTRIP(holder.token);
    token_layout_check(holder.prefix == 0xA7, "leading byte preserved");
    token_layout_check(result.TOKEN_LAYOUT_FIELD_KIND == holder.token.TOKEN_LAYOUT_FIELD_KIND &&
                       result.TOKEN_LAYOUT_FIELD_FLAGS == holder.token.TOKEN_LAYOUT_FIELD_FLAGS &&
                       result.TOKEN_LAYOUT_FIELD_RESERVED == holder.token.TOKEN_LAYOUT_FIELD_RESERVED &&
                       result.TOKEN_LAYOUT_FIELD_NEXT == UINT32_C(0x01234568) &&
                       result.TOKEN_LAYOUT_FIELD_A == holder.token.TOKEN_LAYOUT_FIELD_A &&
                       result.TOKEN_LAYOUT_FIELD_B == holder.token.TOKEN_LAYOUT_FIELD_B &&
                       result.TOKEN_LAYOUT_FIELD_C == holder.token.TOKEN_LAYOUT_FIELD_C,
                       "separate-translation-unit native carrier roundtrip");
    TOKEN_LAYOUT_CARRIER records[2] = { holder.token, result };
    size_t stride = (size_t)((const unsigned char *)&records[1] - (const unsigned char *)&records[0]);
    token_layout_check(stride == TOKEN_LAYOUT_EXPECTED_SIZE, "native Token array stride");
    uint16_t endian = 1;
    printf("{\"sizeof\":%zu,\"alignof\":%zu,\"array_stride\":%zu,"
           "\"embedded_offset\":%zu,\"uint64_scalar_alignment\":%zu,"
           "\"packed_access_u64_alias_alignment\":%zu,\"pointer_bits\":%zu,"
           "\"byte_order\":\"%s\",\"field_offsets\":[%zu,%zu,%zu,%zu,%zu,%zu,%zu],"
           "\"abi_roundtrip\":\"passed\"}\n",
           sizeof(TOKEN_LAYOUT_CARRIER), _Alignof(TOKEN_LAYOUT_CARRIER), stride,
           offsetof(struct token_layout_embedded, token), _Alignof(uint64_t), _Alignof(gs_u64),
           sizeof(void *) * CHAR_BIT, *(const unsigned char *)&endian ? "little" : "big",
           offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_KIND),
           offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_FLAGS),
           offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_RESERVED),
           offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_NEXT),
           offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_A),
           offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_B),
           offsetof(TOKEN_LAYOUT_CARRIER, TOKEN_LAYOUT_FIELD_C));
    goose_exit();
    return 0;
}
