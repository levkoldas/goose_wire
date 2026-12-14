import std;
import capture;
import model;
import error;
import workspace;
import tape;
import json_format;
import decode;
import borrowed;

fn captured(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: bool) -> bool {
    fn failure() { return false from captured; }
    if borrowing {
        let bag = goose_wire_capture::read_borrowed(cursor, ws, goose_wire_capture::unclaimed, failure);
        assert(bag.entries.len == 2);
    } else {
        let bag = goose_wire_capture::read_owned(cursor, ws, goose_wire_capture::unclaimed, failure);
        assert(bag.entries.len == 2);
    }
    return true;
}
fn exercise(document: goose_wire_tape::DocumentOwner&, borrowing: bool, failure_at: u64) -> u64 {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_borrowed::RetainedTextOwner {};
    let prefix, prefix_ok = goose_wire_borrowed::retain_content("kept", owner, ws);
    assert(prefix_ok && goose_wire_workspace::retain_tokens(ws, 2, 0));
    let saved = goose_wire_capture::acquisitions(ws);
    let saved_scratch = ws.accounting.scratch_bytes;
    let initial, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    var cursor = initial;
    if borrowing {
        let bound, bound_ok = goose_wire_borrowed::bind_retained(initial, owner, ws);
        assert(bound_ok);
        cursor = bound;
    }
    let cursor_scratch = ws.accounting.scratch_bytes - saved_scratch;
    let work = ws.accounting.work;
    ws.test_failure_plan = goose_wire_model::TestFailurePlan {
        mode: if failure_at == 0 { goose_wire_model::TestFailureMode.Observe } else { goose_wire_model::TestFailureMode.FailAt },
        fail_at: failure_at
    };
    let success = captured(cursor, ws, borrowing);
    if failure_at == 0 {
        assert(success && !ws.test_failure_plan.fired);
        assert(ws.accounting.result_bytes > saved.bytes && ws.accounting.retained_tokens > saved.tokens);
    } else {
        assert(!success && ws.test_failure_plan.fired);
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
        assert(ws.accounting.result_bytes == saved.bytes && ws.accounting.retained_tokens == saved.tokens);
        for kind in [goose_wire_model::MemoryComponent.ByteSpool, goose_wire_model::MemoryComponent.DecodedText,
                     goose_wire_model::MemoryComponent.DuplicateIndexes, goose_wire_model::MemoryComponent.NormalizationMetadata] {
            assert(goose_wire_model::component(ws.accounting.result_components, kind) == goose_wire_model::component(saved.components, kind));
        }
        assert(ws.accounting.scratch_bytes == saved_scratch + cursor_scratch);
        assert(ws.accounting.scratch_components.decoded_text == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
        assert(ws.path.len == 0 && ws.frames.len == 0 && ws.indices.len == 0);
        assert(owner.used == 4 && owner.decoded_text == 4 && owner.current_ticket == 0);
        assert(ws.accounting.work >= work && ws.accounting.peak_result_bytes >= saved.bytes);
        assert(ws.accounting.peak_tokens >= saved.tokens && ws.accounting.peak_components.decoded_text >= 4);
        let bytes, valid = goose_wire_borrowed::view(prefix, ws);
        assert(valid && bytes.bytes == "kept");
    }
    return ws.test_failure_plan.admissions;
}
fn main() {
    var document = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"first\":{\"nested\":\"text\"},\"second\":[1,\"more\"]}", document, parsews));
    for borrowing in [false, true] {
        let admissions = exercise(document, borrowing, 0);
        assert(admissions > 0);
        for failure_at in 1..(admissions + 1) { exercise(document, borrowing, failure_at); }
    }
    print("direct capture acquisition failures preserve result/component/token and committed retained-owner prefixes at every admission");
}
