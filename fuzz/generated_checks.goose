namespace harness_generated;
import std;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.json_format;
import .models;
import .bindings;

fn byte(input: const u8[:], index: i64) -> u8 { return if index < input.len { input[index] } else { 0 }; }
fn matcher_case<Check>(input: const u8[:], count: u32) {
    let scenario = byte(input, 0) % 5;
    let field = if scenario == 1 || scenario == 2 || scenario == 4 { 0 as u32 } else { byte(input, 1) as u32 % count };
    let value = byte(input, 2);
    var text: u8[>..<] = [];
    if scenario == 1 { format(text, "{\"old_f0\":", value, "}"); }
    else if scenario == 2 { format(text, "{\"field0\":", value, ",\"old_f0\":", value, "}"); }
    else if scenario == 3 { format(text, "{\"field", field, "x\":", value, "}"); }
    else if scenario == 4 { format(text, "{\"old_\\u00660\":", value, "}"); }
    else { format(text, "{\"field", field, "\":", value, "}"); }
    var doc = goose_wire_tape::DocumentOwner {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(text, doc, parse_ws));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let category = if scenario == 2 { goose_wire_error::Category.DuplicateField } else if scenario == 3 { goose_wire_error::Category.UnknownField } else { goose_wire_error::Category.None };
    Check(goose_wire_tape::root(doc), ws, field, value, category);
    assert(ws.accounting.work > 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(ws.frames.len == 0 && ws.slots.len == 0 && ws.path.len == 0);
    if category != goose_wire_error::Category.None { assert(ws.accounting.result_bytes == 0); }
    assert(goose_wire_workspace::reset(ws));
    ws.limits.work = 0;
    Check(goose_wire_tape::root(doc), ws, field, value, goose_wire_error::Category.LimitExceeded);
    assert(ws.accounting.work == 0 && ws.accounting.result_bytes == 0);
}
fn matcher(input: const u8[:]) {
    matcher_case(input, 7, harness_bindings::check_Linear);
    matcher_case(input, 8, harness_bindings::check_Tree);
    matcher_case(input, 63, harness_bindings::check_BoundaryTree);
    matcher_case(input, 64, harness_bindings::check_Hash);
    print("field-matcher");
}
fn no_scratch(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(ws.tokens.len == 0 && ws.bytes.len == 0 && ws.frames.len == 0 && ws.slots.len == 0 && ws.indices.len == 0 && ws.path.len == 0 && ws.cursors.len == 0);
}
fn untagged(input: const u8[:]) {
    let count = 1 + byte(input, 0) as i64 % 32;
    var later: u8[>..<] = []; later.append("{\"bytes\":[");
    for i in count { if i != 0 { later.push(','); } format(later, byte(input, i + 1)); }
    later.append("],\"required\":\"mismatch-after-array-allocation\"}");
    var doc = goose_wire_tape::DocumentOwner {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(later, doc, parse_ws));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let success = harness_bindings::retry(goose_wire_tape::root(doc), ws);
    match success {
        Value item => {
            match item.value {
                Later payload => { assert(payload.bytes.len == count); for value, i in payload.bytes { assert(value == byte(input, i + 1)); } },
                _ => abort("untagged declaration order/mismatch rollback selected wrong variant")
            }
            assert(ws.accounting.result_bytes == storage_size(item.value) as u64);
            assert(ws.accounting.peak_result_bytes >= count as u64);
        },
        Error item => abort(item.error.detail)
    }
    assert(ws.accounting.candidates == 2 && ws.accounting.candidate_summaries == 1 && ws.accounting.work > 0);
    no_scratch(ws);
    let complete_work = ws.accounting.work;
    // A candidate admission cap must stop, never silently retry or default.
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {}; ws.limits.candidates = 1;
    let capped = harness_bindings::retry(goose_wire_tape::root(doc), ws);
    match capped { Error item => assert(item.error.category == goose_wire_error::Category.LimitExceeded), _ => abort("candidate cap published a value") }
    assert(ws.accounting.candidates == 1 && ws.accounting.work > 0 && ws.accounting.result_bytes == 0);
    no_scratch(ws);
    // Scratch rollback must not refund the work performed by the failed trial.
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {}; ws.limits.work = complete_work - 1;
    let exhausted = harness_bindings::retry(goose_wire_tape::root(doc), ws);
    match exhausted { Error item => assert(item.error.category == goose_wire_error::Category.LimitExceeded), _ => abort("trial rollback refunded work") }
    assert(ws.accounting.work <= ws.limits.work && ws.accounting.result_bytes == 0);
    no_scratch(ws);
    // Both candidates fail after seeing a real out-of-range array element.
    assert(goose_wire_workspace::reset(parse_ws));
    assert(goose_wire_json::parse_document("{\"bytes\":[1,2,256],\"required\":1}", doc, parse_ws));
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    let rejected = harness_bindings::retry(goose_wire_tape::root(doc), ws);
    var owned = goose_wire_error::Error {};
    match rejected {
        Error item => { owned = copy(item.error); assert(owned.category == goose_wire_error::Category.NoMatchingVariant && owned.causes.len == 2); },
        _ => abort("untagged out-of-range candidates published a value")
    }
    assert(ws.accounting.candidates == 2 && ws.accounting.candidate_summaries == 2 && ws.accounting.result_bytes == 0);
    no_scratch(ws);
    // Recover in the same workspace, proving clean reset and first-candidate order.
    assert(goose_wire_workspace::reset(parse_ws));
    assert(goose_wire_json::parse_document("{\"bytes\":[7],\"required\":9}", doc, parse_ws));
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    let first = harness_bindings::retry(goose_wire_tape::root(doc), ws);
    match first {
        Value item => match item.value { First payload => assert(payload.bytes.len == 1 && payload.bytes[0] == 7 && payload.required == 9), _ => abort("untagged declaration order changed") },
        Error item => abort(item.error.detail)
    }
    assert(ws.accounting.candidates == 1 && owned.category == goose_wire_error::Category.NoMatchingVariant && owned.causes.len == 2);
    no_scratch(ws);
    print("untagged");
}
