// https://capnproto.org/encoding#object-encoding and #security-considerations
// Compare https://github.com/capnproto/capnproto-rust/blob/master/capnp/src/private/layout.rs
// (follow_fars, read_list_pointer, amplified_read). Bounds precede every load,
// including double-far targets and inline-composite tag words.
namespace goose_wire_capnproto;
import std;
import binary;
import model;
import workspace;
import error;
import unicode;
import capnproto_frame;

// The caller must keep the input immutable, including through aliases, until
// close(). Views and slots are offsets, never host addresses. A fresh identity
// per opening prevents old handles from being used after reuse.
root struct Reader {
    input: const u8[:],
    segments: Segment[>..<] = [],
    options: Options = Options {},
    remaining: u64 = 0,
    identity: u64 = 0, owner: u64 = 0, generation: u64 = 0
}
enum Kind { Null, Struct, List, Capability }
let VOID: u8 = 0;
let BIT: u8 = 1;
let BYTE: u8 = 2;
let TWO: u8 = 3;
let FOUR: u8 = 4;
let EIGHT: u8 = 5;
let POINTER: u8 = 6;
let COMPOSITE: u8 = 7;
struct Layout { data: u16 = 0, pointers: u16 = 0 }
struct View {
    owner: u64 = 0, kind: Kind = Kind.Null,
    segment: u32 = 0, at: i64 = 0, depth: u32 = 0,
    data_bits: u32 = 0, pointers: u16 = 0,
    code: u8 = 0, count: u32 = 0, capability: u32 = 0
}
struct Slot { owner: u64, segment: u32, at: i64, depth: u32 }
fn indexed(r: Reader&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    if r.identity != 0 { return misuse(ws, "reader must be closed before reopening"); }
    var n: u32 = 1;
    var start: i64 = 0;
    if options.raw {
        if r.input.len < 8 || r.input.len % 8 != 0 { return truncated(ws, r.input.len); }
        if r.input.len / 8 > 0x1FFFFFFF { return limited(ws, 0, "raw segment too large"); }
    } else {
        let count, valid = header(r.input, options, ws);
        if !valid { return false; }
        n = count; start = header_bytes(n);
        if start > r.input.len { return truncated(ws, r.input.len); }
    }
    if !goose_wire_workspace::reserve_array(ws, n, 16, 0) { return false; }
    var ok = true;
    for i in n as i64 {
        var end = r.input.len;
        if !options.raw {
            let next, read = segment_end(r.input, i, start, ws);
            if !read { ok = false; break; }
            end = next;
        }
        if end > r.input.len { ok = truncated(ws, r.input.len); break; }
        r.segments.push(Segment { start, end });
        start = end;
    }
    if ok && start != r.input.len { ok = invalid(ws, start, "trailing bytes after message"); }
    if ok {
        r.identity = goose_wire_model::issue_identity();
        if r.identity == 0 { ok = misuse(ws, "reader identity exhausted"); }
    }
    if !ok {
        r.segments.resize(0, Segment { 0, 0 });
        goose_wire_workspace::release_scratch(ws, n as u64 * 16, 0);
        return false;
    }
    r.options = options; r.remaining = options.traversal_words;
    r.owner = ws.identity; r.generation = ws.generation;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn open(r: Reader&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !start_operation(ws, options) { return false; }
    if options.packed { return misuse(ws, "use unpack or feed before opening a packed image"); }
    return goose_wire_workspace::admit_input(ws, r.input.len as u64, 0) && indexed(r, ws, options);
}
fn open_stream(r: Reader&, s: Stream&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !s.complete || s.owner != ws.identity || s.generation != ws.generation || r.input.len != s.bytes.len ||
       s.options != s.bound_options || s.limits != ws.limits ||
       r.input.len == 0 || r.input[0] .!= s.bytes[0] || ws.state != goose_wire_model::State.Complete {
        return misuse(ws, "reader must borrow this completed stream image");
    }
    return indexed(r, ws, s.options);
}
fn close(r: Reader&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if r.identity == 0 || r.owner != ws.identity || r.generation != ws.generation { return misuse(ws, "stale reader"); }
    let size = r.segments.len as u64 * 16;
    r.identity = 0; r.segments.resize(0, Segment { 0, 0 });
    return goose_wire_workspace::release_scratch(ws, size, 0);
}
fn live(r: Reader&, id: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if id == 0 || r.identity != id || r.owner != ws.identity || r.generation != ws.generation { return misuse(ws, "stale Cap'n Proto view"); }
    return step(ws, 0);
}
fn contains(segment: Segment, at: i64, size: i64) -> bool {
    at >= segment.start && at <= segment.end && size >= 0 && size <= segment.end - at
}
fn element_bits(code: u8) -> u32 {
    if code == BIT { return 1; }
    if code >= BYTE && code <= EIGHT { return 8 as u32 << (code - BYTE); }
    return 0;
}
fn list_words(code: u8, count: u32) -> u64 {
    if code == POINTER { return count; }
    return (count as u64 * element_bits(code) + 63) / 64;
}
fn stride(value: View) -> i64 { value.data_bits as i64 / 8 + value.pointers as i64 * 8 }
fn charge(r: Reader&, words: u64, at: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if words > r.remaining { return limited(ws, at, "Cap'n Proto traversal limit exceeded"); }
    r.remaining -= words;
    return true;
}
fn depth_ok(depth: u32, options: Options, at: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if depth >= min(options.nesting_limit, ws.limits.depth) { return limited(ws, at, "pointer nesting limit exceeded"); }
    ws.accounting.max_depth = max(ws.accounting.max_depth, depth + 1);
    return true;
}
fn far_target(r: Reader&, word: u64, size: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> u32, i64, bool {
    let segment = (word >> 32) as u32;
    if segment >= r.segments.len { return 0, 0, invalid(ws, 0, "far segment ID outside table"); }
    let entry = r.segments[segment];
    let offset = ((word >> 3) & 0x1FFFFFFF) as i64 * 8;
    if offset > entry.end - entry.start || size > entry.end - entry.start - offset {
        return 0, 0, invalid(ws, entry.start, "far pointer escapes segment");
    }
    return segment, entry.start + offset, true;
}
fn follow(r: Reader&, slot: Slot, ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    let none = View { owner: r.identity, depth: slot.depth };
    if !live(r, slot.owner, ws) { return none, false; }
    var seg = slot.segment; var at = slot.at;
    if seg >= r.segments.len || !contains(r.segments[seg], at, 8) || at % 8 != 0 { return none, misuse(ws, "invalid pointer slot"); }
    var word = binary::u64le(r.input, at);
    if word == 0 { return none, true; }
    if !depth_ok(slot.depth, r.options, at, ws) { return none, false; }
    var value = View { owner: r.identity, depth: slot.depth + 1 };
    var direct = false;
    if word & 3 == 2 {
        let double = word & 4 != 0;
        let size: i64 = if double { 16 } else { 8 };
        let pad_seg, landing, ok = far_target(r, word, size, ws);
        if !ok || !charge(r, (size / 8) as u64, at, ws) { return none, false; }
        word = binary::u64le(r.input, landing);
        seg = pad_seg; at = landing;
        if double {
            if word & 7 != 2 { return none, invalid(ws, landing, "double-far pad must start with a single far pointer"); }
            let target_seg, target, valid = far_target(r, word, 0, ws);
            if !valid { return none, false; }
            seg = target_seg; at = target; direct = true;
            word = binary::u64le(r.input, landing + 8);
            if word & 0xFFFFFFFC != 0 { return none, invalid(ws, landing + 8, "nonzero double-far tag offset"); }
        }
        if word & 3 >= 2 { return none, invalid(ws, landing, "invalid far landing pad tag"); }
    }
    if word & 3 == 3 {
        if word & 0xFFFFFFFF != 3 { return none, invalid(ws, at, "reserved other pointer kind"); }
        if word >> 32 >= r.options.capability_count { return none, invalid(ws, at, "capability outside table"); }
        value.kind = Kind.Capability; value.capability = (word >> 32) as u32;
        return value, charge(r, 1, at, ws);
    }
    let region = r.segments[seg];
    if !direct {
        let relative = at - region.start + 8 + ((word as! i32 >> 2) as i64) * 8;
        if relative < 0 || relative > region.end - region.start { return none, invalid(ws, at, "relative pointer escapes segment"); }
        at = region.start + relative;
    }
    value.at = at; value.segment = seg;
    var words: u64 = 0; var virtual_words: u64 = 0;
    if word & 3 == 0 {
        value.kind = Kind.Struct;
        value.data_bits = ((word >> 32) & 65535) as u32 * 64;
        value.pointers = (word >> 48) as u16;
        words = (stride(value) / 8) as u64;
    } else {
        value.kind = Kind.List;
        value.code = ((word >> 32) & 7) as u8;
        value.count = (word >> 35) as u32;
        if value.code == COMPOSITE {
            words = value.count as u64 + 1;
            if !contains(region, at, words as i64 * 8) { return none, invalid(ws, at, "inline-composite extent escapes segment"); }
            let tag = binary::u64le(r.input, at);
            if tag & 3 != 0 { return none, invalid(ws, at, "inline-composite tag is not a struct"); }
            value.at += 8;
            value.count = ((tag >> 2) & 0x3FFFFFFF) as u32;
            value.data_bits = ((tag >> 32) & 65535) as u32 * 64;
            value.pointers = (tag >> 48) as u16;
            if value.count * (stride(value) / 8) as u64 > words - 1 {
                return none, invalid(ws, at, "struct list elements exceed declared word count");
            }
        } else {
            value.data_bits = element_bits(value.code);
            if value.code == POINTER { value.pointers = 1; }
            words = list_words(value.code, value.count);
        }
        if value.data_bits == 0 && value.pointers == 0 { virtual_words = value.count; }
        if value.code != BYTE && value.count > ws.limits.elements { return none, limited(ws, at, "list element limit exceeded"); }
    }
    if !contains(region, at, words as i64 * 8) { return none, invalid(ws, at, "object escapes segment"); }
    if !charge(r, max(1, words + virtual_words), at, ws) { return none, false; }
    return value, true;
}
fn root(r: Reader&, ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    if r.segments.len == 0 { return View {}, misuse(ws, "unopened reader"); }
    return follow(r, Slot { r.identity, 0, r.segments[0].start, 0 }, ws);
}
// A message root has struct type and no field-specific default. Resolve a
// null root as the default struct only for schema defaults and canonical
// messages. Raw pointer views and ordinary copies retain the original null.
fn message_root(r: Reader&, ws: goose_wire_workspace::DecodeWorkspace&, defaults: bool) -> View, bool {
    let value, ok = root(r, ws);
    if !ok || !defaults || value.kind != Kind.Null { return value, ok; }
    let at = r.segments[0].start;
    if !depth_ok(0, r.options, at, ws) || !charge(r, 1, at, ws) { return View {}, false; }
    return View { owner: r.identity, kind: Kind.Struct, at: at, depth: 1 }, true;
}
fn pointer_slot(value: View, index: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> Slot, bool {
    let bad = Slot { 0, 0, 0, 0 };
    if value.kind != Kind.Struct || index >= value.pointers || value.at < 0 ||
       value.at > 0x7FFFFFFFFFFFFFFF - stride(value) { return bad, misuse(ws, "pointer index outside struct"); }
    return Slot { value.owner, value.segment, value.at + value.data_bits as i64 / 8 + index as i64 * 8, value.depth }, true;
}
fn pointer(r: Reader&, value: View, index: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    if !live(r, value.owner, ws) { return View {}, false; }
    if value.kind == Kind.Null || (value.kind == Kind.Struct && index >= value.pointers) {
        return View { owner: r.identity, depth: value.depth }, true;
    }
    let slot, ok = pointer_slot(value, index, ws);
    if !ok { return View {}, false; }
    return follow(r, slot, ws);
}
// Upgrade rules: primitives and pointer lists are a sequence of short structs;
// inline-composite lists expose their first field to older readers. Bit lists
// are not subject to either conversion.
fn element(list: View, index: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    if list.count > ws.limits.elements { return View {}, limited(ws, list.at, "list element limit exceeded"); }
    if list.kind != Kind.List || list.code == BIT || index >= list.count || list.at < 0 ||
       list.at > 0x7FFFFFFFFFFFFFFF - stride(list) * index {
        return View {}, misuse(ws, "invalid list element or bit-list upgrade");
    }
    return View { owner: list.owner, kind: Kind.Struct, segment: list.segment,
        at: list.at + stride(list) * index, depth: list.depth,
        data_bits: list.data_bits, pointers: list.pointers }, step(ws, list.at);
}
fn list_pointer(r: Reader&, list: View, index: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    let item, ok = element(list, index, ws);
    if !ok { return View {}, false; }
    if item.pointers == 0 { return View {}, mismatch(ws, "expected list of pointers"); }
    return pointer(r, item, 0, ws);
}
fn mask(width: u32) -> u64 {
    if width == 64 { return 0xFFFFFFFFFFFFFFFF; }
    return (1 as u64 << width) - 1;
}
fn valid_width(width: u32) -> bool { width == 0 || width == 1 || width == 8 || width == 16 || width == 32 || width == 64 }
// Slot offsets use schema.capnp units (multiples of the field width).
fn bits(r: Reader&, value: View, offset: u32, width: u32, ws: goose_wire_workspace::DecodeWorkspace&, defaults: u64 = 0) -> u64, bool {
    if !live(r, value.owner, ws) { return 0, false; }
    if !valid_width(width) || defaults > mask(width) { return 0, misuse(ws, "invalid scalar field width or default"); }
    let bit = offset as u64 * width;
    if value.kind == Kind.Null || width == 0 { return defaults, true; }
    if value.kind == Kind.Struct {
        if bit + width > value.data_bits { return defaults, true; }
    } else if value.kind != Kind.List || value.code != BIT || width != 1 || offset >= value.count {
        return 0, mismatch(ws, "expected struct data or bit list");
    }
    let length = max(1, width / 8) as i64;
    if value.segment >= r.segments.len || !contains(r.segments[value.segment], value.at, (bit / 8) as i64 + length) {
        return 0, misuse(ws, "invalid data view");
    }
    let at = value.at + (bit / 8) as i64;
    if width == 1 { return ((r.input[at] >> (bit % 8)) & 1) ^ defaults, true; }
    if width == 8 { return r.input[at] ^ defaults, true; }
    if width == 16 { return binary::u16le(r.input, at) ^ defaults, true; }
    if width == 32 { return binary::u32le(r.input, at) ^ defaults, true; }
    return binary::u64le(r.input, at) ^ defaults, true;
}
fn list_bits(r: Reader&, list: View, index: u32, width: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if list.code == BIT && width == 1 { return bits(r, list, index, 1, ws); }
    if width == 1 || width > list.data_bits { return 0, mismatch(ws, "incompatible primitive list"); }
    let item, ok = element(list, index, ws);
    if !ok { return 0, false; }
    return bits(r, item, 0, width, ws);
}
fn blob(r: Reader&, value: View, text: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    if !live(r, value.owner, ws) { return "", false; }
    if value.kind == Kind.Null { return "", true; }
    if value.kind != Kind.List || value.code != BYTE || value.segment >= r.segments.len ||
       !contains(r.segments[value.segment], value.at, value.count) {
        return "", mismatch(ws, "expected a byte list");
    }
    var length = value.count as i64;
    if text {
        if length == 0 || r.input[value.at + length - 1] != 0 {
            return "", goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, value.at as u64, "Text requires a trailing NUL");
        }
        length--;
    }
    if length as u64 > ws.limits.string_bytes { return "", limited(ws, value.at, "blob too large"); }
    let data = r.input[value.at..value.at + length];
    if text && !goose_wire_unicode::validate_text(data, ws, value.at as u64) { return "", false; }
    return data, true;
}
