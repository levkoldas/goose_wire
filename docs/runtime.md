# Runtime and ownership

Choose a result by how long it must live. A callback can inspect a view without copying
it. A value that must survive a document reset needs its own storage or an owner
independent of the document.

| If you need… | Use | Keep alive |
| --- | --- | --- |
| An ordinary, self-contained result | [Owned helper decoding](codecs.md#helper-encoding-and-owned-decoding) | The result itself. The parse and decode workspaces can be reset. |
| Temporary access to parsed data | A document `ValueRef` or [visitor delivery](#handwritten-visitors) | The document at the same epoch. Read scoped views inside the callback. |
| A native text or byte slice | [Borrowed decoding](#leases-and-borrowed-views) | The immutable input lease or retained owner backing each view. |
| A dynamic value independent of the tape | [Frozen materialization](#freeze-a-value) | The resulting `FrozenValue`. |
| Incremental input or output | [Resumable codecs](codecs.md#resumable-codecs) | The original operation state, owners and workspace bindings across polls. |

Workspaces are caller-owned. Start each operation with a ready workspace and explicitly
reset it between operations. Generated APIs do not reset active or completed workspaces
for you. Finish or cancel a suspended operation before reusing its workspace. For prepared
canonical output, [reset the output before the workspace](formats.md#finish-or-cancel).

## Leases and borrowed views

**Keep every alias of leased input immutable while the lease is active.** A document
records where its input came from; it does not grant permission to borrow mutable storage.

- [Leased parsing](../goose_wire/leased.goose) uses
  `goose_wire_leased::parse(lease, start, length, source_format, exact, document, workspace, graph, root_type, options)`.
  Pass a live `goose_wire_raw::InputLease`, the exact source span and the format. Postcard
  uses the descriptor graph and root type. The parser owns its decoded tape and records
  the source lease identity, epoch and base offset in the document’s validity summary.
- [Pull-source parsing](../examples/pull_source/main.goose) binds the actual `SourceLease`
  snapshot. The transport controls polling and the example publishes the decoded value
  exactly once, even when reads would block.
- Ordinary owned parses and independently materialized and reloaded values have source
  identity zero. Resetting a document clears its provenance and invalidates handles from
  previous document epochs.

When a native field borrows bytes, a contiguous view can use the caller’s input lease.
Transformations that need storage use a caller-owned `RetainedTextOwner`. The generated
borrowed entry point takes both; the retained-only entry point uses just the owner. An
ordinary decode without an owner reports `UnsupportedCapability` when it encounters a
borrowed field. The [generator contract](../derive/contract.json) describes the entry
points and caller-owned target variants.

`RetainedTextOwner.used` is the live byte count. Cancellation can leave reusable
storage beyond it; `bytes.len` is not a measure of live results. Use the returned
span or view rather than reading the owner's backing array.

For a handwritten native-slice reader, pass the `goose_wire_borrowed::Context` value
separately from the document cursor through each reader helper. Call
`goose_wire_borrowed::decode_span(cursor, workspace, kind, context)` and check the success
flag before using `NativeView.bytes`. `goose_wire_borrowed::view(span, workspace)` returns
the same `(NativeView, success)` pair. Constructing the fixed-size slice header before the
input and retained-storage branches merge preserves checked storage provenance without
copying the payload. Cursor protocol and epoch checks still apply.

A [borrowed capture bag](codecs.md#capture-unknown-members) owns its frozen values but
borrows its keys. A document reset alone does not invalidate those keys: their lease or
retained owner controls their lifetime.

## Dynamic values

`from_tokens` and `from_scalar` validate caller-provided model records into a caller-owned
document before ordinary decoding. They do not define a public raw-token wire format.

### Index a text-key map

Use `goose_wire_value::TextIndex` when you need repeated lookup by decoded text key. Build
it explicitly with `build_index`, query it with `lookup` and release it with
`reset_index`. These operations account for result storage and work, use decoded-name byte
ordering and reject stale document epochs.

Lookup returns the **first** matching key. The tape retains duplicates and original
iteration order. A compound or non-text key makes indexing fail with
`UnsupportedCapability` before allocation. Use ordered iteration instead; it exposes those
keys without coercing or dropping them.

### Freeze a value

Use `goose_wire_value::materialize` for a standalone outcome. When the destination is a
`FrozenValue` field inside an enclosing owned value, forward
`goose_wire_value::materialize_into(value, workspace, Failure)` directly into that field.
Its compile-time failure callback uses the same atomic resource checks and cleanup as the
outcome wrapper. There is no need to extract and copy a completed variable-sized result.

Grow-only builders write directly into the final immutable fields, without an intermediate
whole-payload buffer. Native byte appends are at most 256 bytes, token and name records
have fixed size, and each completed block checks for cancellation. Failure discards the
provisional result, releases result and token reservations, and refunds only the
decoded-text chunks acquired. Annotation names and opaque bytes do not count as decoded
text.

## Handwritten visitors

`goose_wire_access::visit(cursor, expected_kind, state, workspace, callback)` selects an
overload of the callback at compile time. The
[visitor examples](../goose_wire/access_test.goose) show scalar overloads and recursive
container traversal.

| Delivery | How to read it |
| --- | --- |
| Integers | Native types for each width; two limbs for 128-bit integers. |
| `Text`, `Bytes`, `Decimal`, `Extension` | Call `read_view(delivery, workspace)` inside the callback and check the success flag. Decimal values expose the original lexeme. |
| Named units, newtypes and identifiers | Use `name` for a name or `index` for a numeric identifier. |
| Options, sequences, maps and other compounds | Implement the overload for the corresponding delivery record. |

The byte-bearing records store epoch-checked `ValueRef` handles, not slices into a
growable document or hidden copies. Keeping a delivery does not retain the result. The
getters reject stale document epochs. Postcard requires a typed request: `read_any` fails
before consuming the cursor or calling your callback.

### Traverse compounds

1. Use `SeqAccess` or `MapAccess` to request a child. For maps, request a key and then its
   value. A size hint counts already-validated remaining children; it does not authorize
   an unchecked allocation.
2. Consume each child and finish it before advancing. A successful callback must close the
   compound exactly. The checked cursor protocol enforces child lifetimes, key/value
   alternation and closure.
3. Declare recursive callbacks with Goose `recursive fn`. Each dispatch opens a bounded
   scope in the caller’s workspace. Returning restores the parent cursor and discards
   completed child scratch. Creating fresh root cursors inside callbacks does not bypass
   depth or work limits.

For enums, `enum_access`, `enum_identifier` and `variant` separate the declared identifier
from its payload. An external wire tag is a string for a unit or a one-entry map; it
cannot tell you whether a payload represents a tuple or a newtype. For CBOR tags and
MessagePack extensions, request `extension` with the matching format namespace.

Output limits apply to the encoded shape as well as the model. For example, an
externally tagged tuple needs a member for its name and two levels of nesting, even
when the tuple is empty. A CBOR integer outside the native argument range needs a
tag level and space for its magnitude under `string_bytes`.

Seed and in-place helpers restore framework cursor and path scratch on every exit. They
preserve result prefixes already committed by callbacks, earlier diagnostics, cumulative
work and peak usage. Field preparation ends temporary name views before invoking a
speculative candidate’s rollback callback.

To traverse a type graph rather than a value, use the
[descriptor visitor](formats.md#descriptors-and-schema-export).

## Diagnostics

With `decode_next`, source offsets are absolute in the supplied slice, including
typed errors in later records. A failed decode leaves the cursor unchanged.

Typed error paths retain variant IDs and bounded, owned descriptions of non-text keys
(`kind`, `a`, `b`), never entire compound-key payloads. Excerpts are owned and bounded
too, so rewinding speculative workspace storage or resetting a document does not
invalidate the diagnostic.

`goose_wire_error::json_pointer` converts ordinary field and index paths. It returns false
for symbolic variants and non-text keys without appending a misleading wire pointer. For
missing-value errors, see [field policy](codecs.md#field-policy).

## Duplicate name checks

Strict validation compares **decoded** UTF-8 names. Under the keyed profile it uses a
linear index through eight names, then a SipHash-2-4 flat table with separate control
bytes, full decoded-byte equality and at most 75% load. This is independent of the
[generated name lookup thresholds](codecs.md#tune-generated-name-lookup). Keyed hashes
never determine canonical output order.

Choose the host policy before starting work:

- **Native:** each worker obtains its own immutable secret with `random_bytes` from
  `import os` (`getentropy` on Linux, no clock fallback).
- **Application-provided entropy:** call
  `goose_wire_name_index::configure_host_key(workspace, secret_bytes)` once before the
  worker’s first operation. Supply 16 cryptographically unpredictable bytes. Secrets are
  never serialized or included in diagnostics.
- **No secure entropy:** explicitly select
  `goose_wire_workspace::configure_name_profile(workspace, goose_wire_model::DynamicNameProfile.BoundedSort)`
  while the workspace is ready. This profile uses bounded stable sorting.

Goose copies module globals when spawning workers. The key cache therefore checks the
native `worker_id()` from `import os`, not just a copied initialization flag. A child
rejects an inherited cache entry, even if the parent called `configure_host_key`. It must
obtain its own secret from the host or receive an explicit child key before first use. See
the [worker configuration examples](../goose_wire/name_index_host_test.goose).

Hashing, probing, comparing and sorting consume the monotonic `key_work` and `work`
budgets. Exhaustion reports `LimitExceeded` rather than guessing a lookup result. Changing
the profile or binding invalidates suspended parser, source and output operations.

[Project overview](../README.md) · [Application codecs](codecs.md) ·
[Formats and schemas](formats.md)
