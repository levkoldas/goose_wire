// https://capnproto.org/encoding#inter-segment-pointers
// Append-only arena: slot/view offsets survive growth. No pointer is patched
// before its complete allocation (including any landing pads) is admitted.
namespace goose_wire_capnproto;
import std;
import binary;
import model;
import error;
import workspace;
import unicode;
import capnproto_view;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;

root struct Builder {
    bytes: u8[>..] = [], segments: Segment[>..<] = [],
    options: Options = Options {}, identity: u64 = 0, owner: u64 = 0, generation: u64 = 0,
    replaced: bool = false
}
fn mutable(b: Builder&, owner: u64, ws: w::DecodeWorkspace&) -> bool {
    if owner == 0 || b.identity != owner || b.owner != ws.identity || b.generation != ws.generation || ws.state != m::State.Active {
        return misuse(ws, "stale Cap'n Proto builder handle");
    }
    return step(ws, 0);
}
fn grow(b: Builder&, words: u64, new_segments: u32, ws: w::DecodeWorkspace&) -> bool {
    let at = b.bytes.len;
    if !m::within(b.segments.len as u64, new_segments, b.options.max_segments) || words > 0x20000001 ||
       !m::within(at as u64, words * 8, 0x7FFFFFFFFFFFFFFF) {
        return limited(ws, at, "Cap'n Proto arena or segment count limit exceeded");
    }
    let size = words * 8;
    let tables = new_segments as u64 * 16;
    if !w::work(ws, words, at as u64) || !w::reserve(ws, tables, at as u64) { return false; }
    if !w::reserve_component(ws, m::MemoryComponent.ByteSpool, size, at as u64) {
        w::release_scratch(ws, tables, at as u64);
        return false;
    }
    let end = at + size as i64;
    while b.bytes.len < end {
        let length = min(256, end - b.bytes.len);
        b.bytes.resize(b.bytes.len + length, 0);
        if !w::cancellation_probe(ws, length as u64, at as u64) {
            b.bytes.resize(at, 0);
            w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, size, at as u64);
            w::release_scratch(ws, tables, at as u64);
            return false;
        }
    }
    return true;
}
fn init_arena(b: Builder&, ws: w::DecodeWorkspace&, options: Options) -> bool {
    if b.identity != 0 { return misuse(ws, "finish or discard previous builder first"); }
    let id = m::issue_identity();
    if id == 0 { return misuse(ws, "builder identity exhausted"); }
    b.options = options;
    if !grow(b, 1, 1, ws) { return false; }
    b.identity = id; b.owner = ws.identity; b.generation = ws.generation;
    b.segments.push(Segment { 0, 8 }); b.replaced = false;
    return true;
}
fn begin(b: Builder&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    return start_operation(ws, options) && init_arena(b, ws, options);
}
fn discard(b: Builder&, ws: w::DecodeWorkspace&) -> bool {
    if b.identity == 0 || b.owner != ws.identity || b.generation != ws.generation { return misuse(ws, "stale builder"); }
    let size = b.bytes.len as u64; let count = b.segments.len as u64;
    b.bytes.resize(0, 0); b.segments.resize(0, Segment { 0, 0 }); b.identity = 0;
    return w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, size, 0) && w::release_scratch(ws, count * 16, 0);
}
fn root_slot(b: Builder&) -> Slot { Slot { b.identity, 0, 0, 0 } }
fn writable(b: Builder&, slot: Slot, ws: w::DecodeWorkspace&) -> bool {
    if !mutable(b, slot.owner, ws) { return false; }
    if slot.segment >= b.segments.len || slot.at % 8 != 0 || !contains(b.segments[slot.segment], slot.at, 8) {
        return misuse(ws, "invalid pointer slot");
    }
    return true;
}
fn patch(b: Builder&, slot: Slot, word: u64) {
    // Unreachable old objects must not leak into serialized output. finish()
    // compacts the live tree if a previously non-null slot was overwritten.
    if binary::u64le(b.bytes, slot.at) != 0 { b.replaced = true; }
    store_le(b.bytes, slot.at, word);
}
fn clear(b: Builder&, slot: Slot, ws: w::DecodeWorkspace&) -> bool {
    if !writable(b, slot, ws) { return false; }
    patch(b, slot, 0);
    return true;
}
fn set_capability(b: Builder&, slot: Slot, index: u32, ws: w::DecodeWorkspace&) -> bool {
    if !writable(b, slot, ws) || !depth_ok(slot.depth, b.options, slot.at, ws) { return false; }
    if index >= b.options.capability_count { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, slot.at as u64, "capability index outside table"); }
    patch(b, slot, 3 | (index as u64 << 32));
    return true;
}
fn allocate(b: Builder&, slot: Slot, tag: u64, words: u64, ws: w::DecodeWorkspace&) -> View, bool {
    if !writable(b, slot, ws) || !depth_ok(slot.depth, b.options, slot.at, ws) { return View {}, false; }
    if words > 0x1FFFFFFF { return View {}, limited(ws, slot.at, "object exceeds maximum segment size"); }
    var view = View { owner: b.identity, segment: slot.segment, depth: slot.depth + 1, at: b.bytes.len };
    if words == 0 && tag == 0 {
        patch(b, slot, 0xFFFFFFFC); view.at = slot.at;
        return view, true;
    }
    let src = b.segments[slot.segment];
    // A zero-word list can always live one past the source segment's
    // content. Never make a double-far reference to a zero-byte segment:
    // stream readers may represent such a segment as absent.
    if words == 0 {
        view.at = src.end;
        patch(b, slot, tag | (((src.end - slot.at - 8) / 8) as u64 << 2));
        return view, true;
    }
    let local = slot.segment == b.segments.len - 1 &&
        (b.options.raw || (src.end - src.start) as u64 / 8 + words <= b.options.segment_words);
    if local {
        if (src.end - src.start) as u64 / 8 + words > 0x1FFFFFFF { return View {}, limited(ws, slot.at, "segment too large"); }
        if !grow(b, words, 0, ws) { return View {}, false; }
        b.segments[slot.segment].end = b.bytes.len;
        patch(b, slot, tag | (((view.at - slot.at - 8) / 8) as u64 << 2));
    } else {
        let first = b.segments.len as u32;
        let landing = b.bytes.len;
        if b.options.double_far || words == 0x1FFFFFFF {
            if !grow(b, words + 2, 2, ws) { return View {}, false; }
            view.segment = first + 1; view.at = landing + 16;
            b.segments.push(Segment { landing, view.at });
            b.segments.push(Segment { view.at, b.bytes.len });
            store_le(b.bytes, landing, (view.segment as u64 << 32) | 2);
            store_le(b.bytes, landing + 8, tag);
            patch(b, slot, (first as u64 << 32) | 6);
        } else {
            // Several siblings in a full segment can share the next
            // segment, each landing immediately before its own object.
            let last = b.segments[first - 1];
            let used = ((last.end - last.start) / 8) as u64;
            let reuse = used + 1 + words <= b.options.segment_words;
            if !grow(b, words + 1, if reuse { 0 } else { 1 }, ws) { return View {}, false; }
            view.at = landing + 8;
            var offset: u64 = 0;
            if reuse {
                view.segment = first - 1;
                b.segments[view.segment].end = b.bytes.len;
                offset = used;
            } else {
                view.segment = first;
                b.segments.push(Segment { landing, b.bytes.len });
            }
            store_le(b.bytes, landing, tag);
            patch(b, slot, (view.segment as u64 << 32) | (offset << 3) | 2);
        }
    }
    return view, true;
}
fn layout_tag(layout: Layout) -> u64 { (layout.data as u64 << 32) | (layout.pointers as u64 << 48) }
fn init_struct(b: Builder&, slot: Slot, layout: Layout, ws: w::DecodeWorkspace&) -> View, bool {
    let value, ok = allocate(b, slot, layout_tag(layout), layout.data as u64 + layout.pointers, ws);
    if !ok { return View {}, false; }
    var result = value; result.kind = Kind.Struct;
    result.data_bits = layout.data as u32 * 64; result.pointers = layout.pointers;
    return result, true;
}
fn init_list(b: Builder&, slot: Slot, code: u8, count: u32, ws: w::DecodeWorkspace&, layout: Layout = Layout {}) -> View, bool {
    if code > COMPOSITE || (code != COMPOSITE && layout != Layout {}) { return View {}, misuse(ws, "invalid list layout"); }
    if (code != BYTE && count > ws.limits.elements) || count > 0x3FFFFFFF { return View {}, limited(ws, slot.at, "list element limit exceeded"); }
    var encoded = count as u64; var words = list_words(code, count);
    if code == COMPOSITE {
        encoded = (layout.data as u64 + layout.pointers) * count;
        words = encoded + 1;
    }
    if encoded > 0x1FFFFFFF { return View {}, limited(ws, slot.at, "list size exceeds 29 bits"); }
    let tag = 1 | (code as u64 << 32) | (encoded << 35);
    let value, ok = allocate(b, slot, tag, words, ws);
    if !ok { return View {}, false; }
    var result = value; result.kind = Kind.List; result.count = count; result.code = code;
    if code == COMPOSITE {
        store_le(b.bytes, result.at, layout_tag(layout) | (count as u64 << 2));
        result.at += 8; result.data_bits = layout.data as u32 * 64; result.pointers = layout.pointers;
    } else {
        result.data_bits = element_bits(code);
        if code == POINTER { result.pointers = 1; }
    }
    return result, true;
}
fn set_bits(b: Builder&, value: View, offset: u32, width: u32, data: u64, ws: w::DecodeWorkspace&, defaults: u64 = 0) -> bool {
    if !mutable(b, value.owner, ws) { return false; }
    if !valid_width(width) || defaults > mask(width) || data > mask(width) {
        return w::fail(ws, goose_wire_error::Category.Range, 0, "scalar value or default exceeds field width");
    }
    let bit = offset as u64 * width;
    if value.segment >= b.segments.len || !((value.kind == Kind.Struct && bit + width <= value.data_bits) ||
       (value.kind == Kind.List && value.code == BIT && width == 1 && offset < value.count)) {
        return misuse(ws, "scalar field outside builder layout");
    }
    if width == 0 { return true; }
    let length = max(1, width / 8) as i64;
    if !contains(b.segments[value.segment], value.at, (bit / 8) as i64 + length) { return misuse(ws, "invalid mutable data view"); }
    let at = value.at + (bit / 8) as i64;
    if width == 1 {
        let flag = 1 as u8 << (bit % 8);
        if data != defaults { b.bytes[at] |= flag; } else { b.bytes[at] &= ~flag; }
    } else { store_le(b.bytes, at, data ^ defaults, length); }
    return true;
}
fn set_list_bits(b: Builder&, list: View, index: u32, data: u64, ws: w::DecodeWorkspace&) -> bool {
    if list.code == BIT { return set_bits(b, list, index, 1, data, ws); }
    if list.code >= POINTER { return mismatch(ws, "expected a primitive list"); }
    let item, ok = element(list, index, ws);
    return ok && set_bits(b, item, 0, item.data_bits, data, ws);
}
fn copy_bytes(b: Builder&, at: i64, data: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    if !binary::range_ok(b.bytes, at, data.len) { return misuse(ws, "invalid copy destination"); }
    var i: i64 = 0;
    while i < data.len {
        let end = i + min(256, data.len - i);
        if !step(ws, at + i, (end - i) as u64) { return false; }
        for j in i..end { b.bytes[at + j] = data[j]; }
        i = end;
    }
    return true;
}
fn set_blob(b: Builder&, slot: Slot, data: const u8[:], text: bool, ws: w::DecodeWorkspace&) -> bool {
    let size = data.len as u64 + (if text { 1 as u64 } else { 0 });
    if data.len as u64 > ws.limits.string_bytes || size > 0x1FFFFFFF { return limited(ws, slot.at, "blob length exceeds limit"); }
    if text && !goose_wire_unicode::validate_text(data, ws) { return false; }
    let view, ok = init_list(b, slot, BYTE, size as u32, ws);
    return ok && copy_bytes(b, view.at, data, ws);
}
fn emit_arena(b: Builder&, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !mutable(b, b.identity, ws) { return false; }
    if !b.options.raw {
        let size = header_bytes(b.segments.len as u32);
        if !w::reserve(ws, size as u64, 0) { return false; }
        var table: u8[>..<] = [];
        var ok = true;
        for segment, i in b.segments {
            if !step(ws, i) { ok = false; break; }
            table.resize((i + 2) * 4, 0);
            store_le(table, (i + 1) * 4, ((segment.end - segment.start) / 8) as u64, 4);
        }
        if ok {
            table.resize(size, 0);
            store_le(table, 0, (b.segments.len - 1) as u64, 4);
            ok = emit_block(out, table, b.options.packed, ws);
        }
        if !w::release_scratch(ws, size as u64, 0) || !ok { return false; }
    }
    if !b.options.packed { return emit(out, b.bytes, ws); }
    for segment in b.segments {
        if !emit_block(out, b.bytes[segment.start..segment.end], true, ws) { return false; }
    }
    return true;
}
