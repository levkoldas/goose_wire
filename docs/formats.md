# Formats and schemas

Choose a wire mapping before building descriptors. The same native type can have different
field names, payload shapes, numeric behavior and schema fidelity depending on the format,
profile and direction.

- [Documents and records](#documents-and-records)
- [Schemas and binary views](#schemas-and-binary-views)
- [Columnar batches](#columnar-batches)
- [Choose a mapping and understand its limits](#mapping-boundaries)
- [Build descriptors and interpret schema fidelity](#descriptors-and-schema-export)
- [Prepare and drain canonical output](#canonical-graph-output-and-completion)

## Documents and records

For application types, use the [document codec bridge](codecs.md#document-codecs).
For dynamic values, import the indicated module under `goose_wire`, parse into
a `DocumentOwner` with `parse_document`, and pass a `ValueRef` to `write_value`.
The first column gives the exact `formats` policy spelling. The policy selects
code generation, **not** automatic format detection.

| Policy | Module | Choosing a mapping |
| --- | --- | --- |
| `toml` | [toml](../goose_wire/toml.goose) | TOML 1.1 tables, arrays of tables and native date/time values. No null or byte strings. Use `preserve_source` and `write_edited` to keep comments around edits. |
| `csv`, `tsv` | [delimited](../goose_wire/delimited.goose) | Set `Options.format` and `headers: true` for a sequence of named records. Untyped cells stay text. With a nullable `Column`, an unquoted empty cell is null and `""` is empty text. Use `feed_rows` to avoid retaining the table. |
| `json5`, `jsonc` | [json_dialect](../goose_wire/json_dialect.goose) | Select `Options.format` explicitly. JSONC trailing commas require `allow_trailing_comma`. JSON5 hex integers become exact decimal tokens. Comments and original number spellings are not round-tripped. |
| `ndjson` | [ndjson](../goose_wire/ndjson.goose) | Each line is one strict JSON value. `parse_document` collects a sequence; `write_record` writes a single line. |
| `urlencoded` | [urlencoded](../goose_wire/urlencoded.goose) | Form encoding or RFC 3986 component escaping. Ordered pairs preserve duplicates. Set `record: true` for unique names, strict UTF-8 and typed field reads. Nested records require an explicit mapping. |
| `ini` | [ini](../goose_wire/ini.goose) | Strict, Extended or RawConfig syntax, without interpolation or includes. Use [ini_edit](../goose_wire/ini_edit.goose) to keep formatting. |
| `yaml` | [yaml](../goose_wire/yaml.goose) | Core, JSON or Failsafe resolution. `parse_syntax` retains graph structure and comments. `project` bounds alias expansion and rejects cyclic trees. Streaming buffers a document at a time. |
| `xml` | [xml](../goose_wire/xml.goose) | XML 1.0 with namespaces and ordered mixed content. `parse_model` reads the library's typed mapping, not arbitrary XML as a struct. DTD processing is non-validating; external entities are never fetched. |
| `ron` | [ron](../goose_wire/ron.goose) | Use `parse_typed` with a descriptor to distinguish native enum constructors, numeric widths and newtypes. An internally tagged record uses `parse_document`. |
| `kdl` | [kdl](../goose_wire/kdl.goose) | KDL 2 node and entry views, annotations and lossless edits. Use `parse_model` for the [JSON-in-KDL](https://github.com/kdl-org/kdl/blob/main/JSON-IN-KDL.md) mapping. |
| `bson` | [bson](../goose_wire/bson.goose) | Ordered documents, BSON-specific values, Decimal128 and vectors. Compressed and encrypted binary subtypes remain opaque. |
| `ion` | [ion](../goose_wire/ion.goose) | Ion 1.0 text and binary, typed nulls, symbols, annotations and datagrams. Supply shared symbol tables for imported symbols. |
| `smile` | [smile](../goose_wire/smile.goose) | Header flags, shared names and values, binary and big numbers. `parse_stream` and `write_stream` handle multiple roots. |
| `ubjson` | [ubjson](../goose_wire/ubjson.goose) | Draft 12. Optimized `U` arrays default to bytes; disable `uint8_arrays_as_bytes` for sequences. Nonfinite float output becomes null. |

For UBJSON output consumed by the pure Python decoder in
[py-ubjson 0.16.1](https://pypi.org/project/py-ubjson/0.16.1/), set
`containers: Containers.Delimited`. That decoder can consume the next
marker after an empty counted array or object, corrupting a sibling value.
Delimited output avoids this while preserving binary `U` arrays.

For incremental [NDJSON](https://github.com/ndjson/ndjson-spec), call `begin`
once, then `feed` with disjoint chunks. Advance by `consumed`. On `Record`,
use the published root **before** the next feed, which invalidates it. Pass the
remaining suffix again, even if empty and final, until `End`. Once `final`
is set, you may split that suffix further but cannot shorten or extend the
stream. LF and CRLF are accepted. Empty lines and a missing final newline are errors unless `skip_empty`
or `allow_unterminated` is enabled. `record_bytes` bounds each payload; input
and work budgets apply to the stream. See the [chunk-boundary examples](../goose_wire/ndjson_test.goose).

## Schemas and binary views

Keep schemas and backing bytes alive and immutable while readers reference
them. A generated Goose type alone cannot supply external field numbers,
schema evolution rules or a file identifier. The [schema example](../derive/schema_formats_examples/check.goose.in)
binds the same application record to five independent schemas.

| Policy | Module | Contract |
| --- | --- | --- |
| `protobuf` | [protobuf](../goose_wire/protobuf.goose) | `import_proto` or `import_files`, then `Options { schema, name }`. Preserve unknown fields and check schema changes with `compatible`. Use `export_proto` or `export_model` with explicit bindings. MessageSet is not supported. |
| `avro` | [avro](../goose_wire/avro.goose) | `compile_schema` and `Bound` for datums. Supply writer and reader schemas for resolution. Object containers support null, deflate, Snappy and Zstandard. |
| `bincode` | [bincode](../goose_wire/bincode.goose) | Bincode 2. Match byte order, fixed versus variable integers and array versus sequence layout. |
| `borsh` | [borsh](../goose_wire/borsh.goose) | Fixed little-endian layout; maps and sets require Rust-derived ordering. No custom comparator is inferred. |
| `thrift` | [thrift](../goose_wire/thrift.goose) | `compile_idl` and `Binding` for Binary, Compact or JSON. Message envelopes and framed reads are separate from bare structs. |
| `flatbuffers` | [flatbuffers](../goose_wire/flatbuffers.goose) | Native or BFBS schema, standard 32-bit offsets. `verify` checks the schema walk without a tape. Use [table views](../goose_wire/flatbuffers_view.goose) for direct access. |
| `capnproto` | [capnproto](../goose_wire/capnproto.goose) | Packed or unpacked messages. Direct pointer views and builders; schema projection takes a compiled schema request and root ID. |
| `flexbuffers` | [flexbuffers](../goose_wire/flexbuffers.goose) | No schema. `checked_view` verifies the buffer and supports indexed reads and key lookup. The root is at the end, so the whole frame must be available. |

Bincode and Borsh take a directional `DescriptorGraph` and the generated root
descriptor ID. Use `describe` with `Format.Model` and `MODEL_PROFILE` for these
graphs. Do not substitute the compiler's type ID. As with Postcard, a positional
schema cannot recover omitted fields or arbitrary untagged candidates.

## Columnar batches

[Arrow IPC](https://arrow.apache.org/docs/format/Columnar.html),
[Parquet](https://parquet.apache.org/docs/file-format/) and
[ORC](https://orc.apache.org/specification/ORCv1/) exchange a
[columnar `Batch`](../goose_wire/columnar.goose), not a `DocumentOwner` or
a generator `formats` entry. Columns form a preorder forest with parent
indices. A buffer addresses `batch.bytes` or the original input. Keep the
input stable and pass **that same input** to `view` and to a downstream
writer. `concat` materializes an independent destination and rebases offsets.
Byte-identical dictionary values are stored once and retain their original
indices. Different unordered dictionaries are appended and the right-hand
indices rebased if they fit. Different nonempty ordered dictionaries are
rejected because appending them cannot guarantee their declared order.

Each module exports `read_batch(input, batch, ws, options)` and
`write_batch(batch, source, out, ws, options)`. Start with an empty batch
and ready workspace. Reset the workspace between operations. Projection
uses top-level field ordinals in file order; empty means all fields.

| Module | Reading and writing |
| --- | --- |
| [arrow_ipc](../goose_wire/arrow_ipc.goose) | Streams and files, V4/V5 input and V5 output. `read_next` iterates batches; `poll_stream` handles partial input. Uncompressed buffers may be views. LZ4 frame and Zstandard compression. Dictionary deltas are read; file output requires unchanged dictionaries. |
| [parquet](../goose_wire/parquet.goose) | V1/V2 data pages. `read_metadata`, `read_page_index` and `page_for_row` support planning. `scan` visits row groups. Preserves `PARQUET:field_id` on nested fields. Other per-column metadata requires a leaf and at least one row group. Snappy, gzip, Zstandard and LZ4_RAW; no encrypted or external chunks. |
| [orc](../goose_wire/orc.goose) | Struct roots, stripe scans and indexed row-group reads. RLEv1/v2, direct and dictionary strings, zlib, Snappy, LZ4 and Zstandard. Supply timezone rules for non-UTC local timestamps. Writes one indexed group per stripe when indexing is enabled. |

The [batch benchmark](../bench/batches.goose) constructs a two-column input,
writes all three representations, then checks every decoded buffer. For
independent checks, run the [PyArrow and PyORC drivers](acceptance.md#format-interoperability).

## Mapping boundaries

For the direct codecs and the Model recorder, pass a `goose_wire_descriptor::MappingContext` to generated `describe`, not a
human-readable Boolean. Use the [profile constants](../goose_wire/descriptor.goose) in the
`goose_wire_descriptor` namespace. A profile identifies a wire mapping, **not** a
workspace operation ID or a Postcard root descriptor ID.

| Format | Profiles | Constraints |
| --- | --- | --- |
| JSON | `JSON_NORMAL`, `JSON_JCS` | Rejects nonfinite numbers and duplicate decoded names. Non-string map keys require an explicit adapter. Nullable option and unit values can collide without an adapter. |
| CBOR | `CBOR_NORMAL`, `CBOR_DETERMINISTIC` | Transcoding a tag requires a recognized mapping in the destination. Deterministic encoding can coalesce NaN representations. |
| MessagePack | `MESSAGEPACK_NAMED`, `MESSAGEPACK_TUPLE` | No native numeric `i128` or `u128` representation. Extensions need a recognized destination mapping. The tuple profile also accepts positional structs in deserialization-enabled declaration order. |
| Postcard | `POSTCARD_STANDARD` | Descriptor-directed. Use a typed request, not schema-free `read_any`. Arbitrary captured values cannot be decoded without a schema for their wire representation. |
| Model | `MODEL_PROFILE` | Only the model recorder permits `model_human_readable` to select the readability branch. |

Runtime type registration is finite, not arbitrary type erasure. Untagged `Missing` has no
scalar root or sequence representation; use an explicit presence adapter. Unsupported
capabilities are deliberate rejections. Strict and canonical mappings must not silently
coerce unsupported values.

When a MessagePack container is truncated, the parser diagnoses present children before
reporting missing later children. Nested syntax and count-limit errors therefore stay
consistent across chunk boundaries.

For the precise interoperability options and which comparisons require matching bytes
rather than matching values, see the
[reference configuration](../interop/configuration.json) and
[fxamacker configuration](../interop/fxamacker/configuration.json). These specify
comparisons, not results. Only the [acceptance workflow](../tools/accept.py) records pass
or fail for a run.

### Numbers and captured values

Ordinary float readers use IEEE round-to-nearest, ties-to-even. If you require a bit-exact
round trip, use `goose_wire_float_adapter::narrow_lossless` or
`goose_wire_float_adapter::widen_lossless`. They check signed zero and NaN payloads too. A
changed conversion reports `Range` instead of silently delivering a rounded value.

[Captured JSON values](codecs.md#capture-unknown-members) preserve exact decimal lexemes
during inspection and JSON forwarding. Replay to CBOR and MessagePack uses the same
exact-integer projection as transcoding: supported integral spellings convert without
rounding. Fractional or exponent spellings and unsupported integer widths require an
explicit numeric representation. Postcard does not support replay of arbitrary dynamic
values.

### JSON scanning

`Scanner.Block` builds a structural index local to each feed for chunks of at least 64
bytes. `Scanner.Indexed` forces indexing; `Scanner.Scalar` is the byte-by-byte reference.
Strict validation keeps decoded names for
[duplicate checks](runtime.md#duplicate-name-checks) without retaining scalar value
payloads.

## Descriptors and schema export

Build the graph for the **same direction and mapping** you intend to use. The
[owned decoding example](codecs.md#helper-encoding-and-owned-decoding) passes
`Direction.Deserialization` and `JSON_NORMAL` for ordinary JSON input. A field’s
`declared_type_id` identifies its native type; `type_id` identifies its directional wire
representation.

With paired registered codecs and a concrete `wire_type`, the field descriptor retains the
codec callable IDs. The `EXPLICIT_WIRE` policy bit identifies the concrete wire type. Both
document and incremental Postcard parsers can follow that schema without calling
application hooks. Unresolved hooks, flattening and skips remain subject to rejection, and
the declared exact, approximate or opaque fidelity does not change.

To implement an exporter, call
`goose_wire_descriptor::visit(graph, state, workspace, callback)`. It validates and
traverses the flat type, field, variant and edge records once, even in cyclic graphs. Your
exporter must still apply directional policies and report constraints the target notation
cannot express.

### Read the fidelity report

Two native values can map to the same output. Deterministic CBOR coalesces NaNs and JSON
Canonicalization Scheme (JCS) normalizes signed zero. These mappings are noninjective;
classifications from ordinary and custom children still propagate to their parents.

JSON Schema validates parsed instances, while the typed decoder also checks the original
input and runtime limits. Read the per-node reason flags and runtime-only annotations
alongside the schema:

- **Integer spelling:** JSON Schema accepts mathematical integers such as `1.0` and `1e0`.
  A typed integer reader rejects fraction and exponent spellings instead of coercing a
  float. Integer ranges therefore over-approximate accepted lexemes, including in nested
  fields and byte arrays.
- **Names:** duplicate properties are a parser concern outside JSON Schema’s
  object-instance model, even when the structural property rules are exact.
- **Runtime constraints:** annotations disclose IEEE rounding, numeric-token budgets,
  UTF-8 byte bounds, default and hook effects, declared borrowing lifetimes and immutable
  leases. Defaults and formats are annotations, not promises that a validator enforces
  runtime behavior.

The [native runtime consumer](../goose_wire/schema_runtime_test.goose) emits typed-decoder
observations. The
[independent Draft 2020-12 comparison](../tests/schema_runtime_validate.py) checks exact
Boolean acceptance and examples of runtime-only rejection for text byte lengths, float
ranges and lexical budgets.

### Understand object and variant shapes

- **Struct tags:** `StructTagMapping` identifies the actual required virtual `Text` field.
  The schema constrains its directional value with `const`.
- **Newtype variants:** `VARIANT_NEWTYPE.payload_type` points directly to the sole field’s
  resolved wire descriptor. It does not add a second `NEWTYPE` wrapper. Genuine named
  newtypes keep their own wrapper and identity.
- **Fallback variants:** `fallback_variant` gives the declaration index of the `other`
  variant, not a Boolean. Deserialization keeps known tags and aliases constrained and
  adds branches only for unknown discriminators. Ignored payloads follow the declared
  unit-fallback policy. Serialization emits only the fallback’s declared wire name.
- **Flattened internally tagged enums:** each branch merges the selected payload fields
  with all outer fields before closing the object. This preserves aliases, required fields
  and explicit unknown fallbacks without widening the known payloads.
- **Captured members:** a dynamic `CAPTURE` bag has a Map descriptor without edges, unlike
  a typed `Map<K,V>`. The storage field is not a named wire property. The schema
  explicitly allows additional properties and approximates retained order, duplicate
  checks and budgets.

### Budget schema output

Schema export checks each bounded output block and retained node report against the budget
before growing native storage. Output bytes count alongside existing result reservations.
Cancellation or failure discards the unpublished output and releases only its
reservations. The [schema admission consumer](../goose_wire/schema_admission_test.goose)
covers quotas at and one past the limit, retained occupancy, cancellation during long
strings and completed comparison work.

## Canonical graph output and completion

Use a prepared graph to validate and sort a whole root before sending bytes to a sink.
**Preparation is atomic; draining commits a prefix.** Unsupported values and
preparation-budget failures occur before the first sink callback. Once a sink accepts
bytes, failure, cancellation or traversal-budget exhaustion cannot retract them. If you
need to restore a destination’s original length on failure, use the atomic
`write_document` or `encode_append` APIs instead.

### Prepare the graph

- **JCS:** call `goose_wire_json::prepare_output(document, output, workspace, options)`
  with a caller-owned `goose_wire_json::Output` and `style: goose_wire_json::Style.JCS`.
  JCS sorts decoded names by UTF-16 code units, preserves Unicode scalar sequences, uses a
  conservative exact-number domain for typed integers and reports normalization
  collisions. Dynamic decimal tokens require explicit `decimal_binary64`.
- **CBOR:** call
  `goose_wire_cbor::prepare_output(value, output, workspace, options, limits)` and select
  `deterministic: true` for the core deterministic profile. The graph retains generic tags
  and structural key groups. Deterministic key encodings sort bytewise. Semantic
  duplicates and collisions introduced by output normalization are separate errors.

Both graphs own their encoded fragments independently of the source document. They retain
one append-only byte spool, pieces for each occurrence and child indexes, not a second
flattened root. Retained graph storage, sorting indexes, key encodings and traversal
frames share the workspace scratch limit. Cleanup never rewinds work counters.

### Drain to a sink

1. Start with `goose_wire_piece_stream::begin(state, output, workspace)`.
2. Drive
   `goose_wire_piece_stream::poll(state, output, workspace, sink_lease, poll_function)`
   using a poll function that returns `goose_wire_stream::SinkPoll`.
3. Keep graph bytes, sink lease, workspace generation, limits and options unchanged until
   completion or cancellation.

On `DrainStatus.NeedOutput`, wait until the sink can accept more and poll again. After a
short write, the stream remembers the current piece, child position and span offset.
`bytes_written` counts only externally accepted bytes, including a prefix accepted
together with an error.

### Finish or cancel

A hashing or signing sink can update private state as it accepts bytes. Publish the digest
or signature only through
`goose_wire_piece_stream::complete_sink(state, output, workspace, sink_lease, completion_function)`.
This invokes the typed finalizer once, only after the entire matching graph has drained
successfully. It does not invoke the finalizer for incomplete, failed, cancelled, stale or
already-finalized operations. The sink supplies the cryptographic algorithm and manages
its keys.

To stop an active or suspended drain, call
`goose_wire_piece_stream::cancel(state, workspace)`. Cancellation reports `Cancelled` and
returns false; it does not retract a prefix.

After a terminal state, call the backend’s `reset_output` **before** resetting the
workspace. This invalidates the output epoch and releases graph scratch. See the
[piece-stream consumer](../goose_wire/piece_stream_test.goose) for concrete sink calls.

[Project overview](../README.md) · [Application codecs](codecs.md) ·
[Runtime and ownership](runtime.md)
