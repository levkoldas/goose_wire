import std;
import os;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.decode;
import goose_wire.json_format;
import goose_wire.cbor;
import goose_wire.msgpack;
import goose_wire.postcard;

// Wire bytes and expectations come from the external manifest, never this writer.
fn main() {
    assert(arg_count() == 6);
    var format: u8[>..] = []; arg(1, format);
    var profile: u8[>..] = []; arg(2, profile);
    var declared: u8[>..] = []; arg(3, declared);
    var input_path: u8[>..] = []; arg(4, input_path);
    var output_path: u8[>..] = []; arg(5, output_path);
    var input: u8[>..] = []; assert(read_file(input_path, input));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var ok = false;
    if format == "model-f64" {
        assert(input.len == 8);
        var bits: u64 = 0;
        for byte in input { bits = (bits << 8) | byte as u64; }
        assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
        assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
        assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::F64, next: 1, a: bits }));
        ok = goose_wire_tape::finalize(owner, ws);
    } else if format == "json" {
        if profile == "incremental" {
            var parser = goose_wire_json::Parser {};
            assert(goose_wire_json::begin(parser, owner, ws));
            let first = goose_wire_json::feed(parser, input, false, owner, ws);
            assert(first.status == goose_wire_json::Status.NeedInput && first.consumed == input.len as u64);
            assert(!owner.published);
            let last = goose_wire_json::feed(parser, "", true, owner, ws);
            ok = last.status == goose_wire_json::Status.ValueComplete;
            assert(last.consumed == 0);
        } else { ok = goose_wire_json::parse_document(input, owner, ws); }
    } else if format == "cbor" {
        ok = goose_wire_cbor::parse_document(input, owner, ws, goose_wire_model::Limits {});
    } else if format == "msgpack" {
        ok = goose_wire_msgpack::parse_document(input, owner, ws, goose_wire_msgpack::Options {});
    } else {
        assert(format == "postcard");
        var kind = goose_wire_model::UNIT;
        if declared == "u16" { kind = goose_wire_model::U16; }
        else if declared == "i8" { kind = goose_wire_model::I8; }
        else if declared == "i16" { kind = goose_wire_model::I16; }
        else if declared == "char" { kind = goose_wire_model::CHAR; }
        else if declared == "u128" { kind = goose_wire_model::U128; }
        else { assert(declared == "unit"); }
        graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: kind });
        ok = goose_wire_postcard::decode_exact(input, graph, 0, owner, ws, goose_wire_model::Limits {});
    }
    var a: u64 = 0; var b: u64 = 0;
    if ok {
        a = owner.tokens[0].a; b = owner.tokens[0].b;
        assert(goose_wire_workspace::reset(ws));
        if declared == "f64" || declared == "u64" {
            let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
            assert(made);
            if declared == "f64" {
                let value, converted = goose_wire_decode::float64(cursor, ws);
                ok = converted; a = binary::bits_of_f64(value); b = 0;
            } else {
                let value, converted = goose_wire_decode::unsigned(cursor, ws, 64);
                ok = converted; a = value; b = 0;
            }
        }
    }
    var out: u8[>..<] = [];
    if ok {
        assert(goose_wire_workspace::reset(ws));
        if format == "json" || format == "model-f64" {
            ok = goose_wire_json::write_document(owner, out, ws, goose_wire_json::WriteOptions {
                style: if profile == "jcs" { goose_wire_json::Style.JCS } else { goose_wire_json::Style.Compact },
                decimal_binary64: profile == "jcs" });
            if ok && profile == "jcs" {
                var replay: u8[>..] = [];
                assert(goose_wire_workspace::reset(ws) && goose_wire_json::parse_document(out, owner, ws));
                assert(goose_wire_workspace::reset(ws) && goose_wire_json::write_document(owner, replay, ws,
                    goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true }));
                assert(replay == out);
            }
        } else if format == "cbor" {
            ok = goose_wire_cbor::encode_append(goose_wire_tape::root(owner), out, ws,
                goose_wire_cbor::Options { deterministic: profile == "deterministic" }, goose_wire_model::Limits {});
        } else if format == "msgpack" {
            ok = goose_wire_msgpack::write_document(goose_wire_tape::root(owner), out, ws, goose_wire_msgpack::Options {});
        } else {
            ok = goose_wire_postcard::encode(goose_wire_tape::root(owner), graph, 0, out, ws, goose_wire_model::Limits {});
        }
    }
    if ok { assert(write_file(output_path, out)); }
    else { assert(ws.error.category != goose_wire_error::Category.None); assert(out.len == 0); }
    print(goose_wire_error::name(ws.error.category), "\t", ws.error.offset, "\t", a, "\t", b);
}
