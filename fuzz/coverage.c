/* Clang SanitizerCoverage trace-pc-guard callback protocol:
 * https://clang.llvm.org/docs/SanitizerCoverage.html#tracing-pcs-with-guards
 * Original implementation: a collision-free, per-process shared edge bitset.
 * Compile this translation unit WITHOUT -fsanitize-coverage.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>

enum { HEADER_BYTES = 32, BITMAP_BYTES = 1048576 };
static unsigned char *shared;
static uint32_t guards;
static int initialized;

static void coverage_error(const char *message) {
    fprintf(stderr, "native coverage error: %s\n", message);
    _Exit(86);
}

/* Explicit little-endian header, independent of host C struct padding. */
static void store32(unsigned offset, uint32_t value) {
    for (unsigned i = 0; i < 4; ++i) shared[offset + i] = (unsigned char)(value >> (8 * i));
}

void __sanitizer_cov_trace_pc_guard_init(uint32_t *start, uint32_t *stop) {
    if (start == stop || *start) return;
    if (!initialized) {
        initialized = 1;
        const char *path = getenv("GOOSE_FUZZ_COVERAGE");
        if (path) {
            int fd = open(path, O_RDWR);
            if (fd < 0) coverage_error("cannot open feedback file");
            struct stat info;
            if (fstat(fd, &info) != 0 || info.st_size != HEADER_BYTES + BITMAP_BYTES)
                coverage_error("feedback file has incorrect size");
            void *mapping = mmap(NULL, HEADER_BYTES + BITMAP_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
            if (mapping == MAP_FAILED) coverage_error("cannot map feedback file");
            if (close(fd) != 0) coverage_error("cannot close feedback descriptor");
            shared = mapping;
            memcpy(shared, "GSCOV001", 8);
            store32(8, 1);
            store32(12, HEADER_BYTES);
            store32(16, BITMAP_BYTES * 8);
        }
    }
    for (uint32_t *guard = start; guard != stop; ++guard) {
        if (guards == BITMAP_BYTES * 8) coverage_error("edge capacity exceeded; no hashed fallback");
        *guard = ++guards;
    }
    if (shared) store32(20, guards);
}

void __sanitizer_cov_trace_pc_guard(uint32_t *guard) {
    if (!shared || !*guard) return;
    uint32_t edge = *guard - 1;
    /* Atomics also make feedback safe if the native runtime starts workers. */
    __atomic_fetch_or(shared + HEADER_BYTES + edge / 8, (unsigned char)(1u << (edge % 8)), __ATOMIC_RELAXED);
}
