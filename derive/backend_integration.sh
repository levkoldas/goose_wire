#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/backend_integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/examples/external_backend/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
args=(describe-types "$work/export.goose" --type 'external_count::Record' --type 'external_count::Unsupported' --type 'external_count::Choice')
for op in begin position boolean unsigned signed signed128 float32 float64 character text bytes unit none begin_compound end_compound identity finish abort complete scalar wrong_boolean canonical_fixture; do
  args+=(--callable "external_count::$op")
done
"$compiler" "${args[@]}" > "$work/types.json"
python3 "$root/examples/external_backend/policy.py" "$work/types.json" > "$work/goose_wire.json"
generate() {
  "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$1" "$work/codecs.goose" models "$root/goose_wire" "$compiler" &&
    "$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
}
generate "$work/goose_wire.json"
encode=$(jq -er '.external_backends[0].roots[0].encode' "$work/manifest.json")
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  printf 'import goose_wire.model;\nimport goose_wire.workspace;\nimport goose_wire.error;\nimport goose_wire.encode;\nimport .models;\nimport .codecs;\n'
  cat <<EOF
fn main() {
    var value = external_count::Record { true, 7 };
    var backend = external_count::Encoder {};
    assert(!goose_wire_encode::is_human_readable(backend));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    let result = goose_wire_generated::$encode(value, backend, ws, goose_wire_model::Limits {});
    match result { Value count => assert(count.events == 5), Error failure => abort(failure.error.detail) }
    assert(ws.state == goose_wire_model::State.Complete);
    assert(ws.accounting.model_tokens == 0 && ws.accounting.output_bytes == 0 && ws.tokens.len == 0 && ws.bytes.len == 0 && ws.frames.len == 0);
    let admissions = ws.test_failure_plan.admissions;
    var conversion_seen = false;
    for position in 1..admissions + 1 {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, position));
        let failure = goose_wire_generated::$encode(value, backend, ws, goose_wire_model::Limits {});
        match failure { Error item => assert(item.error.category == goose_wire_error::Category.LimitExceeded), Value => abort("count backend ignored an injected failure") }
        assert(ws.test_failure_plan.fired && ws.frames.len == 0);
        if ws.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.Conversion { conversion_seen = true; }
    }
    assert(conversion_seen);
    assert(goose_wire_workspace::reset(ws));
    let rejected = goose_wire_generated::$encode(value, backend, ws, goose_wire_model::Limits { depth: 0 });
    match rejected { Error failure => assert(failure.error.category == goose_wire_error::Category.LimitExceeded), Value => abort("counter published a failed root") }
    assert(goose_wire_workspace::reset(ws));
    match rejected { Error failure => assert(failure.error.category == goose_wire_error::Category.LimitExceeded), Value => abort("owned completion changed after reset") }
    assert(external_count::canonical_fixture());
}
EOF
} > "$work/check.goose"
"$compiler" "$work/check.goose"
"$compiler" "$root/derive/main.goose" -- --check "$work/types.json" "$work/goose_wire.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
python3 - "$work" <<'PY'
import json
from pathlib import Path
import sys
work = Path(sys.argv[1])
meta = json.loads((work / 'types.json').read_text())
manifest = json.loads((work / 'manifest.json').read_text())
backend = manifest['external_backends'][0]
assert backend['completion_owned'] and not backend['incremental_bytes']
assert backend['chunks'] == 'none' and backend['canonical'] is None
assert backend['dependencies'] == [{k: d[k] for k in ('module', 'digest')} for d in manifest['dependencies'] if d['kind'] in ('source', 'build_configuration')]
assert backend['digest_algorithm'] == 'sha256'
assert backend['declared_dependency_checksum_algorithm'] == 'fnv1a64'
assert backend['input_linkage'] == ['input_digest', 'generator_source_revision', 'export_digest', 'policy_digest']
assert manifest['digest_algorithm'] == 'sha256'
assert all(len(manifest[k]) == 64 for k in ('export_digest', 'policy_digest', 'generated_source_digest', 'generator_source_revision', 'input_digest'))
PY
for rule in \
  '.backends[0].functions.boolean = "external_count::wrong_boolean"' \
  '.backends[0].functions.position = "external_count::unit"' \
  '.backends[0].functions.complete = "external_count::boolean"' \
  '.backends[0].functions.boolean = "external_count::missing"' \
  '.backends[0].functions.boolean = "external_count::boolean(); abort(1)"' \
  '.backends[0].encoder = "external_count::Missing"' \
  '.backends[0].completion = "external_count::Missing"' \
  '.backends[0].compiler_commit = "different"' \
  '.backends[0].schema = "goose.goose_wire-backend/2"' \
  '.backends[0].name = "json"' \
  '.backends += [.backends[0]]' \
  '.backends += [(.backends[0] | .name = "second_count")]' \
  '.backends[0].ownership.completion = "borrowed"' \
  '.backends[0].ownership.transient = "retained"' \
  '.backends[0].ownership.owner = "unknown"' \
  '.backends[0].chunks = "borrowed"' \
  '.backends[0].chunks = "owned-bytes"' \
  '.backends[0].canonical = true' \
  '.backends[0].canonical = {profile:"events-v1",fixtures:[]}' \
  '.backends[0].canonical = {profile:"events-v1",fixtures:[{callable:"external_count::missing",module:"models.goose",digest:"0000000000000000"}]}' \
  '.backends[0].selection.types = ["external_count::Unsupported"]' \
  '.backends[0].selection.format = "json"' \
  '.backends[0].selection.direction = "deserialize"' \
  '.backends[0].selection.profile = "canonical-v9"' \
  '.backends[0].capabilities.directions += ["deserialize"]' \
  '.backends[0].capabilities.model = [1,7,26]' \
  '.backends[0].capabilities.model = ["Bool"]'; do
  jq "$rule" "$work/goose_wire.json" > "$work/rejected.json"
  if generate "$work/rejected.json" > "$work/rejected.log" 2>&1; then
    printf 'invalid external backend accepted: %s\n' "$rule" >&2
    exit 1
  fi
  expected='backend|canonical|goose_wire policy'
  case "$rule" in
    '.backends[0].chunks = "owned-bytes"')
      expected='owned byte chunks require the concrete owned BytesOutcome completion identity' ;;
    '.backends[0].capabilities.directions += ["deserialize"]')
      expected='external encoder manifests cannot advertise an unregistered decode direction' ;;
  esac
  if ! grep -Eq "$expected" "$work/rejected.log"; then
    cat "$work/rejected.log" >&2
    printf 'unexpected external backend rejection: %s\n' "$rule" >&2
    exit 1
  fi
done
# Canonical evidence uses the actual exported fixture identity and its source
# dependency digest, not a handwritten digest or executable sidecar fragment.
python3 - "$work" <<'PY'
import json
from pathlib import Path
import sys
work = Path(sys.argv[1])
meta = json.loads((work / 'types.json').read_text())
policy = json.loads((work / 'goose_wire.json').read_text())
fixture = next(c for c in meta['callables'] if c['name'] == 'external_count::canonical_fixture')
module = fixture['source']['file']
digest = next(d['digest'] for d in meta['dependencies'] if d['module'] == module)
policy['backends'][0]['canonical'] = {'profile': 'events-v1', 'fixtures': [{'callable': fixture['name'], 'module': module, 'digest': digest}]}
(work / 'canonical.json').write_text(json.dumps(policy))
PY
generate "$work/canonical.json"
jq -e '.external_backends[0].canonical.fixtures[0].callable == "external_count::canonical_fixture"' "$work/manifest.json" > /dev/null
"$compiler" "$work/check.goose"
# Identity labels are not text events; none of these variants emits a named
# field, and the skipped struct variant must not require its U16 operation.
jq '.roots += ["external_count::Choice"] |
    .types["external_count::Choice"] = {derive:["serialize"],variants:{Number:{shape:"newtype"},Pair:{shape:"tuple"},Masked:{skip_serializing:true}}} |
    .backends[0].selection.types = ["external_count::Choice"] |
    .backends[0].capabilities.model = [7,27,28,29]' "$work/goose_wire.json" > "$work/choice.json"
generate "$work/choice.json"
choice=$(jq -er '.external_backends[0].roots[] | select(.type=="external_count::Choice") | .encode' "$work/manifest.json")
cat > "$work/choice.goose" <<EOF
import goose_wire from "$root/goose_wire";
import goose_wire.model;
import goose_wire.workspace;
import .models;
import .codecs;
fn check(value: external_count::Choice, expected: u32) {
    var backend = external_count::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    let result = goose_wire_generated::$choice(value, backend, ws, goose_wire_model::Limits {});
    match result { Value count => assert(count.events == expected), Error failure => abort(failure.error.detail) }
}
fn main() {
    check(external_count::Choice.Idle, 1);
    check(external_count::Choice.Number { 7 }, 2);
    check(external_count::Choice.Pair { 3, 5 }, 3);
}
EOF
"$compiler" "$work/choice.goose"
for missing in 27 28 29; do
  jq --argjson missing "$missing" '.backends[0].capabilities.model |= (. - [$missing] + [15,30])' "$work/choice.json" > "$work/missing.json"
  if generate "$work/missing.json" > "$work/rejected.log" 2>&1; then
    echo "backend missing variant operation $missing unexpectedly generated" >&2
    exit 1
  fi
  grep -q 'outside the backend capability set' "$work/rejected.log"
done
printf 'external backend integration passed\n'
