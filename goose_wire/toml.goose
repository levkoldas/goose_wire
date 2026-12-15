namespace goose_wire_toml;
import std;
import model;
import error;
import workspace;
import tape;
import toml_tree;
import toml_scalar;
import toml_writer;

// TOML 1.1.0: https://toml.io/en/v1.1.0
// A document is a MAP; all keys are TEXT. Dates/times are TOML EXTENSIONs,
// never inferred from strings. As with the other wire formats, reset the
// workspace between public operations, not between steps of a stream.
struct Options {
    allow_bom: bool = true,
    preserve_source: bool = false,
    inline_tables: bool = false
}
let PROFILE: u64 = 0x010100;
let PRESERVED: u64 = 0x010101;
let WITHOUT_BOM: u64 = 2;
fn profile(options: Options) -> u64 {
    let storage = if options.preserve_source { PRESERVED } else { PROFILE };
    return if options.allow_bom { storage } else { storage | WITHOUT_BOM };
}
fn decode(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
          options: Options, storage: goose_wire_tape::Storage) -> bool {
    if !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, profile(options), storage) { return false; }
    var tree = goose_wire_toml_tree::Tree {};
    if !goose_wire_workspace::admit_input(ws, input.len as u64, 0) || !goose_wire_toml_tree::begin(tree, ws) ||
       !goose_wire_toml_tree::consume(tree, input, 0, doc, ws, options.allow_bom) { return false; }
    return publish(tree, input.len as u64, input, doc, ws, options);
}
fn publish(tree: goose_wire_toml_tree::Tree&, size: u64, source: const u8[:], doc: goose_wire_tape::DocumentOwner&,
           ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    if !goose_wire_toml_tree::flatten(tree, size, doc, ws) { return false; }
    if options.preserve_source && !goose_wire_tape::append_bytes(doc, ws, source, 0) { return false; }
    if !goose_wire_tape::finalize(doc, ws) { return false; }
    doc.validation_flags |= goose_wire_tape::VALID_SYNTAX | goose_wire_tape::VALID_DUPLICATE_KEYS;
    return true;
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: Options = Options {}) -> bool {
    let ready = ws.state == goose_wire_model::State.Ready;
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.TOML, ws.limits, profile(options)) {
        if ready { goose_wire_tape::reset(doc, ws); }
        return false;
    }
    let saved = goose_wire_workspace::mark(ws);
    let ok = decode(input, doc, ws, options, goose_wire_tape::Storage.Result);
    if !goose_wire_workspace::restore(ws, saved) || !ok {
        goose_wire_tape::reset(doc, ws);
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
// The returned fraction is the exact digit sequence (without the decimal
// point), borrowed from the document. Omitted seconds have value zero.
fn date_time(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_toml_scalar::DateTime, const u8[:], bool {
    let date, ok = goose_wire_toml_scalar::date_time(value, ws);
    if !ok { return date, "", false; }
    let text, found = goose_wire_tape::bytes(value, ws);
    if !found { return date, "", false; }
    return date, text[date.fraction_start..date.fraction_end], true;
}
fn finish_output(out: u8[>..<]&, start: i64, before: u64, saved: goose_wire_workspace::Mark,
                 ws: goose_wire_workspace::DecodeWorkspace&, ok: bool) -> bool {
    if !goose_wire_workspace::restore(ws, saved) || !ok {
        out.resize(start, 0);
        if !goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - before, 0) { return false; }
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options = Options {}) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.TOML, ws.limits, PROFILE) { return false; }
    let start = out.len;
    let before = ws.accounting.result_bytes;
    let saved = goose_wire_workspace::mark(ws);
    let ok = goose_wire_toml_writer::document(root, out, ws, options.inline_tables);
    return finish_output(out, start, before, saved, ws, ok);
}
fn write_literal(value: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.TOML, ws.limits, PROFILE) { return false; }
    let start = out.len;
    let before = ws.accounting.result_bytes;
    let saved = goose_wire_workspace::mark(ws);
    let ok = goose_wire_toml_writer::literal(value, out, ws);
    return finish_output(out, start, before, saved, ws, ok);
}

// Source editing keeps a single owned original, not per-token trivia lists.
// Like https://docs.rs/toml_edit/latest/toml_edit/ it preserves comments,
// whitespace and ordering; even out-of-order dotted definitions, CRLF, BOM
// and a missing final newline survive. Edits are nonoverlapping and ordered
// by original byte offset. No unaffected span is formatted or re-encoded.
struct Edit { target: goose_wire_tape::ValueRef, replacement: goose_wire_tape::ValueRef }
struct Change { start: u64, end: u64, replacement: const u8[:] }
fn original(root: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    // Frozen replay retains the format profile but not source spans or
    // trivia. Only a parsed source (including a genuinely empty one) is editable.
    if !goose_wire_tape::valid(root) || root.index != 0 || root.owner.format != goose_wire_model::Format.TOML ||
       root.owner.validation_flags & goose_wire_tape::VALID_SYNTAX == 0 ||
       (root.owner.profile & ~WITHOUT_BOM) != PRESERVED || root.owner.source_length > root.owner.bytes.len as u64 {
        return "", goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "TOML editing requires a preserved source root");
    }
    let start = root.owner.bytes.len - root.owner.source_length as i64;
    return root.owner.bytes[start..], true;
}
fn copy_gap(input: const u8[:], previous: u64, start: u64, end: u64, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if previous > start || start > end || end > input.len as u64 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, start, "overlapping or invalid TOML edit range");
    }
    return goose_wire_toml_writer::emit(out, input[(previous as i64)..(start as i64)], ws);
}
fn apply(input: const u8[:], root: goose_wire_tape::ValueRef, edits: const Edit[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var previous: u64 = 0;
    for edit in edits {
        let target = edit.target;
        let token, ok = goose_wire_tape::read(target, ws);
        if !ok { return false; }
        if target.owner.identity != root.owner.identity || target.epoch != root.epoch ||
           (token.kind == goose_wire_model::TEXT && token.flags == goose_wire_toml_tree::KEY) ||
           (goose_wire_model::compound(token.kind) && token.flags == goose_wire_toml_tree::SECTION) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "edit target must be a value literal in this TOML document");
        }
        let span, found = goose_wire_tape::span(target, ws);
        if !found || !copy_gap(input, previous, span.start, span.end, out, ws) ||
           !goose_wire_toml_writer::literal(edit.replacement, out, ws) { return false; }
        previous = span.end;
    }
    return goose_wire_toml_writer::emit(out, input[(previous as i64)..], ws);
}
fn apply(input: const u8[:], root: goose_wire_tape::ValueRef, changes: const Change[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var previous: u64 = 0;
    for change in changes {
        if !goose_wire_workspace::work(ws, 1, change.start) ||
           !copy_gap(input, previous, change.start, change.end, out, ws) ||
           !goose_wire_toml_writer::emit(out, change.replacement, ws) { return false; }
        previous = change.end;
    }
    return goose_wire_toml_writer::emit(out, input[(previous as i64)..], ws);
}
// Edit replaces a value through the semantic writer. Change also supports
// inserting/deleting members, renaming keys and changing comments. Revalidate
// the whole result so edits cannot introduce collisions or exceed tree limits.
fn write_edited<T>(root: goose_wire_tape::ValueRef, edits: const T[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.TOML, ws.limits, PRESERVED) { return false; }
    let start = out.len;
    let before = ws.accounting.result_bytes;
    let saved = goose_wire_workspace::mark(ws);
    let input, found = original(root, ws);
    var ok = found && apply(input, root, edits, out, ws);
    if ok {
        var checked = goose_wire_tape::DocumentOwner {};
        let options = Options { allow_bom: root.owner.profile & WITHOUT_BOM == 0 };
        ok = decode(out[start..], checked, ws, options, goose_wire_tape::Storage.Scratch);
        if !goose_wire_tape::reset(checked, ws) { ok = false; }
    }
    return finish_output(out, start, before, saved, ws, ok);
}
