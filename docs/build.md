# Building goose_wire

Run these commands from the repository root on Linux x86-64.

## Application build

Install Bash, Git, `jq`, GNU coreutils and findutils, CMake 3.27 or newer,
Ninja, a C compiler and a C++20 compiler. You need network access to GitHub
for the first fetch. No Python environment, Go, Rust, test corpora or
prebuilt Goose distribution is required.

```sh
bash tools/build.sh
GOOSE="$PWD/compiler/build/user/goose"
"$GOOSE" run examples/pull_source/main.goose --offline
"$GOOSE" run examples/recursive_pool/main.goose --offline
bash examples/external_backend/run.sh "$GOOSE"
```

[Generate your first codecs](codecs.md#generate-application-codecs) with this
compiler. Keep its checkout in place: it contains the standard library and
build support files.

[The script](../tools/build.sh) fetches the locked commit, applies the patch
in a private directory and checks the source SHA-256 before installing it as
`compiler/`. The patch includes the embedded runtime header. Reruns check the
existing checkout offline and reuse the Ninja build. A mismatch stops the
build without resetting or patching your files. Preserve local edits and move
the mismatched checkout aside before retrying.

## Development and release build

Use this path for verification, benchmarks, fuzzing and release evidence.
It shares `compiler/` with the application build but has its own build directory.
It regenerates the embedded header independently and produces a working set of
[example codecs](codecs.md). It does **not** run the conformance or benchmark
suites or seal the [acceptance ledger](acceptance.md).

### Prepare a fresh checkout

1. Install Git, CPython **3.14.10** with `venv` and pip, and the tools matching
   the exact version lines in [toolchain.lock.json](../toolchain.lock.json).
   The build checks the entire lock, including Clang, Go, Cargo and Rust.
2. With `python3` pointing to that interpreter, create the environment and
   install the compiler and fixture inputs:

   ```sh
   python3 -m venv .venv
   .venv/bin/python tools/bootstrap.py
   ```

   Bootstrap verifies and extracts the upstream Goose v2026.6 Linux x64
   distribution into `goose-v2026.6-linux-x64/`, prepares `compiler/` at the
   pinned revision with the local patch, and installs the JSONTestSuite,
   JSON Schema and SoftFloat checkouts under `fixtures/`. The release binary
   generates the first runtime header; it cannot replace the patched compiler.
3. [Install the locked Python packages](dependencies.md#install-the-locked-python-packages)
   in that same `.venv`. This is a separate step. The complete distribution
   set, including pip, must match [requirements.lock.json](../requirements.lock.json).
   These are observed versions, not archive hashes. The [msgspec lock](../bench/reference/msgspec.lock.json)
   also pins the wheel URL and SHA-256.

See [dependency setup](dependencies.md) for offline transfer, recovery and
verification. `.venv/bin/python tools/bootstrap.py --check` verifies the five
bootstrap inputs without downloading anything; it does not test the Python
packages or system toolchain. Leave the compiler's local changes intact.

## Build and generate

Finish concurrent source edits first. With the dependencies in place, run:

```sh
.venv/bin/python tools/build.py --jobs 1
```

The compiler is `compiler/build/reproducible/goose`. The build script does
not fetch a substitute compiler package. Compiler CMake uses vendored TinyCC,
subprocess and cute_spirv. Missing prerequisites, incompatible versions,
changed locks or pinned corpus inventories, and missing native exporter
integration fail the build.

[The build script](../tools/build.py) performs these steps:

1. Inventory the [normative design](Goose_Serialization_Design_v2.docx), the
   complete upstream distribution, compiler base revision **and actual local
   source tree**, corpus revisions and inventories including SoftFloat, installed
   Python distribution files, `interop/Cargo.lock`, `interop/fxamacker/go.sum`
   and available reference locks.
2. Set `GOOSE_RUNTIME` to the patched `compiler/src/runtime` and use the bootstrap
   compiler to regenerate `compiler/src/runtime_inline.h`.
3. Configure a fresh CMake **Release** build with Ninja, build native `goose`,
   then regenerate the runtime header with it. If the header changes, rebuild
   and check it again. Unstable regeneration or changes to inputs during the
   build invalidate the result.
4. Run native `describe-types` with schema `goose.describe-types/1`, concrete
   example roots and the resolved `container_default` and `borrowed_length`
   callables. Export uses the compiler's resolved type graph without executing
   application code.
5. Generate the example facade, validate its immutable source and manifest,
   run a native capability and matcher probe (including bounded fallback and
   intended unsupported operations), and emit the embedded runtime C.

## Where the results go

| Option | Default | Contents |
| --- | --- | --- |
| `--build-dir` | `compiler/build/reproducible/` | Compiler and build products. The stable `acceptance-generation/` subdirectory holds `models.goose`, `goose_wire.json`, `model_export.goose`, `types.json`, `codecs.goose` and immutable generated sets. |
| `--out` | `artifacts/native-build/` | Observations only: `runtime.c`, `build-probe.json`, `provenance.json`, generation observations, package, mapping, ownership, effects, capabilities, algorithm and validation-plan manifests, plus library, type and generation evidence. |

This separation keeps random acceptance-run paths out of the actual compiler
export and generated source. Preserve the checkout, local patches, dependency
locks and invocation manifests. Provenance records every generated file's hash,
actual compile commands and flags, CMake cache, compiler, runtime, generator,
target and schema identities, dependency locks and source inventories. Corpus
pins describe committed archive bytes; generated-output hashes are observations,
not permanent source locks. Reproducing the sources and toolchain does not
promise identical machine code across hosts, absolute paths or system linkers.

## Inspect provenance and check the build

Refresh the input inventory alone, or also bind it to a validated facade:

```sh
.venv/bin/python tools/provenance.py --out artifacts/source-provenance.json
.venv/bin/python tools/provenance.py --out artifacts/native-build/verified-provenance.json \
  --goose compiler/build/reproducible/goose \
  --facade compiler/build/reproducible/acceptance-generation/codecs.goose \
  --types compiler/build/reproducible/acceptance-generation/types.json
```

After a build, independently check the generated manifests, preserved upstream
vectors and rejection guards:

```sh
.venv/bin/python tools/build_conformance.py \
  --goose compiler/build/reproducible/goose \
  --build-provenance artifacts/native-build/provenance.json \
  --out artifacts/build-conformance.json
```

The [numeric](../source-attribution/numeric/lock.json) and
[UTF-8/hash](../source-attribution/utf8-hash/lock.json) attribution locks
record exact upstream revisions or content-addressed standards snapshots,
complete sources and licenses, local-file identities, arithmetic, table and
ownership changes, and preserved vector pins. The dedicated runners exercise
the translated native implementations. Notices and the build's validation plan
are not test results. See [acceptance](acceptance.md) for the separate observed
validation manifest, [benchmarks](benchmarks.md) for the pinned reference
implementations, and [fuzzing](fuzzing.md) for sanitizer and coverage campaigns.

## Why the compiler patch matters

The compiler is based on [Goose `34cdaa04`](https://github.com/aardappel/goose/commit/34cdaa04f3c2577c987ac957cdbb84ceae07b7e5),
newer than the bootstrap release. The library uses the standard library’s wide
integer operations, Base64URL encoder and OS entropy. The exporter resolves
file-local namespace aliases in generated defaults. It rejects linear resources and suspended
coroutine frames rather than treating them as ordinary copyable wire data.

These are compiler fixes, not serialization API workarounds. Invocation
manifests hash the actual implementation and regression sources. The paths
below are relative to `compiler/test/` unless marked otherwise.

- **Packed arithmetic.** The runtime accepts byte-aligned output references for
  `mul_wide`, `add_carry` and `sub_borrow`, matching Goose's packed layout.
  The [sanitized limb oracle](../tests/limb_oracle.py) treats incompatible
  pointer alignment as a compile error.
- **Stored references.** A checked, completed nonrecursive callee can preserve
  known stored-slot provenance on a returned reference. Scratch shrink checks
  distinguish slot-readable stored root fields from retargetable standalone
  references. Known direct roots, indirect slice-slot reachability, relative
  references and the prohibition on storing references into grow-shrink
  elements retain their checks. See `lifetimes/root_stored_reference_shrink.goose`
  and `errors_tc/root_stored_reference_growshrink.goose`.
- **Deferred actions.** Conditional exits from inlined boolean functions run
  defers even without stack-watermark saves. See `codegen/defer_exits.goose`.
  When an exit runs a deferred shrink, a slice read from a stored field
  remains valid across cleanup of grow-shrink scratch. A returned collection
  can also retain references to owners whose types cannot occur inside the
  discarded elements, such as borrowed member names. Direct views into
  discarded elements are still rejected. See `lifetimes/defer_shrink_exits.goose`
  and the `errors_tc/defer_shrink_*` controls.
- **Temporary holder arrays.** Loops retain known initial element roots, type
  and local owner in the existing store-provenance graph. Later mutable-element
  stores still participate in shrink checks; unknown contents keep conservative
  treatment. `lifetimes/literal_sequence_shrink.goose` covers five literal-only
  iterations. The `errors_tc/` controls `literal_sequence_growonly_shrink.goose`,
  `literal_sequence_mutated_growonly_shrink.goose` and
  `shrink_elem_refs_for_temp.goose` require rejection of live views.
- **Root projections.** Stored root reference components follow their recorded
  store sources. Ordinary local reference bindings remain conservative.
  `lifetimes/root_projection_source.goose` forwards an external component
  through a projection. The `errors_tc/` controls `root_projection_rebound.goose`,
  `root_projection_incoming_source.goose` and `root_projection_incoming_holder.goose`
  require rejection of dangling views. All four are registered in
  [ownership conformance](../compiler-conformance/ownership_test.py).
