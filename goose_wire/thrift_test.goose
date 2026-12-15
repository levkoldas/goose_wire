namespace t = goose_wire_thrift;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace a = goose_wire_tape;
namespace e = goose_wire_error;
namespace enc = goose_wire_encode;
import std;
import thrift;
import framing;
import api;
import encode;
import workspace;
import model;
import tape;
import error;

fn compact_primitives() {
    var ws = w::DecodeWorkspace {};
    assert(w::begin(ws, m::Format.Thrift, ws.limits, 0));
    var out: u8[>..<] = [];
    var p = t::Writer { out, ws };
    assert(t::write_field(p, 0, 1, t::BOOL, false));
    assert(t::write_field(p, 1, 17, t::I64));
    assert(t::write_integer(p, t::I64, -9223372036854775808));
    assert(t::write_field(p, 17, 2, t::LIST));
    assert(t::write_collection(p, t::LIST, t::Collection { value: t::BOOL, count: 2 }));
    assert(t::write_bool(p, false) && t::write_bool(p, true) && t::write_stop(p));
    assert(out == "\x12\x06\x22\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01\x09\x04\x21\x02\x01\x00");
    read_primitives(out, ws);
}
fn read_primitives(input: const u8[:], ws: w::DecodeWorkspace&) {
    var r = t::Reader { ws };
    let f, ok = t::read_field(input, r, 0);
    assert(ok && f.id == 1 && f.kind == t::BOOL);
    let b, valid = t::read_bool(input, r, f);
    assert(valid && !b && r.at == 1);
    let g, gok = t::read_field(input, r, f.id);
    assert(gok && g.id == 17 && g.kind == t::I64);
    let x, number = t::read_integer(input, r, g.kind);
    assert(number && x == -9223372036854775808);
    let h, hok = t::read_field(input, r, g.id);
    assert(hok && h.id == 2 && h.kind == t::LIST);
    let c, cok = t::read_collection(input, r, h.kind);
    assert(cok && c.count == 2 && c.value == t::BOOL);
    assert(t::skip(input, r, t::Field { t::BOOL }) && t::skip(input, r, t::Field { t::BOOL }));
    let stop, end_ok = t::read_field(input, r, h.id);
    assert(end_ok && stop.kind == t::STOP && r.at == input.len);
}
let IDL: const u8[:] = "namespace * demo\n typedef i64 Id enum Color { Red, Blue = 7 } union Choice { 1: Id n; 2:string s } struct Row { 1:required bool ok, 2:optional i16 delta = -1; 3: binary data; 4: string name, 5:list<Id> nums; 6:set<bool> flags; 7: map<i32,Choice> choices; 8:double score; 9:uuid guid; 10:Color color; 11:byte tag; 17:map<string, i64> empty } exception Problem {1: string reason} service Base { Row get(1:Row row) throws(1:Problem p) } service Api extends Base { oneway void notify(1:bool b) }";
fn idl_cases() {
    var s = t::Schema {};
    var ws = w::DecodeWorkspace {};
    assert(t::compile_idl(IDL, s, ws));
    assert(s.published && s.methods.len == 2 && s.methods[1].oneway);
    assert(w::reset(ws));
    assert(!t::compile_idl("typedef B A typedef A B", s, ws));
    assert(!s.published && ws.accounting.result_bytes == 0);
    assert(w::reset(ws));
    assert(!t::compile_idl("struct Test {1:bool x 1:double y}", s, ws));
    assert(ws.error.category == e::Category.DuplicateField);
}
fn messages(protocol: t::Protocol) {
    var ws = w::DecodeWorkspace {};
    var s = t::Schema {};
    assert(t::compile_idl(IDL, s, ws));
    assert(w::reset(ws));
    var doc = a::DocumentOwner {};
    let options = t::Options { protocol };
    let text = "[1,\"Api:get\",1,-1,{\"1\":{\"rec\":{\"1\":{\"tf\":0},\"2\":{\"i16\":-1},\"3\":{\"str\":\"AP8=\"},\"4\":{\"str\":\"a\\n\\uD83D\\uDE00\"},\"5\":{\"lst\":[\"i64\",2,-9223372036854775808,9223372036854775807]},\"6\":{\"set\":[\"tf\",2,1,0]},\"7\":{\"map\":[\"i32\",\"rec\",1,{\"-1\":{\"2\":{\"str\":\"ok\"}}}]},\"8\":{\"dbl\":-2.5},\"9\":{\"uid\":\"00112233-4455-6677-8899-aabbccddeeff\"},\"10\":{\"i32\":7},\"11\":{\"i8\":-128},\"17\":{\"map\":[\"str\",\"i64\",0,{}]}}}}]";
    var msg = t::Message {};
    assert(t::parse_message(text, s, "Api", msg, doc, ws, t::Options { t::Protocol.JSON }));
    assert(msg.kind == t::CALL && msg.sequence == -1 && doc.tokens[2].c == 12);
    assert(doc.tokens[8].kind == m::BYTES && t::payload(doc, doc.tokens[8]) == "\x00\xff");
    assert(w::reset(ws));
    var out: u8[>..<] = [];
    assert(t::write_message(a::root(doc), s, "Api", "Api:get", t::CALL, -1, out, ws, options, true));
    assert(ws.accounting.result_bytes == out.len as u64 && ws.accounting.output_bytes == out.len as u64);
    assert(w::reset(ws));
    var frames = t::FrameReader {};
    var decoded = a::DocumentOwner {};
    for i in 0..out.len {
        assert(t::read_frame(out[..i], false, frames, s, "Api", msg, decoded, ws, options) == goose_wire_framing::Status.NeedInput);
        assert(!decoded.published);
    }
    assert(t::read_frame(out, true, frames, s, "Api", msg, decoded, ws, options) == goose_wire_framing::Status.Record);
    let name, valid = t::method_name(decoded, msg, ws);
    assert(valid && name == "Api:get" && msg.sequence == -1 && decoded.bytes == doc.bytes);
    assert(ws.accounting.input_bytes == out.len as u64 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    var replay: u8[>..<] = [];
    assert(t::write_message(a::root(decoded), s, "Api", name, msg.kind, msg.sequence, replay, ws, options));
    assert(replay == out[4..]);
    assert(ws.accounting.result_bytes == replay.len as u64);
    assert(w::reset(ws));
    assert(t::parse_message(replay, msg, decoded, ws, options));
    assert(decoded.tokens[1].kind == m::I16 && decoded.tokens[1].a == 1);
    assert(w::reset(ws));
    var raw: u8[>..<] = [];
    assert(t::write_message(a::root(decoded), "Api:get", msg.kind, msg.sequence, raw, ws, options));
    assert(raw == replay);
}
fn output_limits(protocol: t::Protocol) {
    var doc = a::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    var s = t::Schema {};
    assert(t::compile_idl(IDL, s, ws));
    assert(w::reset(ws));
    let input = "{\"1\":{\"tf\":1},\"3\":{\"str\":\"YWI\"},\"4\":{\"str\":\"abc\\n\"}}";
    assert(t::parse_document(input, s, "Row", doc, ws, t::Options { t::Protocol.JSON }));
    assert(w::reset(ws));
    let binding = t::Binding { s, "Row", t::Options { protocol } };
    var out: u8[>..<] = [97];
    assert(w::reserve_result(ws, 17, 0));
    assert(t::write_value(a::root(doc), out, ws, binding));
    let count = out.len as u64 - 1;
    assert(ws.accounting.result_bytes == 17 + count && ws.accounting.output_bytes == count);
    assert(ws.state == m::State.Complete && ws.format == m::Format.Thrift && ws.accounting.scratch_bytes == 0);
    out.resize(1, 0);
    assert(w::reset(ws));
    ws.limits.result_bytes = 17 + count - 1;
    assert(w::reserve_result(ws, 17, 0));
    assert(!t::write_value(a::root(doc), out, ws, binding));
    assert(ws.error.category == e::Category.LimitExceeded && out == "a" && ws.accounting.result_bytes == 17 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    ws.limits.result_bytes = count;
    ws.limits.output_bytes = count - 1;
    assert(!t::write_value(a::root(doc), out, ws, binding));
    assert(ws.error.category == e::Category.LimitExceeded && out == "a" && ws.accounting.result_bytes == 0);
}
fn record_model<E>(value: bool&, doc: E&, ws: w::DecodeWorkspace&, limits: m::Limits) -> bool {
    if !enc::begin(doc, ws, limits) { return false; }
    if !enc::begin_compound(doc, ws, m::STRUCT, true, 3, 0) ||
       !enc::text(doc, ws, "ok") || !enc::boolean(doc, ws, value) ||
       !enc::text(doc, ws, "delta") || !enc::none(doc, ws) ||
       !enc::text(doc, ws, "color") || !enc::text(doc, ws, "Blue") ||
       !enc::end_compound(doc, ws) || !enc::finish(doc, ws) {
        enc::abort(doc, ws); return false;
    }
    return true;
}
fn model_binding() {
    var s = t::Schema {};
    var ws = w::DecodeWorkspace {};
    assert(t::compile_idl(IDL, s, ws) && w::reset(ws));
    var value = false;
    let binding = t::Binding { s, "Row", t::Options { t::Protocol.Compact } };
    let result = goose_wire_api::to_document_bytes(value, m::Format.Thrift, ws, m::Limits { result_bytes: 4 }, binding, record_model, t::write_value);
    match result {
        Value bytes => assert(bytes.value == "\x12\x95\x0e\x00"),
        Error failure => abort(failure.error.detail),
    }
    assert(ws.accounting.result_bytes == 4 && ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    let denied = goose_wire_api::to_document_bytes(value, m::Format.Thrift, ws, m::Limits { result_bytes: 3 }, binding, record_model, t::write_value);
    match denied {
        Value => abort("over-budget Thrift output"),
        Error failure => assert(failure.error.category == e::Category.LimitExceeded),
    }
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn wrapped_presence() {
    var ws = w::DecodeWorkspace {}; var s = t::Schema {}; var doc = a::DocumentOwner {};
    assert(t::compile_idl("struct M {1: optional i32 x = 7; 2: required bool b} typedef set<M> Rows", s, ws));
    assert(w::reset(ws) && enc::begin(doc, ws, m::Limits {}));
    assert(enc::begin_compound(doc, ws, m::SEQUENCE, true, 2, 0));
    for i in 2 {
        assert(enc::begin_compound(doc, ws, m::STRUCT, true, if i == 0 { 2 } else { 1 }, 0));
        if i == 0 {
            assert(enc::text(doc, ws, "x") && enc::begin_compound(doc, ws, m::NEWTYPE, true, 1, 0));
            assert(enc::none(doc, ws) && enc::end_compound(doc, ws));
        }
        assert(enc::text(doc, ws, "b") && enc::boolean(doc, ws, false) && enc::end_compound(doc, ws));
    }
    assert(enc::end_compound(doc, ws) && enc::finish(doc, ws));
    let compact = t::Options { t::Protocol.Compact };
    var out: u8[>..<] = [];
    assert(w::reset(ws) && t::write_value(a::ValueRef { doc, doc.epoch, 1 }, s, "M", out, ws, compact));
    assert(out == "\x22\x00");
    // Elision makes both rows the same set member.
    assert(w::reset(ws) && !t::write_value(a::root(doc), s, "Rows", out, ws, compact));
    assert(ws.error.category == e::Category.DuplicateField && out == "\x22\x00" && ws.accounting.result_bytes == 0);
}
fn malformed(bytes: const u8[:], protocol: t::Protocol, category: e::Category) {
    var doc = a::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(!t::parse_document(bytes, doc, ws, t::Options { protocol }));
    assert(ws.error.category == category && !doc.published);
    assert(ws.accounting.retained_tokens == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn adversarial() {
    malformed("\x15\xff\xff\xff\xff\x10\x00", t::Protocol.Compact, e::Category.Range);
    malformed("\x14\x80\x80\x04\x00", t::Protocol.Compact, e::Category.Range);
    malformed("\x16\x80\x80\x80\x80\x80\x80\x80\x80\x80\x02", t::Protocol.Compact, e::Category.Range);
    malformed("\x19\xf5\xfe\xff\xff\xff\x07", t::Protocol.Compact, e::Category.LimitExceeded);
    malformed("\x19\x30\x00", t::Protocol.Compact, e::Category.Syntax);
    malformed("\x1e", t::Protocol.Compact, e::Category.Syntax);
    malformed("\x12\x02\x02\x00", t::Protocol.Compact, e::Category.DuplicateField);
    malformed("\x1a\x25\x02\x02\x00", t::Protocol.Compact, e::Category.DuplicateField);
    malformed("\x1b\x02\x55\x04\x01\x04\x02\x00", t::Protocol.Compact, e::Category.DuplicateField);
    malformed("\x0b\x00\x01\xff\xff\xff\xff", t::Protocol.Binary, e::Category.InvalidLength);
    malformed("\x0b\x00\x01\x00\x00\x00\x04\x01", t::Protocol.Binary, e::Category.UnexpectedEnd);
    malformed("\x00\x00", t::Protocol.Binary, e::Category.Syntax);
    malformed("{\"1\":{\"tf\":2}}", t::Protocol.JSON, e::Category.Syntax);
    malformed("{\"1\":{\"i8\":128}}", t::Protocol.JSON, e::Category.Range);
    malformed("{\"1\":{\"lst\":[\"i64\",1,5,6]}}", t::Protocol.JSON, e::Category.Syntax);
    malformed("{\"1\":{\"set\":[\"map\",2,[\"str\",\"i32\",2,{\"x\":1,\"y\":2}],[\"str\",\"i32\",2,{\"y\":2,\"x\":1}]]}}",
        t::Protocol.JSON, e::Category.DuplicateField);
    malformed("{\"1\":{\"str\":\"\\uDC00\"}}", t::Protocol.JSON, e::Category.Syntax);
    var doc = a::DocumentOwner {}; var ws = w::DecodeWorkspace {}; var s = t::Schema {};
    assert(t::compile_idl("struct Empty {}", s, ws));
    let json = t::Options { t::Protocol.JSON };
    assert(w::reset(ws) && !t::parse_document("{\"1\":{\"uid\":\"invalid\"}}", s, "Empty", doc, ws, json));
    assert(ws.error.category == e::Category.Syntax && !doc.published && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); ws.limits.string_bytes = 16;
    assert(t::parse_document("{\"1\":{\"uid\":\"00112233-4455-6677-8899-aabbccddeeff\"}}", s, "Empty", doc, ws, json));
    assert(doc.tokens[0].c == 0 && ws.accounting.scratch_bytes == 0);
    let nan = "\x04\x00\x01\x7f\xf8\x00\x00\x00\x00\x00\x01\x00";
    assert(w::reset(ws) && t::parse_document(nan, doc, ws));
    var out: u8[>..<] = [97];
    assert(w::reset(ws) && !t::write_value(a::root(doc), out, ws, json));
    assert(out == "a" && ws.error.category == e::Category.UnsupportedCapability && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    out.resize(0, 0);
    assert(w::reset(ws) && t::write_value(a::root(doc), out, ws) && out == nan);
}
fn evolution() {
    var s = t::Schema {};
    var ws = w::DecodeWorkspace {};
    var doc = a::DocumentOwner {};
    assert(t::begin_schema(s, ws));
    assert(t::add_module(s, "shared", "typedef i32 Code", ws));
    assert(t::add_module(s, "", "include \"shared.thrift\" struct V {1:required bool ok 2:optional shared.Code code = 0 3:V child}", ws));
    assert(t::finish_schema(s, ws) && w::reset(ws));
    let newer = "\x11\x39\x1c\x12\x18\x03abc\x00\x05\x04\x00\x00";
    let compact = t::Options { t::Protocol.Compact };
    assert(t::parse_document(newer, s, "V", doc, ws, compact));
    assert(doc.tokens[0].c == 2 && doc.tokens[4].kind == m::I32 && doc.tokens[4].a == 0);
    assert(w::reset(ws));
    var out: u8[>..<] = [];
    assert(t::write_value(a::root(doc), s, "V", out, ws, compact));
    assert(out == "\x11\x15\x00\x00");
    assert(w::reset(ws));
    assert(!t::parse_document(newer, s, "V", doc, ws, t::Options { t::Protocol.Compact, t::Unknown.Reject }));
    assert(ws.error.category == e::Category.UnknownField && !doc.published);
    assert(w::reset(ws));
    let preserve = t::Options { t::Protocol.Compact, t::Unknown.Preserve };
    assert(t::parse_document(newer, s, "V", doc, ws, preserve) && doc.tokens[0].c == 3);
    assert(w::reset(ws));
    out.resize(0, 0);
    assert(t::write_value(a::root(doc), s, "V", out, ws, preserve) && out == newer);
    assert(w::reset(ws));
    assert(!t::parse_document("\x00", s, "V", doc, ws, compact));
    assert(ws.error.category == e::Category.MissingField);
    assert(w::reset(ws));
    assert(!t::parse_document("\x15\x00\x00", s, "V", doc, ws, compact));
    assert(ws.error.category == e::Category.TypeMismatch);
    assert(w::reset(ws));
    ws.limits.depth = 2;
    assert(!t::parse_document(newer, s, "V", doc, ws, compact));
    assert(ws.error.category == e::Category.LimitExceeded && !doc.published);
    assert(w::reset(ws));
    assert(t::parse_document("\x11\x2c\x12\x00\x00", s, "V", doc, ws, compact));
    assert(doc.max_depth == 2);
    assert(w::reset(ws));
    assert(w::configure_test_cancellation_probe(ws, 3));
    assert(!t::parse_document(newer, s, "V", doc, ws, compact));
    assert(ws.state == m::State.Cancelled && !doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
}
fn exceptions() {
    var s = t::Schema {};
    var ws = w::DecodeWorkspace {};
    var doc = a::DocumentOwner {};
    var msg = t::Message {};
    assert(t::compile_idl(IDL, s, ws) && w::reset(ws));
    let json = t::Options { t::Protocol.JSON };
    assert(t::parse_message("[1,\"get\",2,4,{\"1\":{\"rec\":{\"1\":{\"str\":\"bad\"}}}}]", s, "Api", msg, doc, ws, json));
    assert(t::payload(doc, doc.tokens[1]) == "p" && t::payload(doc, doc.tokens[3]) == "reason");
    assert(w::reset(ws));
    assert(!t::parse_message("[1,\"get\",2,4,{}]", s, "Api", msg, doc, ws, json));
    assert(ws.error.category == e::Category.MissingField && !doc.published);
    assert(w::reset(ws));
    assert(t::parse_message("[1,\"unknown\",3,4,{\"1\":{\"str\":\"missing\"},\"2\":{\"i32\":1}}]", s, "Api", msg, doc, ws, json));
    assert(t::payload(doc, doc.tokens[1]) == "message" && t::payload(doc, doc.tokens[3]) == "type");
    assert(w::reset(ws));
    assert(!t::parse_document("{\"1\":{\"i64\":3},\"2\":{\"str\":\"x\"}}", s, "Choice", doc, ws, json));
    assert(ws.error.category == e::Category.InvalidLength);
    assert(w::reset(ws) && !t::parse_document("{\"9\":{\"tf\":1},\"1\":{\"i64\":3}}", s, "Choice", doc, ws, json));
    assert(ws.error.category == e::Category.InvalidLength && !doc.published && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && !t::parse_message("[1,\"get\",2,4,{\"1\":{\"rec\":{}},\"2\":{\"rec\":{}}}]", s, "Api", msg, doc, ws, json));
    assert(ws.error.category == e::Category.InvalidLength && !doc.published && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && t::compile_idl("service Sink { void accept() }", s, ws));
    assert(w::reset(ws) && t::parse_message("[1,\"accept\",2,4,{}]", s, "Sink", msg, doc, ws, json));
    assert(w::reset(ws) && !t::parse_message("[1,\"accept\",2,4,{\"2\":{\"rec\":{}}}]", s, "Sink", msg, doc, ws, json));
    assert(ws.error.category == e::Category.MissingField && !doc.published && ws.accounting.result_bytes == 0);
    assert(w::reset(ws));
    let old = "\x00\x00\x00\x01f\x01\x00\x00\x00\x01\x00";
    assert(!t::parse_message(old, msg, doc, ws) && ws.error.category == e::Category.Syntax);
    assert(w::reset(ws));
    let loose = t::Options { strict_read: false, strict_write: false };
    assert(t::parse_message(old, msg, doc, ws, loose) && msg.sequence == 1);
    assert(w::reset(ws));
    var out: u8[>..<] = [];
    assert(t::write_message(a::root(doc), "f", msg.kind, msg.sequence, out, ws, loose) && out == old);
}
fn defaults() {
    var s = t::Schema {};
    var ws = w::DecodeWorkspace {};
    var doc = a::DocumentOwner {};
    assert(t::compile_idl("enum Color {Red,Blue=0x07} const i64 LIMIT = -0x3 struct Config { 1:optional Color color = Color.Blue; 2: map<string,list<i64>> values = {'k':[LIMIT,4]} } const Config C = {'color':Color.Red} const list<double> F = [-.5, +002e0, 0x07]", s, ws));
    assert(w::reset(ws) && t::default_document(s, "Config", "color", doc, ws));
    assert(doc.tokens[0].kind == m::I32 && doc.tokens[0].a == 7);
    assert(w::reset(ws) && t::default_document(s, "Config", "values", doc, ws));
    assert(doc.tokens[0].kind == m::MAP && doc.tokens[2].c == 2 && doc.tokens[3].a as! i64 == -3 && doc.tokens[4].a == 4);
    assert(w::reset(ws) && t::constant_document(s, "C", doc, ws));
    assert(doc.tokens[0].c == 1 && doc.tokens[2].a == 0);
    var out: u8[>..<] = [];
    assert(w::reset(ws) && t::write_value(a::root(doc), s, "Config", out, ws, t::Options { t::Protocol.Compact }));
    assert(out == "\x15\x00\x00");
    assert(w::reset(ws) && t::parse_document("\x00", s, "Config", doc, ws));
    assert(doc.tokens[0].c == 0);
    assert(w::reset(ws) && t::constant_document(s, "F", doc, ws));
    assert(doc.tokens[1].a == 0xBFE0000000000000 && doc.tokens[2].a == 0x4000000000000000 && doc.tokens[3].a == 0x401C000000000000);
    assert(w::reset(ws) && !t::compile_idl("struct S {1:double n=1e+}", s, ws));
    assert(ws.error.category == e::Category.Syntax && !s.published);
    assert(w::reset(ws) && !t::compile_idl("include \"missing.thrift\"", s, ws));
    assert(ws.error.category == e::Category.UnknownField && !s.published);
    assert(w::reset(ws) && t::compile_idl("struct Bounds {1:i64 low=-0x8000000000000000}", s, ws));
    assert(w::reset(ws) && t::default_document(s, "Bounds", "low", doc, ws));
    assert(doc.tokens[0].kind == m::I64 && doc.tokens[0].a as! i64 == -9223372036854775807 - 1);
    let bad: const u8[:][7] = ["const i16 TOO_BIG = 32768", "struct S { 1:list<byte> a = [1,-129] }",
        "const i64 HI=0x8000000000000000", "const i64 LO=-0x8000000000000001",
        "enum Color { Red } struct S {1:Color c = Color.Blue}", "const map<string,i32> D = {'k':1,'k':2}",
        "struct S {1:required bool yes} const S VALUE = {}"];
    for source in bad {
        assert(w::reset(ws) && !t::compile_idl(source, s, ws));
        assert(!s.published && ws.error.category != e::Category.None && ws.accounting.retained_tokens == 0);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
}
fn enum_initializers() {
    var s = t::Schema {}; var ws = w::DecodeWorkspace {}; var doc = a::DocumentOwner {};
    assert(t::begin_schema(s, ws));
    assert(t::add_module(s, "palette", "enum Color {Red=7, Blue=9} const Color PICK=Color.Red", ws));
    assert(t::add_module(s, "", "include 'palette.thrift' struct Row { 1:optional list<i16> codes=[palette.Color.Blue, palette.PICK]; 2: optional palette.Color color=palette.PICK; 3: double sample=palette.Color.Red }", ws));
    assert(t::finish_schema(s, ws));
    assert(w::reset(ws) && t::default_document(s, "Row", "codes", doc, ws));
    assert(doc.tokens[0].c == 2 && doc.tokens[1].kind == m::I16 && doc.tokens[1].a == 9 && doc.tokens[2].a == 7);
    assert(w::reset(ws) && t::default_document(s, "Row", "sample", doc, ws));
    assert(doc.tokens[0].kind == m::F64 && doc.tokens[0].a == 0x401C000000000000);
    assert(w::reset(ws) && t::default_document(s, "Row", "color", doc, ws) && doc.tokens[0].a == 7);
    // IDL defaults are checked against the declaration. A newer sender's
    // enum number is still preserved, not replaced by the accessor default.
    let compact = t::Options { t::Protocol.Compact };
    assert(w::reset(ws) && t::parse_document("\x25\x10\x00", s, "Row", doc, ws, compact));
    assert(doc.tokens[0].c == 1 && doc.tokens[2].a == 8);
    var out: u8[>..<] = [];
    assert(w::reset(ws) && t::write_value(a::root(doc), s, "Row", out, ws, compact) && out == "\x25\x10\x00");
    assert(w::reset(ws) && !t::compile_idl("enum E { A=7 } typedef E Code struct S { 1:list<Code> codes=[7,8] }", s, ws));
    assert(ws.error.category == e::Category.UnknownVariant && !s.published && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && !t::compile_idl("enum E { A=128 } const byte TOO_BIG=E.A", s, ws));
    assert(ws.error.category == e::Category.Range && !s.published && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && t::begin_schema(s, ws));
    assert(t::add_module(s, "palette", "enum Color { Red=7 }", ws));
    assert(t::add_module(s, "", "include 'palette.thrift' enum Color { Red=1 } struct Row { 1: palette.Color color=Color.Red }", ws));
    assert(!t::finish_schema(s, ws) && ws.error.category == e::Category.UnknownField && !s.published);
}
fn main() {
    compact_primitives();
    idl_cases();
    messages(t::Protocol.Binary);
    messages(t::Protocol.Compact);
    messages(t::Protocol.JSON);
    output_limits(t::Protocol.Binary);
    output_limits(t::Protocol.Compact);
    output_limits(t::Protocol.JSON);
    model_binding();
    wrapped_presence();
    adversarial();
    evolution();
    exceptions();
    defaults();
    enum_initializers();
}
