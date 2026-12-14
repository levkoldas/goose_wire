import std;
import model;
import error;
import workspace;
import tape;
import decode;
import raw;
import borrowed;
import json_format;

struct NativeText { value: const u8[:] }
enum NativeOutcome { Value { value: NativeText }, Error { error: goose_wire_error::Error } }
fn same_byte(left: const u8&, right: const u8&) -> bool { return left .== right; }
fn child_cursor<Failure>(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, index: u32) -> goose_wire_decode::Cursor {
    if !goose_wire_decode::check(parent, ws) { Failure(); }
    let child, accepted = goose_wire_decode::make(goose_wire_tape::ValueRef { parent.value.owner, parent.value.epoch, index }, ws, parent.borrowing);
    if !accepted { Failure(); }
    ws.cursors[child.slot].parent = parent.slot;
    ws.cursors[child.slot].parent_version = ws.cursors[parent.slot].version;
    return child;
}
fn decoded_text<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&,
                         index: u32, kind: u8, context: goose_wire_borrowed::Context) -> const u8[:] {
    let child = child_cursor(cursor, ws, index, Failure);
    let token, valid = goose_wire_decode::peek(child, ws);
    if !valid { Failure(); }
    let text, accepted = goose_wire_borrowed::decode_span(child, ws, kind, context);
    if !accepted { Failure(); }
    return text.bytes;
}
fn decoded_native<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&,
                           kind: u8, context: goose_wire_borrowed::Context) -> NativeText {
    return NativeText { decoded_text(cursor, ws, cursor.value.index, kind, context, Failure) };
}
fn decoded_context(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&,
                   context: goose_wire_borrowed::Context) -> NativeOutcome.. {
    let scratch_mark = goose_wire_workspace::mark(ws);
    fn failure() {
        goose_wire_decode::decorate_error(cursor.value, ws);
        if !goose_wire_workspace::restore(ws, scratch_mark) {
            return NativeOutcome.Error { error: copy(ws.error) } from decoded_context;
        }
        return NativeOutcome.Error { error: copy(ws.error) } from decoded_context;
    }
    let value = decoded_native(cursor, ws, goose_wire_model::TEXT, context, failure);
    if !goose_wire_workspace::restore(ws, scratch_mark) { failure(); }
    return NativeOutcome.Value { value };
}
fn decoded_result(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&,
                  lease: goose_wire_raw::InputLease&, owner: goose_wire_borrowed::RetainedTextOwner&, retained_only: bool) -> NativeOutcome.. {
    let context: goose_wire_borrowed::Context = if retained_only {
        goose_wire_borrowed::Context.Retained { owner, owner.identity, owner.epoch }
    } else {
        goose_wire_borrowed::Context.Input { lease, lease.identity, lease.epoch, owner, owner.identity, owner.epoch, 0 }
    };
    return decoded_context(cursor, ws, context);
}
fn decoded_without_owner(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> NativeOutcome.. {
    let context: goose_wire_borrowed::Context = goose_wire_borrowed::Context.None;
    return decoded_context(cursor, ws, context);
}
fn native_view(input: const u8[:], escaped: bool, retained_only: bool) {
    var lease = goose_wire_raw::InputLease { input, 701 };
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    var document = goose_wire_tape::DocumentOwner {};
    var parser_ws = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(input, document, parser_ws));
    let plain, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    fn bound_cursor() -> goose_wire_decode::Cursor, bool {
        if retained_only { return goose_wire_borrowed::bind_retained(plain, retained, ws); }
        return goose_wire_borrowed::bind_input(plain, lease, retained, ws);
    }
    let cursor, bound = bound_cursor();
    assert(bound);
    assert(goose_wire_decode::consume(cursor, ws));
    let outcome = decoded_result(cursor, ws, lease, retained, retained_only);
    match outcome {
        Error item => abort(item.error.detail),
        Value item => {
            let value = item.value;
            assert(goose_wire_decode::complete(cursor, ws));
            assert(value.value == "Ada");
            if escaped || retained_only {
                assert(same_byte(retained.bytes[0], value.value[0]));
                assert(retained.used == 3 && ws.accounting.result_bytes == 3);
            } else {
                assert(same_byte(input[1], value.value[0]));
                assert(retained.used == 0 && ws.accounting.result_bytes == 0);
            }
            assert(goose_wire_tape::reset(document, parser_ws));
            let extra, copied = goose_wire_borrowed::retain_content("later", retained, ws);
            assert(copied && value.value == "Ada");
        },
    }
}
fn transactions() {
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let prefix, copied = goose_wire_borrowed::retain_content("P", retained, ws);
    assert(copied);
    let stable_view, readable = goose_wire_borrowed::view(prefix, ws);
    let stable = stable_view.bytes;
    assert(readable);
    let context = goose_wire_borrowed::Context.Retained { retained, retained.identity, retained.epoch };
    let outer, opened = goose_wire_borrowed::checkpoint(context, ws);
    assert(opened);
    {
        let temporary, accepted = goose_wire_borrowed::retain_content("12345", retained, ws);
        assert(accepted && retained.used == 6);
    }
    let amount, measured = goose_wire_borrowed::retained_delta(context, outer, ws);
    assert(measured && amount == 5);
    assert(goose_wire_borrowed::rollback(context, outer, ws));
    assert(goose_wire_workspace::release_result(ws, amount, 0));
    assert(retained.used == 1 && retained.bytes.len == 6 && stable == "P");
    let peak = ws.accounting.peak_result_bytes;
    let next, next_opened = goose_wire_borrowed::checkpoint(context, ws);
    assert(next_opened);
    let current, current_ok = goose_wire_borrowed::retain_content("x", retained, ws);
    assert(current_ok && retained.used == 2 && retained.bytes.len == 6);
    assert(goose_wire_borrowed::commit(context, next, ws));
    let visible_view, visible_ok = goose_wire_borrowed::view(current, ws);
    let visible = visible_view.bytes;
    assert(visible_ok && visible == "x" && stable == "P");
    assert(ws.accounting.result_bytes == 2 && ws.accounting.peak_result_bytes == peak);
    assert(!goose_wire_borrowed::rollback(context, next, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState && retained.used == 2 && visible == "x");
}
fn nested() {
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let context = goose_wire_borrowed::Context.Retained { retained, retained.identity, retained.epoch };
    let outer, a = goose_wire_borrowed::checkpoint(context, ws);
    assert(a);
    let first, b = goose_wire_borrowed::retain_content("A", retained, ws);
    assert(b);
    let inner, c = goose_wire_borrowed::checkpoint(context, ws);
    assert(c);
    let second, d = goose_wire_borrowed::retain_content("B", retained, ws);
    assert(d);
    assert(goose_wire_borrowed::commit(context, inner, ws));
    assert(goose_wire_borrowed::rollback(context, outer, ws));
    assert(goose_wire_workspace::release_result(ws, 2, 0));
    assert(retained.used == 0 && retained.bytes.len == 2 && retained.current_ticket == 0);
    let replacement, e = goose_wire_borrowed::retain_content("XY", retained, ws);
    assert(e && retained.used == 2 && retained.bytes.len == 2);
    let bytes_view, f = goose_wire_borrowed::view(replacement, ws);
    let bytes = bytes_view.bytes;
    assert(f && bytes == "XY");
}
fn invalid_context() {
    let input = "\"Ada\"";
    var lease = goose_wire_raw::InputLease { input, 702 };
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    var document = goose_wire_tape::DocumentOwner {};
    var parser_ws = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(input, document, parser_ws));
    let plain, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    let cursor, bound = goose_wire_borrowed::bind_input(plain, lease, retained, ws);
    assert(bound && goose_wire_raw::invalidate(lease));
    let bytes, accepted = goose_wire_borrowed::decode_span(cursor, ws, goose_wire_model::TEXT, cursor.borrowing);
    assert(!accepted && bytes.bytes.len == 0 && retained.used == 0);
    assert(ws.error.category == goose_wire_error::Category.APIState);
}
fn without_owner() {
    var document = goose_wire_tape::DocumentOwner {};
    var parser_ws = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("\"Ada\"", document, parser_ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made && goose_wire_decode::consume(cursor, ws));
    let cursor_count = ws.cursors.len;
    let outcome = decoded_without_owner(cursor, ws);
    match outcome {
        Error item => assert(item.error.category == goose_wire_error::Category.UnsupportedCapability),
        Value item => abort("native borrowed text decoded without caller owners"),
    }
    assert(ws.cursors.len == cursor_count && ws.accounting.result_bytes == 0);
}
fn main() {
    native_view("\"Ada\"", false, false);
    native_view("\"A\\u0064a\"", true, false);
    native_view("\"Ada\"", false, true);
    transactions();
    nested();
    invalid_context();
    without_owner();
    print("native borrowed holders, input/retained provenance, nested rollback and stable published prefixes passed");
}
