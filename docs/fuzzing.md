# Fuzzing goose_wire

Parsing, scalar/block equivalence, partitions, replay/skip, numeric conversions
and named metamorphic assertions execute in `fuzz/main.goose`. Python constructs
fixtures, schedules native processes and consumes native edge feedback. No
Python parser decides whether a mutated payload is valid.
The four-format campaigns below target JSON, CBOR, MessagePack and Postcard.
They do not imply coverage of the [other codecs](formats.md).

## Build and run campaigns

Use the [development build](build.md#development-and-release-build) and Clang on Linux. Run these commands from
the repository root; save reports and failure directories before rerunning.

```sh
.venv/bin/python fuzz/build.py --goose compiler/build/reproducible/goose \
  --cc clang --coverage --out fuzz/build-guided
ASAN_OPTIONS=detect_leaks=1 UBSAN_OPTIONS=halt_on_error=1 \
  .venv/bin/python fuzz/check.py --exe fuzz/build-guided/fuzz --cc clang
ASAN_OPTIONS=detect_leaks=1 UBSAN_OPTIONS=halt_on_error=1 \
  .venv/bin/python fuzz/run.py --exe fuzz/build-guided/fuzz --guided \
  --cases 256 --property-cases 8 --seed 20261115 --report fuzz/guided-results.json
ASAN_OPTIONS=detect_leaks=1 UBSAN_OPTIONS=halt_on_error=1 \
  .venv/bin/python fuzz/run.py --exe fuzz/build-guided/fuzz \
  --cases 1000 --property-cases 8 --seed 20261115 --report fuzz/sanitizer-results.json
```

The first campaign uses `native-edge-guided` scheduling. The second uses
`seeded-random` scheduling on the same sanitizer-instrumented executable.
Neither establishes exhaustive coverage or replaces [acceptance](acceptance.md).
The legacy `fuzz/results.json` records random testing only; it does not establish
coverage guidance, the current properties or minimization.

### What the build records

`fuzz/build.py` uses the actual compiler interface `goose -o file.c source.goose
--standalone --debug --no-bce -O0`, then Linux linking with `-lm -pthread -ldl`.
ASan/UBSan instrument generated code and its embedded runtime. With `--coverage`,
Clang also compiles that generated C with
`-fsanitize-coverage=edge,trace-pc-guard`. `fuzz/coverage.c` is compiled separately
without coverage instrumentation, preventing callback recursion. Exact commands,
versions, generated-C/executable/sidecar hashes and coverage configuration remain
in `provenance.json`. Omitting `--coverage` builds the sanitizer-only target.

Before C generation, the build stages `fuzz/models.goose` and the harness
modules beneath the selected output directory. It runs the real `describe-types`
exporter and passes `fuzz/goose_wire.json` to the native generator's six-argument CLI:
resolved export, sidecar, facade, model module, absolute runtime package,
absolute formatter compiler. The committed generation manifest supplies public
decode symbols; no generated identifiers are guessed. Build provenance embeds
that manifest and hashes fixture inputs. Build through `fuzz/build.py`, not a
direct compile of the ungenerated source tree.

Before staging/export/generation, the build snapshots the selected Goose and C
compiler binaries, authored fuzz inputs, all top-level production generator and
`goose_wire` modules, compiler stdlib files and the shared provenance helper. Generator
modules are enumerated dynamically, including newly added source-identity and
ownership modules. After native linking the complete snapshot is collected again;
any addition, removal or content change aborts instead of publishing successful
provenance. Recorded fixture/sidecar/compiler hashes come from the **initial**
snapshot, never from whatever sources happen to exist after compilation.

The generated roots have 8, 9, 64 and 65 accepted names including aliases.
The build requires their actual manifest algorithms to be length-filtered
linear, balanced exact-byte tree, balanced tree, and bounded displacement hash
respectively. A changed algorithm or an unexpected hash-construction fallback
fails this fixture build rather than silently claiming hash coverage.

`fuzz/check.py` checks native feedback across all four formats and numeric inputs,
executes named properties, generated matcher/untagged, decimal-oracle and every
locked exact-vector case, and deliberately violates an acceptance contract to
exercise real native assertion reduction. It also obtains a real invalid-C syntax diagnostic and
verifies that reduction refuses it without any probes.
The intentional assertion and compiler rejection are checks, not discovered
serialization failures.

## Actual coverage feedback

The native constructor assigns consecutive stable-within-this-executable edge
IDs. Callbacks atomically set a collision-free 1 MiB shared bitmap (8,388,608
maximum edges). Overflow, missing instrumentation, malformed headers or a
changing guard count fail the campaign; there is no hashed/random fallback.
The bitmap covers real generated parser, scanner, numeric, field matcher and
untagged-trial branches **and embedded runtime branches**; it is not parser-only
coverage or a source-line percentage. Python/subprocess wiring is uninstrumented.

Each successful guided case records its bitmap hash, observed/new edge counts,
and whether it entered the mutation corpus. Seeds bootstrap the corpus; later
mutants enter only when they add native edges and the corpus cap permits.
Subsequent mutations choose from that evolving corpus, so observed native
coverage changes future inputs. IEEE, state-control, generated matcher,
untagged-trial, decimal and limb cases have independent scheduling lanes.
Partition-only mutations preserve payload bytes while changing independently
supplied chunk/source-stop controls. Property and exact decimal-oracle pairs are
checked but not mutated into pairs that would violate their equivalence or
expected-bit premise.

Defaults: 256 mutations, eight instances per main property, 4096 bytes per input
buffer, 1024 corpus entries and five seconds per native process. Bootstrap seeds
and named properties are additional executions. Corpus loading is bounded to
1024 seeds and reads at most 4097 bytes per file before enforcing the input cap.
`--corpus DIR` reads `DIR/{json,cbor,msgpack,postcard}` and the explicit scalar
Postcard mode directories listed below, with expectation `either`. Plain
`postcard` means `Seq<U64>`; scalar modes carry their own actual descriptors.

Every campaign loads **all** records from `fixtures/exact/vectors.json`,
verifies each input SHA-256, and records the manifest hash and fixture ID,
backend, profile and declared type. Each gets a fixed `exact` assertion case and
a separate mutation seed. Exact assertions apply the complete original contract:
wire parse versus typed conversion, JCS/deterministic output, expected category,
optional offset/scalar observations/output bytes, and normalization-stage errors.
No typed Range or output-normalization failure is relabeled as a syntax failure.
Model-f64 fixed cases retain original big-endian bytes; their numeric mutation
projection to little-endian IEEE payloads is recorded explicitly.

## Native contracts and named properties

```text
fuzz/build-guided/fuzz json|cbor|msgpack|postcard PAYLOAD CONTROLS accept|reject|either
fuzz/build-guided/fuzz postcard-u16|postcard-i8|postcard-i16|postcard-char|postcard-u128|postcard-unit PAYLOAD CONTROLS accept|reject|either
fuzz/build-guided/fuzz exact PAYLOAD VECTOR_JSON_FILE vector
fuzz/build-guided/fuzz numeric PAYLOAD
fuzz/build-guided/fuzz control PAYLOAD
fuzz/build-guided/fuzz field-matcher|untagged|decimal|limb PAYLOAD
fuzz/build-guided/fuzz decimal32|decimal64 PAYLOAD EXPECTED_BITS bits|Range|Syntax
fuzz/build-guided/fuzz property-whitespace PAYLOAD TRANSFORMED property
fuzz/build-guided/fuzz property-unicode-escape PAYLOAD TRANSFORMED property
fuzz/build-guided/fuzz property-object-permutation PAYLOAD TRANSFORMED property
fuzz/build-guided/fuzz property-numeric-reformat PAYLOAD TRANSFORMED property
fuzz/build-guided/fuzz property-ordered-map-exception PAYLOAD TRANSFORMED property
```

* Rejection requires a failed workspace, unpublished document and real
  diagnostic; APIState/IO/Cancelled are not accepted payload errors.
* Scalar/block JSON scanning compares acceptance, decoded tape, error category
  and offset. All four formats check every two-way split of inputs <=64 bytes,
  including empty chunks. Every payload also compares synchronous parsing,
  independently chunked native feeds and real `SourceLease` pull parsing.
  Control bytes select chunk widths and genuine WouldBlock stops; suspended
  pulls remain unpublished. Monotonic work, consumed/fetched prefix counters,
  exact category/offset, and decoded tapes agree. Accepted roots get a bounded
  appended suffix: synchronous decode_next and pull parsing must leave the same
  first suffix byte and all buffered/unfetched bytes. Postcard uses explicit
  descriptor/message counts, never inferred framing.
* Arbitrary payloads, including rejected ones, enter the actual
  `SourceLease`/`visit` validating-discard workflow. Its callback invokes native
  `ignored_any` and decoder completion exactly once for valid roots and never
  for invalid roots; acceptance/category/offset must match retained parsing.
  JSON additionally compares independent `goose_wire_json::validate` raw validation
  and verifies no result/tape retention. **Binary validating discard retains
  bounded parser tape internally**; it is not advertised as a zero-tape,
  allocation-free binary raw-skip implementation.
* Accepted documents replay through independent decoder cursors and supported
  skip operations. Encode/parse/encode must be byte-idempotent. Binary key
  normalization may fail only with DuplicateField and zero committed output.
* IEEE bit payloads check finite f32/f64 shortest-text roundtrips including
  signed zero, and reject nonfinite output without appending bytes. Control
  inputs deliberately stale parser state and require APIState.
* `exact` reads the individual locked vector JSON as its second input buffer.
  Schema/profile/type controls are not inferred from wire bytes. Scalar Postcard
  fixtures therefore execute real u16/i8/i16/Char/UInt128/unit descriptors,
  including zero-byte unit roots. Exact CBOR cases preserve ordinary versus
  deterministic profiles and input-duplicate versus output-normalization errors.
* `field-matcher` constructs bounded canonical, alias, escaped-alias,
  alias-plus-canonical duplicate and near-prefix unknown-name records. It invokes
  actual generated decoders at all four matcher thresholds, checks every field's
  value/default, precise DuplicateField/UnknownField, zero-work admission failure
  and cleaned scratch. Input bytes vary scenarios, field indices and values.
* `untagged` invokes the actual generated enum alternatives. The first candidate
  allocates its byte array and then fails on a present wrong-typed required
  field; the second succeeds with exactly the retained result charge. Separate
  passes exhaust candidate/work budgets, reject both alternatives with retained
  owned causes, and reset the same workspace before first-alternative success.
  Checks cover declaration order, monotonic candidate/work admissions, cleanup
  of result/scratch/token/cursor state and diagnostic survival after reuse.
* `decimal` feeds arbitrary decimal bytes into native f32/f64 parsing, including
  grammar/range rejection, long exact fallback, retained-scratch cleanup,
  cumulative work exhaustion and workspace recovery. `decimal32`/`decimal64`
  compare against exact-rational midpoint/adjacent-bit expectations built using
  the existing `tests/numeric_oracle.py` fixture helpers. Expected ties use IEEE
  even-significand parity, not Python floats or this library's formatter. Cases
  include subnormals, normal boundaries, double-rounding-sensitive ties,
  overflow and malformed exponents. These fixed oracle pairs are retained, not
  independently mutated.
* `limb` varies actual `numeric_limb` multiply/add, normalized division/remainder,
  shifts, powers of five, copy/compare/bit-length and admission-failure calls.
  Small-domain arithmetic is checked against exact native u64 arithmetic;
  cross-limb shifts also compare the existing UInt128 implementation. This
  complementary bounded property target is not advertised as a replacement for
  the independent general Python-bigint limb oracle.
* `property-whitespace`: insert only legal whitespace outside strings at
  structural boundaries; decoded native values and member/sequence order agree.
* `property-unicode-escape`: raw UTF-8 versus equivalent JSON escapes, including
  escaped keys and supplementary-plane surrogate pairs, gives identical decoded
  values. NUL and literal backslash/quote content are included.
* `property-object-permutation`: reorder a unique-key unordered JSON record.
  Native comparison matches decoded keys and their values, recursively; sequence
  order is preserved. Lookup work has a monotonic budget and bounded input.
* `property-numeric-reformat`: redistribute decimal coefficient zeros/exponent
  without changing the exact decimal value. Native digit/exponent normalization
  proves exact equality **before** checking native f32/f64 bits or matching range
  errors; equality is not inferred from rounded binary64 alone. Coefficients
  include zero and values beyond binary64's exact-integer range, signs include
  negative zero, generated exponents are [-64,64], and tokens are <=256 bytes.
* Ordered exceptions are explicit: deliberately ordered maps retain insertion
  order (`property-ordered-map-exception` requires differing first members while
  checking unordered value equality). Untagged variant declaration order is
  never permuted or treated as semantically interchangeable. A separate
  generated `untagged` target checks the specified declaration-order behavior.

## Reproduction and bounded minimization

Each case stores exact payload/control hex, seed, case number, parent case,
mutation lane, expected outcome, native status and executable/source hashes.
Guided records also retain admission reasons and edge feedback. Native runtime
nondeterminism can affect corpus admission; retained bytes reproduce an
individual case without relying on seed-only regeneration.

```sh
.venv/bin/python fuzz/run.py --exe fuzz/build-guided/fuzz \
  --replay fuzz/guided-results.json --replay-index 0 --report fuzz/replay-results.json
```

Every observed failure retains original bytes/stderr, reduced bytes, final
stdout/stderr, exact replay argument array and `failure.json` under `--failures`.
Pass that `failure.json` to `--replay` to reproduce its reduced case.

The reducer uses deterministic complement-based delta debugging, independently
deleting payload and control spans. It first requires stable reproduction, then
accepts a deletion only if it preserves the exact Goose runtime assertion/site,
ASan summary/site, UBSan diagnostic/site, or the original process timeout.
It invokes only the supplied native executable, never a compiler. Unclassified
nonzero exits, protocol failures and arbitrary compiler diagnostics are retained
but not reduced. Operand-dependent diagnostics deliberately use a conservative
exact signature rather than broadening the failure category.

Reduction defaults to at most 128 probes and 30 seconds, using the same process
timeout as the original case. Reports distinguish exhausted budgets, unstable
failures and proven single-byte-deletion minimality across both buffers; they
never claim a global minimum. No crash, timeout, unexpected stderr or failing
assertion becomes a passing campaign, even if minimization cannot progress.

Algorithms: [Clang SanitizerCoverage callbacks](https://clang.llvm.org/docs/SanitizerCoverage.html#tracing-pcs-with-guards)
provide the native edge IDs; [Zeller and Hildebrandt, delta debugging](https://www.st.cs.uni-saarland.de/publications/files/zeller-tse-2002.pdf)
motivates bounded deletion minimization. Both local implementations are original,
not copied third-party implementations. Fixture contracts:
[JSON RFC 8259](https://www.rfc-editor.org/rfc/rfc8259.html),
[CBOR RFC 8949 §3](https://www.rfc-editor.org/rfc/rfc8949.html#section-3),
[MessagePack](https://github.com/msgpack/msgpack/blob/master/spec.md),
[Postcard](https://postcard.jamesmunns.com/wire-format).
