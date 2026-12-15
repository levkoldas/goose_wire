// https://capnproto.org/encoding#canonicalization
// Preorder copy uses one cursor per open pointer section, not per sibling.
// Thus a huge list of pointers doesn't require a huge traversal stack.
namespace goose_wire_capnproto;
import std;
import binary;
import model;
import workspace;
import error;
import capnproto_builder;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;

struct CopyCursor { src: View, dst: View, index: u32 = 0, pointer: u32 = 0 }
fn records(value: View) -> u32 { if value.kind == Kind.List { value.count } else { 1 } }
fn record(value: View, index: u32) -> View {
    var item = value;
    item.kind = Kind.Struct; item.at += stride(value) * index;
    return item;
}
fn trim_layout(r: Reader&, value: View, ws: w::DecodeWorkspace&) -> Layout, bool {
    var layout = Layout {};
    let data = (value.data_bits / 64) as u16;
    for i in records(value) {
        if layout.data == data && layout.pointers == value.pointers { break; }
        if !step(ws, value.at) { return Layout {}, false; }
        let start = value.at + stride(value) * i;
        var n = data;
        while n > layout.data {
            let at = start + (n as i64 - 1) * 8;
            if !step(ws, at) { return Layout {}, false; }
            if binary::u64le(r.input, at) != 0 { layout.data = n; break; }
            n--;
        }
        n = value.pointers;
        while n > layout.pointers {
            let at = start + (data as i64 + n - 1) * 8;
            if !step(ws, at) { return Layout {}, false; }
            if binary::u64le(r.input, at) != 0 { layout.pointers = n; break; }
            n--;
        }
    }
    return layout, true;
}
fn copy_object(r: Reader&, src: View, b: Builder&, slot: Slot, canonical: bool,
               stack: CopyCursor[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !live(r, src.owner, ws) { return false; }
    if src.kind == Kind.Null { return clear(b, slot, ws); }
    if src.kind == Kind.Capability {
        if canonical { return w::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "capability table references have no canonical encoding"); }
        return set_capability(b, slot, src.capability, ws);
    }
    if src.segment >= r.segments.len || src.data_bits > 65535 * 64 ||
       !contains(r.segments[src.segment], src.at, stride(src) * records(src)) { return misuse(ws, "invalid source object"); }
    var layout = Layout {};
    let structs = src.kind == Kind.Struct || src.code == COMPOSITE;
    if structs {
        if src.data_bits % 64 != 0 { return mismatch(ws, "cannot copy an upgraded list element as an independent wire struct"); }
        layout = Layout { (src.data_bits / 64) as u16, src.pointers };
        if canonical {
            let trimmed, ok = trim_layout(r, src, ws);
            if !ok { return false; }
            layout = trimmed;
        }
    }
    var dst = View {};
    if src.kind == Kind.Struct {
        let result, ok = init_struct(b, slot, layout, ws);
        if !ok { return false; }
        dst = result;
    } else {
        let result, ok = init_list(b, slot, src.code, src.count, ws, layout);
        if !ok { return false; }
        dst = result;
    }
    if !structs && src.code != POINTER {
        // Clear spare high bits as well as any byte padding in the final word.
        let bits_used = src.count as u64 * element_bits(src.code);
        let bytes = ((bits_used + 7) / 8) as i64;
        if !contains(r.segments[src.segment], src.at, bytes) { return misuse(ws, "invalid primitive list extent"); }
        if !copy_bytes(b, dst.at, r.input[src.at..src.at + bytes], ws) { return false; }
        if bits_used % 8 != 0 { b.bytes[dst.at + bytes - 1] &= mask((bits_used % 8) as u32) as u8; }
        return true;
    }
    if dst.data_bits != 0 {
        for i in records(dst) {
            let at = src.at + stride(src) * i;
            if !copy_bytes(b, dst.at + stride(dst) * i, r.input[at..at + dst.data_bits as i64 / 8], ws) { return false; }
        }
    }
    if dst.pointers != 0 && records(dst) != 0 {
        if !w::admit_depth(ws, stack.len as u64, 1, src.at as u64) || !w::reserve(ws, 104, src.at as u64) { return false; }
        stack.push(CopyCursor { src, dst });
    }
    return true;
}
fn copy_tree(r: Reader&, value: View, b: Builder&, target: Slot, canonical: bool, ws: w::DecodeWorkspace&) -> bool {
    var stack: CopyCursor[>..<] = [];
    var ok = copy_object(r, value, b, target, canonical, stack, ws);
    while ok && stack.len != 0 {
        let index = stack.len - 1;
        let frame = stack[index];
        if frame.index == records(frame.dst) {
            stack.pop();
            ok = w::release_scratch(ws, 104, 0);
            continue;
        }
        stack[index].pointer++;
        if stack[index].pointer == frame.dst.pointers { stack[index].pointer = 0; stack[index].index++; }
        let src, read = pointer(r, record(frame.src, frame.index), frame.pointer, ws);
        if !read { ok = false; break; }
        let slot, valid = pointer_slot(record(frame.dst, frame.index), frame.pointer, ws);
        ok = valid && copy_object(r, src, b, slot, canonical, stack, ws);
    }
    return w::release_scratch(ws, stack.len as u64 * 104, 0) && ok;
}
// A cancelled emission can have reserved a whole block but copied only a
// prefix. Roll back its entire live reservation, not just out.len - start.
fn rollback(out: u8[>..<]&, start: i64, retained: u64, ws: w::DecodeWorkspace&) -> bool {
    out.resize(start, 0);
    w::release_result(ws, ws.accounting.result_bytes - retained, 0);
    return false;
}
fn copy_message(r: Reader&, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options, canonical: bool) -> bool {
    let value, ok = message_root(r, ws, canonical);
    if !ok { return false; }
    var b = Builder {};
    if !init_arena(b, ws, options) { return false; }
    let start = out.len;
    let retained = ws.accounting.result_bytes;
    let copied = copy_tree(r, value, b, root_slot(b), canonical, ws) && emit_arena(b, out, ws);
    if !discard(b, ws) || !copied { return rollback(out, start, retained, ws); }
    return true;
}
fn canonical_options(options: Options, framed: bool) -> Options {
    var result = options;
    result.raw = !framed; result.packed = false; result.segment_words = 0x1FFFFFFF;
    result.max_segments = 1; result.double_far = false;
    return result;
}
// Copy all reachable data, including fields unknown to the caller's schema.
// The target may have different segment sizes, framing and packing.
fn reencode(input: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options, target: Options,
            canonical: bool = false) -> bool {
    var stream = Stream {};
    if options.packed && !unpack(stream, input, ws, options) { return false; }
    let image: const u8[:] = if options.packed { stream.bytes[..] } else { input };
    var r = Reader { input: image };
    let opened = if options.packed { open_stream(r, stream, ws) } else { open(r, ws, options) };
    var ok = false;
    if opened {
        ws.state = m::State.Active;
        let output = if canonical { canonical_options(target, !target.raw) } else { target };
        ok = valid_options(ws, output) && copy_message(r, out, ws, output, canonical);
        if !close(r, ws) { ok = false; }
    }
    if options.packed && !discard(stream, ws) { return false; }
    if ok { ws.state = m::State.Complete; }
    return ok;
}
// Unframed by default: the single segment is the signature/hash input.
fn canonicalize(input: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}, framed: bool = false) -> bool {
    var target = options;
    target.raw = !framed;
    return reencode(input, out, ws, options, target, true);
}
fn compact(b: Builder&, out: u8[>..<]&, ws: w::DecodeWorkspace&, canonical: bool) -> bool {
    var r = Reader { input: b.bytes, identity: b.identity, owner: ws.identity, generation: ws.generation,
        remaining: b.options.traversal_words, options: b.options };
    if !w::reserve_array(ws, b.segments.len as u64, 16, 0) { return false; }
    var ok = true;
    for segment in b.segments {
        if !step(ws, segment.start) { ok = false; break; }
        r.segments.push(segment);
    }
    let options = if canonical { canonical_options(b.options, !b.options.raw) } else { b.options };
    ok = ok && copy_message(r, out, ws, options, canonical);
    return w::release_scratch(ws, b.segments.len as u64 * 16, 0) && ok;
}
fn finish(b: Builder&, out: u8[>..<]&, ws: w::DecodeWorkspace&, canonical: bool = false) -> bool {
    let start = out.len;
    let retained = ws.accounting.result_bytes;
    var ok = mutable(b, b.identity, ws);
    if ok {
        ok = if canonical || b.replaced { compact(b, out, ws, canonical) } else { emit_arena(b, out, ws) };
    }
    if !discard(b, ws) || !ok { return rollback(out, start, retained, ws); }
    ws.state = m::State.Complete;
    return true;
}
