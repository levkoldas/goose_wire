# goose_wire

Native [Goose](https://github.com/aardappel/goose) serialization for **31 wire formats**, from JSON and TOML to Protocol Buffers and Parquet.

Define your types in Goose. Put wire names, aliases and format choices in a small JSON policy. `goose_wire` reads the compiler’s resolved types and generates ordinary Goose functions you can inspect, compile and call. No source scraping or foreign codec runtime is involved.

[Build](docs/build.md) · [Generate codecs](docs/codecs.md) · [Formats](docs/formats.md) · [Streaming and ownership](docs/runtime.md) · [Examples](examples/)

## One field, two names

Suppose an older client sends `name`, but your current JSON API writes `displayName`. The [example model](derive/examples/models.goose) keeps the Goose spelling:

```goose
struct Record {
    id: u64,
    display_name: u8[],
    active: bool = default_active(),
    scores: u16[]
}
```

The [policy](derive/examples/goose_wire.json) selects camel case, treats `display_name` as text and accepts `name` on input. The generated reader can decode this record:

```json
{"scores":[4,9],"name":"Ada","id":7}
```

The writer emits the current name and the default value for `active`:

```json
{"id":7,"displayName":"Ada","active":true,"scores":[4,9]}
```

Both spellings identify the same field. Sending both is a duplicate, not a last-write-wins update. See the [round-trip example](docs/codecs.md#helper-encoding-and-owned-decoding) for the complete caller, including error handling and workspace reset.

## Run an example

On **Linux x86-64**, install Bash, Git, `jq`, GNU coreutils and findutils, CMake 3.27+, Ninja, a C compiler and a C++20 compiler. **No Python is needed** to build Goose, generate codecs or run your application.

```sh
git clone https://github.com/levkoldas/goose_wire.git
cd goose_wire
bash tools/build.sh
compiler/build/user/goose run examples/pull_source/main.goose --offline
```

The [build script](tools/build.sh) fetches and verifies the pinned Goose source with the project patch. Stock Goose lacks the type exporter and runtime support required here. Next, [generate codecs and round-trip the record above](docs/codecs.md#generate-application-codecs).

The [reader](examples/pull_source/main.goose) consumes `12345` in small chunks and delivers the number once. For a more involved example, [decode a recursive structure](examples/recursive_pool/main.goose) into a caller-owned pool or [register an external backend](examples/external_backend/).

## Choose the interface

| When you need to… | Start here |
| --- | --- |
| Read or write an application type | [Generated codecs and field policy](docs/codecs.md) |
| Read configuration, tabular data or a stream of records | [Text formats, CSV, TSV and NDJSON](docs/formats.md#documents-and-records) |
| Exchange schema-bound messages or inspect a buffer in place | [Schemas and binary views](docs/formats.md#schemas-and-binary-views) |
| Read or write columnar batches | [Arrow IPC, Parquet and ORC](docs/formats.md#columnar-batches) |
| Inspect unknown data or retain a subtree | [Documents, leases and frozen values](docs/runtime.md#dynamic-values) |
| Process a large array incrementally | [Root-array visitors](docs/codecs.md#root-arrays) |
| Produce canonical bytes for hashing or signing | [JSON JCS and deterministic CBOR](docs/formats.md#canonical-graph-output-and-completion) |
| Describe what a reader accepts or a writer emits | [Directional schemas and fidelity](docs/formats.md#descriptors-and-schema-export) |

Choose the representation before generating code. A CSV row has scalar cells, a Protocol Buffers field has a stable number, and a Parquet reader can skip entire columns. The [format guide](docs/formats.md) lists the APIs, mapping limits and runnable examples.

## Development and validation

Python is for the [locked development build](docs/build.md#development-and-release-build), independent correctness checks, benchmarks, fuzzing and release evidence. You can reuse the compiler checkout from the quick start.

The [runtime](goose_wire/) and [generator](derive/) are written in Goose. The [compiler patch](tools/compiler.patch) applies to the exact upstream revision in [the dependency lock](requirements.lock.json). The patch is based on [Apache-2.0-licensed Goose](source-attribution/numeric/licenses/Goose-Apache-2.0.txt); the [source inventories](source-attribution/) record additional algorithm sources, licenses and test vectors.

- [Build and provenance](docs/build.md) · [Design specification](docs/Goose_Serialization_Design_v2.docx)
- [Release acceptance](docs/acceptance.md) · [Requirement ledger](acceptance/requirements.json) · [Interoperability settings](interop/configuration.json)
- [Fuzzing](docs/fuzzing.md) · [Benchmark methodology](docs/benchmarks.md) · [Historical measurements](docs/measurements.md)

A release seal applies only to its recorded inputs. The historical measurements predate the `goose_wire` rename and are not performance claims for this checkout.
