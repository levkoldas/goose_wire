#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
compiler=${1:?usage: bash derive/conversion_integration.sh /path/to/exporter-enabled/goose}
compiler=$(realpath "$compiler")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/examples/conversion_models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/model_export.goose"
"$compiler" describe-types "$work/model_export.goose" \
  --type 'conversion_fixture::Converted' --type 'conversion_fixture::Checked' \
  --type 'conversion_fixture::External' --type 'conversion_fixture::Wire' \
  --type 'conversion_fixture::Owner' --type u8 --type u16 \
  --type 'conversion_fixture::FlatSource' --type 'conversion_fixture::FlatWire' \
  --type 'conversion_fixture::RemoteFlat' --type 'conversion_fixture::RemoteWire' \
  --type 'conversion_fixture::Combined' \
  --callable 'conversion_fixture::from_byte' --callable 'conversion_fixture::into_word' \
  --callable 'conversion_fixture::checked_byte' --callable 'conversion_fixture::checked_into' \
  --callable 'conversion_fixture::external_get' --callable 'conversion_fixture::external_construct' \
  --callable 'conversion_fixture::owner_construct' --callable 'conversion_fixture::wrong_argument' \
  --callable 'conversion_fixture::project_flat' \
  --callable 'conversion_fixture::remote_code' --callable 'conversion_fixture::remote_inner' \
  --callable 'conversion_fixture::remote_extras' --callable 'conversion_fixture::skip_code' \
  --callable 'conversion_fixture::skip_child' \
  --callable 'conversion_fixture::wrong_result' --callable 'conversion_fixture::wrong_getter' > "$work/types.json"
"$compiler" "$root/derive/conversion_test.goose"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/examples/conversion_goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --check "$work/types.json" "$root/derive/examples/conversion_goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  for entry in Converted Checked External; do
    decoder=$(jq -er --arg name "conversion_fixture::$entry" '.roots[] | select(.type == $name) | .decode' "$work/manifest.json")
    descriptor=$(jq -er --arg name "conversion_fixture::$entry" '.roots[] | select(.type == $name) | .descriptor' "$work/manifest.json")
    printf 'fn decode_%s(value:goose_wire_tape::ValueRef,ws:goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value,ws); }\n' "$entry" "$decoder"
    printf 'fn descriptor_%s() -> u32 { return goose_wire_generated::%s(); }\n' "$entry" "$descriptor"
    if [[ $entry == External ]]; then
      input='{\"visible\":9}'
    else
      input=7
    fi
    cat <<EOF
fn failures_$entry() {
    var doc = goose_wire_tape::DocumentOwner {}; var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("$input", doc, parse_ws));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    let baseline = goose_wire_generated::$decoder(goose_wire_tape::ValueRef { doc, doc.epoch, 0 }, ws);
    match baseline { Value item => {}, Error item => abort(item.error.detail) }
    let admissions = ws.test_failure_plan.admissions;
    var reached_conversion = false;
    for position in 1..admissions + 1 {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, position));
        let rejected = goose_wire_generated::$decoder(goose_wire_tape::ValueRef { doc, doc.epoch, 0 }, ws);
        match rejected {
            Error item => assert(item.error.category == goose_wire_error::Category.LimitExceeded),
            Value item => abort("injected decode failure published a value")
        }
        assert(ws.test_failure_plan.fired);
        if ws.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.Conversion { reached_conversion = true; }
    }
    assert(reached_conversion);
}
EOF
  done
  for entry in Converted External FlatSource RemoteFlat; do
    if [[ $entry == External ]]; then
      path_check='assert(ws.error.path.len == 1 && ws.error.path[0].excerpt == "visible");'
    elif [[ $entry == RemoteFlat ]]; then
      path_check='assert(ws.error.path.len >= 1 && (ws.error.path[0].excerpt == "code" || ws.error.path[0].excerpt == "inner" || ws.error.path[0].excerpt == "extras"));'
    elif [[ $entry == FlatSource ]]; then
      path_check='assert(ws.error.path.len == 0 || ws.error.path[0].excerpt == "inner");'
    else
      path_check='assert(ws.error.path.len == 0);'
    fi
    if [[ $entry == FlatSource ]]; then
      value_expr="conversion_fixture::$entry { 9, 10 }"
    elif [[ $entry == RemoteFlat ]]; then
      value_expr='conversion_fixture::remote_flat("extra", 3, 4)'
    else
      value_expr="conversion_fixture::$entry { 9 }"
    fi
    cat <<EOF
fn encode_failures_$entry() {
    let value = $value_expr;
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(goose_wire_generated::encode(value, encoder, ws, goose_wire_model::Limits {}));
    let admissions = ws.test_failure_plan.admissions;
    var reached_conversion = false;
    for position in 1..admissions + 1 {
        var failed_encoder = goose_wire_direct_json::Encoder {};
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, position));
        assert(!goose_wire_generated::encode(value, failed_encoder, ws, goose_wire_model::Limits {}));
        assert(ws.test_failure_plan.fired && ws.error.category == goose_wire_error::Category.LimitExceeded);
        assert(ws.path.len == 0);
        assert(ws.accounting.scratch_bytes == 0);
        if ws.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.Conversion {
            reached_conversion = true;
            assert(failed_encoder.output.len == 0);
            $path_check
        }
    }
    assert(reached_conversion);
}
EOF
  done
  combined_state=$(jq -er '.roots[] | select(.type == "conversion_fixture::Combined") | .encode_state' "$work/manifest.json")
  combined_resume=$(jq -er '.roots[] | select(.type == "conversion_fixture::Combined") | .encode_resume' "$work/manifest.json")
  combined_cancel=$(jq -er '.roots[] | select(.type == "conversion_fixture::Combined") | .cancel_encode' "$work/manifest.json")
  cat <<EOF
fn combined_projection_resume(value: const conversion_fixture::Combined&, encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, sink: ProjectionSink&, lease: goose_wire_stream::SinkLease<ProjectionSink>&, cancel: bool) {
    let getters = conversion_fixture::remote_getter_calls;
    var state = goose_wire_generated::$combined_state<goose_wire_direct_json::Encoder> { value: value };
    loop {
        let status = goose_wire_generated::$combined_resume(state, encoder, ws, lease, goose_wire_model::Limits {}, projection_poll);
        assert(status != goose_wire_stream::DrainStatus.Error);
        if status == goose_wire_stream::DrainStatus.Complete { assert(!cancel); break; }
        assert(status == goose_wire_stream::DrainStatus.NeedOutput);
        if cancel && conversion_fixture::remote_getter_calls == getters + 3 {
            assert(!goose_wire_generated::$combined_cancel(state, encoder, ws));
            assert(ws.error.category == goose_wire_error::Category.Cancelled && state.state == goose_wire_model::State.Cancelled);
            assert(ws.accounting.scratch_bytes == 0);
            break;
        }
        sink.allow = true;
    }
}
EOF
  owner=$(jq -er '.roots[] | select(.type == "conversion_fixture::Owner") | .decode_into' "$work/manifest.json")
  printf 'fn owner_case(doc:goose_wire_tape::DocumentOwner&,ws:goose_wire_workspace::DecodeWorkspace&) {\n'
  printf '  var target = conversion_fixture::Owner {};\n'
  printf '  assert(goose_wire_workspace::reset(ws));\n'
  printf '  let accepted = goose_wire_generated::%s(goose_wire_tape::ValueRef{doc,doc.epoch,0},target,ws);\n' "$owner"
  printf '  match accepted { Value => assert(target.values == [9 as u8]), Error item => abort(item.error.detail) }\n'
  printf '  assert(goose_wire_workspace::reset(ws));\n'
  printf '  assert(goose_wire_json::parse_document("{\\"visible\\":0}",doc,ws));\n'
  printf '  assert(goose_wire_workspace::reset(ws));\n'
  printf '  let rejected = goose_wire_generated::%s(goose_wire_tape::ValueRef{doc,doc.epoch,0},target,ws);\n' "$owner"
  printf '  match rejected { Error item => assert(item.error.category == goose_wire_error::Category.Conversion), Value => abort("owner conversion accepted rejected input") }\n'
  printf '  assert(target.values == [9 as u8]);\n}\n'
  cat <<EOF
fn failures_Owner() {
    var doc = goose_wire_tape::DocumentOwner {}; var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\\"visible\\":9}", doc, parse_ws));
    var ws = goose_wire_workspace::DecodeWorkspace {}; var baseline_target = conversion_fixture::Owner {};
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    let baseline = goose_wire_generated::$owner(goose_wire_tape::ValueRef { doc, doc.epoch, 0 }, baseline_target, ws);
    match baseline { Value => {}, Error item => abort(item.error.detail) }
    let admissions = ws.test_failure_plan.admissions;
    var reached_conversion = false;
    for position in 1..admissions + 1 {
        var target = conversion_fixture::Owner {};
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, position));
        let rejected = goose_wire_generated::$owner(goose_wire_tape::ValueRef { doc, doc.epoch, 0 }, target, ws);
        match rejected {
            Error item => assert(item.error.category == goose_wire_error::Category.LimitExceeded),
            Value => abort("injected constructor failure published completion")
        }
        assert(ws.test_failure_plan.fired);
        if ws.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.Conversion {
            reached_conversion = true;
            assert(target.values.len == 0);
        }
    }
    assert(reached_conversion);
}
EOF
  cat "$root/derive/examples/conversion_check.goose.in"
} > "$work/check.goose"
if ! "$compiler" "$work/check.goose"; then
  printf 'Failed generated conversion consumer:\n' >&2
  nl -ba "$work/check.goose" >&2
  exit 1
fi
# The export also contains omission/flatten policies, but none of those
# mappings is needed by these Postcard roots.
jq '.formats = ["postcard"] | .roots = [.roots[] | select(endswith("FlatSource") or endswith("RemoteFlat") or endswith("Combined") | not)]' \
  "$root/derive/examples/conversion_goose_wire.json" > "$work/postcard.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/postcard.json" \
  "$work/postcard.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/postcard.goose" > "$work/postcard-manifest.json"
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  for entry in Converted Checked External Owner; do
    descriptor=$(jq -er --arg name "conversion_fixture::$entry" '.roots[] | select(.type == $name) | .descriptor' "$work/postcard-manifest.json")
    decoder=$(jq -er --arg name "conversion_fixture::$entry" '.roots[] | select(.type == $name) | (.decode_into // .decode)' "$work/postcard-manifest.json")
    printf 'fn descriptor_%s() -> u32 { return goose_wire_generated::%s(); }\n' "$entry" "$descriptor"
    if [[ $entry == Owner ]]; then
      printf 'fn decode_Owner(doc: goose_wire_tape::DocumentOwner&, target: conversion_fixture::Owner&, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(goose_wire_tape::root(doc), target, ws); }\n' "$decoder"
    else
      printf 'fn decode_%s(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(goose_wire_tape::root(doc), ws); }\n' "$entry" "$decoder"
    fi
  done
  cat "$root/derive/examples/conversion_postcard.goose.in"
} > "$work/postcard-check.goose"
"$compiler" "$work/postcard-check.goose"
jq '.roots += ["conversion_fixture::FlatSource"]' "$work/postcard.json" > "$work/omission.json"
if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/omission.json" \
    "$work/omission.goose" models "$root/goose_wire" "$compiler" > "$work/omission.log" 2>&1; then
  echo 'reachable Postcard flatten accepted' >&2
  exit 1
fi
grep -q 'Postcard requires a fixed shared positional mapping' "$work/omission.log"
test ! -e "$work/omission.goose"
for rule in \
  '.types["conversion_fixture::Converted"].from.callable = "conversion_fixture::missing"' \
  '.types["conversion_fixture::Converted"].from.callable = "conversion_fixture::wrong_argument"' \
  '.types["conversion_fixture::Converted"].from.callable = "conversion_fixture::wrong_result"' \
  '.types["conversion_fixture::Converted"].from.callable = "conversion_fixture::from_byte();evil()"' \
  '.types["conversion_fixture::Checked"].try_from.callable = "conversion_fixture::checked_into"' \
  '.types["conversion_fixture::External"].fields.visible.getter = "conversion_fixture::wrong_getter"' \
  '.types["conversion_fixture::External"].fields.visible.getter = "conversion_fixture::missing"' \
  '.types["conversion_fixture::External"].constructor = "conversion_fixture::wrong_result"' \
  '.types["conversion_fixture::Owner"].constructor = "conversion_fixture::external_construct"'; do
  jq "$rule" "$root/derive/examples/conversion_goose_wire.json" > "$work/rejected.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/rejected.json" \
      "$work/rejected.goose" models "$root/goose_wire" "$compiler" > "$work/rejected.out" 2>&1; then
    echo "invalid conversion unexpectedly generated: $rule" >&2
    exit 1
  fi
  if ! grep -q 'models.goose:' "$work/rejected.out"; then
    cat "$work/rejected.out" >&2
    printf 'conversion rejection omitted its native model location: %s\n' "$rule" >&2
    exit 1
  fi
  test ! -e "$work/rejected.goose"
done
