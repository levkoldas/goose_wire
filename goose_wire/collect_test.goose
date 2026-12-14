import std;
import encode;
import direct_json;
import direct_binary;
import integer;
import model;
import error;
import tape;
import workspace;

struct Entry { key: u8, value: bool }
var formats: u64 = 0;
fn format_text(value: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<goose_wire_model::Text>.. {
    formats++;
    if !value { return goose_wire_model::Option<goose_wire_model::Text>.None; }
    return goose_wire_model::Option<goose_wire_model::Text>.Some { goose_wire_model::Text { "ok" } };
}
fn invalid_text(value: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<goose_wire_model::Text>.. {
    formats++;
    return goose_wire_model::Option<goose_wire_model::Text>.Some { goose_wire_model::Text { "\xFF" } };
}
fn number<E>(value: u16, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::UInt128 { value, 0 });
}
fn boolean<E>(value: bool, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_encode::boolean(encoder, ws, value);
}
fn key<E>(value: u8, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes: u8[1] = [value];
    return goose_wire_encode::text(encoder, ws, bytes);
}
fn collection<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) {
    let values: u16[2] = [1,2];
    let entries: Entry[2] = [Entry { 'a', true }, Entry { 'b', false }];
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 4, 0));
    assert(goose_wire_encode::collect_sequence(values, encoder, ws, number));
    assert(goose_wire_encode::collect_tuple(values, encoder, ws, number));
    assert(goose_wire_encode::collect_map(entries, encoder, ws, key, boolean));
    let show = true;
    let before = formats;
    assert(goose_wire_encode::display_to_text(show, encoder, ws, format_text));
    assert(formats == before + 1);
    assert(goose_wire_encode::end_compound(encoder, ws) && goose_wire_encode::finish(encoder, ws));
}
var callbacks: u32 = 0;
fn uneven<E>(value: u16, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    callbacks++;
    return value == 2 || (number(value, encoder, ws) && number(value, encoder, ws));
}
fn partial<E>(value: u16, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    callbacks++;
    return goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE, true, 1, 0) &&
        number(value, encoder, ws);
}
fn nested_tuple<E>(value: u16, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let pair: u16[2] = [value, value];
    return goose_wire_encode::collect_tuple(pair, encoder, ws, number);
}
fn both<E>(value: u8, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    callbacks++;
    return key(value, encoder, ws) && boolean(true, encoder, ws);
}
fn omitted<E>(value: bool, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    callbacks++;
    return true;
}
fn invalid_collection<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) {
    let values: u16[2] = [1, 2];
    let entries: Entry[1] = [Entry { 'a', true }];
    assert(goose_wire_workspace::reset(ws) && goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::collect_sequence(values, encoder, ws, nested_tuple) && goose_wire_encode::finish(encoder, ws));
    for mode in 0..4 {
        callbacks = 0;
        assert(goose_wire_workspace::reset(ws) && goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
        if mode == 0 { assert(!goose_wire_encode::collect_sequence(values, encoder, ws, uneven)); }
        else if mode == 1 { assert(!goose_wire_encode::collect_tuple(values, encoder, ws, partial)); }
        else if mode == 2 { assert(!goose_wire_encode::collect_map(entries, encoder, ws, both, omitted)); }
        else { assert(!goose_wire_encode::collect_map(entries, encoder, ws, key, omitted)); }
        assert(callbacks == 1 && ws.error.category == goose_wire_error::Category.APIState);
        assert(!goose_wire_encode::unit(encoder, ws) && !goose_wire_encode::abort(encoder, ws));
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
}
fn main() {
    let yes = true;
    let no = false;
    var json = goose_wire_direct_json::Encoder {};
    var jw = goose_wire_workspace::DecodeWorkspace {};
    collection(json, jw);
    assert(json.output == "[[1,2],[1,2],{\"a\":true,\"b\":false},\"ok\"]");
    var cbor = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    var cw = goose_wire_workspace::DecodeWorkspace {};
    collection(cbor, cw);
    assert(cbor.output == "\x84\x82\x01\x02\x82\x01\x02\xA2\x61a\xF5\x61b\xF4\x62ok");
    var msgpack = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    var mw = goose_wire_workspace::DecodeWorkspace {};
    collection(msgpack, mw);
    assert(msgpack.output == "\x94\x92\x01\x02\x92\x01\x02\x82\xA1a\xC3\xA1b\xC2\xA2ok");
    var postcard = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> {};
    var pw = goose_wire_workspace::DecodeWorkspace {};
    collection(postcard, pw);
    assert(postcard.output == "\x04\x02\x01\x02\x01\x02\x02\x01a\x01\x01b\x00\x02ok");
    var doc = goose_wire_tape::DocumentOwner {};
    var dw = goose_wire_workspace::DecodeWorkspace {};
    collection(doc, dw);
    assert(doc.tokens[0].kind == goose_wire_model::SEQUENCE && doc.tokens[doc.tokens[1].next].kind == goose_wire_model::TUPLE);
    invalid_collection(doc, dw);
    invalid_collection(json, jw);
    invalid_collection(cbor, cw);
    invalid_collection(msgpack, mw);
    invalid_collection(postcard, pw);
    var failed = goose_wire_direct_json::Encoder {};
    var fw = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(failed, fw, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::display_to_text(no, failed, fw, format_text));
    assert(fw.error.category == goose_wire_error::Category.Conversion && failed.output.len == 0);
    assert(goose_wire_workspace::reset(fw));
    assert(goose_wire_encode::begin(failed, fw, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::display_to_text(yes, failed, fw, invalid_text));
    assert(fw.error.category == goose_wire_error::Category.InvalidText && failed.output.len == 0);
    print("single-pass collection and once-only display conversion across recorder and four direct backends passed");
}
