"""Declarations, native-generator integration, and handwritten-codec constructor glue."""
import json

FIELD_COUNTS = (7, 8, 9, 63, 64, 65, 128)
PREFIX = "long_common_prefix_for_dispatch_field_"
ROOTS = {
    "Record": [("id", "u64"), ("text", "u8[]")],
    "BorrowedRecord": [("id", "u64"), ("text", "const u8[:]")],
    "Web": [("id", "u64"), ("method", "u8[]"), ("path", "u8[]"), ("agent", "u8[]"), ("body", "u8[]")],
    "BorrowedWeb": [("id", "u64"), ("method", "const u8[:]") , ("path", "const u8[:]") , ("agent", "const u8[:]") , ("body", "const u8[:]")],
    "Nested": [("records", "bench_models::Record[]")],
    "BorrowedNested": [("records", "bench_models::BorrowedRecord[]")],
    "Numbers": [("values", "u64[]")],
}
for count in FIELD_COUNTS:
    ROOTS[f"Wide{count}"] = [(f"{PREFIX}{i:03}", "u64") for i in range(count)]


def declarations(directory, selected=None):
    source = ["namespace bench_models;"]
    policies = {}
    for name, fields in ROOTS.items():
        if selected is not None and name not in selected:
            continue
        source.append(f"struct {name} {{ " + ", ".join(f"{field}: {kind}" for field, kind in fields) + " }")
        rules = {field: {"wire": "text", **({"borrow": True} if kind == "const u8[:]" else {})}
                 for field, kind in fields if kind in ("u8[]", "const u8[:]")}
        if name.startswith("Wide"):
            rules = {fields[0][0]: {"alias": ["alias_000"]}}
        policies[f"bench_models::{name}"] = {"derive": ["serialize", "deserialize"], "fields": rules}
    (directory / "models.goose").write_text("\n".join(source) + "\n")
    (directory / "goose_wire.json").write_text(json.dumps({"formats": ["model", "json", "cbor", "msgpack", "postcard"], "types": policies}, indent=2) + "\n")
    return list(policies)


def dispatch(manifest):
    roots = {r["type"]: r for r in manifest["roots"]}
    bodies = []
    for name in ROOTS:
        if f"bench_models::{name}" not in roots:
            continue
        root = roots[f"bench_models::{name}"]
        borrowed = name.startswith("Borrowed")
        decoder = "decode_borrowed_" + root["decode"].removeprefix("decode_") if borrowed else root["decode"]
        arguments = "goose_wire_tape::root(document), lease, retained, codecws" if borrowed else "goose_wire_tape::root(document), codecws"
        call = f'if operation == "handwritten" {{ hand_{name.lower()}(goose_wire_tape::root(document), codecws, borrowing) }} else {{ goose_wire_generated::{decoder}({arguments}) }}'
        context = "goose_wire_borrowed::Context.Input { lease, lease.identity, lease.epoch, retained, retained.identity, retained.epoch, 0 }" if borrowed else "goose_wire_borrowed::Context.None"
        bodies.append(f'''    if root_name == "{name}" {{
        let root_type = goose_wire_generated::{root['descriptor']}();
        let consumed, parsed = goose_wire_api::parse(input, source_format, true, document, parsews, graph, root_type, goose_wire_api::Options {{}});
        assert(parsed && consumed == input.len as u64);
        if operation == "dynamic-document" {{
            let stop = clock_ns();
            observe_bulk_copies(sample, copy_start, move_start);
            sample.elapsed += stop - start;
            latencies.push(stop - start);
            sample.checksum += document.tokens.len as u64 + document.bytes.len as u64;
            observe_operation(sample, document, parsews, codecws, writews, operation);
            return;
        }}
        let borrowing: goose_wire_borrowed::Context = {context};
        let outcome = {call};
        match outcome {{
            Value &item => {{
                let operation_copy_start = if operation == "typed-encode" {{ bulk_copy_bytes() }} else {{ copy_start }};
                let operation_move_start = if operation == "typed-encode" {{ bulk_move_bytes() }} else {{ move_start }};
                let decoded_at = clock_ns();
                if operation == "typed-encode" || operation == "typed-transform" {{
                    let encoded = goose_wire_api::encode_append(item.value, source_format, output, writews, writews.limits,
                        goose_wire_api::Options {{}}, goose_wire_generated::{root['encode']});
                    assert(encoded.success && writews.accounting.model_tokens == 0);
                }}
                let stop = clock_ns();
                observe_bulk_copies(sample, operation_copy_start, operation_move_start);
                sample.elapsed += stop - (if operation == "typed-encode" {{ decoded_at }} else {{ start }});
                latencies.push(stop - (if operation == "typed-encode" {{ decoded_at }} else {{ start }}));
                let logical = storage_size(item.value);
                sample.typed_logical_bytes = max(sample.typed_logical_bytes, logical);
                sample.retained_text_live_bytes = max(sample.retained_text_live_bytes, retained.used);
                sample.retained_text_extent_bytes = max(sample.retained_text_extent_bytes, retained.bytes.len as u64);
                sample.borrowed_source_lease_bytes = max(sample.borrowed_source_lease_bytes, {"lease.bytes.len as u64" if borrowed else "0"});
                observe_operation(sample, document, parsews, codecws, writews, operation);
                if operation == "generated" || operation == "handwritten" {{
                    let verified = goose_wire_api::encode_append(item.value, source_format, output, writews, writews.limits,
                        goose_wire_api::Options {{}}, goose_wire_generated::{root['encode']});
                    assert(verified.success && writews.accounting.model_tokens == 0);
                }}
                sample.checksum += logical;
                sample.output_bytes = max(sample.output_bytes, output.len as u64);
                return;
            }},
            Error &item => abort(item.error.detail)
        }}
    }}''')
    return "\n".join(bodies)


def handwritten_wrappers(manifest):
    """Mechanically specialize the manually authored linear codec, not derive."""
    roots = {r["type"]: r for r in manifest["roots"]}
    code = []
    arrays = []
    for name, fields in ROOTS.items():
        if f"bench_models::{name}" not in roots:
            continue
        root = roots[f"bench_models::{name}"]
        outcome = root["outcome"].removesuffix("..")
        names = ", ".join(json.dumps(field) for field, _ in fields)
        code.append(f'''fn hand_read_{name.lower()}<Failure>(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: const goose_wire_borrowed::Context&) -> bench_models::{name} {{
    let slots = hand_fields(value, ws, [{names}], {str(name.startswith("Wide")).lower()}, Failure);
''')
        expressions = []
        for index, (field, kind) in enumerate(fields):
            value = f"goose_wire_tape::ValueRef {{ value.owner, value.epoch, slots[{index}] }}"
            if kind == "u64":
                expression = f"hand_unsigned({value}, ws, Failure)"
            elif kind in ("u8[]", "const u8[:]"):
                expression = f"hand_owned_text({value}, ws, Failure)" if kind == "u8[]" else f"hand_borrowed_text({value}, ws, borrowing, Failure).bytes"
            else:
                child = "borrowedrecord" if kind == "bench_models::BorrowedRecord[]" else "record"
                child_type = "bench_models::BorrowedRecord" if child == "borrowedrecord" else "bench_models::Record"
                reader = f"hand_read_{child}"
                if kind == "u64[]":
                    child_type, reader = "u64", "hand_unsigned"
                reader_args = "ws, Failure" if kind == "u64[]" else "ws, borrowing, Failure"
                builder = f"hand_array_{name.lower()}_{field}"
                arrays.append(f'''fn {builder}<Failure>(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: const goose_wire_borrowed::Context&) -> ({child_type})[>..] {{
    let sequence = value.owner.tokens[value.index];
    if sequence.kind != goose_wire_model::SEQUENCE && sequence.kind != goose_wire_model::TUPLE {{
        goose_wire_decode::mismatch(ws, goose_wire_model::SEQUENCE, sequence.kind); Failure();
    }}
    let empty: ({child_type})[] = [];
    if !goose_wire_workspace::reserve_result(ws, storage_size(empty), 0) {{ Failure(); }}
    var records: ({child_type})[>..] = [];
    var at = value.index + 1;
    while at < sequence.next {{
        records.push({reader}(goose_wire_tape::ValueRef {{ value.owner, value.epoch, at }}, {reader_args}));
        at = value.owner.tokens[at].next;
    }}
    return records;
}}
''')
                expression = f"{builder}({value}, ws, borrowing, Failure)"
            expressions.append(f"{field}: {expression}")
        code.append(f'    let result = bench_models::{name} {{ ' + ", ".join(expressions) + f' }};\n    if !goose_wire_workspace::release_scratch(ws, {len(fields) * 4}, 0) {{ Failure(); }}\n    return result;\n}}\n')
        code.append(f'''fn hand_{name.lower()}(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: const goose_wire_borrowed::Context&) -> goose_wire_generated::{outcome}.. {{
    let scratch_mark = goose_wire_workspace::mark(ws);
    let result_mark = ws.accounting.result_bytes;
    let token_mark = ws.accounting.retained_tokens;
    fn failed() {{
        goose_wire_decode::decorate_error(value, ws);
        return goose_wire_generated::{outcome}.Error {{ copy(ws.error) }} from hand_{name.lower()};
    }}
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) {{ failed(); }}
    let publication, opened = goose_wire_borrowed::publication_checkpoint(borrowing, ws);
    if !opened {{ failed(); }}
    fn bound_failure() {{
        let closed = goose_wire_borrowed::rollback(borrowing, publication, ws);
        let restored = goose_wire_workspace::restore(ws, scratch_mark);
        let released_result = ws.accounting.result_bytes <= result_mark ||
            goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - result_mark, 0);
        let released_tokens = ws.accounting.retained_tokens <= token_mark ||
            goose_wire_workspace::release_tokens(ws, ws.accounting.retained_tokens - token_mark, 0);
        if !closed || !restored || !released_result || !released_tokens {{ failed(); }}
        failed();
    }}
    let result = hand_read_{name.lower()}(value, ws, borrowing, bound_failure);
    let external_bytes, measured = goose_wire_borrowed::retained_delta(borrowing, publication, ws);
    if !measured {{ bound_failure(); }}
    let native_bytes = storage_size(result);
    if external_bytes > 0xFFFFFFFFFFFFFFFF - native_bytes {{
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "native result and retained payload size overflow");
        bound_failure();
    }}
    let desired_bytes = native_bytes + external_bytes;
    if ws.accounting.result_bytes < result_mark {{
        goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "handwritten result accounting crossed its scope");
        bound_failure();
    }}
    let billed = ws.accounting.result_bytes - result_mark;
    if desired_bytes > billed && !goose_wire_workspace::reserve_result(ws, desired_bytes - billed, 0) {{ bound_failure(); }}
    if billed > desired_bytes && !goose_wire_workspace::release_result(ws, billed - desired_bytes, 0) {{ bound_failure(); }}
    if !goose_wire_workspace::restore(ws, scratch_mark) || !goose_wire_borrowed::publish(borrowing, publication, ws) {{ bound_failure(); }}
    ws.state = goose_wire_model::State.Complete;
    return goose_wire_generated::{outcome}.Value {{ result }};
}}''')
    return "\n".join(arrays + code)


def matcher_dispatch(manifest, generated):
    import re
    bodies = []
    for root in manifest["roots"]:
        name = root["type"].removeprefix("bench_models::")
        if not name.startswith("Wide"):
            continue
        body = re.search(rf"fn read_body_{root['type_id']}<Failure>\([^{{]+\{{(.*?)\n\}}", generated, re.S)
        if body is None:
            raise ValueError(f"no generated reader for {root['type']}")
        matcher = re.search(r"\b(field_\d+), Failure", body[1])
        if matcher is None:
            raise ValueError(f"no generated matcher for {root['type']}")
        bodies.append(f'''    if root_name == "{name}" {{
        assert(goose_wire_json::parse_document(input, document, parsews));
        var checksum: u64 = 0;
        var at: u32 = 1;
        let copy_start = bulk_copy_bytes();
        let move_start = bulk_move_bytes();
        let start = clock_ns();
        while at < document.tokens[0].next {{
            let name, ok = goose_wire_tape::bytes(goose_wire_tape::ValueRef {{ document, document.epoch, at }}, codecws);
            assert(ok);
            checksum += goose_wire_generated::{matcher[1]}(name, codecws) as u64;
            at = document.tokens[document.tokens[at].next].next;
        }}
        let stop = clock_ns();
        observe_bulk_copies(sample, copy_start, move_start);
        assert(codecws.error.category == goose_wire_error::Category.None);
        sample.elapsed += stop - start;
        latencies.push(stop - start);
        sample.checksum += checksum;
        observe_operation(sample, document, parsews, codecws, writews, "matcher");
        return;
    }}''')
    return "\n".join(bodies)
