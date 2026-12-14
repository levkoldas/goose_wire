import std;
import raw;
import model;
import workspace;
import tape;
import error;
import json_format;

fn reject_validation(input: const u8[:], category: goose_wire_error::Category, pointer: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.result_bytes = 0;
    let validation = goose_wire_json::validate(input, ws);
    assert(!validation.valid && ws.error.category == category);
    var path: u8[>..] = [];
    assert(goose_wire_error::json_pointer(path, ws.error) && path == pointer);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.frames.len == 0 && ws.indices.len == 0);
}
fn validation_grammar() {
    reject_validation("{\"a\":0,\"\\u0061\":1}", goose_wire_error::Category.DuplicateField, "/a");
    reject_validation("{\"skip\":[0,{\"a\":0,\"\\u0061\":1}]}", goose_wire_error::Category.DuplicateField, "/skip/1/a");
    reject_validation("{\"skip\":[0,\"\\q\"]}", goose_wire_error::Category.Syntax, "/skip/1");
    reject_validation("{\"skip\":[01]}", goose_wire_error::Category.Syntax, "/skip/0");
    reject_validation("{\"skip\":[\"\\uD800\"]}", goose_wire_error::Category.InvalidText, "/skip/0");
    reject_validation("[true,]", goose_wire_error::Category.Syntax, "/1");
    reject_validation("[] false", goose_wire_error::Category.Syntax, "");
    let invalid_utf8: u8[5] = ['[', '"', 0xC0, '"', ']'];
    reject_validation(invalid_utf8, goose_wire_error::Category.InvalidText, "/0");
    reject_validation("{\"skip\":[1e", goose_wire_error::Category.UnexpectedEnd, "/skip/0");
}
fn validation_splits(input: const u8[:]) {
    for split in input.len + 1 {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var scratch = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        ws.limits.result_bytes = 0;
        assert(goose_wire_json::begin_validation(parser, scratch, ws));
        let first = goose_wire_json::feed(parser, input[..split], false, scratch, ws);
        assert(first.status == goose_wire_json::Status.NeedInput && first.consumed == split as u64);
        assert(!scratch.published && !parser.validation.valid);
        let second = goose_wire_json::feed(parser, input[split..], true, scratch, ws);
        assert(second.status == goose_wire_json::Status.ValueComplete);
        assert(parser.validation.valid && parser.validation.source_length == input.len as u64);
        assert(parser.validation.max_depth == 2 && parser.validation.nodes == 9);
        assert(scratch.tokens.len == 0 && scratch.bytes.len == 0 && !scratch.published);
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
        assert(ws.accounting.retained_tokens == 0 && ws.accounting.wire_tokens == 9);
        let work = ws.accounting.work;
        let again = goose_wire_json::feed(parser, "", true, scratch, ws);
        assert(again.status == goose_wire_json::Status.ValueComplete && again.consumed == 0);
        assert(ws.accounting.work == work);
        let extra = goose_wire_json::feed(parser, " ", true, scratch, ws);
        assert(extra.status == goose_wire_json::Status.Error && extra.consumed == 0);
        assert(ws.error.category == goose_wire_error::Category.APIState && !parser.validation.valid);
        let failed = goose_wire_json::feed(parser, "", true, scratch, ws);
        assert(failed.status == goose_wire_json::Status.Error && ws.accounting.work == work);
    }
}
fn validation_continuations() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var scratch = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_json::Parser {};
    assert(goose_wire_json::begin_validation(parser, scratch, ws));
    let first = goose_wire_json::feed(parser, "[\"\\uD8", false, scratch, ws);
    assert(first.status == goose_wire_json::Status.NeedInput);
    let last = goose_wire_json::feed(parser, "", true, scratch, ws);
    assert(last.status == goose_wire_json::Status.Error && ws.error.category == goose_wire_error::Category.UnexpectedEnd);
    assert(!scratch.published && !parser.validation.valid);
    assert(ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
    let work = ws.accounting.work;
    let failed = goose_wire_json::feed(parser, "\"]", true, scratch, ws);
    assert(failed.status == goose_wire_json::Status.Error && failed.consumed == 0);
    assert(ws.accounting.work == work);
    assert(goose_wire_workspace::reset(ws));
    let stale = goose_wire_json::feed(parser, "", true, scratch, ws);
    assert(stale.status == goose_wire_json::Status.Error && ws.error.category == goose_wire_error::Category.APIState);
}
fn bounded_validation() {
    var input: u8[>..] = [];
    input.push('[');
    for i in 20000 {
        if i != 0 { input.push(','); }
        input.push('0');
    }
    input.push(']');
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.result_bytes = 0;
    ws.limits.scratch_bytes = 128;
    var lease = goose_wire_raw::InputLease { input, 11 };
    let raw, ok = goose_wire_raw::borrow(lease, 0, input.len as u64, ws);
    assert(ok && raw.nodes == 20001 && raw.relative_depth == 1);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.peak_result_bytes == 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.peak_scratch_bytes <= 128);
    assert(ws.accounting.tokens == 20001 && ws.accounting.wire_tokens == 20001);
    assert(ws.accounting.retained_tokens == 0 && ws.accounting.peak_tokens == 2);
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    assert(goose_wire_raw::write(raw, out, ws, 0, goose_wire_json::WriteOptions {}));
    assert(out == input && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);

    var nested: u8[>..<] = [];
    for i in 256 { nested.push('['); }
    nested.push('0');
    for i in 256 { nested.push(']'); }
    assert(goose_wire_workspace::reset(ws));
    ws.limits.depth = 256;
    ws.limits.scratch_bytes = 32768;
    let validation = goose_wire_json::validate(nested, ws);
    assert(validation.valid && validation.max_depth == 256 && validation.nodes == 257);
    assert(validation.source_length == 513 && ws.accounting.max_depth == 256);
    assert(ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.depth = 255;
    let too_deep = goose_wire_json::validate(nested, ws);
    assert(!too_deep.valid && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn raw_admission() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..<] = [];
    out.append("prefix");
    ws.limits.work = 7;
    ws.accounting.work = 7;
    assert(!goose_wire_raw::write_checked("[0]", out, ws, 0, goose_wire_json::WriteOptions {}));
    assert(out == "prefix" && ws.accounting.work == 7 && ws.accounting.peak_scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.input_bytes = 3;
    ws.accounting.input_bytes = 2;
    assert(!goose_wire_raw::write_checked("null", out, ws, 0, goose_wire_json::WriteOptions {}));
    assert(out == "prefix" && ws.accounting.input_bytes == 3);
    assert(goose_wire_workspace::reset(ws));
    // Canonical graph pieces now share the validation scope. Measure its full
    // high water, then test the exact one-byte admission boundary below.
    var measured_ws = goose_wire_workspace::DecodeWorkspace {};
    measured_ws.limits.result_bytes = 0;
    var measured: u8[>..<] = [];
    assert(goose_wire_raw::write_checked("{\"a\":0}", measured, measured_ws, 0,
        goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true }));
    assert(measured == "{\"a\":0}" && measured_ws.accounting.scratch_bytes == 0);
    let canonical_scratch = measured_ws.accounting.peak_scratch_bytes;
    assert(canonical_scratch > 180);
    ws.limits = goose_wire_model::Limits {};
    ws.limits.result_bytes = 0;
    ws.limits.scratch_bytes = canonical_scratch - 1;
    assert(!goose_wire_raw::write_checked("{\"a\":0}", out, ws, 0,
        goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true }));
    assert(out == "prefix" && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(ws.accounting.peak_scratch_bytes < canonical_scratch && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.scratch_bytes = canonical_scratch;
    assert(goose_wire_raw::write_checked("{\"a\":0}", out, ws, 0,
        goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true }));
    assert(out == "prefix{\"a\":0}" && ws.accounting.peak_scratch_bytes == canonical_scratch);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.output_bytes = 1;
    assert(!goose_wire_raw::write_checked("[1]", out, ws, 0, goose_wire_json::WriteOptions { style: goose_wire_json::Style.Pretty }));
    assert(out == "prefix{\"a\":0}" && ws.accounting.output_bytes == 1);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
}
fn owned_admission() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.result_bytes = 3;
    var source: u8[>..<] = [];
    source.append("[1]");
    let captured: goose_wire_raw::OwnedOutcome.. = goose_wire_raw::owned(source, ws);
    source[1] = '2';
    assert(ws.accounting.result_bytes == 3 && ws.accounting.peak_result_bytes == 3);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    match captured {
        Value value => assert(value.value.bytes == "[1]" && value.value.nodes == 2 && value.value.relative_depth == 1),
        Error => assert(false),
    }
    assert(goose_wire_workspace::reset(ws));
    ws.limits.result_bytes = 4;
    assert(goose_wire_workspace::reserve_result(ws, 2, 0));
    let denied: goose_wire_raw::OwnedOutcome.. = goose_wire_raw::owned("[1]", ws);
    match denied {
        Value => assert(false),
        Error value => assert(value.error.category == goose_wire_error::Category.LimitExceeded),
    }
    assert(ws.accounting.result_bytes == 2 && ws.accounting.peak_result_bytes == 2);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
}
fn main() {
    let source = " {\"b\":2,\"a\":1} ";
    var lease = goose_wire_raw::InputLease { source, 5 };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let raw, borrowed = goose_wire_raw::borrow(lease, 0, source.len as u64, ws);
    assert(borrowed && goose_wire_raw::valid(raw));
    assert(raw.relative_depth == 1 && raw.nodes == 5);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_raw::write(raw, output, ws, 0, goose_wire_json::WriteOptions {}));
    assert(output == source);
    assert(goose_wire_workspace::reset(ws));
    output.resize(0, 0);
    assert(goose_wire_raw::write(raw, output, ws, 0, goose_wire_json::WriteOptions {
        style: goose_wire_json::Style.JCS, decimal_binary64: true }));
    assert(output == "{\"a\":1,\"b\":2}");
    assert(goose_wire_raw::invalidate(lease));
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_raw::write(raw, output, ws, 0, goose_wire_json::WriteOptions {}));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    let captured: goose_wire_raw::OwnedOutcome.. = goose_wire_raw::owned("[1]", ws);
    assert(goose_wire_workspace::reset(ws));
    output.resize(0, 0);
    match captured {
        Value value => {
            assert(goose_wire_raw::write(value.value, output, ws, 0, goose_wire_json::WriteOptions {}));
            assert(output == "[1]");
        },
        Error => assert(false),
    }
    assert(goose_wire_workspace::reset(ws));
    output.resize(0, 0);
    ws.limits.depth = 1;
    assert(!goose_wire_raw::write_checked("[1]", output, ws, 1, goose_wire_json::WriteOptions {}));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && output.len == 0);
    assert(goose_wire_workspace::reset(ws));
    output.resize(0, 0);
    assert(goose_wire_raw::write_checked("true", output, ws, 1, goose_wire_json::WriteOptions {}));
    assert(output == "true");
    assert(goose_wire_workspace::reset(ws));
    output.resize(0, 0);
    ws.limits.depth = 2;
    assert(goose_wire_raw::write_checked("[0]", output, ws, 1,
        goose_wire_json::WriteOptions { style: goose_wire_json::Style.Pretty }));
    assert(output == "[\n    0\n  ]" && ws.accounting.max_depth == 2);
    assert(goose_wire_workspace::reset(ws));
    output.resize(0, 0);
    ws.limits.depth = 1;
    var nested_lease = goose_wire_raw::InputLease { "[0]", 7 };
    let nested, nested_ok = goose_wire_raw::borrow(nested_lease, 0, 3, ws);
    assert(nested_ok);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_raw::write(nested, output, ws, 1,
        goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true }));
    assert(output.len == 0 && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.elements = 0;
    assert(!goose_wire_raw::write(nested, output, ws, 0, goose_wire_json::WriteOptions {}));
    assert(output.len == 0 && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    nested_lease.identity = 8;
    assert(!goose_wire_raw::valid(nested));
    assert(!goose_wire_raw::write(nested, output, ws, 0, goose_wire_json::WriteOptions {}));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    validation_grammar();
    validation_splits(" {\"a\":[\"\\uD834\\uDD1E\",-1.2e+3,true,null],\"b\":{}} ");
    validation_continuations();
    bounded_validation();
    raw_admission();
    owned_admission();
    print("raw JSON lease, ownership, embedding depth and canonicalization checks passed");
}
