namespace goose_wire_ion;
import std;
import binary;
import model;
import workspace;
import error;
import ion_types;
import tape;
import unicode;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace u = goose_wire_unicode;
namespace t = goose_wire_tape;

// UTF-8 is the usual zero-copy path. The Ion text corpus also includes
// BOM-less UTF-16BE and UTF-32BE. Ion syntax always starts with ASCII;
// apply RFC 4627 §3 octet-pattern discrimination, and also accept BOMs.
// https://www.rfc-editor.org/rfc/rfc4627#section-3
fn text_width(data: const u8[:]) -> i64 {
    if data.len >= 4 {
        if data[..4] == "\x00\x00\xfe\xff" || data[0] == 0 && data[1] == 0 && data[2] == 0 && data[3] != 0 { return 4; }
        if data[..4] == "\xff\xfe\x00\x00" || data[0] != 0 && data[1] == 0 && data[2] == 0 && data[3] == 0 { return -4; }
    }
    if data.len >= 2 {
        if data[..2] == "\xfe\xff" || data[0] == 0 && data[1] != 0 { return 2; }
        if data[..2] == "\xff\xfe" || data[0] != 0 && data[1] == 0 { return -2; }
    }
    return 1;
}
// positions includes a terminal source offset. In pull mode a split code
// unit or UTF-16 surrogate pair remains in the byte spool until next feed.
fn wide_text(data: const u8[:], width: i64, out: Parser&, ws: w::DecodeWorkspace&, final: bool = true) -> bool {
    var origin: u64 = 0;
    if out.positions.len == 0 {
        if !w::reserve(ws, 8, 0) { return false; }
    } else {
        origin = out.positions[out.positions.len-1];
        out.positions.pop();
    }
    var i = 0;
    while i < data.len {
        let at = origin + i as u64;
        if !w::work(ws, 1, at) { return false; }
        if data.len - i < abs(width) {
            if !final { break; }
            return w::fail(ws, e::Category.UnexpectedEnd, at, "truncated Ion code unit");
        }
        var cp: u32 = if width == 4 { binary::u32be(data, i) } else if width == -4 { binary::u32le(data, i) }
            else if width == 2 { binary::u16be(data, i) } else { binary::u16le(data, i) };
        i += abs(width);
        if abs(width) == 2 && cp >= 0xD800 && cp <= 0xDBFF {
            if data.len - i < 2 {
                if !final { i -= 2; break; }
                return w::fail(ws, e::Category.UnexpectedEnd, at, "truncated surrogate pair");
            }
            let low = if width == 2 { binary::u16be(data, i) } else { binary::u16le(data, i) };
            if low < 0xDC00 || low > 0xDFFF { return w::fail(ws, e::Category.InvalidText, at, "invalid low surrogate"); }
            cp = 0x10000 + ((cp - 0xD800) << 10) + low - 0xDC00;
            i += 2;
        }
        var utf: u8[..4] = [];
        if !u::append_scalar(utf, cp) { return w::fail(ws, e::Category.InvalidText, at, "invalid Ion Unicode scalar"); }
        if !w::admit_native_bytes(ws, out.text.len as u64, utf.len as u64 + 1, at) ||
           !w::reserve(ws, utf.len as u64 * 9, at) { return false; }
        out.text.append(utf);
        for j in utf.len { out.positions.push(at); }
    }
    out.positions.push(origin + i as u64);
    return true;
}
fn transcode(p: Parser&, ws: w::DecodeWorkspace&, final: bool) -> bool {
    if p.buffer.len == 0 { return true; }
    if !wide_text(p.buffer, p.width, p, ws, final) { return false; }
    let offset = p.positions[p.positions.len-1];
    let pending = (ws.accounting.input_bytes - offset) as i64;
    let consumed = p.buffer.len - pending;
    if consumed == 0 { return true; }
    for i in pending { p.buffer[i] = p.buffer[consumed+i]; }
    p.buffer.resize(pending, 0);
    return w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, consumed as u64, offset);
}
fn map_spans(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, positions: const u64[:], origin: u64) -> bool {
    for i in doc.spans.len {
        if !w::work(ws, 1, origin) { return false; }
        let source = doc.spans[i];
        if positions.len != 0 {
            doc.spans[i] = t::SourceSpan { positions[source.start as i64], positions[source.end as i64] };
        } else { doc.spans[i] = t::SourceSpan { origin + source.start, origin + source.end }; }
    }
    return true;
}
