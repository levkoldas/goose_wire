import std;
import model;
import error;
import workspace;
import tape;
import encode;
import decode;
import borrowed;
import json_format;
import cbor;
import msgpack;
import transcode;
import stream;
import direct_json;
import direct_binary;
import raw;

fn model_widths() {
    let kinds: u8[13] = [goose_wire_model::I8, goose_wire_model::I16, goose_wire_model::I32,
        goose_wire_model::I64, goose_wire_model::I128, goose_wire_model::U8, goose_wire_model::U16,
        goose_wire_model::U32, goose_wire_model::U64, goose_wire_model::U128, goose_wire_model::F16,
        goose_wire_model::F32, goose_wire_model::F64];
    let payloads: u64[13] = [7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 0x7E55, 0x7FC12345, 0x7FF8123456789ABC];
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(owner, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(owner, ws, goose_wire_model::TUPLE, true, 13, 0));
    for kind, index in kinds { assert(goose_wire_encode::scalar(owner, ws, kind, payloads[index], 0)); }
    assert(goose_wire_encode::end_compound(owner, ws) && goose_wire_encode::finish(owner, ws));
    assert(owner.tokens.len == 14 && owner.tokens[0].kind == goose_wire_model::TUPLE);
    for kind, index in kinds {
        let token = owner.tokens[index + 1];
        assert(token.kind == kind && token.a == payloads[index] && token.b == 0);
        assert(token.reserved == 0 && token.next == (index + 2) as u32);
    }
}
fn no_integer_coercion() {
    for kind in [goose_wire_model::TEXT, goose_wire_model::F32, goose_wire_model::F64] {
        for signed in [false, true] {
            var owner = goose_wire_tape::DocumentOwner {};
            var ws = goose_wire_workspace::DecodeWorkspace {};
            assert(goose_wire_encode::begin(owner, ws, goose_wire_model::Limits {}));
            if kind == goose_wire_model::TEXT { assert(goose_wire_encode::text(owner, ws, "7")); }
            else { assert(goose_wire_encode::scalar(owner, ws, kind,
                if kind == goose_wire_model::F32 { 0x40E00000 } else { 0x401C000000000000 }, 0)); }
            assert(goose_wire_encode::finish(owner, ws) && goose_wire_workspace::reset(ws));
            let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
            assert(made);
            if signed {
                let value, accepted = goose_wire_decode::signed(cursor, ws, 64);
                assert(!accepted && value == 0);
            } else {
                let value, accepted = goose_wire_decode::unsigned(cursor, ws, 64);
                assert(!accepted && value == 0);
            }
            assert(ws.error.category == goose_wire_error::Category.TypeMismatch && ws.error.observed == kind);
            assert(ws.cursors[cursor.slot].position == 0 && ws.cursors[cursor.slot].phase == 0);
        }
    }
}
fn ignored_and_skipped() {
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"a\":[true,\"\\u0061\"]}", owner, ws));
    assert(goose_wire_workspace::reset(ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
    assert(made && goose_wire_decode::ignored_any(cursor, ws) && goose_wire_decode::complete(cursor, ws));
    assert(!goose_wire_decode::ignored_any(cursor, ws) && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    let map, opened = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
    assert(opened && goose_wire_decode::open(map, ws, true));
    assert(goose_wire_decode::skip_remaining(map, ws) && goose_wire_decode::complete(map, ws));
    for invalid in ["{\"a\":\"\\q\"}", "{\"a\":\"\\uD800\"}", "{\"a\":0,\"\\u0061\":1}"] {
        assert(goose_wire_workspace::reset(ws));
        assert(!goose_wire_json::parse_document(invalid, owner, ws) && !owner.published);
        assert(ws.error.category == goose_wire_error::Category.Syntax ||
            ws.error.category == goose_wire_error::Category.InvalidText ||
            ws.error.category == goose_wire_error::Category.DuplicateField);
    }
    assert(goose_wire_workspace::reset(ws));
    ws.limits.depth = 1;
    assert(!goose_wire_json::parse_document("{\"a\":[[]]}", owner, ws) && !owner.published);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
}
fn terminal_compound() {
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(owner, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(owner, ws, goose_wire_model::SEQUENCE, true, 1, 0));
    assert(!goose_wire_encode::end_compound(owner, ws));
    let count = owner.tokens.len;
    let first = ws.error;
    assert(!goose_wire_encode::unit(owner, ws) && !goose_wire_encode::end_compound(owner, ws));
    assert(owner.tokens.len == count && !owner.published);
    assert(ws.error.category == first.category && ws.error.offset == first.offset);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(owner, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::unit(owner, ws) && goose_wire_encode::finish(owner, ws));
}
fn epoch_retirement() {
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("true", owner, ws));
    let stale = goose_wire_tape::root(owner);
    owner.epoch = 0xFFFFFFFFFFFFFFFF;
    assert(!goose_wire_tape::reset(owner, ws));
    assert(owner.retired && !owner.published && !goose_wire_tape::valid(stale));
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Wire, 0));
    assert(owner.retired && owner.epoch == 0xFFFFFFFFFFFFFFFF && !owner.published);
    assert(ws.error.category == goose_wire_error::Category.APIState && !goose_wire_tape::valid(stale));
}
fn retained_independence_and_growth() {
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let original, accepted = goose_wire_borrowed::retain_content("stable", retained, ws);
    assert(accepted);
    let first_view, readable = goose_wire_borrowed::view(original, ws);
    let first = first_view.bytes;
    assert(readable && first == "stable" && first[0] .== retained.bytes[0]);
    for _ in 1000 {
        let later, appended = goose_wire_borrowed::retain_content("more", retained, ws);
        assert(appended);
    }
    assert(first == "stable" && first[0] .== retained.bytes[0]);
    var unrelated = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_json::parse_document("[1,]", unrelated, ws));
    assert(goose_wire_tape::reset(unrelated, ws) && goose_wire_workspace::reset(ws));
    let after_view, valid = goose_wire_borrowed::view(original, ws);
    let after = after_view.bytes;
    assert(valid && after == "stable" && first[0] .== after[0] && retained.bytes.len == 4006);
}
fn independent_nested_decode() {
    var outer = goose_wire_tape::DocumentOwner {};
    var outer_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("[1,2]", outer, outer_ws));
    assert(goose_wire_workspace::reset(outer_ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(outer), outer_ws);
    assert(made && goose_wire_decode::open(cursor, outer_ws, false));
    let first, found = goose_wire_decode::next_element(cursor, outer_ws);
    assert(found);
    var nested = goose_wire_tape::DocumentOwner {};
    var nested_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"nested\":true}", nested, nested_ws));
    assert(goose_wire_tape::reset(nested, nested_ws));
    let value, accepted = goose_wire_decode::unsigned(first, outer_ws, 8);
    assert(accepted && value == 1 && goose_wire_decode::finish_child(cursor, first, outer_ws));
    assert(goose_wire_decode::skip_remaining(cursor, outer_ws) && goose_wire_decode::complete(cursor, outer_ws));
}
fn wire_identity_and_validity() {
    for format in [goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR, goose_wire_model::Format.MessagePack] {
        var owner = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        if format == goose_wire_model::Format.JSON {
            assert(goose_wire_json::parse_document("[null,[7]]", owner, ws));
        } else if format == goose_wire_model::Format.CBOR {
            assert(goose_wire_cbor::parse_document("\x82\xF6\x81\x07", owner, ws, goose_wire_model::Limits {}));
        } else {
            assert(goose_wire_msgpack::parse_document("\x92\xC0\x91\x07", owner, ws, goose_wire_msgpack::Options {}));
        }
        assert(owner.domain == goose_wire_model::Domain.Wire && owner.format == format && owner.identity != 0);
        assert(owner.validation_flags == 7 && owner.published && owner.max_depth == 2);
        assert(owner.tokens[0].kind == goose_wire_model::SEQUENCE && owner.tokens[1].kind == goose_wire_model::NULL);
        assert(owner.tokens[2].kind == goose_wire_model::SEQUENCE && owner.annotations.len == 0);
    }
}
fn ordered_compound_keys() {
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document("\xA2\x82\x01\x02\x61a\x81\x03\x61b", owner, ws, goose_wire_model::Limits {}));
    var iterator, iterable = goose_wire_tape::iterate(goose_wire_tape::root(owner), ws);
    assert(iterable);
    let first, have_first = goose_wire_tape::next(iterator, ws);
    let first_value, have_first_value = goose_wire_tape::next(iterator, ws);
    let second, have_second = goose_wire_tape::next(iterator, ws);
    let second_value, have_second_value = goose_wire_tape::next(iterator, ws);
    assert(have_first && have_first_value && have_second && have_second_value);
    assert(first.index == 1 && first_value.index == 4 && second.index == 5 && second_value.index == 7);
    let a, read_a = goose_wire_tape::bytes(first_value, ws);
    let b, read_b = goose_wire_tape::bytes(second_value, ws);
    assert(read_a && read_b && a == "a" && b == "b");
    assert(owner.tokens[first.index].kind == goose_wire_model::SEQUENCE && owner.tokens[first.index].c == 2);
    assert(owner.tokens[second.index].kind == goose_wire_model::SEQUENCE && owner.tokens[second.index].c == 1);
    let end, exists = goose_wire_tape::next(iterator, ws);
    assert(!exists);
}
fn nonfinite_transcode() {
    for input in ["\xF9\x7C\x00", "\xF9\xFC\x00", "\xF9\x7E\x01"] {
        var owner = goose_wire_tape::DocumentOwner {};
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var write_ws = goose_wire_workspace::DecodeWorkspace {};
        var output: u8[>..<] = "prefix";
        let result = goose_wire_transcode::transcode_wire(input, goose_wire_model::Format.CBOR,
            goose_wire_model::Format.JSON, owner, parse_ws, write_ws, output, goose_wire_transcode::Options {});
        assert(!result.success && result.bytes_written == 0 && output == "prefix");
        assert(write_ws.error.category == goose_wire_error::Category.Range);
    }
}
struct PrefixSink { bytes: u8[..64] = [], prefix: u64 = 0, paused: bool = false, oversized: bool = false, calls: u64 = 0 }
fn prefix_sink(sink: PrefixSink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    if sink.oversized { return goose_wire_stream::SinkPoll { bytes.len as u64 + 1, goose_wire_stream::PollStatus.Ready }; }
    let count = if sink.paused { min(bytes.len, 1) } else { min(bytes.len as u64, sink.prefix) as i64 };
    sink.bytes.append(bytes[..count]);
    sink.paused = true;
    return goose_wire_stream::SinkPoll { count as u64, goose_wire_stream::PollStatus.WouldBlock };
}
fn output_schedules<E>(encoder: E&, expected: const u8[:]) {
    for prefix in 0..expected.len + 1 {
        encoder.output.resize(0, 0);
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
        assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 2, 0));
        assert(goose_wire_encode::boolean(encoder, ws, true) && goose_wire_encode::boolean(encoder, ws, false));
        assert(goose_wire_encode::end_compound(encoder, ws) && goose_wire_encode::finish(encoder, ws));
        var sink = PrefixSink { prefix: prefix as u64 };
        var lease = goose_wire_stream::SinkLease<PrefixSink> { state: sink };
        var progress = goose_wire_stream::DrainState {};
        var status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, prefix_sink);
        while status == goose_wire_stream::DrainStatus.NeedOutput {
            assert(progress.bytes_written == sink.bytes.len as u64 && sink.bytes == expected[..sink.bytes.len]);
            status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, prefix_sink);
        }
        assert(status == goose_wire_stream::DrainStatus.Complete && sink.bytes == expected && progress.bytes_written == expected.len as u64);
        let calls = sink.calls;
        assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, prefix_sink) == goose_wire_stream::DrainStatus.Complete);
        assert(sink.calls == calls);
    }
    encoder.output.resize(0, 0);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::boolean(encoder, ws, true) && goose_wire_encode::finish(encoder, ws));
    var sink = PrefixSink { oversized: true };
    var lease = goose_wire_stream::SinkLease<PrefixSink> { state: sink };
    var progress = goose_wire_stream::DrainState {};
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, prefix_sink) == goose_wire_stream::DrainStatus.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState && progress.bytes_written == 0 && sink.bytes.len == 0);
}
fn output_prefix_matrix() {
    var json = goose_wire_direct_json::Encoder {};
    output_schedules(json, "[true,false]");
    var cbor = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    output_schedules(cbor, "\x82\xF5\xF4");
    var msgpack = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    output_schedules(msgpack, "\x92\xC3\xC2");
    var postcard = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> {};
    output_schedules(postcard, "\x02\x01\x00");
}
fn retention_amplification() {
    var input: u8[>..] = [];
    for _ in 65536 { input.push(' '); }
    input.append("\"tiny\"");
    var lease = goose_wire_raw::InputLease { input, goose_wire_model::issue_identity() };
    var owner = goose_wire_tape::DocumentOwner {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    assert(goose_wire_json::parse_document(input, owner, parse_ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), decode_ws);
    let value, accepted = goose_wire_borrowed::decode_text(cursor, lease, retained, decode_ws);
    assert(made && accepted);
    match value.span { Input span => assert(span.length == 4), Retained => assert(false), }
    let text, readable = goose_wire_borrowed::text(value, decode_ws);
    assert(readable && text == "tiny" && decode_ws.accounting.result_bytes == 0);
    let copied, copy_ok = goose_wire_borrowed::retain_content(text, retained, decode_ws);
    assert(copy_ok && retained.bytes.len == 4 && decode_ws.accounting.result_bytes == 4);
    assert(lease.bytes.len == 65542 && lease.bytes.len > retained.bytes.len * 10000);
    print("retained_source_bytes=", lease.bytes.len, " copied_result_bytes=", retained.bytes.len);
}
fn invalid_alias_contract() {
    // Deliberately invalid immutable-lease contract: this is not a supported
    // mutation API or an example that promises stale borrows stay meaningful.
    var source: u8[3] = ['[', '1', ']'];
    var lease = goose_wire_raw::InputLease { source, goose_wire_model::issue_identity() };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let raw, accepted = goose_wire_raw::borrow(lease, 0, 3, ws);
    assert(accepted && goose_wire_workspace::reset(ws));
    source[1] = 'x';
    var output: u8[>..<] = "prefix";
    assert(!goose_wire_raw::write(raw, output, ws, 0, goose_wire_json::WriteOptions {}));
    assert(ws.error.category == goose_wire_error::Category.Syntax && output == "prefix");
}
fn stable_categories() {
    let categories: goose_wire_error::Category[18] = [goose_wire_error::Category.Syntax,
        goose_wire_error::Category.UnexpectedEnd, goose_wire_error::Category.TypeMismatch,
        goose_wire_error::Category.Range, goose_wire_error::Category.MissingField,
        goose_wire_error::Category.DuplicateField, goose_wire_error::Category.UnknownField,
        goose_wire_error::Category.UnknownVariant, goose_wire_error::Category.InvalidText,
        goose_wire_error::Category.InvalidLength, goose_wire_error::Category.UnsupportedCapability,
        goose_wire_error::Category.LimitExceeded, goose_wire_error::Category.Conversion,
        goose_wire_error::Category.NoMatchingVariant, goose_wire_error::Category.APIState,
        goose_wire_error::Category.IO, goose_wire_error::Category.Cancelled, goose_wire_error::Category.InternalInvariant];
    let names = ["Syntax", "UnexpectedEnd", "TypeMismatch", "Range", "MissingField",
        "DuplicateField", "UnknownField", "UnknownVariant", "InvalidText", "InvalidLength",
        "UnsupportedCapability", "LimitExceeded", "Conversion", "NoMatchingVariant",
        "APIState", "IO", "Cancelled", "InternalInvariant"];
    for category, index in categories {
        var error = goose_wire_error::Error {};
        assert(!goose_wire_error::set(error, category, goose_wire_model::Format.JSON, 7, "bounded", 4));
        assert(error.category == category && goose_wire_error::name(category) == names[index]);
        assert(error.offset == 7 && error.format == goose_wire_model::Format.JSON && error.detail == "boun");
    }
    for input in ["[1,]", "{\"x\":01}", "\"\\uD800\"", "1e", "{"] {
        var owner = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(!goose_wire_json::parse_document(input, owner, ws) && !owner.published);
        assert(ws.error.category != goose_wire_error::Category.InternalInvariant && ws.error.category != goose_wire_error::Category.None);
    }
}
fn main() {
    model_widths();
    no_integer_coercion();
    ignored_and_skipped();
    terminal_compound();
    epoch_retirement();
    retained_independence_and_growth();
    independent_nested_decode();
    wire_identity_and_validity();
    ordered_compound_keys();
    nonfinite_transcode();
    output_prefix_matrix();
    retention_amplification();
    invalid_alias_contract();
    stable_categories();
    print("runtime model widths, coercion refusal, cursor validation, epochs, retention and transcode contracts passed");
}
