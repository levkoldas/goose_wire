# Benchmarking goose_wire

Complete the [development build](build.md#development-and-release-build) first, then run the commands below from
the repository root. The default matrix measures Goose and five independent
references. Use a **new output directory** for each run. Keep the entire
directory for review; [release acceptance](acceptance.md) imports four of its
files and requires separate approval. See [historical measurements](measurements.md)
for the pre-rename results and their limitations.

- [Workloads and real generated code](#workloads-and-real-generated-code)
- [Reference semantics and policy checks](#references-and-semantic-alignment)
- [Timing, memory and copies](#timing-memory-and-copies)
- [Reports and threshold review](#reproducibility-artifacts)
- [Complexity qualifications](#qualified-complexity-not-timing-derived-guarantees)

## Commands

The release matrix below covers JSON, CBOR, MessagePack and Postcard.
For a separate native columnar microbenchmark, run:

```sh
compiler/build/reproducible/goose run bench/batches.goose --offline
```

This checks 4,096 signed IDs and UTF-8 labels using each format's default
settings, with one warm-up and five measured samples. Each CSV row reports
wire length, encode and decode times in nanoseconds, and workspace peaks
in bytes. The timer excludes constructing the batch, stabilizing the input,
checking decoded buffers and resetting storage. Scratch and result peaks
are separate logical counters, not RSS. This is not a release measurement.

Focused native smoke (explicitly **not full acceptance**):

```sh
.venv/bin/python bench/run.py --goose compiler/build/reproducible/goose \
  --workloads smoke --references none --samples 2 --iterations 3 --elements 32 \
  --out bench/results/new-smoke
```

Smoke including the pinned independent references:

```sh
PATH="$PWD/.venv/bin:$PATH" .venv/bin/python bench/run.py \
  --goose compiler/build/reproducible/goose --workloads smoke \
  --samples 2 --iterations 3 --elements 32 --out bench/results/new-reference-smoke
```

Full measurement, including generated owned/borrowed codecs, per-width builds,
memory workloads, and independent references:

```sh
PATH="$PWD/.venv/bin:$PATH" .venv/bin/python bench/run.py \
  --goose compiler/build/reproducible/goose --cc cc \
  --workloads all --references all --samples 9 --iterations 100 \
  --elements 4096 --out bench/results/new-full
```

Artifact-pin and publication-contract unit tests use real file hashes and synthetic
telemetry respectively; they are **not benchmark acceptance**:

```sh
.venv/bin/python -m unittest discover -s bench -p 'test_run.py'
```

By default the runner inherits affinity. With `--worker-cpu N`, start with at
least two allowed CPUs: the runner excludes N from the sampling process and
uses Linux `taskset` to pin every measured worker to N. Builds and policy
probes retain the launch affinity. This keeps 1 ms `/proc` sampling off the
worker CPU; it does not isolate that CPU from other processes or interrupts.
The metadata records both masks, CPU information and available governors.
Nine samples are a reproducible default, not a statistical
power or throughput claim. `--workloads integer-sequence` is a labeled narrow selection.

## Prerequisites

The runner requires Linux, Python 3.9+ (use the [locked environment](dependencies.md)
for release work), the pinned exporter-enabled Goose compiler and
working native generator integration, a native C/C++ toolchain (C++23 for Glaze),
binutils `size`, Cargo/Rust, Go **1.27.4** with its installed
`GOEXPERIMENT=jsonv2` source, and the repository `.venv/bin/python` with
**msgspec 0.22.0**. Glaze **v9.1.0** is vendored under `bench/reference/vendor/glaze`.
Both its strict guard and the native/scalar simdjson comparison compile the
same hash-checked **v5.0.5** amalgamation under `bench/reference/vendor/simdjson`.
Neither requires a system simdjson installation.
Native-only smoke does not need reference tools. Missing prerequisites, artifact
pin mismatches and failed probes stop the run rather than silently dropping rows.
The msgspec wheel/reinstallation, Glaze build and strict-guard configuration, and
vendored simdjson provenance are in the [msgspec](../bench/reference/msgspec.lock.json),
[Glaze](../bench/reference/glaze.lock.json) and
[simdjson](../bench/reference/simdjson.lock.json) locks, respectively.
Rust uses the actual `interop/Cargo.lock` and exact versions: Serde 1.0.229,
serde_json 1.0.154, ciborium 0.2.2, rmp-serde 1.3.1, Postcard 1.1.3
(`alloc`, default features disabled).

## Workloads and real generated code

`bench/models.py` emits **model declarations and declarative sidecars**, not codecs.
The runner invokes the actual compiler `describe-types` exporter, compiles the
native Goose generator from `derive/main.goose`, runs that executable, runs its
`--check` stale-output check, reads its manifest, and compiles a benchmark using
the manifest's actual typed entrypoints. Every export, sidecar, generated Goose
file and manifest is retained. No handwritten function is labeled generated.

The ordinary full matrix includes:

* an exact 64-byte JSON record; an exact 1 KiB HTTP-like web record; an exact
  100 KiB nested array-of-records payload; multi-MiB records and completed-item
  streams; integer arrays in all four formats; Unicode and long escaped strings.
  Full numeric-array fixtures contain at least 65,536 u64 values independently
  of the smaller `--elements` microbenchmark setting;
* generated owned and lease/retained-owner-borrowing text fields, direct typed encode, and
  parse/typed-construction/direct-encode transforms;
* a manually authored alternative typed decoder using the same grammar, numeric
  primitives, duplicate and unknown-field policies, one structural walk, linear
  exact-name matching and a presence bitset. The harness mechanically expands its
  concrete constructor boilerplate for **all** benchmark models; this alternative
  is not mislabeled native compiler-derived code;
* generated wide structs at 7, 8, 9, 63, 64, 65 and 128 fields, ordered and
  reversed members, escaped spellings, an accepted alias, long common prefixes,
  unknown names selected to share a primary FNV hash bucket, direct matcher
  rows and whole-decode rows. One alias on field zero means accepted-name counts
  are field-count + 1; manifest lookup algorithms, fallback and construction
  work remain authoritative. Full runs also export/generate/compile each width
  separately, recording per-width text/ELF section sizes, build time and generator RSS;
* dynamic documents and same-format transforms, plus genuine strict JSON
  `goose_wire_json::validate` rows. No binary full-tape parser is relabeled syntax-only;
* nested canonical CBOR maps, 32-level compound CBOR keys, long escaped text,
  retained tiny fields from exactly 64 MiB input, and repeated small-request
  reuse after one untimed 2 MiB Record request.

Postcard always has an explicit descriptor. Dynamic integer arrays use `Seq<U64>`;
typed structs use generated descriptors. Names, aliases, reordering and unknown
members have no positional Postcard analogue and are excluded from those rows.
Deterministic CBOR fixtures sort already encoded key bytes lexicographically;
ordinary CBOR/MessagePack fixture and struct output remains declaration/insertion
ordered. The CBOR compound-key workloads are not projected into JSON.

Generated and handwritten borrowed rows use the same explicit immutable input
lease and a request-local retained-text owner. Eligible contiguous unescaped spans
borrow original input; escaped text is copied from the decoded document into the
stable retained owner. Parsing still materializes its document payload. Borrowed
constructors use `NativeView` before storing `.bytes`, never document-arena views.
Retained-owner live payload/storage extent and the supplied source-lease buffer
size are reported separately; the latter is not an inferred retention obligation
for every field. The owner is fresh per request even when parser/codec workspaces
are reused, and all borrowed results are consumed before that owner ends.
`bench/retention.goose` separately exercises actual immutable-input `BorrowedText`
leases, resets parser storage, and verifies the tiny field remains readable.
The owned counterpart survives input-lease invalidation. Both subprocesses keep
their file input buffered; required lease retention is not a claimed RSS difference.
The retained-text owner reports its logical `used` frontier separately from the
grow-only `bytes.len` storage extent. Rollback can reuse an unpublished suffix
without shrinking the physical byte array or invalidating older slices. That
extent is not OS commitment or RSS. This contiguous unescaped fixture requires
neither retained-text payload nor retained-text storage.

## References and semantic alignment

Rust compares typed unsigned arrays and the same two-field Record in all four
formats, plus JSON dynamic values. Its self-describing decode explicitly pays
for a strict duplicate-name validation pass **and** ordinary Serde conversion:
two parser passes, not an invented one-pass strict Serde backend. Postcard needs
one schema-directed pass. The selected Rust typed shapes are flat; no general
deep-recursion-budget equivalence is asserted.

Go JSON v2 uses strict defaults, explicit depth 128, required Record fields,
exact input consumption and deterministic compact output. Its bounded-depth
token validation uses the decoder's existing nesting stack (linear token work,
depth-bounded state), then typed decoding makes a second pass; both passes are
inside decode timing and reported. Syntax-only rows perform only validation.
Marshal allocates a new result per call; its `reused` rows do not claim in-place
application-value reuse. Postcard's Rust writer moves its existing Vec through
the owned `to_extend` interface and back without copying or replacing its allocation.
simdjson DOM rows include recursive decoded-name duplicate checking and
depth checks inside timing. Both native and fallback scalar implementations
come from the **same unmodified upstream v5.0.5 amalgamation**, compiled directly
into one executable with `-DSIMDJSON_IMPLEMENTATION_FALLBACK=1` for both
translation units. The Glaze strict guard compiles the same sources separately
with Glaze's C++23 flags, without forcing the fallback implementation.
The comparison explicitly selects the best runtime-supported native backend
and the actual compiled fallback backend; it rejects missing fallback or a
native selection that is itself fallback. Both run the policy probes, process
identical measured inputs and report the selected implementation. An environment
override cannot silently turn the native row into another fallback row.
Goose's separately labeled `syntax` block/SWAR8 and `syntax-scalar` rows also
process identical JSON inputs; neither is called instruction-level SIMD.

Before any reference timings, executable policy probes must reject decoded
duplicate names, unpaired surrogates, invalid UTF-8 and trailing values. Rust
also probes binary duplicate string keys. Failed probes stop the run.
Outputs are checked outside timing: exact shared binary model bytes, semantic
JSON equality (so deterministic map order is not mistaken for another value).
References with different construction/ownership strategies remain separately
labeled; do not combine the rows into a single winner.

msgspec uses a typed `Struct` for Record, checked unsigned 64-bit arrays, and
`Any` for separately labeled dynamic rows. Its default duplicate handling is not
strict enough: each timed decode includes a CPython strict UTF-8/JSON guard with
decoded-name duplicate, finite-number and scalar checks, followed by msgspec
materialization. Native nonnegative constraints plus a timed upper-bound check
for every array element and Record.id enforce u64. Decode always allocates a new
result. Reused encode overwrites a warmed bytearray; its capacity is unavailable,
not inferred from length or Python object size.

Glaze's compile-time `glz::meta<Record>` supplies the generated-code reference.
Its array type is `std::vector<uint64_t>`; its dynamic type preserves i64/u64.
Each timed decode includes the simdjson strict DOM/decoded-key guard plus Glaze
materialization, **two parser passes**. Cold uses a fresh destination/guard;
reused reads into a persistent destination/guard. Nested storage reuse is
library-dependent. Output string and exposed decoded string/vector capacities
are measured through their APIs (including SSO); maps, variants, parser internals
and allocator overhead are excluded. These capacities are not owned-result sizes
or total allocated memory. Both msgspec and Glaze probe u64 rejection and positive
boundaries, including values above u32, before measurement.

Only the shared Record and integer-array models are called typed reference
comparisons. Web, Nested and wide Goose structs are compared with explicitly
dynamic reference shapes, not equivalent typed validators. Integration alone
does not establish that the builds, policy probes or measurements passed.


Installed msgspec file hashes, all vendored Glaze header hashes, the shared
simdjson source lock and every vendored simdjson input hash, and native
reference executable hashes are
retained with policy probe records. `simdjson_reference_source` records the
release commit and explicit build/source distinction; `simdjson_vendor_sha256`
records the amalgamation and license inputs. Reference JSON outputs are
semantically compared and shared binary outputs compared byte-for-byte before
any sample is admitted to the report. Vendoring/build definitions do not claim
that either backend has built or passed until a fresh run records that result.

## Timing, memory and copies

Each operation has its own monotonic interval; all durations are kept. Setup,
boundary reset, final-result destruction, verification, hashing and file IO are
outside `native_ns`; clock-call overhead and library-internal temporary cleanup
are included. Encode preparses/constructs its source outside timing. Typed encode
includes the direct writer and public `encode_append` copy; its
`model_tokens == 0` invariant is checked. Decode reencoding is verification, not
timed encoding work. Each raw row and the planned case matrix name the semantic
task, buffered-input assumption and backend-specific workspace policy.

Goose cold creates fresh logical owners/output per iteration, **not cold OS
pages or caches**. Goose reused performs one untimed operation; after-large reuse
instead primes with the explicitly recorded large request. Rust/msgspec decode
still creates fresh results in both modes; Go's modes do not control internal
pools or reuse an application target. Root-owner lifetime and native stack-page
retention are not a general-purpose allocator reuse guarantee.
Handwritten owned text appends once into a forwarded grow-only builder that freezes
directly in the typed constructor. It does not `copy` a slice or stage a second
payload buffer. Array fields likewise forward typed grow-only helper returns
directly into their frozen constructor fields, rather than copying named builders.
Handwritten construction retains its independent linear field
walk/bitset, with explicit borrowed publication/rollback and native result-byte
accounting. Descriptor generation uses the actual task's explicit wire mapping
context (JSON normal, CBOR normal, MessagePack named, or Postcard standard).

### Latency and throughput

`p50_ns`, `p95_ns`, `p99_ns` use linearly interpolated quantiles of individually
clocked operations, not batch-average quantiles. Throughput uses total wire input
bytes or declared values divided by summed native time. Matcher values are
member-name lookups; its byte-rate numerator is the entire fixture length even
though parsing is setup, not a claim of bytes scanned by the matcher.
Batch-mean sample variance/stdev and every per-sample batch mean are retained
separately from individual-latency population variance. Process wall time,
per-child wait4 peak RSS, user/system CPU time, voluntary/involuntary context
switches and minor/major faults remain raw separate metrics. These describe
the whole process, including setup, and cannot identify the cause of a
specific latency outlier. No outlier is discarded.

### Allocator and process memory

`GS_STACK_STATS=1` emits `goose memory stats:` JSON records per worker and
`goose region memory stats:` records for individual OS-disjoint stack regions.
The opt-in hooks measure exact live/peak stack allocation bytes, including cached
tops and rewinds, plus actual virtual reservations and writable mappings.
Worker and region records remain separate. A sum of region historical high-water
marks is not a simultaneous worker peak or a semantic-component peak.

Builders use exact stack bumps, not geometrically overallocated vectors.
Published allocator high-water is the native calling thread's **simultaneous**
allocation peak. Live bytes and actual usable virtual/writable backing are
published as distinct measurements, with individual region records retained.
These are allocator/backing quantities, not a sum of per-buffer logical lengths
or independently observed region peaks. The topmost-builder
`gs_bld_capacity_bytes` ABI is not treated as an aggregate buffer registry.
Windows commitment uses `VirtualQuery`; Linux physical allocator commitment stays
null with its recorded overcommit-semantics reason. Neither logical lengths,
writable mappings nor RSS are relabeled as commitment.

Every Goose sample includes a coherent `native_memory_after_cleanup` snapshot,
taken after final document/workspace reset and output clear, before the snapshot
JSON or final protocol is written. Input buffers, schemas and latency/sample
bookkeeping deliberately remain live. Actual top-level published fields include
`native_allocator_simultaneous_high_water_bytes_at_cleanup`,
`native_allocator_live_bytes_after_cleanup`, and
`native_allocator_retained_virtual_backing_bytes_after_cleanup` /
`native_allocator_retained_writable_backing_bytes_after_cleanup`.
Worker-exit values use a distinct `_at_worker_report` suffix. Disjoint region
current backing is checked against snapshot totals; historical region peaks are
not used to manufacture an aggregate peak. Obsolete `aggregate_buffer_*` null
fields are not published.

Other process observations remain distinct:
* `/proc/PID/status` VmPeak is process virtual-address-space high water;
  sampled VmSize is current address-space size; sampled VmStk is the native
  C-stack mapping, **not commitment**. `wait4` peak RSS is whole-process physical
  residency high water including runtime/input/setup/warmup/result/output.

### Work budgets and result storage

Goose reports monotonic operation-work and key-work admissions (per-operation
maxima, not CPU instructions), token admissions (`model_tokens`/`wire_tokens`
distinguished), and actual logical scratch/result reservation peaks. Typed rows
separate parse, codec and timed writer accounting; parse/codec setup for
`typed-encode`, and parse setup for `matcher`, are not timed work.
Decode verification does not contaminate the timed-writer counters.

`storage_size(item.value)` measures the native inline typed-result layout,
including owned variable fields but **not borrowed targets**. It is not allocator
capacity. Document token/span/annotation byte images and decoded payload lengths
are measured separately with actual array byte views, without hardcoded layouts.
Workspace array endpoint lengths and document lengths after cleanup are logical
live bytes, not retained capacity. Separately, acquisition/release instrumentation
records semantic peaks for byte spools, decoded text, duplicate indexes and
normalization metadata. Each category's peak is the actual maximum simultaneous
scratch-plus-result live bytes in its workspace, preserved across scratch restore.
Typed parse/codec/writer category peaks remain separate; neither those peaks nor
independent categories are summed and mislabeled as simultaneous operation memory.

### Worker totals and timed copies

Worker-exit stack live/peak, reserved/writable backing and bulk-copy/move totals
cover the entire worker, including setup, warmup, instrumentation, verification
and reporting. They are published under explicitly worker-report-scoped names,
not presented as cleanup snapshots. Unobservable Linux physical commitment,
native C-stack commitment and complete semantic payload-copy totals remain
separate from the actual allocator and native bulk-event measurements.
Rust Vec capacities, Go output slice capacities and simdjson input capacities
name exactly those API quantities.

Native timed copy/move fields are deltas of monotonic per-thread instrumented bulk
operation counters, snapshotted around the actual operation before verification
or cleanup. Typed encode excludes parse/decode setup; matcher excludes parsing.
They count requested bytes once per explicit generated/runtime bulk copy or move,
including native builder requests. They exclude scalar loads/bitcasts/assignments,
zero fill and libc/foreign-library internals; they are **not** CPU memory traffic
or complete semantic payload-copy totals. Whole-worker runtime totals additionally
include setup, warmup, verification and reporting and are not relabeled as timed
operation totals.

Separate semantic copy records give source-observed **lower bounds**
(parser-owned payload and explicit typed append bytes), with null complete totals.
Source reading and simdjson's padded input copy occur outside timing.
`goose_wire/api.goose` implements the explicit typed append-copy path;
`goose_wire/tape.goose` owns parsed payload; generated slice readers retain that storage.
Parser-pass counts describe inspected call paths, not inferred throughput.

### JSON scanner comparison

The JSON `syntax` and `syntax-scalar` rows use identical inputs and grammar.
For chunks of at least 64 bytes the default block path indexes structural
positions and string boundaries in 64-byte windows, following the two-stage
approach of [Langdale and Lemire](https://arxiv.org/abs/1902.08318).
It uses bounded eight-byte SWAR masks for ASCII and batches complete UTF-8
and escape runs. Split or malformed sequences and near-limit cases go through
the scalar DFA to preserve exact failure offsets. Validation retains decoded
names, but counts non-key string and number bytes without storing them.
The scalar/block equivalence fixture covers every byte in every lane, tails,
all chunk splits and input/work/result/string limits. This is a word-at-a-time
implementation, **not a SIMD instruction claim**.
Algorithm: [Anderson, byte classification](https://graphics.stanford.edu/~seander/bithacks.html#ZeroInWord),
O(bytes) time and O(1) auxiliary storage; checked loads never require padding.

## Reproducibility artifacts

The output directory contains build stdout/stderr and `logs/builds.json`
(every exact command, per-child peak RSS, wall/user/system compile/generator time),
generated source/type exports/sidecars/manifests, native executables and ELF
section-size output, exact fixtures, output files, executable/source/compiler
SHA-256 values, CPU/OS/toolchain/policy metadata in `metadata.json`, raw `samples.jsonl`,
`summary.json` and `thresholds.json`. Records flush per completed sample. Case
order rotates deterministically. Metadata records the full selected case matrix,
expected/completed sample counts and measurement completion separately from
`complete_matrix_selected`; none is a general acceptance verdict.

### Interpreting the lookup thresholds

`thresholds.json` is produced by `bench/run.py:threshold_report`. Each `widths[]`
entry retains matcher and generated/handwritten whole-decode `measurements`,
`lookup_contracts`, `isolated_width_build` (Goose/C/executable byte sizes and ELF
section output), and `isolated_width_build_records` (exact commands, wall/CPU
time and per-child RSS). The isolated executable contains **both** alternatives:
its size/build cost is not an incremental code-size or compile-time difference
between matchers. Reduced selections lack these isolated builds; null means
unobserved, not zero.

`widths[].same_case_tradeoffs[]` joins generated decode to the independent
handwritten linear decoder only at the **same width, workload/profile, format
and workspace mode**. `whole_decode_metrics` publishes the two observations,
`generated_minus_handwritten` and `generated_over_handwritten` for p50/p95/p99,
batch-mean median, byte/value throughput and process peak RSS. A zero denominator
produces a null ratio. These are ratios of distributions, not paired per-operation
speedups, significance tests or confidence intervals. Scoped
`observed_metric_maxima` retains actual parse/codec/writer/component, cleanup and
whole-worker observations separately; missing sides remain null. No allocation
counts, physical commitment or aggregate component peaks are inferred.
`matcher.summary` and `matcher.raw_samples` are attached for JSON where observed:
matcher parsing is setup and its latency is **not** whole-decode latency.

`generated_raw_samples` / `handwritten_raw_samples` identify the exact raw case,
sample IDs, input length/hash, executable hash and `source_manifest_sha256`.
The runner rejects duplicate/missing repetition IDs, inconsistent iteration
counts, and fixture/source/executable mismatches before publishing a tradeoff.
Every raw row carries the source-manifest hash; typed rows also carry
`measurement_executable_sha256`. The manifest hash is SHA-256 of the
`metadata.source_sha256` mapping serialized as sorted-key compact JSON (UTF-8).
That mapping includes the simdjson dependency lock, both actual vendored
amalgamation files and both retained upstream licenses.
Generated/build output directories are excluded from this authored-source inventory;
the actual generated benchmark sources and executables retain their separate
measurement bindings. Acceptance also inventories the dependency licenses.
`evidence_binding` retains that mapping and compiler/runtime hashes and names
the raw, summary and metadata artifacts. This binds a report to its captured
source set; it does not substitute for freezing sources during measurement.

`review_basis` records required widths **7/8/9 and 63/64/65**, plus width 128,
profiles, scopes, limitations and `manual_review_required`.
The policy's **8/64 thresholds count accepted names including aliases**:
one alias puts widths 7/63 exactly at the boundaries. All wide fixtures have
long common prefixes; profiles cover ordered/reordered members (including an
escaped JSON spelling), an alias, and eight unknown names sharing field zero's
primary FNV bucket. That last case is adversarial to the generated primary
bucket, **not** a collision attack on the separate secret-key SipHash index.
There is no short-name control. `coverage` lists missing whole-decode pairs
and JSON matchers and whether isolated-width builds were observed; a completed
smoke selection remains an incomplete sweep. Width sweeps also change the
schema: they do not measure forced alternative generated algorithms at the
same schema, and cannot alone establish a universal crossover.

`thresholds_accepted` stays **null**. A reviewer must run and inspect the full
matrix, verify repetition/source/environment bindings and coverage, then
explicitly approve or reject retaining the policy using whole-decode median
and tail tradeoffs alongside matcher timing, observed memory and isolated
code/build costs. There are no invented numeric acceptance criteria,
automatic composite winners, or inferences of whole-operation benefit from
matcher speed. `complete_matrix_selected` and measurement completion are
coverage facts, not that approval.

## Qualified complexity, not timing-derived guarantees

`metadata.json` and `thresholds.json` both publish `complexity_qualifications`
from `bench/run.py:complexity_qualifications`, with source files, algorithm references,
cost variables, bounds and qualifications:

* `keyed_decoded_names`: the dynamic index uses
  [SipHash-2-4](https://www.aumasson.jp/siphash/siphash.pdf), scalar linear probing
  at load at most 3/4, and exact decoded-byte equality. Hashing pays for every
  byte. Expected O(total name bytes + names) hash/table work assumes an
  unpredictable secret and well-distributed hashes; it is **not** worst-case
  constant lookup or worst-case linear validation. Collisions can require
  quadratic probes plus repeated byte equality. `key_work` and total work
  bound hostile work by failing with `LimitExceeded`. At most eight names
  use bounded pairwise comparisons; the explicit no-entropy `BoundedSort`
  profile uses mergesort and pays common-prefix bytes on each comparison.
* `exact_numeric_conversion`: `number.goose` / `numeric_limb.goose` use
  growing base-2^32 multiply-add limbs, repeated small powers of five and
  [Knuth Algorithm D](https://github.com/golang/go/blob/go1.23.4/src/math/big/natdiv.go).
  A conservative bound is O(dL + pL + L²) time and O(L) scratch for d significant
  digits, absolute effective exponent p and maximum limb count L. Growing
  digit/power construction can be quadratic; the quotient is bounded to 54
  bits, so this does not claim every division itself takes quadratic time.
  `numeric_bytes` (default 1024), scratch and monotonic work caps bound
  admitted conversion. Configurable caps do not turn it into a universal
  linear-time algorithm.
* `compound_cbor_keys`: `cbor_keys.goose` builds normalized nodes and
  fingerprints bottom-up and uses stable mergesort of map entries with exact
  iterative structural comparisons
  ([RFC 8949 §5.6.1](https://www.rfc-editor.org/rfc/rfc8949.html#section-5.6.1)).
  Construction pays visited tokens/child edges/payload bytes. Each m-entry
  map adds O(m log m) structural comparisons plus adjacent duplicate checks,
  and **each** comparison pays visited nodes and compared common-prefix bytes.
  Nested comparisons can revisit subtrees. Fingerprint matches never prove
  equality. Compound-key hashing/equality is not unit cost, and no
  unconditional linear wire-byte bound is claimed. Key/total work, depth,
  input and scratch limits apply; restoring scratch does not refund work.
* `generated_field_lookup`: by default, length and last-byte filters plus full
  equality through eight accepted names, a balanced length/reverse-byte tree
  through 64, then displacement hashing with exact sorted fallback. Name bytes still
  count: conservative bounds are O(A l), O(l log A), and O(l) respectively
  for A accepted names and maximum compared/hashed length l. Construction
  allows 1024 attempts per bucket at each of at most two capacities (one
  doubling), sharing a 262144 candidate name-byte-plus-step budget across
  both. The manifest's construction counter is not all generator work.
  This static FNV table is distinct from keyed dynamic-name validation.

## Algorithm and profile references

Algorithms/profiles: [RFC 8259](https://www.rfc-editor.org/rfc/rfc8259),
[RFC 8949 §4.2](https://www.rfc-editor.org/rfc/rfc8949.html#section-4.2),
[MessagePack](https://github.com/msgpack/msgpack/blob/master/spec.md),
[Postcard](https://postcard.jamesmunns.com/wire-format),
[Serde data model](https://serde.rs/data-model.html),
[Go JSON v2](https://pkg.go.dev/encoding/json/v2),
[simdjson 5.0.5](https://github.com/simdjson/simdjson/blob/v5.0.5/doc/basics.md),
[gperf](https://www.gnu.org/software/gperf/manual/html_node/Description.html)
and [CHD](https://cmph.sourceforge.net/chd.html).
