namespace goose_wire_smile;
import std;
import model;
import tape;
import workspace;
import error;
import name_index;
namespace m = goose_wire_model;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;

// Smile 1.0.7, High-level format, Tokens, Resolved Shared String references:
// https://github.com/FasterXML/smile-format-specification/blob/master/smile-specification.md
// The header is authoritative on input. Without one only names can be shared.
// On output the defaults match SmileGenerator.Feature's defaults.
struct Options {
    write_header: bool = true,
    shared_names: bool = true,
    shared_values: bool = false,
    raw_binary: bool = false,
    end_marker: bool = false,
    require_header: bool = false,
    require_end_marker: bool = false,
    reject_duplicates: bool = true
}
fn flags(o: Options) -> u8 {
    var bits: u8 = 0;
    if o.shared_names { bits |= 1; }
    if o.shared_values { bits |= 2; }
    if o.raw_binary { bits |= 4; }
    return bits;
}
fn profile(o: Options, sequence: bool = false, exact: bool = true) -> u64 {
    var bits: u64 = flags(o);
    if o.write_header { bits |= 8; }
    if o.end_marker { bits |= 16; }
    if o.require_header { bits |= 32; }
    if o.require_end_marker { bits |= 64; }
    if o.reject_duplicates { bits |= 128; }
    if sequence { bits |= 256; }
    if !exact { bits |= 512; }
    return bits;
}
let BIG_INTEGER: u8 = 0x26;
let BIG_DECIMAL: u8 = 0x2A;
fn zig(value: i64) -> u64 {
    if value < 0 { return ((~(value as! u64)) << 1) | 1; }
    return (value as u64) << 1;
}
fn unzig(value: u64) -> i64 {
    let magnitude = (value >> 1) as i64;
    return if (value & 1) == 0 { magnitude } else { -1 - magnitude };
}
fn pop_frame(ws: w::DecodeWorkspace&, offset: u64) -> bool {
    ws.frames.pop();
    return w::release_scratch(ws, 30, offset);
}
// Use the same bounded hash/sort policy as other text-keyed wire formats.
// No duplicate index stays live across siblings, even for nested objects.
fn check_names(doc: t::DocumentOwner&, index: u32, ws: w::DecodeWorkspace&, offset: u64, writing: bool) -> bool {
    let object = doc.tokens[index];
    if object.c < 2 { return true; }
    let saved = w::mark(ws);
    if !w::reserve_component(ws, m::MemoryComponent.DuplicateIndexes, object.c * 4, offset) { return false; }
    var key = index + 1;
    while key < object.next {
        if !w::key_work(ws, 1, offset) { return false; }
        if doc.tokens[key].kind != m::TEXT { return w::fail(ws, e::Category.TypeMismatch, offset, "Smile object keys must be text"); }
        ws.indices.push(key);
        key = doc.tokens[doc.tokens[key].next].next;
    }
    let ok = goose_wire_name_index::check(doc, ws, saved.indices, ws.indices.len, offset);
    if !ok && ws.error.category == e::Category.DuplicateField {
        if writing { ws.error.stage = e::Stage.Normalization; }
        else { ws.error.offset = doc.spans[ws.error.token].start; }
    }
    return w::restore(ws, saved) && ok;
}
