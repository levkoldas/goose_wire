# Application codecs

`goose_wire` generates ordinary Goose functions from the compiler’s resolved type graph
and a `goose_wire.json` policy. Your application imports one module, the **facade**, and
calls statically typed helpers. It does not parse declarations or load a foreign runtime.

- [Generate and check the facade](#generate-application-codecs)
- [Round-trip an owned value](#helper-encoding-and-owned-decoding)
- [Configure fields](#field-policy) and
  [capture unknown members](#capture-unknown-members)
- [Resume encoding or decoding](#resumable-codecs) or
  [process a root array one item at a time](#root-arrays)

## Generate application codecs

After the [application build](build.md#application-build), run both examples
from the repository root in the same Bash session. This example selects just
`Record` from the [model](../derive/examples/models.goose) and
[policy](../derive/examples/goose_wire.json). The export module imports the
runtime and model, not the not-yet-generated facade. Neither step needs Python.

```sh
set -euo pipefail
GOOSE="$PWD/compiler/build/user/goose"
OUT="$PWD/artifacts/record"
mkdir -p "$OUT"
cp derive/examples/models.goose "$OUT/models.goose"
jq '.types |= with_entries(select(.key == "derive_fixture::Record"))' \
  derive/examples/goose_wire.json > "$OUT/goose_wire.json"
printf 'import goose_wire from "%s";\nimport .models;\n' "$PWD/goose_wire" > "$OUT/export.goose"
"$GOOSE" describe-types "$OUT/export.goose" --offline --schema goose.describe-types/1 \
  --type 'derive_fixture::Record' > "$OUT/types.json"
"$GOOSE" derive/main.goose -- "$OUT/types.json" "$OUT/goose_wire.json" \
  "$OUT/codecs.goose" models "$PWD/goose_wire" "$GOOSE"
"$GOOSE" derive/main.goose -- --check "$OUT/types.json" "$OUT/goose_wire.json" \
  "$OUT/codecs.goose" models "$PWD/goose_wire" "$GOOSE"
"$GOOSE" derive/main.goose -- --manifest "$OUT/codecs.goose"
"$GOOSE" derive/main.goose -- --source "$OUT/codecs.goose"
```

The arguments after `--` are the resolved types, policy, output facade, model module,
runtime package directory and selected compiler. Pass a package-root-qualified module name
(`models`, **not** `.models`) and absolute paths for the last two arguments. In Goose code
next to the facade, use relative imports (`.models` and `.codecs`).

For your own application, replace `models.goose` and supply your own policy.
Repeat `--type` for each concrete root and `--callable` for required hooks,
such as `--callable 'derive_fixture::container_default'` for the example
`Container`. Use the resolved type spellings in the policy, including generic
arguments, qualifiers and enum storage suffixes. Repeat the export when the model
or its dependencies change; `--check` uses the supplied `types.json`.

The generator formats and checks the code with the selected compiler before atomically
switching the facade. Do not edit the immutable source or manifest, supply a second
mutable manifest path, or infer helper names from type names.

| Command | When to use it |
| --- | --- |
| `--check` followed by the six generation arguments | Regenerate in private staging and compare without publishing. A missing, stale or corrupt set fails the check. |
| `--manifest` followed by the facade path | Print the validated manifest. Its `roots` entries name the encode, decode, outcome and descriptor helpers. |
| `--source` followed by the facade path | Find the generated source referenced by compiler diagnostics. |

### Helper encoding and owned decoding

This example writes `use.goose` beside the model and facade. It resolves the
`derive_fixture::Record` helpers from the facade’s manifest, encodes the record as
JSON and builds a **deserialization** graph for the same mapping. It resets the parse and
decode workspaces *before* reading the decoded name, because the result owns its data.

```sh
helpers=$("$GOOSE" derive/main.goose -- --manifest "$OUT/codecs.goose" |
  jq -er '.roots[] | select(.type == "derive_fixture::Record") |
    [.encode, .decode, .outcome, .descriptor] | @tsv')
IFS=$'\t' read -r encode decode outcome descriptor <<< "$helpers"
cat > "$OUT/use.goose" <<EOF
import std;
import goose_wire from "$PWD/goose_wire";
import goose_wire.api;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.descriptor;
import goose_wire.schema;
import .models;
import .codecs;
fn main() {
    var value = derive_fixture::Record { 7, "Ada", true, [4, 9] };
    var encode_ws = goose_wire_workspace::DecodeWorkspace {};
    let bytes = goose_wire_api::to_bytes(value, goose_wire_model::Format.JSON, encode_ws,
        goose_wire_model::Limits {}, goose_wire_api::Options {}, goose_wire_generated::$encode);
    match bytes {
        Error failed => abort(failed.error.detail),
        Value encoded => {
            var graph = goose_wire_descriptor::DescriptorGraph {};
            var schema_options = goose_wire_schema::Options {};
            var graph_ws = goose_wire_workspace::DecodeWorkspace {};
            assert(goose_wire_generated::describe(graph, schema_options,
                goose_wire_schema::Direction.Deserialization, graph_ws,
                goose_wire_descriptor::MappingContext { goose_wire_model::Format.JSON, goose_wire_descriptor::JSON_NORMAL }));
            var parse_ws = goose_wire_workspace::DecodeWorkspace {};
            var decode_ws = goose_wire_workspace::DecodeWorkspace {};
            let decoded = goose_wire_api::decode_exact<goose_wire_generated::$outcome>(
                encoded.value, goose_wire_model::Format.JSON, graph,
                goose_wire_generated::$descriptor(), parse_ws, decode_ws,
                goose_wire_api::Options {}, goose_wire_generated::$decode);
            assert(goose_wire_workspace::reset(parse_ws));
            assert(goose_wire_workspace::reset(decode_ws));
            match decoded {
                Value item => assert(item.value.display_name == "Ada"),
                Error failed => abort(failed.error.detail),
            }
        },
    }
}
EOF
"$GOOSE" "$OUT/use.goose"
```

The manifest comes from the same facade the application imports. No separate
build receipt or script evaluation is needed.

Use `goose_wire_api::to_bytes` for runtime selection among JSON, CBOR, MessagePack and Postcard. Its
callback must support the model backend used by buffered JSON and CBOR profiles. For a
format-specific hook, use
`goose_wire_api::to_bytes_with_backend(value, backend, workspace, limits, Encode)` to
select a concrete backend at compile time without instantiating unrelated encoders. See
the [external backend example](../examples/external_backend/).

Pass distinct, ready parse and decode workspaces. `decode_exact` expects the whole input
to be one value; `decode_next` advances a cursor over successive values. An owned outcome
survives parser and workspace reset. For a result that contains borrowed data, use an
explicit [document, lease or retained owner](runtime.md#leases-and-borrowed-views) rather
than an owned helper.

## Document codecs

Use the [format guide](formats.md#documents-and-records) to select a policy name
and import the corresponding module. Its functions are compile-time arguments;
choosing TOML does not pull in the other document parsers. The generated
manifest lists these selections under `document_formats`.

- Encode with `goose_wire_api::to_document_bytes(value, target, ws, limits, options, Encode, Write)`.
  `Encode` is the generated function. `Write` is the module's `write_value`
  or a local function binding a schema. The intermediate model consumes
  scratch space while the final bytes consume result space.
- Decode with `goose_wire_api::from_document_bytes<Outcome>(input, parser, decoder, options, Parse, Decode)`.
  Use the generated outcome type, including `..` for variable storage. `Parse`
  must publish one complete document. The helper releases it after the generated
  owned reader returns. Use the lower-level document API for borrowed results.

[Record, table and enum examples](../derive/document_check.goose.in) and
[schema bindings](../derive/schema_formats_examples/check.goose.in) are executable
from the repository root:

```sh
bash derive/document_integration.sh compiler/build/user/goose
bash derive/schema_formats_examples/integration.sh compiler/build/user/goose
```

## Field policy

The policy’s `roots` list limits both the public entry points and the native and schema
dependencies emitted for them. Required conversion surrogates and registered adapter wire
types stay in the generated set without becoming public roots. Serializer errors,
including errors in resumable serializers, point back to the original model field and
policy location. Readonly remote projections preserve readonly references and slice slots.

In the example, `Record.display_name` uses the text wire mapping, `rename_all` makes its
output name `displayName`, and the alias `name` is accepted on input.
`deny_unknown_fields` rejects unrecognized names. Missing values follow declared defaults
in both named and positional representations. Without a default:

- A missing required named member reports `MissingField` with a `Field` path.
- A missing required positional element reports `InvalidLength` with an `Index` path. The
  index is the active wire ordinal; skipped positions do not count.

`goose_wire_model::nonzero(value)` returns a `NonZero<T>` and a success flag. Check the
flag before using the result. Generated writers and readers reject zero, even when a
missing field defaults to zero.

### Tune generated name lookup

The optional top-level policy setting `"lookup": {"linear_max": 8, "tree_max": 64}` shows
the defaults. The thresholds must be unsigned and ordered. Count accepted names,
**including aliases**, not just fields. Small sets use linear lookup, the next range uses
a balanced decision tree, and larger sets use bounded displacement hashing with an exact
sorted fallback. The manifest records the thresholds and selected algorithms. Measure on
your actual schemas before changing them. This lookup is separate from
[duplicate checks on incoming names](runtime.md#duplicate-name-checks).

## Capture unknown members

Ignoring unknown members allocates no retained result. To keep them, declare a
`goose_wire_capture::OwnedMembers` or `goose_wire_capture::BorrowedMembers` field and set
`{"capture": true}` on that field in `goose_wire.json`. Compare the
[capture models](../derive/examples/capture_models.goose) with their
[policy](../derive/examples/capture_goose_wire.json).

Both bags preserve validated residual names in input order and own frozen dynamic values.
Only the borrowed bag keeps its names in the caller’s input lease or retained owner.
`capture` is not `flatten`: a flattened map shares the view of unclaimed members. Capture
excludes every recognized outer and flattened-struct field, even those declared after the
bag.

On output, collisions are checked against the names actually emitted after renaming and
skipping. Duplicate captured names also fail. An [AVL index](https://xlinux.nist.gov/dads/HTML/avltree.html)
keeps `goose_wire_capture::OutputName` provenance and bounds comparisons per insertion
logarithmically, including for sorted input. Comparisons and rebalancing consume `key_work`.
Resumable encoders release this index before polling the sink; they do not copy key bytes
into continuation frames. Dynamic aggregation stays a named map even with positional MessagePack. See
[mapping boundaries](formats.md#mapping-boundaries) for decimal replay and Postcard
restrictions.

A borrowed key is a `goose_wire_borrowed::BorrowedText` handle. Call
`goose_wire_capture::key(entry, workspace)` for a scoped `(bytes, success)` view.
Resetting the document does not invalidate the retained bag. An expired input lease or a
retired retained owner invalidates access to the corresponding keys through their epoch
checks.

Run the [capture integration](../derive/capture_integration.sh) and
[native consumer](../goose_wire/capture_test.goose) with the compiler selected above (or
set `GOOSE=compiler/build/goose` for a compiler built there):

```sh
bash derive/capture_integration.sh "$GOOSE"
"$GOOSE" goose_wire/capture_test.goose
```

## Resumable codecs

Keep the original mutable roots alive and pass them explicitly on every call. Resume with
the same owners, epochs, workspace generations and options. The signatures below show
argument order; use the manifest for the actual names. See the
[resumable examples](../derive/resume_examples/) and
[generator contract](../derive/contract.json).

### Encoding

Construct `EncodeState_<identity><E>{value}` to fix the backend type `E`.

- Resume:
  `encode_resume_<identity>(state, encoder, workspace, sink_lease, limits, callback)`.
- Cancel: `cancel_encode_<identity>(state, encoder, workspace)`.

JSON checkpoints expose the append-only encoded prefix. Binary checkpoints expose output
only after the complete root has been buffered and flattened. Completing a binary root
releases intermediate scratch but keeps the flat output and its result accounting.

`goose_wire_encode::bound_to(encoder, workspace)` checks the operation binding without
changing state. Cancellation can therefore validate the original encoder and reclaim its
storage even after a diagnostic, without overwriting that diagnostic.

### Decoding

Construct `DecodeState_<identity><P>{parser[,target]}` once. It keeps the typed result and
scalar bindings. A resumable `Value` borrows that state; an `Error` owns its diagnostic.

| Operation | Arguments in order |
| --- | --- |
| Begin or cancel | `state, document, codec_workspace, [retained_owner,] parse_workspace` |
| Feed | `state, input, final, document, codec_workspace, [retained_owner,] parse_workspace` |

Include `retained_owner` **exactly when** the root’s manifest entry sets
`decode_requires_borrow_context`. The state stores the owner’s identity and epoch, not a
reference to it or its context. Format-specific descriptors and options follow the listed
arguments where required.

Caller-owned constructors discard temporary borrowed wire data if the native target cannot
keep views. If it has native borrowed fields, published owner storage must remain live,
including views installed by a partial update before a constructor rejected the input.

### Root arrays

Choose the failure behavior before deciding how to feed an array:

- **Atomic decode:** keep the syntax tape and reserve a codec-workspace slot for each
  completed element across suspensions. Construct the result once, only after final
  validation.
- **Item visitor:** use the root’s `json_items`, `cbor_items`, `msgpack_items` or
  `postcard_items` manifest entry. Completed callbacks commit a prefix that a later error
  cannot roll back. Budget for parser state, the largest unfinished item, its scoped
  publication copy and any results the callback keeps. For borrowed items, keep the
  retained owner alive for as long as those views are used.

The [visitor contract](../derive/contract.json) lists the format-specific calls. For
transport-controlled polling and exactly-once publication of a complete root, see the
[pull-source example](../examples/pull_source/main.goose).

## Generation identity

The facade points into `_goose_wire_generated/`. Each generation directory has a
129-character name: `g`, the full SHA-256 digest of the source, then the full SHA-256
digest of the manifest. A failed publication leaves the previous facade authoritative.

Generation hashes metadata, policy, formatted source, the selected compiler executable and
actual declaration and runtime dependencies with SHA-256. The framed generator revision
covers the generator, runtime and standard library source bytes compiled into the
generator. The framed input identity also binds the model and runtime settings and the
ordered dependencies. The compiler’s `describe-types` dependency checksums retain their
separate FNV-1a64 contract, including byte-order-mark handling.

[Project overview](../README.md) · [Runtime and ownership](runtime.md) ·
[Formats and schemas](formats.md)
