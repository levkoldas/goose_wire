namespace goose_wire_ion;
import std;
import model;
import workspace;
import error;
import ion_types;
import ion_text;
import ion_binary;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;

// Lexical framing only; never accept a value without the normal decoder.
// Keep bounded lookahead across feeds so quotes, comments, annotation
// separators and numeric stop characters can straddle any byte boundary.
fn binary_boundary(data: const u8[:], f: Framer&, final: bool, ws: w::DecodeWorkspace&, origin: u64) -> i64 {
    if data.len == 0 { return 0; }
    if f.needed != 0 {
        if f.needed <= data.len as u64 { return f.needed as i64; }
        return if final { data.len } else { 0 };
    }
    let marker = data[0];
    if f.pos == 0 {
        f.pos = 1;
        let low = marker & 15;
        if marker == 0xE0 { f.needed = 4; }
        else if illegal_descriptor(marker) || low == 15 || marker >> 4 == 1 { f.needed = 1; }
        else if low != 14 && marker != 0xD1 { f.needed = low + 1; }
    }
    while f.needed == 0 && f.pos < data.len {
        if !w::work(ws, 1, origin) { return -1; }
        let c = data[f.pos]; f.pos++;
        if f.length > 0xFFFFFFFFFFFFFFFF >> 7 { w::fail(ws, e::Category.Range, origin, "Ion frame length overflow"); return -1; }
        f.length = (f.length << 7) | (c & 127);
        if c >= 128 {
            if !w::admit_native_bytes(ws, f.pos as u64, f.length, origin) { return -1; }
            f.needed = f.pos as u64 + f.length;
        }
    }
    if !w::admit_extent(ws, origin, f.needed, ws.limits.input_bytes, origin, "Ion frame exceeds input budget") { return -1; }
    // A complete prefix bounds the entire spool. Reject impossible frames
    // before waiting for their bodies, including short-form scalar lengths.
    if f.needed != 0 && !admit_binary_payload(marker >> 4, f.needed - f.pos as u64, ws, origin + f.pos as u64) { return -1; }
    if f.needed > data.len as u64 && !w::admit_extent(ws, ws.accounting.scratch_bytes,
        f.needed - data.len as u64, ws.limits.scratch_bytes, origin, "Ion frame exceeds scratch budget") { return -1; }
    if f.needed != 0 && f.needed <= data.len as u64 { return f.needed as i64; }
    return if final { data.len } else { 0 };
}
fn text_boundary(data: const u8[:], f: Framer&, final: bool, ws: w::DecodeWorkspace&, origin: u64) -> i64 {
    while f.pos < data.len {
        if !w::work(ws, 1, origin + f.pos as u64) { return -1; }
        let i = f.pos;
        let left = data.len - i;
        let c = data[i];
        if !final && (left < 3 && c == 39 || left == 1 &&
           (c == '/' || c == '*' || c == ':' || c == '{' || c == '}' && f.lob || c == '\\')) { return 0; }
        let next: u8 = if left > 1 { data[i+1] } else { 0 };
        let triple = left >= 3 && c == 39 && next == 39 && data[i+2] == 39;
        if f.comment != 0 {
            if f.comment == '/' && (c == 10 || c == 13) { f.comment = 0; }
            else if f.comment == '*' && c == '*' && next == '/' { f.comment = 0; f.pos++; }
            f.pos++; continue;
        }
        if f.quote != 0 {
            if c == '\\' && left > 1 { f.pos += 2; continue; }
            if f.quote == 3 && triple || f.quote == c && f.quote != 3 {
                f.pos += if f.quote == 3 { 3 } else { 1 };
                if f.depth == 0 {
                    if f.quote == 34 { return f.pos; }
                    f.pending = f.quote;
                }
                f.quote = 0;
            } else { f.pos++; }
            continue;
        }
        if f.lob {
            if c == '}' && next == '}' {
                f.pos += 2; f.lob = false; f.depth--;
                if f.depth == 0 { return f.pos; }
            } else if c == 34 || triple {
                f.quote = if triple { 3 } else { 34 }; f.pos += if triple { 3 } else { 1 };
            } else { f.pos++; }
            continue;
        }
        let comment_start = c == '/' && (next == '/' || next == '*');
        if white(c) || comment_start {
            if f.bare_start >= 0 {
                // Only a symbol can acquire a following ::. Finish a literal
                // immediately rather than spooling an unbounded gap after it.
                let word = data[f.bare_start..i];
                if ascii::is_digit(word[0]) || word[0] == '-' || word[0] == '+' ||
                   keyword(word) || word.len >= 5 && word[..5] == "null." { return i; }
                f.pending = 39; f.bare_start = -1;
            }
            if comment_start { f.comment = next; f.pos += 2; }
            else { f.pos++; }
            continue;
        }
        if f.depth == 0 {
            if c == ':' && next == ':' && (f.bare_start >= 0 || f.pending == 39) {
                f.bare_start = -1; f.pending = 0; f.pos += 2; continue;
            }
            if f.pending != 0 {
                if f.pending != 3 || !triple { return f.pos; }
                f.pending = 0;
            }
            if f.bare_start >= 0 && (c == 34 || c == 39 || c == '[' || c == '(' || c == '{') { return f.pos; }
        }
        if c == 39 || c == 34 {
            f.quote = if triple { 3 } else { c }; f.pos += if triple { 3 } else { 1 }; continue;
        }
        if c == '(' || c == '[' || c == '{' {
            f.depth++;
            if c == '{' && next == '{' { f.lob = true; f.pos++; }
        } else if c == ')' || c == ']' || c == '}' {
            f.depth--;
            if f.depth <= 0 { return f.pos + 1; }
        } else if f.depth == 0 && f.bare_start < 0 { f.bare_start = i; }
        f.pos++;
    }
    return if final { data.len } else { 0 };
}
