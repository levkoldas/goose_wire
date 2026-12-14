import std;
import model;
import error;
import workspace;
import presence;

fn boundaries() {
    assert(goose_wire_presence::word_count(0) == 0);
    assert(goose_wire_presence::word_count(64) == 0);
    assert(goose_wire_presence::word_count(65) == 3);
    assert(goose_wire_presence::word_count(96) == 3);
    assert(goose_wire_presence::word_count(97) == 4);
    assert(goose_wire_presence::word_count(128) == 4);
    assert(goose_wire_presence::word_count(129) == 5);
    assert(goose_wire_presence::word_count(0xFFFFFFFF) == 134217728);
    let counts: u32[7] = [0, 1, 32, 64, 65, 128, 129];
    for count in counts {
        let bytes = goose_wire_presence::word_count(count) * 4;
        var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits.scratch_bytes = bytes;
        var mask, ok = goose_wire_presence::open(ws, count);
        assert(ok && mask.words == goose_wire_presence::word_count(count));
        assert(mask.live_words == mask.words && ws.indices.len as u64 == mask.words);
        assert(ws.accounting.scratch_bytes == bytes);
        assert(ws.accounting.scratch_components.duplicate_indexes == bytes);
        for field in count {
            let present, valid = goose_wire_presence::contains(mask, ws, field as u32);
            assert(valid && !present);
            assert(goose_wire_presence::claim(mask, ws, field as u32, "canonical"));
        }
        for field in count {
            let present, valid = goose_wire_presence::contains(mask, ws, field as u32);
            assert(valid && present);
        }
        assert(ws.accounting.peak_scratch_bytes == bytes);
        assert(ws.accounting.peak_components.duplicate_indexes == bytes);
        if count != 0 {
            assert(!goose_wire_presence::claim(mask, ws, count - 1, "alias"));
            assert(ws.error.category == goose_wire_error::Category.DuplicateField);
        }
        goose_wire_presence::release(mask, ws);
        assert(!mask.active && mask.live_words == 0 && ws.indices.len == 0);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
        assert(ws.accounting.peak_scratch_bytes == bytes && ws.accounting.peak_components.duplicate_indexes == bytes);
        goose_wire_presence::release(mask, ws);
        assert(ws.accounting.scratch_bytes == 0);
        if bytes != 0 {
            var rejected = goose_wire_workspace::DecodeWorkspace {};
            rejected.limits.scratch_bytes = bytes - 1;
            var denied, admitted = goose_wire_presence::open(rejected, count);
            assert(!admitted && !denied.active && denied.live_words == 0 && rejected.indices.len == 0);
            assert(rejected.error.category == goose_wire_error::Category.LimitExceeded);
            assert(rejected.accounting.scratch_bytes == 0 && rejected.accounting.peak_scratch_bytes == 0);
            assert(rejected.accounting.scratch_components.duplicate_indexes == 0);
        }
        var invalid_ws = goose_wire_workspace::DecodeWorkspace {};
        var invalid, admitted = goose_wire_presence::open(invalid_ws, count);
        assert(admitted);
        assert(!goose_wire_presence::claim(invalid, invalid_ws, count, "one-past-native-fields"));
        assert(invalid_ws.error.category == goose_wire_error::Category.InternalInvariant);
        goose_wire_presence::release(invalid, invalid_ws);
        assert(invalid_ws.accounting.scratch_bytes == 0);
    }
}
fn independent_nested_masks() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, 0));
    ws.indices.push(123);
    var outer, opened = goose_wire_presence::open(ws, 129);
    assert(outer.base == 1 && outer.words == 5 && ws.indices.len == 6);
    assert(opened && goose_wire_presence::claim(outer, ws, 128, "outer-last"));
    var inner, admitted = goose_wire_presence::open(ws, 65);
    assert(inner.base == 6 && inner.words == 3 && ws.indices.len == 9);
    assert(admitted && goose_wire_presence::claim(inner, ws, 64, "inner-last"));
    assert(goose_wire_presence::claim(inner, ws, 0, "inner-first"));
    var small, inline_ok = goose_wire_presence::open(ws, 64);
    assert(inline_ok && goose_wire_presence::claim(small, ws, 63, "small-last"));
    assert(small.words == 0 && ws.indices.len == 9 && ws.indices[0] == 123);
    assert(ws.accounting.scratch_bytes == 36 && ws.accounting.peak_components.duplicate_indexes == 36);
    // The outer declaration's first field is still missing, even though the
    // nested declaration claimed its own first/last fields and reused the ID.
    let first_present, first_valid = goose_wire_presence::contains(outer, ws, 0);
    assert(first_valid && !first_present);
    let last_present, last_valid = goose_wire_presence::contains(outer, ws, 128);
    assert(last_valid && last_present);
    goose_wire_presence::release(inner, ws);
    assert(ws.accounting.scratch_bytes == 24);
    assert(ws.indices.len == 6 && ws.indices[0] == 123 && ws.indices[outer.base + 4] == 1);
    assert(goose_wire_presence::claim(outer, ws, 64, "outer-middle"));
    goose_wire_presence::release(small, ws);
    goose_wire_presence::release(outer, ws);
    assert(ws.indices.len == 1 && ws.indices[0] == 123);
    assert(ws.accounting.scratch_bytes == 4 && ws.accounting.scratch_components.duplicate_indexes == 4);
    assert(ws.accounting.peak_scratch_bytes == 36 && ws.accounting.peak_components.duplicate_indexes == 36);
    assert(goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, 0));
    ws.indices.resize(0, 0);
}
fn nested_failure_cleanup() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, 0));
    ws.indices.push(123);
    var outer, opened = goose_wire_presence::open(ws, 129);
    assert(opened && goose_wire_presence::claim(outer, ws, 128, "outer-last"));
    // Reserve and initialize one inner word, then fail admission of the next.
    ws.limits.work = ws.accounting.work + 2;
    var inner, admitted = goose_wire_presence::open(ws, 65);
    assert(!admitted && !inner.active && inner.live_words == 0);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(ws.indices.len == 6 && ws.indices[0] == 123 && ws.indices[outer.base + 4] == 1);
    assert(ws.accounting.scratch_bytes == 24 && ws.accounting.scratch_components.duplicate_indexes == 24);
    assert(ws.accounting.peak_scratch_bytes == 36 && ws.accounting.peak_components.duplicate_indexes == 36);
    goose_wire_presence::release(outer, ws);
    assert(ws.indices.len == 1 && ws.indices[0] == 123);
    assert(ws.accounting.scratch_bytes == 4 && ws.accounting.scratch_components.duplicate_indexes == 4);
    assert(goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, 0));
    ws.indices.resize(0, 0);
}
fn lifo_guard() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var outer, opened = goose_wire_presence::open(ws, 129);
    var inner, admitted = goose_wire_presence::open(ws, 65);
    assert(opened && admitted);
    goose_wire_presence::release(outer, ws);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(outer.active && inner.active && ws.indices.len == 8);
    assert(ws.accounting.scratch_bytes == 32 && ws.accounting.scratch_components.duplicate_indexes == 32);
    goose_wire_presence::release(inner, ws);
    goose_wire_presence::release(outer, ws);
    assert(ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.scratch_components.duplicate_indexes == 0);
}
fn exercise(ws: goose_wire_workspace::DecodeWorkspace&, count: u32) -> bool {
    var mask, ok = goose_wire_presence::open(ws, count);
    if !ok { return false; }
    defer goose_wire_presence::release(mask, ws);
    return goose_wire_presence::claim(mask, ws, count - 1, "last");
}
fn admission_failures() {
    let counts: u32[3] = [64, 65, 129];
    for count in counts {
        var baseline = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_workspace::configure_test_failure(baseline, goose_wire_model::TestFailureMode.Observe));
        assert(exercise(baseline, count));
        let admissions = baseline.test_failure_plan.admissions;
        assert(admissions != 0 && baseline.accounting.scratch_bytes == 0);
        for point in 1..(admissions + 1) {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, point));
            assert(!exercise(ws, count));
            assert(ws.test_failure_plan.fired && ws.error.category == goose_wire_error::Category.LimitExceeded);
            assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
            let bytes = goose_wire_presence::word_count(count) * 4;
            assert(ws.accounting.peak_scratch_bytes == 0 || ws.accounting.peak_scratch_bytes == bytes);
            assert(ws.accounting.peak_components.duplicate_indexes == ws.accounting.peak_scratch_bytes);
            assert(ws.indices.len == 0);
        }
        var cancelled = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_workspace::configure_test_cancellation(cancelled, 0));
        assert(!exercise(cancelled, count));
        assert(cancelled.error.category == goose_wire_error::Category.Cancelled);
        assert(cancelled.accounting.scratch_bytes == 0 && cancelled.accounting.scratch_components.duplicate_indexes == 0);
    }
}
fn stale_binding() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var mask, opened = goose_wire_presence::open(ws, 65);
    assert(opened && goose_wire_workspace::reset(ws));
    assert(!goose_wire_presence::claim(mask, ws, 64, "stale"));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    goose_wire_presence::release(mask, ws);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
    var other = goose_wire_workspace::DecodeWorkspace {};
    var owner, admitted = goose_wire_presence::open(other, 64);
    assert(admitted);
    assert(!goose_wire_presence::claim(owner, ws, 0, "wrong-workspace"));
    goose_wire_presence::release(owner, other);
}
fn main() {
    boundaries();
    independent_nested_masks();
    nested_failure_cleanup();
    lifo_guard();
    admission_failures();
    stale_binding();
    print("known-field presence conformance passed");
}
