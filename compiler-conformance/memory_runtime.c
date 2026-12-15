/* Allocator-source conformance, shared by standalone and runtime-object builds. */
#define GS_NEED_THREADS 1
#define GS_STACK_RESERVE (64u << 20)
#define GS_STACK_GAP (64u << 10)
#ifdef MEMORY_RUNTIME_OBJECT
#define GS_RUNTIME_OBJECT 1
#define GS_SEPARATE_RUNTIME 1
#endif
#include "../compiler/src/runtime/runtime.h"
#ifndef GS_RUNTIME_OBJECT
#pragma pack(push, 1)
typedef struct { uint8_t *base; int64_t len; } gs_rhdr;
typedef struct { gs_rhdr *hdr; gs_stack *stk; } gs_rref;
typedef struct { uint8_t *data; int64_t len; } sl_u8;
#pragma pack(pop)
#endif
#include "../compiler/src/runtime/runtime_ext.h"
#if !defined(GS_SEPARATE_RUNTIME) || defined(GS_RUNTIME_OBJECT)
#include "../compiler/src/runtime/runtime_impl.h"
#include "../compiler/src/runtime/runtime_threads.h"
#include "../compiler/src/runtime/runtime_os.h"
#endif
#ifndef GS_RUNTIME_OBJECT
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#endif
void memory_native_append(gs_rref out);

static void memory_check(int ok, const char *why) {
    if (!ok) { fprintf(stderr, "memory conformance: %s\n", why); exit(2); }
}

static gs_memory_stats memory_snapshot(uint64_t live, uint64_t peak) {
    gs_memory_stats s;
    gs_memory_stats_read(&s);
    memory_check(s.live_bytes == live, "actual simultaneous live allocation");
#if GS_STACK_STATS
    memory_check(s.peak_available && s.peak_bytes == peak, "exact simultaneous peak");
    memory_check(!s.peak_unavailable_reason, "measured peak has no unavailable reason");
#else
    (void)peak;
    memory_check(!s.peak_available && s.peak_unavailable_reason, "disabled peak unavailable");
#endif
#ifdef _WIN32
    memory_check(s.commit_available && !s.commit_unavailable_reason, "native commit available");
    memory_check(s.writable_bytes == s.committed_bytes, "Windows writable committed pages");
    memory_check(s.retained_committed_bytes <= s.committed_bytes, "retained suffix subset");
#else
    memory_check(!s.commit_available && s.commit_unavailable_reason, "POSIX commit unavailable");
    memory_check(s.committed_bytes == 0, "POSIX does not invent commit");
    memory_check(s.writable_bytes == s.usable_bytes, "POSIX writable reservation not RSS");
#endif
    uint64_t live_sum = 0, usable_sum = 0, highwater_sum = 0;
    for (uint64_t i = 0; i < s.region_count; i++) {
        gs_region_memory_stats region;
        gs_region_stats_read((int64_t)i, &region);
        live_sum += region.live_bytes;
        usable_sum += region.usable_bytes;
        highwater_sum += region.highwater_bytes;
        memory_check(region.usable_bytes >= region.live_bytes, "region owns live extent");
        memory_check(region.virtual_bytes > region.usable_bytes, "region includes its guard gap");
        for (uint64_t j = 0; j < i; j++) {
            gs_region_memory_stats other;
            gs_region_stats_read((int64_t)j, &other);
            memory_check(region.base + region.virtual_bytes <= other.base ||
                         other.base + other.virtual_bytes <= region.base,
                         "capacity sums use disjoint allocator reservations");
        }
#if GS_STACK_STATS
        memory_check(region.highwater_available && region.highwater_bytes >= region.live_bytes,
                     "actual source-observed region highwater");
        memory_check(region.previously_used_suffix_bytes == region.highwater_bytes - region.live_bytes,
                     "historical suffix is not relabeled physical retention");
#else
        memory_check(!region.highwater_available, "disabled region highwater unavailable");
#endif
    }
    memory_check(live_sum == s.live_bytes && usable_sum == s.usable_bytes,
                 "aggregate current bytes equal nonoverlapping region sum");
#if GS_STACK_STATS
    memory_check(highwater_sum == s.region_highwater_sum_bytes &&
                 (!s.region_count || highwater_sum >= s.peak_bytes),
                 "independent region maxima are distinct from simultaneous peak");
#endif
    return s;
}

static void memory_copy_phase(void) {
    uint8_t source[512], destination[512];
    for (size_t i = 0; i < sizeof source; i++) source[i] = (uint8_t)i;
    gs_copy_stats before, after;
    gs_copy_stats_read(&before);
    gs_memcpy(destination, source, 17);
    gs_memcpy(destination, source, 257);
    GS_MEMCPY(destination, source, 13);
    GS_MEMMOVE(destination + 1, destination, 19);
    gs_memcpy(NULL, NULL, 0);
    gs_memmove(NULL, NULL, 0);
    gs_copy_stats_read(&after);
    memory_check(destination[1] == 0 && destination[19] == 18, "copy/move bytes are real");
#if GS_STACK_STATS
    memory_check(after.available && after.copy_bytes - before.copy_bytes == 287,
                 "each requested copy byte counted once, including optimized partition boundaries");
    memory_check(after.move_bytes - before.move_bytes == 19, "overlapping moves count requested width");
    memory_check(gs_bulk_copy_bytes() == after.copy_bytes && gs_bulk_move_bytes() == after.move_bytes,
                 "Goose-callable phase counters match native snapshot");
#else
    memory_check(!after.available, "disabled copies explicitly unavailable");
#endif
}

int main(int argc, char **argv) {
    gs_rt_init(argc, argv, 2, 3, 0);
    gs_stack global;
    gs_stack_init(&global);
    uint8_t *a = GS(0)->top, *b = GS(1)->top, *g = global.top;
    gs_memory_stats initial = memory_snapshot(0, 0);
    memory_check(initial.virtual_bytes == 3 * (GS_STACK_RESERVE + GS_STACK_GAP),
                 "actual reservations include guard gaps");
    memory_check(initial.usable_bytes == 3 * GS_STACK_RESERVE, "usable reservations exclude gaps");
    memory_copy_phase();
    GS_STACK_ADD(GS(0)->top, 8197);
    memset(a, 1, 8197);
    memory_snapshot(8197, 8197);
    /* Cached updates count once; publication and reload count zero times. */
    uint8_t *cached = GS(0)->top;
    GS_STACK_ADD(cached, 4096);
    GS(0)->top = cached;
    memory_snapshot(12293, 12293);
    GS_STACK_SET(cached, a + 1);
    GS(0)->top = cached;
    memory_snapshot(1, 12293);
    gs_rhdr header = { g, 0 };
    gs_rref out = { &header, &global };
    gs_copy_stats native_before, native_after;
    gs_copy_stats_read(&native_before);
    memory_native_append(out);
    memory_check(header.len == 31, "native builder appends bytes");
    memory_check(gs_bld_capacity_bytes(out) == 31, "builder allocator-pointer capacity");
    gs_copy_stats_read(&native_after);
#if GS_STACK_STATS
    memory_check(native_after.copy_bytes - native_before.copy_bytes == 31,
                 "separately compiled native builder participates in copy counters");
#endif
    memory_snapshot(32, 12293);
    GS_STACK_SET(global.top, g + 20000);
    memory_snapshot(20001, 20001);
    GS_STACK_SET(global.top, g);
    GS_STACK_ADD(GS(1)->top, 15000);
    memory_snapshot(15001, 20001); /* Not the sum of separate stack peaks. */
    GS_STACK_SET(GS(1)->top, b);
    int64_t nodes = 0;
    gs_spans_free(b, &nodes, &GS(1)->top, 2, 3);
    memory_check(nodes > 0, "span allocator actually allocates nodes");
    memory_snapshot(1 + (uint64_t)nodes * GS_SPAN_NODE, 20001);
    GS_STACK_SET(GS(1)->top, b);
    GS_STACK_SET(GS(0)->top, a + (4u << 20));
    memset(a, 7, 4u << 20);
    memory_snapshot(4u << 20, 4u << 20);
    GS_STACK_SET(GS(0)->top, a + 1);
    gs_memory_stats retained = memory_snapshot(1, 4u << 20);
#ifdef _WIN32
    SYSTEM_INFO system;
    GetSystemInfo(&system);
    size_t page = system.dwPageSize;
    memory_check(retained.retained_committed_bytes > 0, "retained commit after rewind");
    memory_check(VirtualFree(a + page, page, MEM_DECOMMIT) != 0, "decommit internal hole");
    gs_memory_stats hole = memory_snapshot(1, 4u << 20);
    memory_check(hole.committed_bytes + page == retained.committed_bytes,
                 "actual commit excludes holes below the commit watermark");
#endif
    memory_check(gs_trim_memory(), "trim succeeds");
    gs_memory_stats trimmed = memory_snapshot(1, 4u << 20);
    memory_check(trimmed.virtual_bytes == retained.virtual_bytes, "trim retains reservation");
#ifdef _WIN32
    memory_check(trimmed.retained_committed_bytes == 0, "trim returns unused suffix commit");
#endif
    memory_check(a[0] == 7, "trim preserves live byte");
    GS_STACK_SET(GS(0)->top, a);
    gs_memory_stats cleaned = memory_snapshot(0, 4u << 20);
    memory_check(cleaned.usable_bytes == initial.usable_bytes,
                 "cleanup retains actual reserved backing capacity");
#if GS_STACK_STATS
    memory_check(cleaned.region_highwater_sum_bytes == (4u << 20) + 35000 &&
                 cleaned.previously_used_suffix_bytes == cleaned.region_highwater_sum_bytes,
                 "region highwaters survive cleanup without inventing live buffer capacity");
    gs_rhdr phase_header = { g, 0 };
    gs_rref phase_out = { &phase_header, &global };
    gs_memory_snapshot_json(phase_out);
    int64_t json_length = phase_header.len;
    uint8_t nul = 0;
    gs_bld_append(phase_out, &nul, 1);
    memory_check(json_length > 0 && g[json_length - 1] == '}', "phase snapshot is one JSON object");
    memory_check(strstr((const char *)g, "\"data_stack_live_bytes\":0") != NULL,
                 "cleanup snapshot excludes its own subsequent JSON append");
    memory_check(strstr((const char *)g, "\"snapshot_scope\":\"calling_thread_before_snapshot_output_append\"") != NULL,
                 "phase snapshot declares its actual observation boundary");
    fputs("memory phase snapshot: ", stdout);
    fwrite(g, 1, (size_t)json_length, stdout);
    fputc('\n', stdout);
    GS_STACK_SET(global.top, g);
    memory_snapshot(0, 4u << 20);
#endif
    gs_stack_stats(2);
    gs_rt_stop();
    gs_memory_stats released = memory_snapshot(0, 4u << 20);
    memory_check(released.virtual_bytes == 0, "release removes reservations");
    gs_aligned_free(gs_stks);
    gs_stks = NULL;
    puts("memory runtime conformance passed");
    return 0;
}
#endif
