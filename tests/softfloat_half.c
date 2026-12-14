#include <stdint.h>
#include <stdio.h>
#include "softfloat.h"

static void little(FILE *out, uint64_t value, unsigned size) {
    for (unsigned i = 0; i < size; ++i) fputc((int)((value >> (i * 8)) & 255), out);
}
int main(int argc, char **argv) {
    if (argc != 2) return 2;
    FILE *out = fopen(argv[1], "wb");
    if (!out) return 3;
    for (uint32_t pattern = 0; pattern < 65536; ++pattern) {
        float16_t half = { (uint16_t)pattern };
        float32_t single = f16_to_f32(half);
        float64_t wide = f16_to_f64(half);
        float16_t narrow = f64_to_f16(wide);
        little(out, single.v, 4);
        little(out, wide.v, 8);
        little(out, narrow.v, 2);
        fputc(((pattern & 0x7c00) == 0x7c00 && (pattern & 0x03ff)) ? 0 : 1, out);
    }
    if (ferror(out)) { fclose(out); return 4; }
    return fclose(out) == 0 ? 0 : 5;
}
