#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/traversal_examples/integration.sh compiler/build/reproducible/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/traversal_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/model_export.goose"
"$compiler" describe-types "$work/model_export.goose" \
  --type 'traversal_fixture::Shallow' --type 'traversal_fixture::Deep' --type 'traversal_fixture::Nested' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/traversal_examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
python3 - "$root" "$work" <<'PY'
import json
from pathlib import Path
import sys
root, work = map(Path, sys.argv[1:])
manifest = json.loads((work / 'manifest.json').read_text())
roots = {entry['type']: entry for entry in manifest['roots']}
wrappers = []
for name, paths in [
    ('Shallow', ['leaf']),
    ('Deep', ['.'.join(['next'] * 16)]),
    ('Nested', ['left.leaf', 'right.' + '.'.join(['next'] * 16)]),
]:
    spelling = f'traversal_fixture::{name}'
    api = roots[spelling]
    assert api['serialize'] and api['deserialize']
    assert not api['result_contains_native_borrows'] and not api['decode_requires_borrow_context']
    checks = '\n            '.join(
        f'check_leaf(item.value.{path}.text, item.value.{path}.bytes, n);' for path in paths
    )
    if name == 'Nested':
        checks += '''
            assert(item.value.rows.len == 2);
            for row in item.value.rows { check_leaf(row.text, row.bytes, n); }'''
    wrappers.append(f'''
fn encode_value<E>(value: {spelling}&, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {{
    return goose_wire_generated::{api['encode']}(value, encoder, ws, goose_wire_model::Limits {{}});
}}
fn descriptor(value: {spelling}&) -> u32 {{ return goose_wire_generated::{api['descriptor']}(); }}
fn decode_checked(expected: {spelling}&, doc: goose_wire_tape::DocumentOwner&, parsews: goose_wire_workspace::DecodeWorkspace&,
                  ws: goose_wire_workspace::DecodeWorkspace&, n: i64) {{
    let outcome = goose_wire_generated::{api['decode']}(goose_wire_tape::ValueRef {{ doc, doc.epoch, 0 }}, ws);
    match outcome {{
        Value item => {{
            {checks}
            print("typed_output_owned=", storage_size(item.value), " decode_result_reserved=", ws.accounting.result_bytes);
            // Provisional construction must not survive a late work-budget
            // failure. The syntax owner remains valid for the successful value.
            var limited = goose_wire_workspace::DecodeWorkspace {{}};
            assert(ws.accounting.work > 0);
            limited.limits.work = ws.accounting.work - 1;
            let rejected = goose_wire_generated::{api['decode']}(goose_wire_tape::ValueRef {{ doc, doc.epoch, 0 }}, limited);
            match rejected {{
                Error failure => assert(failure.error.category == goose_wire_error::Category.LimitExceeded),
                Value value => abort("typed work limit published a provisional result")
            }}
            assert(limited.accounting.result_bytes == 0 && limited.accounting.scratch_bytes == 0);
            assert(limited.accounting.retained_tokens == 0 && limited.frames.len == 0 && limited.path.len == 0);
            if ws.test_failure_plan.traversal_limit != 0 {{
                assert_structural_once(doc, ws, "{spelling}", n);
                // The observer's own hard bound must fail closed through the
                // SAME generated decoder rollback, retaining its bounded trace
                // until reset, never publishing a provisional typed value.
                var traced = goose_wire_workspace::DecodeWorkspace {{}};
                assert(goose_wire_workspace::configure_test_traversal(traced, 1));
                let overflow = goose_wire_generated::{api['decode']}(goose_wire_tape::ValueRef {{ doc, doc.epoch, 0 }}, traced);
                match overflow {{
                    Error failure => {{
                        assert(failure.error.category == goose_wire_error::Category.LimitExceeded);
                        assert(failure.error.detail == "test traversal trace bound exceeded");
                    }},
                    Value value => abort("bounded traversal observer published an incomplete trace")
                }}
                assert(traced.test_traversal_edges.len == 1);
                assert(traced.accounting.result_bytes == 0 && traced.accounting.scratch_bytes == 0);
                assert(traced.accounting.retained_tokens == 0 && traced.frames.len == 0 && traced.path.len == 0);
                assert(traced.cursors.len == 0);
                assert(goose_wire_workspace::reset(traced));
                assert(traced.test_traversal_edges.len == 0 && traced.test_failure_plan.traversal_limit == 0);
                print("structural_traversal_failure={{\\"model\\":\\"{spelling}\\",\\"format\\":\\"", format_name(doc.format),
                    "\\",\\"profile\\":", mapping_profile(doc),
                    ",\\"work_budget_rollback\\":true,\\"trace_bound\\":1,\\"trace_bound_rollback\\":true,\\"reset_clears_trace\\":true}}");
            }}
            wipe(doc, parsews);
            {checks}
        }},
        Error failure => abort(failure.error.detail)
    }}
}}
''')
(work / 'check.goose').write_text(
    f'import goose_wire from {json.dumps(str(root / "goose_wire"))};\n'
    + (root / 'derive/traversal_examples/check.goose.in').read_text()
    + ''.join(wrappers))
PY
# Reuse compiler-conformance/memory_test.py's standalone GS_STACK_STATS mode.
# This is allocator instrumentation, not source-text inspection. The tiny ABI
# reader takes the runtime's actual live extent at each consumer boundary.
"$compiler" -o "$work/check.c" --standalone "$work/check.goose" --offline
cat >> "$work/check.c" <<'C'
uint64_t traversal_live_bytes(void) {
    /* The allocation-delta counter includes cached-top mutations. Reading
       region descriptors here would require publishing every caller's top;
       a custom extern is deliberately not given that compiler privilege. */
    return gs_memory_live;
}
C
read -r -a cc <<< "${CC:-cc}"
"${cc[@]}" -O2 -DGS_STACK_STATS=1 -DGS_STACK_RESERVE='(64ull<<20)' \
  "$work/check.c" -o "$work/check" -lm -pthread -ldl
if ! "$work/check" > "$work/stdout" 2> "$work/stderr"; then
  cat "$work/stdout"
  cat "$work/stderr" >&2
  exit 1
fi
cat "$work/stdout"
cat "$work/stderr" >&2
python3 - "$work/stderr" "$work/stdout" <<'PY'
import json
from pathlib import Path
import sys
lines = Path(sys.argv[1]).read_text().splitlines()
prefix = 'goose memory stats: '
region_prefix = 'goose region memory stats: '
records = [json.loads(line[len(prefix):]) for line in lines if line.startswith(prefix)]
regions = [json.loads(line[len(region_prefix):]) for line in lines if line.startswith(region_prefix)]
assert records, 'missing actual allocator statistics'
for item in records:
    assert item['data_stack_peak_bytes'] is not None and not item['peak_unavailable_reason']
    owned = [region for region in regions if region['thread_id'] == item['thread_id']]
    assert len(owned) == item['regions']
    assert sum(region['live_bytes'] for region in owned) == item['data_stack_live_bytes']
    assert sum(region['highwater_bytes'] for region in owned) == item['region_highwater_sum_bytes']
    assert item['grow_buffer_capacity_model'] == 'exact_stack_bump_no_geometric_spare'
    assert item['grow_buffer_spare_capacity_bytes'] == 0
print('native allocator backing/current/highwater records checked separately from semantic ledgers')
prefix = 'structural_traversal='
failure_prefix = 'structural_traversal_failure='
stdout = Path(sys.argv[2]).read_text().splitlines()
traversals = [json.loads(line[len(prefix):]) for line in stdout if line.startswith(prefix)]
failures = [json.loads(line[len(failure_prefix):]) for line in stdout if line.startswith(failure_prefix)]
expected = {
    (f'traversal_fixture::{model}', format_name, 0 if format_name == 'postcard' else 1)
    for model in ['Shallow', 'Deep', 'Nested']
    for format_name in ['json', 'cbor', 'msgpack', 'postcard']
}
identity = lambda row: (row['model'], row['format'], row['profile'])
assert {identity(row) for row in traversals} == expected, 'missing native structural model/format scope'
assert len(traversals) == len(failures) == 36
scopes = []
for model, format_name, profile in sorted(expected):
    rows = [row for row in traversals if identity(row) == (model, format_name, profile)]
    rejected = [row for row in failures if identity(row) == (model, format_name, profile)]
    assert len(rows) == len(rejected) == (1 if model.endswith('::Nested') else 4)
    first = rows[0]
    for row in rows:
        assert row == first, 'partition changed native structural edge findings'
        assert row['scope'] == 'ordinary_generated_record_array_decode' and row['untagged_replay_excluded']
        assert row['payload_length'] == 17 and row['oracle'] == 'ordinal_interval_parent_set'
        assert row['observed_edges'] == row['expected_edges'] == row['retained_tokens'] - 1
        assert row['max_edge_multiplicity'] == 1 and row['missing_edges'] == row['unexpected_edges'] == 0
        assert row['edge_set_equal'] and 0 < row['cursor_metadata_peeks'] <= row['retained_tokens'] * 4
        assert row['observed_edges'] <= row['trace_limit'] == 4096
    for row in rejected:
        assert row['trace_bound'] == 1
        assert row['work_budget_rollback'] and row['trace_bound_rollback'] and row['reset_clears_trace']
    scopes.append({**first, 'native_observations': len(rows), 'failure_observations': len(rejected)})
print('structural_traversal_report=' + json.dumps({
    'producer': 'derive/traversal_examples/integration.sh',
    'native_assertion': 'derive/traversal_examples/check.goose.in::assert_structural_once',
    'scope_count': len(scopes), 'observation_count': len(traversals), 'scopes': scopes,
    'observer_storage': 'test-only bounded trace outside operation resource ledgers; reset clears',
    'disabled_observer_cost': 'one bound-zero guard per structural advance and Cursor.peek plus status propagation; timing not measured; no trace allocation/copy',
    'excluded': ['untagged candidate replay', 'custom adapters', 'flatten', 'unknown-field skipping'],
}, sort_keys=True))
PY
