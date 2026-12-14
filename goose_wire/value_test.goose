import std;
import model;
import error;
import workspace;
import tape;
import encode;
import value;
import decode;

fn main() {
    var document = goose_wire_tape::DocumentOwner { model_human_readable: true };
    var encodews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(document, encodews, goose_wire_model::Limits {}));
    assert(goose_wire_encode::is_human_readable(document));
    assert(goose_wire_encode::begin_compound(document, encodews, goose_wire_model::SEQUENCE, true, 2, 0));
    let selected = goose_wire_encode::position(document);
    assert(goose_wire_encode::begin_compound(document, encodews, goose_wire_model::NEWTYPE, true, 1, 42));
    assert(goose_wire_encode::identity(document, encodews, selected, "Greeting", ""));
    assert(goose_wire_encode::text(document, encodews, "Ada"));
    assert(goose_wire_encode::end_compound(document, encodews));
    assert(goose_wire_encode::scalar(document, encodews, goose_wire_model::U8, 7, 0));
    assert(goose_wire_encode::end_compound(document, encodews));
    assert(goose_wire_encode::finish(document, encodews));
    let source = goose_wire_tape::ValueRef { document, document.epoch, selected };
    var viewws = goose_wire_workspace::DecodeWorkspace {};
    let model, model_ok = goose_wire_value::model_view(source, viewws);
    assert(model_ok && model.root.index == selected);
    let wire, wire_ok = goose_wire_value::wire_view(source, viewws);
    assert(!wire_ok && viewws.error.category == goose_wire_error::Category.APIState);
    var limited = goose_wire_workspace::DecodeWorkspace {};
    limited.limits.result_bytes = 114;
    match goose_wire_value::materialize(source, limited) {
        Value result => { assert(false); },
        Error failure => {
            assert(failure.error.category == goose_wire_error::Category.LimitExceeded);
            assert(limited.accounting.result_bytes == 0 && limited.accounting.retained_tokens == 0);
        },
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    match goose_wire_value::materialize(source, ws) {
        Error failure => { print(failure.error.detail); assert(false); },
        Value result => {
            assert(goose_wire_tape::reset(document, encodews));
            let frozen = result.value;
            assert(frozen.domain == goose_wire_model::Domain.Model);
            assert(frozen.model_human_readable);
            assert(frozen.tokens.len == 2 && frozen.tokens[0].kind == goose_wire_model::NEWTYPE);
            assert(frozen.tokens[0].next == 2 && frozen.tokens[1].next == 2);
            assert(frozen.tokens[1].a == 8 && frozen.tokens[1].b == 3);
            assert(frozen.bytes == "GreetingAda");
            assert(frozen.annotations.len == 1 && frozen.annotations[0].token == 0);
            assert(frozen.annotations[0].type_offset == 0 && frozen.annotations[0].type_length == 8);
            assert(ws.accounting.result_bytes == 115 && ws.accounting.peak_result_bytes == 115);
            assert(ws.accounting.tokens == 2 && ws.accounting.model_tokens == 2 && ws.accounting.retained_tokens == 2);
            assert(encodews.accounting.result_bytes == 0 && encodews.accounting.retained_tokens == 0);
        },
    }
    print("owned subtree materialization, names, relative offsets and atomic admission fixtures passed");
}
