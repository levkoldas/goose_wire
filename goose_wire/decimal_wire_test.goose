import std;
import decimal_wire;
import adapters;
import integer;
import workspace;
import error;
import model;
import tape;
import encode;
import decode;
import cbor;

fn roundtrip(text: const u8[:], mapping: goose_wire_decimal_wire::Mapping) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let value, parsed = goose_wire_adapters::decimal_json(text, ws);
    assert(parsed);
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_decimal_wire::encode(doc, value, mapping, ws));
    assert(goose_wire_encode::finish(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made);
    let restored, ok = goose_wire_decimal_wire::decode(cursor, mapping, ws);
    assert(ok && goose_wire_decode::complete(cursor, ws));
    let equal, compared = goose_wire_adapters::decimal_equal(value, restored, ws, goose_wire_adapters::DecimalNormalization.PreserveScale);
    assert(compared && equal);
}
fn malformed(mapping: goose_wire_decimal_wire::Mapping, tag: u64, count: u64, length: i64) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    if mapping == goose_wire_decimal_wire::Mapping.CBORTag4 {
        assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::TAG, true, 1, tag));
    }
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::TUPLE, true, count, 0));
    if count > 0 { assert(goose_wire_encode::signed(doc, ws, goose_wire_model::I8, 0)); }
    if count > 1 {
        var bytes: u8[..17] = [];
        bytes.resize(length, 0);
        assert(goose_wire_encode::bytes(doc, ws, bytes));
    }
    assert(goose_wire_encode::end_compound(doc, ws));
    if mapping == goose_wire_decimal_wire::Mapping.CBORTag4 { assert(goose_wire_encode::end_compound(doc, ws)); }
    assert(goose_wire_encode::finish(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made);
    let value, ok = goose_wire_decimal_wire::decode(cursor, mapping, ws);
    assert(!ok && ws.error.category != goose_wire_error::Category.None);
}
fn nonminimal_cbor() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    // tag 4, array 2, exponent -2 and coefficient 100, all overlong headers.
    assert(goose_wire_cbor::parse_document([0xD8, 4, 0x98, 2, 0x38, 1, 0x19, 0, 100], doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_workspace::reset(ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made);
    let value, ok = goose_wire_decimal_wire::decode(cursor, goose_wire_decimal_wire::Mapping.CBORTag4, ws);
    assert(ok && value.scale == 2 && value.coefficient.len == 1 && value.coefficient[0] == 100);
}
fn main() {
    nonminimal_cbor();
    for mapping in [goose_wire_decimal_wire::Mapping.CBORTag4, goose_wire_decimal_wire::Mapping.MessagePackCoefficientBytes, goose_wire_decimal_wire::Mapping.PostcardCoefficientScale] {
        for text in ["0.00", "1.00", "-1e1024", "170141183460469231731687303715884105727e-1024", "-170141183460469231731687303715884105728"] {
            roundtrip(text, mapping);
        }
    }
    for text in ["170141183460469231731687303715884105728", "-170141183460469231731687303715884105729", "-0.00"] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let value, parsed = goose_wire_adapters::decimal_json(text, ws);
        assert(parsed);
        let bits, ok = goose_wire_decimal_wire::coefficient(value, ws);
        assert(!ok && ws.error.category == goose_wire_error::Category.Range);
    }
    malformed(goose_wire_decimal_wire::Mapping.CBORTag4, 5, 2, 16);
    malformed(goose_wire_decimal_wire::Mapping.CBORTag4, 4, 1, 16);
    malformed(goose_wire_decimal_wire::Mapping.MessagePackCoefficientBytes, 0, 2, 15);
    malformed(goose_wire_decimal_wire::Mapping.MessagePackCoefficientBytes, 0, 2, 17);
    malformed(goose_wire_decimal_wire::Mapping.PostcardCoefficientScale, 0, 0, 0);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let bounded, ok = goose_wire_decimal_wire::from_coefficient(goose_wire_integer::from_i64(1000), 0, ws, goose_wire_adapters::DecimalLimits { coefficient_digits: 3 });
    assert(!ok && ws.error.category == goose_wire_error::Category.Range);
    var limited = goose_wire_workspace::DecodeWorkspace {};
    limited.limits.work = 0;
    let value, accepted = goose_wire_decimal_wire::from_coefficient(goose_wire_integer::from_i64(1), 0, limited);
    assert(!accepted && limited.error.category == goose_wire_error::Category.LimitExceeded);
}
