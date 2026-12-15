// Shared JSON5, JSONC and NDJSON extensions to the strict JSON engine.
namespace goose_wire_json;
import std;
import json_format;
import unicode;
import workspace;
import error;
import model;
import number;
import tape;

// Name checks run at the closing brace, possibly after unrelated members.
// Resolve the duplicate's actual source span and path before dropping the tape.
fn discard_dialect(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    if ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.has_token {
        ws.error.offset = doc.spans[ws.error.token].start;
        if ws.frames.len > 0 { ws.frames[ws.frames.len - 1].position = ws.error.token; }
    }
    if ws.error.path.len == 0 {
        fail(p, doc, ws, ws.error.category, "");
        for segment in ws.path { ws.error.path.push(segment); }
    }
    goose_wire_tape::reset(doc, ws);
    goose_wire_workspace::restore(ws, p.saved);
    p.started = false;
}

// Result-billed sink. JSON5 alone opts into nonfinite numbers and escapes
// Unicode line separators.
struct DialectOutput { bytes: u8[>..<]& }

fn emit(out: DialectOutput&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // The compact/pretty walk sends one complete numeric token per emit,
    // including the individual integer elements of a byte array. Quoted text
    // uses write_string, never this entry point.
    if bytes.len != 0 && (digit(bytes[0]) || bytes[0] == '-' || bytes[0] == 'I' || bytes[0] == 'N') &&
       !goose_wire_number::admit_bytes(0, bytes.len as u64, ws, 0) { return false; }
    return goose_wire_workspace::reserve_result(ws, bytes.len as u64, 0) && emit_array(out.bytes, bytes, ws);
}

// https://spec.json5.org/#numbers — retain the sign even for NaN. JSON5 has
// no syntax for a NaN payload. Test the original width, without a float cast.
fn emit_nonfinite(out: DialectOutput&, token: goose_wire_model::Token, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.format != goose_wire_model::Format.JSON5 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "strict JSON numbers must be finite");
    }
    let sign: u64 = if token.kind == goose_wire_model::F16 { 0x8000 }
        else if token.kind == goose_wire_model::F32 { 0x80000000 } else { 0x8000000000000000 };
    let fraction: u64 = if token.kind == goose_wire_model::F16 { 0x3FF }
        else if token.kind == goose_wire_model::F32 { 0x7FFFFF } else { 0xFFFFFFFFFFFFF };
    let negative = token.a & sign != 0;
    if token.a & fraction != 0 { return emit(out, if negative { "-NaN" } else { "NaN" }, ws); }
    return emit(out, if negative { "-Infinity" } else { "Infinity" }, ws);
}

fn write_string(text: const u8[:], out: DialectOutput&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let size, ok = checked_string_size(text, ws);
    if !ok || !goose_wire_workspace::reserve_result(ws, size, 0) { return false; }
    if ws.format != goose_wire_model::Format.JSON5 {
        return append_string_validated(text, out.bytes, ws, size);
    }
    // JSON5 §5.2 recommends escaping raw line/paragraph separators. Emit
    // bounded runs with the shared encoder; charge the three extra bytes of
    // each escape before writing it. Never spool a second copy of the string.
    if !goose_wire_workspace::admit_native_bytes(ws, out.bytes.len as u64, size, 0) ||
       !goose_wire_workspace::admit_output(ws, size, 0) { return false; }
    var end = out.bytes.len as u64 + size;
    out.bytes.push('"');
    var i: i64 = 0;
    while i < text.len {
        let start = i;
        // Even a run consisting entirely of six-byte control escapes fits
        // the 256-work cancellation bound, including one final separator.
        let before = out.bytes.len;
        let stop = i + min(40, text.len - i);
        while i < stop && !(text[i] == 0xE2 && text.len - i >= 3 && text[i + 1] == 0x80 &&
              (text[i + 2] == 0xA8 || text[i + 2] == 0xA9)) { i++; }
        if i != start { goose_wire_unicode::append_json_string_content_validated(out.bytes, text[start..i]); }
        if i < stop {
            if !goose_wire_workspace::admit_native_bytes(ws, end, 3, 0) ||
               !goose_wire_workspace::reserve_result(ws, 3, 0) ||
               !goose_wire_workspace::admit_output(ws, 3, 0) { return false; }
            end += 3;
            out.bytes.append(if text[i + 2] == 0xA8 { "\\u2028" } else { "\\u2029" });
            i += 3;
        }
        if !goose_wire_workspace::cancellation_probe(ws, (out.bytes.len - before) as u64, 0) { return false; }
    }
    out.bytes.push('"');
    return goose_wire_workspace::cancellation_probe(ws, 2, 0);
}
