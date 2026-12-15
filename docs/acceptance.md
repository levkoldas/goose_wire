# Release acceptance

A release requires both **a fresh passing run** and **reviewed evidence for
every mandatory requirement**. [The acceptance runner](../tools/accept.py)
builds the compiler and runs the suites. It imports measurements; it never
runs the benchmark or approves a performance claim just because the data loaded.
The [pre-rename measurements and seal](measurements.md) do not cover goose_wire.

## Format interoperability

The runner discovers native `*_test.goose` files and generator integration
scripts. The original requirement ledger and performance matrix do not
certify every feature of the additional formats. Independent reference
checks have their own prerequisites; they are not application dependencies.
For example, use `protoc` for Protocol Buffers and a separate Python
environment with PyArrow and PyORC for the columnar checks:

```sh
GOOSE=compiler/build/reproducible/goose
python3 interop/xml_differential.py "$GOOSE"
python3 interop/protobuf_check.py
python3 interop/arrow_ipc_pyarrow.py "$GOOSE"
python3 interop/parquet_pyarrow.py "$GOOSE"
python3 interop/orc_pyarrow.py "$GOOSE"
```

The [reference drivers](../interop/) also include corpus and cross-language
checks for schema, document and compression codecs. Some require an upstream
corpus or a separate reference toolchain. Keep these outside the locked
development environment.

## 1. Measure the current checkout

Follow the [development build guide](build.md#development-and-release-build) and [benchmark prerequisites](benchmarks.md#prerequisites).
Acceptance also needs Bash, `jq`, Make, Git and a loadable MPFR shared library.
Run from the repository root. Choose unused paths for the matrix and its review;
never overwrite the bytes an earlier reviewer inspected.

Build first, then run the full workload and independent-reference matrix. This
example assumes CPUs 18 and 19 are allowed. Choose two available CPUs on your
host and keep the worker on one of them, or omit both `taskset -c 18,19` and
`--worker-cpu 19` to inherit affinity.

```sh
.venv/bin/python tools/build.py --jobs 1
PATH="$PWD/.venv/bin:$PATH" taskset -c 18,19 .venv/bin/python bench/run.py \
  --goose compiler/build/reproducible/goose --cc cc \
  --worker-cpu 19 --workloads all --references all --samples 9 --iterations 12 \
  --elements 4096 --out bench/results/new-run
```

Keep the entire results directory. Acceptance hashes `metadata.json`,
`summary.json`, `samples.jsonl` and `thresholds.json` into `input_id` before
joining any manual evidence. It rechecks them after execution and during import.
A changed raw sample invalidates the review even if the summary is unchanged.
Receipt locations are observations, not semantic input identity.

## 2. Obtain the identity and review the evidence

Run acceptance without a review to establish the exact inputs:

```sh
.venv/bin/python tools/accept.py --out artifacts/acceptance \
  --benchmark-report bench/results/new-run
```

**This is not a passing release run.** Expect unresolved performance rows and
exit 1. Inspect `artifacts/acceptance/report.json` and the run's `unresolved.json`;
do not mistake a build, import or suite failure for a missing review. Each fresh
run writes `source-identity.json` in its `run-*` directory after building and
before running suites. A valid import reports `imported-not-row-approval`.

Review the [raw repetitions and threshold tradeoffs](benchmarks.md#reproducibility-artifacts),
reference policies, output checks, distributions, memory, generated sizes and
build costs. Include regressions, missing metrics and the limits of each
comparison. Inspect the actual rows in the [requirements ledger](../acceptance/requirements.json).
Do not approve unavailable measurements or infer whole-decode speed from
matcher timings.

Write a new reviewer artifact at `artifacts/verification/new-review.json` using
[the manual evidence schema](../acceptance/manual.schema.json). Create its
parent directory if needed. Store reviews outside the inventoried source trees
so the review does not change the identity it attests to.

- Use schema `goose.acceptance-manual/1`, the exact `input_id`, an identified
  `reviewer` and a `requirements` array. For each reviewed row, use its `id`
  and unchanged `contract_sha256` from the report. Give its status, rationale,
  coverage, [coverage bindings](#coverage-bindings) and concrete proof. A
  completed row must have no `unproven` obligations.
- Cite executed assertions or exact report fields. A `benchmark` proof checks a
  JSON pointer and expected value in `metadata.json`, `summary.json` or
  `thresholds.json`. For a `manual` proof, point to a specific finding in the
  supplied artifact's `observations` for that requirement, with source paths,
  hashes, line ranges and reasons. Historical suite labels and blanket “all
  green” statements are not evidence.
- `--manual-evidence` may be repeated for separate reviews. Do not name the
  same requirement twice. Each manual review supplies the whole reviewed row,
  not just an extra note for an existing proof.

## 3. Run final acceptance

Keep the same build directory and freeze sources, configuration, compiler,
generated bytes, dependencies and measured files between the preliminary and
final fresh builds. If a measured source or toolchain changes, rebuild,
remeasure in another new directory and review the new identity.

```sh
.venv/bin/python tools/accept.py --out artifacts/acceptance \
  --benchmark-report bench/results/new-run \
  --manual-evidence artifacts/verification/new-review.json
```

Require **exit 0 and `complete_seal: true`** in `artifacts/acceptance/report.json`.
That file contains the latest result, including the run directory. Each
invocation retains a separate `run-*` directory with its own `report.json`,
byte-exact stdout and stderr, exit statuses, executable and output hashes,
command environments, full input inventories and `unresolved.json`. Missing,
stale or failed evidence prevents sealing. Check unresolved requirements,
failed commands and other failures separately.

For diagnostics only, pass both `--goose` and matching `--build-provenance`.
A reused build cannot satisfy `build.single-command`, even if every suite passes.

## What the runner executes

The runner builds through `tools/build.py`, checks Release build and generation
provenance, and revalidates generated manifests, upstream vectors and rejection
guards. It then exercises:

- Native runtime and derive suites, compiler conformance, generated integration
  fixtures, the [helper encoding and owned decoding example](codecs.md#helper-encoding-and-owned-decoding),
  every source `examples/**/main.goose` and the external-backend shell integration.
- JSONTestSuite, exact vectors, external schema validation, MPFR, shortestness,
  SoftFloat and bigint oracles, Rust and generated typed Rust interoperability,
  and fxamacker.
- Admission, source, sink and process boundaries, five targeted mutations,
  [sanitizer and coverage-guided campaigns](fuzzing.md), and native coverage
  and reducer consumer checks.

Command order is fixed. Fuzz payload generation and scheduling use a fixed seed;
finite campaigns do not establish exhaustive coverage. Dedicated runners check
expected compiler rejections, process exits and mutation kills. Arbitrary
failures and exit 77 do not pass. Changes to compiler, runtime, generator,
sources, corpora or dependencies during execution invalidate acceptance.

After the suites, `tools/provenance.py` receives `--validation-commands`,
`--source-identity` and `--out`. It joins immutable `observed-commands.json`
records with the exact-vector and reference configuration and the input identity
in `validation.manifest.json` (schema `goose.validation-manifest/1`). Missing,
blocked, failed or changed evidence cannot pass this check. The manifest does
not seal requirements; that is a separate decision.

## How requirements are resolved

The [ledger](../acceptance/requirements.json) defines mandatory contracts, not
results. [The evidence mapping](../acceptance/evidence.json) and exactly three
review files connect them to concrete proof:

- [Runtime](../acceptance/reviewed-runtime.json)
- [Formats](../acceptance/reviewed-formats.json)
- [Generator and build](../acceptance/reviewed-generator-build.json)

The three files use `goose.acceptance-evidence/1`. Together their rows must
cover every ledger ID exactly once. Each file is reported by path and hash.
Unknown or duplicate IDs, malformed proof hashes and contradictory complete
assertions fail. Compatible current central and file reviews retain both sets
of proofs. Stale central source assertions are explicitly superseded. An older
central claim of completeness cannot erase a required review's open obligations.

### Coverage bindings

Each complete or terminal-pending review needs `coverage_bindings` with exactly
`behavior`, `failure`, `interoperability` and `format_restrictions`. For each:

- Declare `applicability` as `required` or `not-applicable` and give a nonempty,
  scoped `reason`. Non-applicability needs a reviewed explanation of normative
  scope; it is not an inferred waiver.
- List unique, zero-based `proofs` indices into that review's `proof` array.
  Required bindings need actual proofs. Associate each assertion only with
  obligations it establishes.

Merging compatible reviews remaps indices and rejects contradictory
applicability. The finalizer rechecks current observations and publishes each
association. Coverage prose and suite membership alone do not suffice.

### Source reviews

Four structural claims permit a `source-review` proof in a review file:
`compiler-export.resolved-graph`, `compiler-export.iterative-scc`,
`generator.native` and `generator.code-size`. An identified reviewer provides
the control-flow argument and exact source, function, line, hash and anchor
citations. Acceptance verifies the cited bytes and scopes and binds the
observation to the final `input_id`; the source review need not hash itself.
This is manual architecture evidence, not an inferred command pass. It cannot
replace behavioral evidence for other rows.

Two other cases require command-observed assertions alongside source review:

- `enum.candidate-cache`: review may establish that the optional mismatch cache
  is absent. Cite actual candidate and hook assertions too. Introducing a cache
  would still require proving its behavior.
- `generator.finite-registration`: cite actual runtime dispatch control flow and
  exercised alternatives in registration consumers. Generation-time loops do
  not establish finite runtime dispatch.

### Terminal checks

Four report-level rows are never pre-approved: `validation.ledger`,
`validation.format-restrictions`, `build.acceptance-report` and
`build.single-command`. Each has status `terminal-observation-required`, a
`terminal` proof naming the same requirement, and one pending obligation:
`Current-run terminal verification is required.`

After ordinary evidence is joined, acceptance writes immutable
`terminal-basis.json`, records current proofs, provenance and command coverage
in `terminal-observations.json`, constructs the four results and verifies the
entire ledger including those results before sealing. The observation includes
every row's final status and typed coverage trace without hashing its own
eventual report.

The `acceptance-guards` consumer exercises the same join and finalizer with real
subprocess and file fixtures. It covers missing, stale, failed, omitted-stage,
contradictory, premature-terminal and malformed-coverage claims as well as
positive finite-closure controls. It runs the real exporter and generator twice
through the production build helper, using a stable generation workspace and
separate observation directories. To run it independently, use the selected
native compiler and a fresh output path:

```sh
.venv/bin/python tools/acceptance_test.py compiler/build/reproducible/goose \
  --output artifacts/acceptance-guards-identity/report.json
```
