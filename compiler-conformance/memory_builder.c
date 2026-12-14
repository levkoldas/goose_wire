#include "../compiler/src/runtime/goose.h"

void memory_native_append(gs_rref out) {
    static const uint8_t bytes[31] = { 1 };
    gs_bld_append(out, bytes, sizeof bytes);
}
