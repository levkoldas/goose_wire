import std;
import model;
import error;
import workspace;
import descriptor;
import tape;
import encode;
import json_format;
import cbor;

fn context_contract() {
    for index in 0..goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
        let context = goose_wire_descriptor::mapping_context(index as u32);
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_descriptor::validate_mapping_context(context, ws));
        let human = goose_wire_descriptor::is_human_readable(context);
        assert(human == (context.format == goose_wire_model::Format.JSON || (context.format == goose_wire_model::Format.Model && context.model_human_readable)));
        let nullable = goose_wire_descriptor::optional_injectivity(context, goose_wire_model::SOME, goose_wire_model::Injectivity.Proven);
        assert(nullable == (if context.format == goose_wire_model::Format.Postcard || context.format == goose_wire_model::Format.Model { goose_wire_model::Injectivity.Proven } else { goose_wire_model::Injectivity.Noninjective }));
        let named_unit = goose_wire_descriptor::optional_injectivity(context, goose_wire_model::UNIT_STRUCT, goose_wire_model::Injectivity.Proven);
        assert(named_unit == (if context.format == goose_wire_model::Format.JSON || context.format == goose_wire_model::Format.CBOR { goose_wire_model::Injectivity.Noninjective } else { goose_wire_model::Injectivity.Proven }));
        assert(goose_wire_descriptor::optional_injectivity(context, goose_wire_model::UNIT, goose_wire_model::Injectivity.Proven) == nullable);
        assert(goose_wire_descriptor::optional_injectivity(context, goose_wire_model::TEXT, goose_wire_model::Injectivity.Unknown) == goose_wire_model::Injectivity.Unknown);
        assert(goose_wire_descriptor::scalar_injectivity(context, goose_wire_model::F64, goose_wire_model::Injectivity.Unknown) == goose_wire_model::Injectivity.Unknown);
        let normalized = (context.format == goose_wire_model::Format.JSON && context.profile == goose_wire_descriptor::JSON_JCS) ||
            (context.format == goose_wire_model::Format.CBOR && context.profile == goose_wire_descriptor::CBOR_DETERMINISTIC);
        assert(goose_wire_descriptor::scalar_injectivity(context, goose_wire_model::F64, goose_wire_model::Injectivity.Proven) ==
            (if normalized { goose_wire_model::Injectivity.Noninjective } else { goose_wire_model::Injectivity.Proven }));
    }
    for format in [goose_wire_model::Format.Model, goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR, goose_wire_model::Format.MessagePack, goose_wire_model::Format.Postcard] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(!goose_wire_descriptor::validate_mapping_context(goose_wire_descriptor::MappingContext { format, 999 }, ws));
        assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_descriptor::validate_mapping_context(goose_wire_descriptor::MappingContext { goose_wire_model::Format.JSON, goose_wire_descriptor::JSON_NORMAL, true }, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState);
}
fn normalized_float_collisions() {
    var positive = goose_wire_tape::DocumentOwner {}; var negative = goose_wire_tape::DocumentOwner {};
    var positive_ws = goose_wire_workspace::DecodeWorkspace {}; var negative_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(positive, positive_ws, goose_wire_model::Limits {}) && goose_wire_encode::scalar(positive, positive_ws, goose_wire_model::F64, 0, 0) && goose_wire_encode::finish(positive, positive_ws));
    assert(goose_wire_encode::begin(negative, negative_ws, goose_wire_model::Limits {}) && goose_wire_encode::scalar(negative, negative_ws, goose_wire_model::F64, 0x8000000000000000, 0) && goose_wire_encode::finish(negative, negative_ws));
    assert(positive.tokens[0].a != negative.tokens[0].a);
    var left: u8[>..<] = []; var right: u8[>..<] = [];
    var left_ws = goose_wire_workspace::DecodeWorkspace {}; var right_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::write_document(positive, left, left_ws) && goose_wire_json::write_document(negative, right, right_ws));
    assert(left != right);
    left.resize(0, 0); right.resize(0, 0);
    assert(goose_wire_workspace::reset(left_ws) && goose_wire_workspace::reset(right_ws));
    assert(goose_wire_json::write_document(positive, left, left_ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS }));
    assert(goose_wire_json::write_document(negative, right, right_ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS }));
    assert(left == "0" && right == left);

    var nan_left = goose_wire_tape::DocumentOwner {}; var nan_right = goose_wire_tape::DocumentOwner {};
    var nan_left_ws = goose_wire_workspace::DecodeWorkspace {}; var nan_right_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(nan_left, nan_left_ws, goose_wire_model::Limits {}) && goose_wire_encode::scalar(nan_left, nan_left_ws, goose_wire_model::F64, 0x7FF8000000000001, 0) && goose_wire_encode::finish(nan_left, nan_left_ws));
    assert(goose_wire_encode::begin(nan_right, nan_right_ws, goose_wire_model::Limits {}) && goose_wire_encode::scalar(nan_right, nan_right_ws, goose_wire_model::F64, 0xFFF8000000000002, 0) && goose_wire_encode::finish(nan_right, nan_right_ws));
    assert(nan_left.tokens[0].a != nan_right.tokens[0].a);
    left.resize(0, 0); right.resize(0, 0);
    assert(goose_wire_workspace::reset(left_ws) && goose_wire_workspace::reset(right_ws));
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(nan_left), left, left_ws, goose_wire_cbor::Options {}, goose_wire_model::Limits {}));
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(nan_right), right, right_ws, goose_wire_cbor::Options {}, goose_wire_model::Limits {}));
    assert(left != right);
    left.resize(0, 0); right.resize(0, 0);
    assert(goose_wire_workspace::reset(left_ws) && goose_wire_workspace::reset(right_ws));
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(nan_left), left, left_ws, goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits {}));
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(nan_right), right, right_ws, goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits {}));
    assert(left == "\xF9\x7E\x00" && right == left);
}
fn main() {
    context_contract(); normalized_float_collisions();
    print("exact semantic mapping contexts and native JCS/CBOR normalization collisions passed");
}
