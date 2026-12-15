namespace goose_wire_ion;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import number;
import unicode;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace e = goose_wire_error;
namespace n = goose_wire_number;
namespace u = goose_wire_unicode;

// Ion 1.0 type IDs use the binary high nibble. Wire flags retain the Ion
// identity even when several types project to a single tape kind. TAGs are
// unary, ordered outermost first. Each holds the same symbol span as TEXT.
// https://amazon-ion.github.io/ion-docs/docs/spec.html
let DATAGRAM: u8 = 16;
let UNKNOWN: u8 = 17;
let IMPORTED: u8 = 18;
let BVM = "\xe0\x01\x00\xea";
enum Encoding { Auto, Text, Binary }
struct SharedSymbol { text: const u8[:], known: bool = true }
struct SharedTable { name: const u8[:], version: u64, symbols: const SharedSymbol[:] }
let EMPTY_CATALOG: SharedTable[0] = [];
struct Options {
    encoding: Encoding = Encoding.Auto,
    // Read by exact version (or highest version with explicit max_id).
    catalog: const SharedTable[:] = EMPTY_CATALOG,
    // Emit shared imports in this order, before any local symbol definitions.
    imports: const SharedTable[:] = EMPTY_CATALOG
}
struct Entry { start: u64 = 0, size: u64 = 0, known: bool = false }
struct Import {
    name: Entry, version: u64, base: u64, count: u64, table: i64 = -1
}
struct Reader {
    options: Options, pos: i64 = 0, bin: bool = false,
    count: u64 = 0
}
struct Framer {
    pos: i64 = 0, depth: i64 = 0, lob: bool = false,
    quote: u8 = 0, comment: u8 = 0, bare_start: i64 = -1,
    pending: u8 = 0, needed: u64 = 0, length: u64 = 0
}
struct StreamBinding {
    encoding: Encoding = Encoding.Auto, profile: m::DynamicNameProfile = m::DynamicNameProfile.HostSecret, key: u64 = 0
}
fn stream_binding(ws: w::DecodeWorkspace&, encoding: Encoding) -> StreamBinding {
    return StreamBinding { encoding, ws.name_profile, ws.name_binding };
}
root struct Parser {
    state: m::State = m::State.Ready,
    reader: Reader = Reader { Options {} },
    bytes: u8[>..<] = [], locals: Entry[>..<] = [], imports: Import[>..<] = [],
    base: u64 = 9, billed: u64 = 0,
    saved: w::Mark = w::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    buffer: u8[>..<] = [], text: u8[>..<] = [], positions: u64[>..<] = [],
    framer: Framer = Framer {}, width: i64 = 0, origin: u64 = 0,
    head: i64 = 0, ended: bool = false,
    workspace: u64 = 0, generation: u64 = 0, owner: u64 = 0, epoch: u64 = 0,
    limits: m::Limits = m::Limits {}, binding: StreamBinding = StreamBinding {}
}
fn type_name(code: u8) -> const u8[:] {
    match code {
        0 => "null", 1 => "bool", 2 => "int", 3 => "int", 4 => "float",
        5 => "decimal", 6 => "timestamp", 7 => "symbol", 8 => "string", 9 => "clob",
        10 => "blob", 11 => "list", 12 => "sexp", 13 => "struct", _ => "",
    }
}
fn system(id: u64) -> const u8[:] {
    match id {
        1 => "$ion", 2 => "$ion_1_0", 3 => "$ion_symbol_table", 4 => "name",
        5 => "version", 6 => "imports", 7 => "symbols", 8 => "max_id",
        9 => "$ion_shared_symbol_table", _ => "",
    }
}
fn system_id(text: const u8[:]) -> u64 {
    for i in 1..10 { if text == system(i as u64) { return i as u64; } }
    return 0;
}
fn syntax(ws: w::DecodeWorkspace&, r: Reader&, detail: const u8[:]) -> bool {
    return w::fail(ws, e::Category.Syntax, r.pos as u64, detail);
}
fn short_input(ws: w::DecodeWorkspace&, r: Reader&) -> bool {
    return w::fail(ws, e::Category.UnexpectedEnd, r.pos as u64, "incomplete Ion value");
}
fn span(doc: t::DocumentOwner&, token: m::Token) -> const u8[:] {
    return doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn add(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, token: m::Token, start: i64) -> bool {
    var item = token;
    if !t::admit_token_count(doc.tokens.len as u64, 1, ws, start as u64) { return false; }
    item.next = doc.tokens.len as u32 + 1;
    return t::append_span(doc, ws, item, start as u64, r.pos as u64);
}
fn bytes_token(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, start: i64, kind: u8, code: u8, data: const u8[:]) -> bool {
    if (kind == m::TEXT || kind == m::BYTES) && data.len as u64 > ws.limits.string_bytes {
        return w::fail(ws, e::Category.LimitExceeded, start as u64, "Ion string or lob limit exceeded");
    }
    let token = m::Token { kind: kind, flags: code, a: doc.bytes.len as u64, b: data.len as u64 };
    return t::append_bytes(doc, ws, data, start as u64, kind == m::TEXT) && add(doc, ws, r, token, start);
}
fn frame(ws: w::DecodeWorkspace&, r: Reader&, code: u8, index: u32, end: i64, ordered: bool = false) -> bool {
    return w::push_frame(ws, w::Frame { kind: code, state: if ordered { 1 } else { 0 },
        token: index, position: end as u64 }, r.pos as u64);
}
fn close_frame(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&) -> bool {
    let top = ws.frames[ws.frames.len - 1];
    ws.frames.pop();
    doc.tokens[top.token].next = doc.tokens.len as u32;
    doc.tokens[top.token].c = top.count;
    return w::release_scratch(ws, 30, r.pos as u64) && t::close_span(doc, ws, top.token, r.pos as u64);
}
fn increment(ws: w::DecodeWorkspace&, r: Reader&) -> bool {
    let i = ws.frames.len - 1;
    let limit = if ws.frames[i].kind == 13 { ws.limits.members } else { ws.limits.elements };
    if !w::admit_extent(ws, ws.frames[i].count, 1, limit, r.pos as u64, "Ion container limit exceeded") { return false; }
    ws.frames[i].count++;
    return true;
}
fn annotate(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, end: i64) -> bool {
    let index = doc.tokens.len - 1;
    doc.tokens[index].kind = m::TAG;
    if !frame(ws, r, 14, index as u32, end) { return false; }
    ws.frames[ws.frames.len - 1].count = 1;
    return true;
}
fn finish_tags(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&) -> bool {
    while ws.frames.len != 0 && ws.frames[ws.frames.len - 1].kind == 14 {
        if !w::work(ws, 1, r.pos as u64) || !close_frame(doc, ws, r) { return false; }
    }
    return true;
}
fn var_size(value: u64) -> i64 {
    var v = value;
    var size = 1;
    while v >= 128 { size++; v >>= 7; }
    return size;
}
fn put_var<A>(out: A&, value: u64, signed: bool = false, negative: bool = false) {
    var shift = (var_size(value) - 1) * 7;
    if signed && value >> shift >= 64 { shift += 7; }
    var sign: u8 = if negative { 64 } else { 0 };
    while shift > 0 {
        out.push(sign | ((value >> shift) & 127) as u8);
        sign = 0; shift -= 7;
    }
    out.push(sign | 128 | (value & 127) as u8);
}
fn get_var(data: const u8[:], pos: i64&, ws: w::DecodeWorkspace&, offset: u64,
           signed: bool = false) -> u64, bool {
    var value: u64 = 0;
    var mask: u8 = if signed { 63 } else { 127 };
    while pos < data.len {
        if !w::work(ws, 1, offset + pos as u64) { return 0, false; }
        let c = data[pos]; pos++;
        if value > 0xFFFFFFFFFFFFFFFF >> 7 {
            return 0, w::fail(ws, e::Category.Range, offset + pos as u64 - 1, "Ion field exceeds u64");
        }
        value = (value << 7) | (c & mask); mask = 127;
        if c >= 128 { return value, true; }
    }
    return 0, w::fail(ws, e::Category.UnexpectedEnd, offset + pos as u64, "unterminated Ion VarInt");
}
