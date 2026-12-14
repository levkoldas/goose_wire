/* Native OS bridge behavior; the real compiler is supplied by the driver. */
#define GS_NEED_THREADS 1
#include "../compiler/src/runtime/runtime.h"
#pragma pack(push, 1)
typedef struct { uint8_t *base; int64_t len; } gs_rhdr;
typedef struct { gs_rhdr *hdr; gs_stack *stk; } gs_rref;
typedef struct { uint8_t *data; int64_t len; } sl_u8;
#pragma pack(pop)
#include "../compiler/src/runtime/runtime_ext.h"
#include "../compiler/src/runtime/runtime_impl.h"
#include "../compiler/src/runtime/runtime_threads.h"
#include "../compiler/src/runtime/runtime_os.h"

static void require(int ok, const char *message) {
    if (!ok) { fprintf(stderr, "validation conformance: %s\n", message); exit(2); }
}
static sl_u8 text(const char *value) { return (sl_u8){(uint8_t *)value, (int64_t)strlen(value)}; }
typedef struct { gs_rhdr header; gs_stack stack; } buffer;
static gs_rref make_buffer(buffer *value, size_t capacity) {
    memset(value, 0, sizeof *value);
    value->header.base = (uint8_t *)calloc(1, capacity);
    require(value->header.base != NULL, "allocating bounded fixture buffer");
    value->stack.top = value->header.base;
    return (gs_rref){&value->header, &value->stack};
}
static void reset(buffer *value) { value->header.len = 0; value->stack.top = value->header.base; }
static char *string(buffer *value) { value->header.base[value->header.len] = 0; return (char *)value->header.base; }
static void put(const char *path, const char *source) {
    FILE *file = fopen(path, "wb"); require(file != NULL, "opening source");
    require(fwrite(source, 1, strlen(source), file) == strlen(source), "writing source");
    require(fclose(file) == 0, "closing source");
}
#define PARALLEL 12
typedef struct { const char *parent; char path[GS_OS_PATH_MAX]; pthread_barrier_t *barrier; } stage_job;
static void *stage_thread(void *argument) {
    stage_job *job = (stage_job *)argument;
    buffer directory, diagnostic;
    gs_rref d = make_buffer(&directory, GS_OS_PATH_MAX), e = make_buffer(&diagnostic, 8192);
    pthread_barrier_wait(job->barrier);
    require(gs_os_validation_stage(text(job->parent), d, e), string(&diagnostic));
    strcpy(job->path, string(&directory));
    free(directory.header.base); free(diagnostic.header.base);
    return NULL;
}
int main(int argc, char **argv) {
    /* This child is only an IO stress probe, never a substitute for the
       actual compiler success/failure checks below. */
    if (argc == 7 && !strcmp(argv[1], "check")) {
        require(!strcmp(argv[2], "flood ; $(must_not_execute)") &&
                !strcmp(argv[3], "--diagnostics") && !strcmp(argv[4], "json") &&
                !strcmp(argv[5], "--color") && !strcmp(argv[6], "never"), "literal child arguments");
        char bytes[65536]; memset(bytes, 'J', sizeof bytes);
        for (int i = 0; i < 40; i++) require(fwrite(bytes, 1, sizeof bytes, stdout) == sizeof bytes, "long stdout");
        memset(bytes, 'E', sizeof bytes);
        for (int i = 0; i < 40; i++) require(fwrite(bytes, 1, sizeof bytes, stderr) == sizeof bytes, "long stderr");
        return 37;
    }
    require(argc == 4, "arguments: COMPILER PACKAGE_ROOT SELF");
    buffer directory, diagnostic, json;
    gs_rref d = make_buffer(&directory, GS_OS_PATH_MAX);
    gs_rref e = make_buffer(&diagnostic, 8u << 20), j = make_buffer(&json, 8u << 20);
    pthread_t threads[PARALLEL]; stage_job jobs[PARALLEL]; pthread_barrier_t barrier;
    require(pthread_barrier_init(&barrier, NULL, PARALLEL) == 0, "parallel barrier");
    for (int i = 0; i < PARALLEL; i++) {
        jobs[i] = (stage_job){.parent = argv[2], .barrier = &barrier};
        require(pthread_create(&threads[i], NULL, stage_thread, &jobs[i]) == 0, "parallel stage thread");
    }
    for (int i = 0; i < PARALLEL; i++) require(pthread_join(threads[i], NULL) == 0, "joining stage thread");
    require(pthread_barrier_destroy(&barrier) == 0, "destroying barrier");
    for (int i = 0; i < PARALLEL; i++) {
        struct stat st; require(jobs[i].path[0] == '/' && stat(jobs[i].path, &st) == 0 &&
                               (st.st_mode & 0777) == 0700, "absolute private stage");
        for (int k = 0; k < i; k++) require(strcmp(jobs[i].path, jobs[k].path), "exclusive parallel stage");
        require(gs_os_validation_cleanup(text(jobs[i].path), e), string(&diagnostic));
    }
    require(gs_os_validation_stage(text(argv[2]), d, e), string(&diagnostic));
    char stage[GS_OS_PATH_MAX], root[GS_OS_PATH_MAX], external[GS_OS_PATH_MAX], link[GS_OS_PATH_MAX];
    strcpy(stage, string(&directory)); snprintf(root, sizeof root, "%s/check.goose", stage);
    snprintf(external, sizeof external, "%s/outside", argv[2]); require(mkdir(external, 0700) == 0, "outside directory");
    char marker[GS_OS_PATH_MAX]; snprintf(marker, sizeof marker, "%s/keep", external); put(marker, "keep");
    snprintf(link, sizeof link, "%s/link", stage); require(symlink(external, link) == 0, "external symlink fixture");
    /* A model sibling import proves that the checker root keeps the facade
       package root, rather than accidentally using its private stage. */
    char model[GS_OS_PATH_MAX]; snprintf(model, sizeof model, "%s/models.goose", argv[2]);
    put(model, "namespace bridge_model;\nstruct Value { id: u64 }\n");
    char codecs[GS_OS_PATH_MAX]; snprintf(codecs, sizeof codecs, "%s/codecs.goose", stage);
    put(codecs, "namespace bridge_codec;\nfn value() -> u64 { 1 }\n");
    char valid[GS_OS_PATH_MAX + 256];
    snprintf(valid, sizeof valid,
        "import os;\nimport models;\nimport .%s.codecs;\nfn main() { let v = bridge_model::Value { id: 1 }; assert(v.id == bridge_codec::value()); assert(write_file(\"%s/executed\", \"executed\")); }\n",
        strrchr(stage, '/') + 1, argv[2]);
    /* A successful check must not execute this observable write. */
    put(root, valid);
    char alias[GS_OS_PATH_MAX]; snprintf(alias, sizeof alias, "%s_check.goose", stage);
    put(alias, "unrelated sibling");
    require(!gs_os_check_goose(text(argv[1]), text(root), j, e), "exclusive root alias collision");
    require(gs_os_file_exists(text(alias)), "preexisting root alias is preserved");
    require(unlink(alias) == 0, "removing fixture alias");
    reset(&diagnostic);
    require(!gs_os_check_goose(text("/definitely/missing/goose/compiler"), text(root), j, e), "spawn failure reported");
    struct stat alias_stat;
    require(lstat(alias, &alias_stat) < 0 && errno == ENOENT, "spawn failure cleans root alias");
    reset(&diagnostic);
    if (!gs_os_check_goose(text(argv[1]), text(root), j, e)) {
        fwrite(json.header.base, 1, (size_t)json.header.len, stderr);
        require(0, string(&diagnostic));
    }
    require(strstr(string(&json), "[") != NULL, "real compiler JSON success");
    struct stat st;
    char executed[GS_OS_PATH_MAX]; snprintf(executed, sizeof executed, "%s/executed", argv[2]);
    require(lstat(executed, &st) < 0 && errno == ENOENT, "program was not executed");
    reset(&json); reset(&diagnostic);
    put(root, "fn main() { definitely_missing_native_validation_symbol(); }\n");
    require(!gs_os_check_goose(text(argv[1]), text(root), j, e), "actual compiler rejects invalid source");
    require(strstr(string(&json), "definitely_missing_native_validation_symbol") != NULL, "failure JSON preserved");
    require(strstr(string(&diagnostic), "status") != NULL, "actual compiler exit captured");
    reset(&json); reset(&diagnostic);
    require(!gs_os_check_goose(text(argv[3]), text("flood ; $(must_not_execute)"), j, e), "stress child nonzero exit");
    require(json.header.len == 40 * 65536 && json.header.base[0] == 'J' &&
            json.header.base[json.header.len - 1] == 'J', "large separate stdout");
    require(diagnostic.header.len > 40 * 65536 && diagnostic.header.base[0] == 'E' &&
            diagnostic.header.base[40 * 65536 - 1] == 'E' && strstr(string(&diagnostic), "37"), "large stderr and exact exit");
    reset(&diagnostic);
    uint8_t nul[] = {'/', 'x', 0, 'y'}; int64_t before = json.header.len;
    require(!gs_os_check_goose((sl_u8){nul, 4}, text(root), j, e) && json.header.len == before, "embedded NUL is atomic");
    require(!gs_os_validation_cleanup(text(external), e), "unowned cleanup rejected");
    char forged[GS_OS_PATH_MAX]; snprintf(forged, sizeof forged, "%s/_goose_wire_validate_forged", argv[2]);
    require(mkdir(forged, 0700) == 0 && !gs_os_validation_cleanup(text(forged), e), "prefix is not ownership");
    char moved[GS_OS_PATH_MAX]; snprintf(moved, sizeof moved, "%s_moved", stage);
    require(rename(stage, moved) == 0 && symlink(external, stage) == 0, "root replacement fixture");
    require(!gs_os_validation_cleanup(text(stage), e), "replaced root rejected");
    require(unlink(stage) == 0 && rename(moved, stage) == 0, "restoring owned root");
    reset(&diagnostic);
    require(gs_os_validation_cleanup(text(stage), e), string(&diagnostic));
    require(lstat(stage, &st) < 0 && errno == ENOENT && stat(marker, &st) == 0, "cleanup cannot cross symlink boundary");
    require(!gs_os_validation_cleanup(text(stage), e), "consumed ownership rejected");
    DIR *entries = opendir(argv[2]); require(entries != NULL, "opening package root");
    struct dirent *entry;
    while ((entry = readdir(entries))) require(strstr(entry->d_name, "_check.goose") == NULL, "root aliases cleaned");
    require(closedir(entries) == 0, "closing package root");
    free(directory.header.base); free(diagnostic.header.base); free(json.header.base);
    puts("native validation conformance passed");
    return 0;
}
