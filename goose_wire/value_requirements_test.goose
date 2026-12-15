import std;
import binary;
import model;
import error;
import workspace;
import tape;
import encode;
import decode;
import descriptor;
import api;
import raw;
import leased;
import value;
import float_adapter;
import cbor;
import msgpack;
import json_format;

fn leased_sources() {
    for format in [goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR, goose_wire_model::Format.MessagePack, goose_wire_model::Format.Postcard] {
        let bytes = if format == goose_wire_model::Format.JSON { "xtruey" }
            else if format == goose_wire_model::Format.CBOR { "x\xF5y" }
            else if format == goose_wire_model::Format.MessagePack { "x\xC3y" } else { "x\x01y" };
        var lease = goose_wire_raw::InputLease { bytes: bytes, identity: goose_wire_model::issue_identity(), epoch: 7 };
        var document = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        var graph = goose_wire_descriptor::DescriptorGraph {};
        graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::BOOL });
        let consumed, parsed = goose_wire_leased::parse(lease, 1, bytes.len as u64 - 2, format, true, document, ws, graph, 0);
        assert(parsed && consumed == bytes.len as u64 - 2 && document.published);
        assert(document.source_identity == lease.identity && document.source_epoch == 7 && document.source_base == 1);
        assert(document.source_identity != document.identity && document.format == format);
        assert(document.epoch != 0 && (document.validation_flags & goose_wire_tape::VALID_UTF8) != 0);
        assert(document.domain == (if format == goose_wire_model::Format.Postcard { goose_wire_model::Domain.Model } else { goose_wire_model::Domain.Wire }));
        if format != goose_wire_model::Format.Postcard {
            assert((document.validation_flags & goose_wire_tape::VALID_SYNTAX) != 0);
            assert((document.validation_flags & goose_wire_tape::VALID_DUPLICATE_KEYS) != 0);
        }
        let source, located = goose_wire_tape::span(goose_wire_tape::root(document), ws);
        assert(located && source.start == 0 && source.end == consumed && document.source_length == consumed);
        assert(goose_wire_raw::invalidate(lease));
        var copied = goose_wire_tape::DocumentOwner {}; var copy_ws = goose_wire_workspace::DecodeWorkspace {};
        match goose_wire_value::materialize(goose_wire_tape::root(document), copy_ws) {
            Error failed => abort(failed.error.detail),
            Value result => {
                var frozen = result.value;
                assert(goose_wire_workspace::reset(copy_ws));
                assert(goose_wire_value::load(frozen, copied, copy_ws, goose_wire_model::Limits {}));
                assert(copied.source_identity == 0 && copied.source_epoch == 0 && copied.source_base == 0);
                assert(copied.format == format && copied.domain == document.domain);
            },
        }
        assert(goose_wire_tape::valid(goose_wire_tape::root(document)));
        assert(goose_wire_workspace::reset(ws));
        assert(!goose_wire_tape::bind_source(document, lease.identity, lease.epoch, 0, ws));
        assert(ws.error.category == goose_wire_error::Category.APIState && document.source_epoch == 7);
        assert(goose_wire_workspace::reset(ws) && goose_wire_tape::reset(document, ws));
        assert(document.source_identity == 0 && document.source_epoch == 0 && document.source_base == 0);
        let ignored, accepted = goose_wire_leased::parse(lease, 1, bytes.len as u64 - 2, format, true, document, ws, graph, 0);
        assert(!accepted && ignored == 0 && !document.published && ws.error.category == goose_wire_error::Category.APIState);
        assert(goose_wire_workspace::reset(ws));
        let ordinary, ordinary_ok = goose_wire_api::parse(bytes[1..bytes.len - 1], format, true, document, ws, graph, 0, goose_wire_api::Options {});
        assert(ordinary_ok && ordinary == bytes.len as u64 - 2 && document.source_identity == 0);
    }
}
fn replay_limits() {
    let limits = goose_wire_model::Limits { string_bytes: 1, numeric_bytes: 3, elements: 0 };
    for decimal in [true, false] {
        var document = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits = limits;
        if decimal { assert(goose_wire_json::parse_document("123", document, ws)); }
        else { assert(goose_wire_cbor::parse_document("\xC1\x01", document, ws, limits)); }
        match goose_wire_value::materialize(goose_wire_tape::root(document), ws) {
            Error failed => abort(failed.error.detail),
            Value result => {
                var frozen = result.value;
                assert(goose_wire_workspace::reset(ws));
                assert(goose_wire_value::load(frozen, document, ws, limits));
                assert(document.published);
                if decimal {
                    assert(document.tokens[0].kind == goose_wire_model::DECIMAL && document.bytes == "123");
                    assert(goose_wire_workspace::reset(ws));
                    assert(!goose_wire_value::load(frozen, document, ws, goose_wire_model::Limits { numeric_bytes: 2 }));
                    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && !document.published);
                    assert(document.bytes.len == 0 && ws.accounting.result_bytes == 0);
                } else {
                    assert(document.tokens[0].kind == goose_wire_model::TAG && document.tokens[0].a == 1);
                    assert(document.tokens[1].a == 1);
                }
            },
        }
    }
}
fn raw_tokens_are_not_wire() {
    let tokens: goose_wire_model::Token[1] = [goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 1, a: 1 }];
    var document = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    var graph = goose_wire_descriptor::DescriptorGraph {};
    let consumed, accepted = goose_wire_api::parse(bytes_of(tokens), goose_wire_model::Format.Model, true, document, ws, graph, 0, goose_wire_api::Options {});
    assert(!accepted && consumed == 0 && !document.published && document.tokens.len == 0);
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    assert(ws.accounting.input_bytes == 0 && ws.accounting.result_bytes == 0);
}
fn rounded_and_lossless() {
    let inputs: u64[5] = [0x3FF0000010000000, 0x3FF0000030000000, 0x3FF8000000000000, 0x8000000000000000, 1];
    let expected: u32[5] = [0x3F800000, 0x3F800002, 0x3FC00000, 0x80000000, 0];
    for bits, index in inputs {
        var document = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_encode::begin(document, ws, goose_wire_model::Limits {}));
        assert(goose_wire_encode::scalar(document, ws, goose_wire_model::F64, bits, 0) && goose_wire_encode::finish(document, ws));
        assert(goose_wire_workspace::reset(ws));
        let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
        let rounded, converted = goose_wire_decode::float32(cursor, ws);
        assert(made && converted && binary::bits_of_f32(rounded) == expected[index] && goose_wire_decode::complete(cursor, ws));
        assert(goose_wire_workspace::reset(ws));
        let narrow, lossless = goose_wire_float_adapter::narrow_lossless(binary::f64_of_bits(bits), ws);
        let exact = index == 2 || index == 3;
        assert(lossless == exact);
        if exact {
            assert(binary::bits_of_f32(narrow) == expected[index]);
            let wide, widened = goose_wire_float_adapter::widen_lossless(narrow, ws);
            assert(widened && binary::bits_of_f64(wide) == bits && ws.error.category == goose_wire_error::Category.None);
        } else { assert(ws.error.category == goose_wire_error::Category.Range); }
    }
    // A payload bit outside binary32's NaN fraction cannot survive narrowing.
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let nan, accepted = goose_wire_float_adapter::narrow_lossless(binary::f64_of_bits(0x7FF8000000000001), ws);
    assert(!accepted && ws.error.category == goose_wire_error::Category.Range);
}
fn tagged_words_and_auxiliary_names() {
    for kind in 1..37 {
        var owner = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_encode::begin(owner, ws, goose_wire_model::Limits {}));
        var token = goose_wire_model::Token { kind: kind as u8, next: 1 };
        let payload = if kind == goose_wire_model::TEXT { "\xF4\x8F\xBF\xBF" }
            else if kind == goose_wire_model::BYTES || kind == goose_wire_model::EXTENSION { "\x00\xFF" }
            else if kind == goose_wire_model::DECIMAL { "-1.25e+3" } else { "" };
        assert(goose_wire_tape::append_bytes(owner, ws, payload, 0, kind == goose_wire_model::TEXT));
        if kind == goose_wire_model::BOOL { token.a = 1; }
        else if kind >= goose_wire_model::I8 && kind <= goose_wire_model::I128 { token.a = 0xFFFFFFFFFFFFFFFF; token.b = 0xFFFFFFFFFFFFFFFF; }
        else if kind >= goose_wire_model::U8 && kind <= goose_wire_model::U128 {
            token.a = if kind == goose_wire_model::U8 { 255 } else if kind == goose_wire_model::U16 { 65535 } else if kind == goose_wire_model::U32 { 0xFFFFFFFF } else { 0xFFFFFFFFFFFFFFFF };
            if kind == goose_wire_model::U128 { token.b = 0xFFFFFFFFFFFFFFFF; }
        } else if kind == goose_wire_model::F16 { token.a = 0xFE01; }
        else if kind == goose_wire_model::F32 { token.a = 0xFFC12345; }
        else if kind == goose_wire_model::F64 { token.a = 0xFFF8000000002345; }
        else if kind == goose_wire_model::CHAR { token.a = 0x10FFFF; }
        else if goose_wire_tape::text_kind(kind as u8) { token.b = payload.len as u64; }
        else if kind == goose_wire_model::SIMPLE { token.a = 255; }
        if kind == goose_wire_model::EXTENSION { token.flags = 0x80; }
        if kind == goose_wire_model::TAG { token.a = 0xFFFFFFFFFFFFFFFF; }
        let unary = kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::TAG || kind == goose_wire_model::VARIANT_NEWTYPE;
        if goose_wire_model::compound(kind as u8) { token.flags = 1; token.c = if unary { 1 } else { 0 }; token.next = if unary { 2 } else { 1 }; }
        assert(goose_wire_tape::append(owner, ws, token));
        if unary { assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 2, a: 1 })); }
        let names = owner.bytes.len as u64;
        assert(goose_wire_tape::append_bytes(owner, ws, "TypeVariant", 0));
        assert(goose_wire_tape::annotate(owner, ws, goose_wire_tape::Annotation { token: 0, type_offset: names, type_length: 4, variant_offset: names + 4, variant_length: 7, field_id: 0xFFFFFFFF }));
        assert(goose_wire_encode::finish(owner, ws));
        let value = goose_wire_tape::root(owner);
        let observed, readable = goose_wire_tape::read(value, ws);
        assert(readable && observed.kind == token.kind && observed.flags == token.flags && observed.reserved == 0);
        assert(observed.a == token.a && observed.b == token.b && observed.c == token.c && observed.next == token.next);
        let annotation, named = goose_wire_tape::annotation(value, ws);
        assert(named && annotation.field_id == 0xFFFFFFFF && annotation.type_offset == names && annotation.variant_offset == names + 4);
        assert(owner.bytes[(annotation.type_offset as i64)..((annotation.type_offset + annotation.type_length) as i64)] == "Type");
        assert(owner.bytes[(annotation.variant_offset as i64)..((annotation.variant_offset + annotation.variant_length) as i64)] == "Variant");
        if goose_wire_tape::text_kind(kind as u8) {
            let bytes, viewed = goose_wire_tape::bytes(value, ws); assert(viewed && bytes == payload);
        }
        if goose_wire_model::compound(kind as u8) {
            var children, opened = goose_wire_tape::iterate(value, ws); assert(opened);
            if unary { let child, found = goose_wire_tape::next(children, ws); assert(found && child.index == 1); }
            let end, found = goose_wire_tape::next(children, ws); assert(!found && children.remaining == 0);
        }
    }
}
fn observed_extension_provenance() {
    for code in [0x80, 0xFF, 0, 0x7F] {
        // -1 is the standardized timestamp extension, whose width is 4/8/12,
        // not an arbitrary one-byte extension payload.
        let expected = if code == 0xFF { "\x00\x00\x00\xFF" } else { "\xFF" };
        var wire: u8[>..] = [];
        wire.push(if code == 0xFF { 0xD6 } else { 0xD4 });
        wire.push(code as u8); wire.append(expected);
        var document = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_msgpack::parse_document(wire, document, ws, goose_wire_msgpack::Options {}));
        let token, readable = goose_wire_tape::read(goose_wire_tape::root(document), ws);
        let span, located = goose_wire_tape::span(goose_wire_tape::root(document), ws);
        assert(readable && token.kind == goose_wire_model::EXTENSION && token.flags == code as u8);
        assert(document.domain == goose_wire_model::Domain.Wire && document.annotations.len == 0);
        assert(located && span.start == 0 && span.end == wire.len as u64);
        let payload, viewed = goose_wire_tape::bytes(goose_wire_tape::root(document), ws); assert(viewed && payload == expected);
    }
    var invalid = goose_wire_tape::DocumentOwner {}; var invalid_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_msgpack::parse_document("\xD4\xFF\xFF", invalid, invalid_ws, goose_wire_msgpack::Options {}));
    assert(!invalid.published && invalid_ws.error.category == goose_wire_error::Category.InvalidLength);
    var document = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document("\xDB\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xF8\xFF", document, ws, goose_wire_model::Limits {}));
    assert(document.tokens[0].kind == goose_wire_model::TAG && document.tokens[0].a == 0xFFFFFFFFFFFFFFFF);
    assert(document.tokens[1].kind == goose_wire_model::SIMPLE && document.tokens[1].a == 255);
    let span, located = goose_wire_tape::span(goose_wire_tape::root(document), ws);
    assert(located && span.start == 0 && span.end == 11 && document.annotations.len == 0);
}
fn checked_tape_extents() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_tape::admit_token_count(0xFFFFFFFE, 1, ws, 9));
    assert(goose_wire_tape::admit_token_count(0xFFFFFFFF, 0, ws, 9));
    for current in [0xFFFFFFFF as u64, 0xFFFFFFFFFFFFFFFF as u64] {
        assert(!goose_wire_tape::admit_token_count(current, 1, ws, 9));
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 9);
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
        assert(goose_wire_workspace::reset(ws));
    }
    assert(goose_wire_tape::admit_byte_count(0x7FFFFFFFFFFFFFFE, 1, ws, 11));
    assert(goose_wire_tape::admit_byte_count(0x7FFFFFFFFFFFFFFF, 0, ws, 11));
    for current in [0x7FFFFFFFFFFFFFFF as u64, 0xFFFFFFFFFFFFFFFF as u64] {
        assert(!goose_wire_tape::admit_byte_count(current, 1, ws, 11));
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 11);
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
        assert(goose_wire_workspace::reset(ws));
    }
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(owner, ws, goose_wire_model::Limits {}));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 1, a: 0xFFFFFFFFFFFFFFFF, b: 1 }));
    assert(!goose_wire_encode::finish(owner, ws) && !owner.published);
    assert(ws.error.category == goose_wire_error::Category.InvalidLength);
}
fn optional_text_index() {
    var owner = goose_wire_tape::DocumentOwner {}; var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"z\":1,\"\":2,\"\\u0061\":3,\"aa\":4}", owner, parse_ws));
    var index = goose_wire_value::TextIndex { goose_wire_tape::root(owner) };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(index.keys.len == 0 && ws.accounting.result_bytes == 0);
    assert(goose_wire_value::build_index(index, ws) && index.keys.len == 4);
    assert(ws.accounting.result_bytes == 16 && ws.accounting.result_components.duplicate_indexes == 16);
    for name, position in ["z", "", "a", "aa"] {
        let found, exists = goose_wire_value::lookup(index, name, ws);
        let number, readable = goose_wire_tape::bytes(found, ws);
        assert(exists && readable && number.len == 1 && number[0] == '1' + position);
        assert(owner.tokens[position * 2 + 1].next == position * 2 + 2);
    }
    let missing, found = goose_wire_value::lookup(index, "not-present", ws);
    assert(!found && ws.error.category == goose_wire_error::Category.None);
    var limited = goose_wire_workspace::DecodeWorkspace {}; limited.limits.result_bytes = 15;
    var rejected = goose_wire_value::TextIndex { goose_wire_tape::root(owner) };
    assert(!goose_wire_value::build_index(rejected, limited));
    assert(!rejected.built && rejected.keys.len == 0 && limited.accounting.result_bytes == 0);
    assert(limited.error.category == goose_wire_error::Category.LimitExceeded && goose_wire_tape::valid(goose_wire_tape::root(owner)));
    var exhausted = goose_wire_workspace::DecodeWorkspace {}; exhausted.limits.key_work = 5;
    var partial = goose_wire_value::TextIndex { goose_wire_tape::root(owner) };
    assert(!goose_wire_value::build_index(partial, exhausted));
    assert(!partial.built && partial.keys.len == 0 && exhausted.accounting.result_bytes == 0);
    assert(exhausted.accounting.result_components.duplicate_indexes == 0 && exhausted.accounting.peak_result_bytes == 16);
    assert(exhausted.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_value::reset_index(index, ws) && ws.accounting.result_bytes == 0 && ws.accounting.result_components.duplicate_indexes == 0);
    assert(goose_wire_value::build_index(index, ws) && goose_wire_tape::reset(owner, parse_ws));
    let stale, exists = goose_wire_value::lookup(index, "a", ws);
    assert(!exists && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_value::reset_index(index, ws));

    var model = goose_wire_tape::DocumentOwner {}; var model_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(model, model_ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(model, model_ws, goose_wire_model::MAP, true, 2, 0));
    for value in [true, false] { assert(goose_wire_encode::text(model, model_ws, "x") && goose_wire_encode::boolean(model, model_ws, value)); }
    assert(goose_wire_encode::end_compound(model, model_ws) && goose_wire_encode::finish(model, model_ws));
    var duplicates = goose_wire_value::TextIndex { goose_wire_tape::root(model) }; var duplicate_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_value::build_index(duplicates, duplicate_ws) && duplicates.keys.len == 2);
    let first, exists_first = goose_wire_value::lookup(duplicates, "x", duplicate_ws);
    assert(exists_first && first.index == 2 && model.tokens[first.index].a == 1);
    assert(duplicates.keys[0] == 1 && duplicates.keys[1] == 3 && model.tokens[4].a == 0);

    var compound = goose_wire_tape::DocumentOwner {}; var compound_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document("\xA1\x81\x01\xF5", compound, compound_ws, goose_wire_model::Limits {}));
    var unsupported = goose_wire_value::TextIndex { goose_wire_tape::root(compound) }; var index_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_value::build_index(unsupported, index_ws));
    assert(index_ws.error.category == goose_wire_error::Category.UnsupportedCapability && unsupported.keys.len == 0 && index_ws.accounting.result_bytes == 0);
    var entries, opened = goose_wire_tape::iterate(goose_wire_tape::root(compound), compound_ws);
    let key, key_found = goose_wire_tape::next(entries, compound_ws); let value, value_found = goose_wire_tape::next(entries, compound_ws);
    assert(opened && key_found && value_found && compound.tokens[key.index].kind == goose_wire_model::SEQUENCE);
    assert(compound.tokens[value.index].kind == goose_wire_model::BOOL && compound.tokens[value.index].a == 1 && entries.remaining == 0);
}
fn materialization_cancellation() {
    var payload: u8[>..] = [];
    for _ in 65536 { payload.push('a'); }
    for kind in [goose_wire_model::TEXT, goose_wire_model::BYTES, goose_wire_model::UNIT_STRUCT] {
        var document = goose_wire_tape::DocumentOwner {}; var source_ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_encode::begin(document, source_ws, goose_wire_model::Limits {}));
        if kind == goose_wire_model::TEXT { assert(goose_wire_encode::text(document, source_ws, payload)); }
        else if kind == goose_wire_model::BYTES { assert(goose_wire_encode::bytes(document, source_ws, payload)); }
        else {
            assert(goose_wire_encode::scalar(document, source_ws, kind, 0, 0));
            assert(goose_wire_encode::identity(document, source_ws, 0, payload, ""));
        }
        assert(goose_wire_encode::finish(document, source_ws));
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_workspace::configure_test_cancellation(ws, 300));
        match goose_wire_value::materialize(goose_wire_tape::root(document), ws) {
            Value result => abort("cancelled materialization published a value"),
            Error failed => assert(failed.error.category == goose_wire_error::Category.Cancelled),
        }
        assert(ws.test_cancellation_plan.fired && ws.test_cancellation_plan.observed_work >= 300);
        assert(ws.test_cancellation_plan.observed_work <= 300 + goose_wire_model::CANCELLATION_PROBE_WORK);
        assert(ws.accounting.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK);
        assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
        assert(ws.accounting.result_components.decoded_text == 0);
        assert(ws.accounting.peak_components.decoded_text == (if kind == goose_wire_model::TEXT { 512 } else { 0 }));
        assert(goose_wire_tape::valid(goose_wire_tape::root(document)));
        var complete = goose_wire_workspace::DecodeWorkspace {};
        match goose_wire_value::materialize(goose_wire_tape::root(document), complete) {
            Error failed => abort(failed.error.detail),
            Value result => {
                assert(result.value.bytes.len == payload.len && result.value.bytes[0] == 'a' && result.value.bytes[payload.len - 1] == 'a');
                assert(complete.accounting.result_components.decoded_text == (if kind == goose_wire_model::TEXT { payload.len as u64 } else { 0 }));
                assert(result.value.annotations.len == (if kind == goose_wire_model::UNIT_STRUCT { 1 } else { 0 }));
            },
        }
        var counters = goose_wire_workspace::DecodeWorkspace {}; counters.accounting.tokens = 0xFFFFFFFFFFFFFFFF;
        match goose_wire_value::materialize(goose_wire_tape::root(document), counters) {
            Value result => abort("overflowed token counter published a value"),
            Error failed => assert(failed.error.category == goose_wire_error::Category.LimitExceeded),
        }
        assert(counters.accounting.tokens == 0xFFFFFFFFFFFFFFFF && counters.accounting.result_bytes == 0 && counters.accounting.retained_tokens == 0);
    }
}
struct FrozenHolder { marker: u8, value: goose_wire_value::FrozenValue }
enum HeldFrozen { Value { value: FrozenHolder }, Error { error: goose_wire_error::Error } }
fn freeze_held(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, failures: u32&) -> HeldFrozen.. {
    fn failure() {
        failures++;
        return HeldFrozen.Error { error: copy(ws.error) } from freeze_held;
    }
    return HeldFrozen.Value { FrozenHolder { marker: 17, value: goose_wire_value::materialize_into(value, ws, failure) } };
}
fn direct_materialization() {
    var document = goose_wire_tape::DocumentOwner {}; var source_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(document, source_ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::text(document, source_ws, "Ada") && goose_wire_encode::finish(document, source_ws));
    let source = goose_wire_tape::root(document);
    for cap in [34 as u64, 35 as u64] {
        var ws = goose_wire_workspace::DecodeWorkspace {}; ws.limits.result_bytes = cap;
        var failures: u32 = 0;
        match freeze_held(source, ws, failures) {
            Error failed => {
                assert(cap == 34 && failures == 1 && failed.error.category == goose_wire_error::Category.LimitExceeded);
                assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0 && ws.accounting.tokens == 0);
            },
            Value item => {
                assert(cap == 35 && failures == 0 && item.value.marker == 17);
                assert(item.value.value.tokens.len == 1 && item.value.value.tokens[0].kind == goose_wire_model::TEXT);
                assert(item.value.value.bytes == "Ada" && item.value.value.annotations.len == 0);
                assert(ws.accounting.result_bytes == 35 && ws.accounting.retained_tokens == 1 && ws.accounting.model_tokens == 1);
                assert(ws.accounting.result_components.decoded_text == 3);
                assert(goose_wire_tape::reset(document, source_ws) && item.value.value.bytes == "Ada");
                match freeze_held(source, ws, failures) {
                    Value unexpected => abort("stale direct materialization published a value"),
                    Error failed => assert(failures == 1 && failed.error.category == goose_wire_error::Category.APIState),
                }
                assert(ws.accounting.result_bytes == 35 && ws.accounting.retained_tokens == 1 && item.value.value.bytes == "Ada");
            },
        }
    }
}
fn indexed_prefix_limits() {
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_workspace::DecodeWorkspace {};
    var input: u8[>..] = "{\"";
    input.resize(259, 'a');
    input.append("\":true}");
    assert(goose_wire_json::parse_document(input, doc, parser));
    var index = goose_wire_value::TextIndex { goose_wire_tape::root(doc) };
    assert(goose_wire_value::build_index(index, parser));
    var key: u8[257] = ['a'; 257];
    for position in [0, 7, 8, 127, 128, 255, 256, 257] {
        if position < key.len { key[position] = 'b'; }
        let required = min(position + 1, key.len) as u64;
        for short in [false, true] {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            ws.limits.key_work = required - (if short { 1 } else { 0 });
            let value, found = goose_wire_value::lookup(index, key, ws);
            assert(ws.accounting.key_work == ws.limits.key_work);
            assert(found == (!short && position == key.len));
            if found { assert(value.index == 2); }
            if short { assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == required - 1); }
            else { assert(ws.error.category == goose_wire_error::Category.None); }
        }
        if position < key.len { key[position] = 'a'; }
    }
}
fn main() {
    replay_limits();
    indexed_prefix_limits();
    leased_sources(); raw_tokens_are_not_wire(); rounded_and_lossless(); tagged_words_and_auxiliary_names(); observed_extension_provenance(); checked_tape_extents(); optional_text_index(); materialization_cancellation(); direct_materialization();
    print("native leased provenance, owned-copy summaries, raw-wire rejection, lossless floats and tagged-word boundaries passed");
}
