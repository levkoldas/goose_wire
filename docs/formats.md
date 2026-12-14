# Formats and schemas

Choose a wire mapping before building descriptors. The same native type can have different
field names, payload shapes, numeric behavior and schema fidelity depending on the format,
profile and direction.

- [Choose a mapping and understand its limits](#mapping-boundaries)
- [Build descriptors and interpret schema fidelity](#descriptors-and-schema-export)
- [Prepare and drain canonical output](#canonical-graph-output-and-completion)

## Mapping boundaries

Pass a `goose_wire_descriptor::MappingContext` to generated `describe`, not a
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
