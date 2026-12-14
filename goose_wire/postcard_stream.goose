namespace goose_wire_postcard_stream;
import std;
import model;
import error;
import workspace;
import tape;
import descriptor;
import postcard;
import integer;
import unicode;

enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status, item_ready: bool = false }
// Descriptor lease: begin through completion/cancellation must receive the SAME
// live graph, immutable through every alias. No descriptor/source copy is kept.
// Frames are descriptor program counters; only an unfinished scalar survives a
// transport boundary. Text/bytes go directly to the declared Model document.
root struct Parser {
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    retired: bool = false,
    generation: u64 = 0,
    operation: u64 = 0,
    workspace_generation: u64 = 0,
    workspace_identity: u64 = 0,
    owner_identity: u64 = 0,
    epoch: u64 = 0,
    options_id: u64 = 0,
    exact: bool = true,
    saved_exact: bool = true,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    checkpoint: bool = false,
    root_type: u32 = 0,
    type_id: u32 = 0,
    frame_type: u32 = 0,
    offset: u64 = 0,
    root_end: u64 = 0,
    root_complete: bool = false,
    // Descriptor entry, raw discriminant/scalar, varint, float, payload, return.
    mode: u8 = 0,
    start: u64 = 0,
    payload_start: u64 = 0,
    token: goose_wire_model::Token = goose_wire_model::Token { 0 },
    argument: goose_wire_integer::UInt128 = goose_wire_integer::UInt128 { 0, 0 },
    shift: u32 = 0,
    bits: u32 = 0,
    remaining: u64 = 0,
    utf8: u8[..4] = []
}
fn release(p: Parser&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !p.checkpoint { return true; }
    if !goose_wire_workspace::restore(ws, p.saved) { return false; }
    p.checkpoint = false;
    return true;
}
fn failed(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&,
          ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    doc.published = false;
    goose_wire_postcard::attach_path(doc, graph, ws);
    p.state = if ws.error.category == goose_wire_error::Category.Cancelled {
        goose_wire_model::State.Cancelled
    } else { goose_wire_model::State.Failed };
    return release(p, ws);
}
fn fail(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&, category: goose_wire_error::Category,
        offset: u64, detail: const u8[:]) -> bool {
    goose_wire_workspace::fail(ws, category, offset, detail);
    failed(p, graph, doc, ws);
    return false;
}
fn begin(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32,
         doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, exact: bool = true) -> bool {
    if p.retired || p.state != goose_wire_model::State.Ready {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "begin requires a ready Postcard parser");
    }
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Postcard, ws.limits, ws.options_id) ||
       !goose_wire_descriptor::validate(graph, ws) { p.state = goose_wire_model::State.Failed; return false; }
    if type_id as i64 >= graph.types.len {
        p.state = goose_wire_model::State.Failed;
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "unknown Postcard descriptor type");
    }
    if !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Model, type_id) { p.state = goose_wire_model::State.Failed; return false; }
    p.operation = p.generation;
    p.workspace_generation = ws.generation;
    p.workspace_identity = ws.identity;
    p.owner_identity = doc.identity;
    p.epoch = doc.epoch;
    p.options_id = ws.options_id;
    p.exact = exact;
    p.saved_exact = exact;
    p.limits = ws.limits;
    p.root_type = type_id;
    p.type_id = type_id;
    p.saved = goose_wire_workspace::mark(ws);
    p.checkpoint = true;
    p.state = goose_wire_model::State.Active;
    return true;
}
fn emit(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, compound: bool, count: u64) -> bool {
    if compound {
        let limit = if goose_wire_model::associative(p.token.kind) { ws.limits.members } else { ws.limits.elements };
        if count > limit || p.token.kind == goose_wire_model::MAP && count > 0x7FFFFFFFFFFFFFFF {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, p.offset, "Postcard compound count exceeds limit");
        }
        p.token.c = count;
    }
    let index = doc.tokens.len as u32;
    p.token.next = index + 1;
    if !goose_wire_tape::append_span(doc, ws, p.token, p.start, p.offset) { return false; }
    if compound && !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
        kind: p.token.kind, token: index, mark: p.frame_type,
        count: if p.token.kind == goose_wire_model::MAP { count * 2 } else { count }
    }, p.offset) { return false; }
    p.mode = 5;
    return true;
}
fn enter(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::work(ws, 1, p.offset) { return false; }
    if p.type_id as i64 >= graph.types.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "unknown Postcard descriptor type"); }
    let item = graph.types[p.type_id];
    let kind = item.kind;
    if kind < goose_wire_model::BOOL || kind > goose_wire_model::STRUCT && kind != goose_wire_model::ENUM || kind == goose_wire_model::NONE {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, p.offset, "descriptor has no native Postcard mapping");
    }
    p.start = p.offset;
    p.frame_type = p.type_id;
    p.token = goose_wire_model::Token { kind: kind, a: if kind == goose_wire_model::UNIT_STRUCT || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::STRUCT { p.type_id as u64 } else { 0 } };
    p.argument = goose_wire_integer::UInt128 { 0, 0 };
    p.shift = 0;
    if kind == goose_wire_model::BOOL || kind == goose_wire_model::I8 || kind == goose_wire_model::U8 || kind == goose_wire_model::SOME { p.mode = 1; return true; }
    if kind == goose_wire_model::F32 || kind == goose_wire_model::F64 {
        p.remaining = if kind == goose_wire_model::F32 { 4 } else { 8 };
        p.mode = 3;
        return true;
    }
    if goose_wire_postcard::integer_kind(kind) || kind == goose_wire_model::ENUM || kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::MAP ||
       kind == goose_wire_model::CHAR || kind == goose_wire_model::TEXT || kind == goose_wire_model::BYTES {
        if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::MAP {
            let count, ok = goose_wire_postcard::layout_count(item, ws);
            if !ok { return false; }
        }
        p.bits = if kind == goose_wire_model::ENUM { 32 } else if goose_wire_postcard::integer_kind(kind) { goose_wire_postcard::width(kind) } else { 64 };
        p.mode = 2;
        return true;
    }
    let compound = goose_wire_model::compound(kind);
    let count, ok = goose_wire_postcard::layout_count(item, ws);
    if !ok || compound && !goose_wire_postcard::bounds(item, count, ws, p.start) { return false; }
    return emit(p, doc, ws, compound, count);
}
fn argument(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&,
            ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let item = graph.types[p.type_id];
    let kind = item.kind;
    let count = p.argument.lo;
    if goose_wire_postcard::integer_kind(kind) {
        if goose_wire_postcard::signed_kind(kind) {
            let value = goose_wire_integer::zigzag_decode(p.argument);
            p.token.a = value.lo; p.token.b = value.hi;
        } else { p.token.a = p.argument.lo; p.token.b = p.argument.hi; }
        return emit(p, doc, ws, false, 0);
    }
    if kind == goose_wire_model::ENUM {
        for i in item.variant_count {
            if !goose_wire_workspace::work(ws, 1, p.offset) { return false; }
            let variant = graph.variants[item.variant_start + i];
            if variant.declaration_index as u64 != count { continue; }
            p.token.kind = variant.kind;
            p.token.a = count; p.token.b = p.type_id;
            p.frame_type = variant.payload_type;
            if variant.kind == goose_wire_model::VARIANT_UNIT { return emit(p, doc, ws, false, 0); }
            if variant.kind == goose_wire_model::VARIANT_NEWTYPE { return emit(p, doc, ws, true, 1); }
            let payload = graph.types[variant.payload_type];
            if variant.kind != goose_wire_model::VARIANT_TUPLE && variant.kind != goose_wire_model::VARIANT_STRUCT {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, p.offset, "invalid variant descriptor kind");
            }
            if variant.kind == goose_wire_model::VARIANT_TUPLE && payload.kind != goose_wire_model::TUPLE ||
               variant.kind == goose_wire_model::VARIANT_STRUCT && payload.kind != goose_wire_model::STRUCT {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, p.offset, "variant payload descriptor shape mismatch");
            }
            let length, ok = goose_wire_postcard::layout_count(payload, ws);
            if !ok || !goose_wire_postcard::bounds(payload, length, ws, p.start) { return false; }
            return emit(p, doc, ws, true, length);
        }
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, p.start, "unknown Postcard declaration index");
    }
    if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::MAP {
        return goose_wire_postcard::bounds(item, count, ws, p.start) && emit(p, doc, ws, true, count);
    }
    if !goose_wire_postcard::payload_bounds(item, count, ws, p.start) { return false; }
    p.payload_start = p.offset;
    p.remaining = count;
    p.token.a = if kind == goose_wire_model::CHAR { 0 } else { doc.bytes.len as u64 };
    p.token.b = if kind == goose_wire_model::CHAR { 0 } else { count };
    p.utf8.resize(0, 0);
    p.mode = 4;
    return true;
}
fn advance(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&,
           ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    while ws.frames.len > p.saved.frames {
        let top = ws.frames.len - 1;
        if ws.frames[top].count != 0 {
            var unused: u32 = 0;
            let child, ok = goose_wire_postcard::child_type(ws.frames[top], graph, doc, ws, false, unused, p.offset);
            if !ok { return false; }
            p.type_id = child;
            p.mode = 0;
            return true;
        }
        let index = ws.frames[top].token;
        doc.tokens[index].next = doc.tokens.len as u32;
        if !goose_wire_tape::close_span(doc, ws, index, p.offset) { return false; }
        ws.frames.pop();
        ws.accounting.scratch_bytes -= 30;
    }
    p.root_complete = true;
    p.root_end = p.offset;
    return true;
}
fn publish(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&,
           ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    doc.source_length = p.offset;
    if !goose_wire_tape::finalize(doc, ws) { failed(p, graph, doc, ws); return false; }
    p.epoch = doc.epoch;
    if !release(p, ws) { return false; }
    p.state = goose_wire_model::State.Complete;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn feed(p: Parser&, input: const u8[:], final: bool, graph: goose_wire_descriptor::DescriptorGraph&,
        doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    return feed_until(p, input, final, graph, doc, ws, false);
}
fn feed_until(p: Parser&, input: const u8[:], final: bool, graph: goose_wire_descriptor::DescriptorGraph&,
              doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, items: bool) -> FeedResult {
    if p.operation != p.generation || p.workspace_generation != ws.generation || p.workspace_identity != ws.identity ||
       p.owner_identity != doc.identity || p.epoch != doc.epoch || p.options_id != ws.options_id ||
       p.exact != p.saved_exact || p.limits != ws.limits || ws.format != goose_wire_model::Format.Postcard ||
       doc.domain != goose_wire_model::Domain.Model || doc.profile != p.root_type {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale Postcard parser continuation");
        p.state = goose_wire_model::State.Failed;
        return FeedResult { 0, Status.Error };
    }
    if p.state == goose_wire_model::State.Complete { return FeedResult { 0, Status.ValueComplete }; }
    if p.state == goose_wire_model::State.Failed || p.state == goose_wire_model::State.Cancelled { return FeedResult { 0, Status.Error }; }
    if p.state != goose_wire_model::State.Active && p.state != goose_wire_model::State.Suspended || doc.published ||
       ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended {
        fail(p, graph, doc, ws, goose_wire_error::Category.APIState, p.offset, "invalid Postcard parser continuation");
        return FeedResult { 0, Status.Error };
    }
    p.state = goose_wire_model::State.Active;
    ws.state = goose_wire_model::State.Active;
    var at: i64 = 0;
    loop {
        if ws.cancelled {
            fail(p, graph, doc, ws, goose_wire_error::Category.Cancelled, p.offset, "operation cancelled");
            return FeedResult { at as u64, Status.Error };
        }
        var ok = true;
        if !p.root_complete && p.mode == 0 { ok = enter(p, graph, doc, ws); }
        if ok && !p.root_complete && p.mode == 4 && p.remaining == 0 {
            if p.token.kind == goose_wire_model::TEXT {
                ok = goose_wire_unicode::validate_text(doc.bytes[(p.token.a as i64)..], ws, p.payload_start);
            } else if p.token.kind == goose_wire_model::CHAR {
                ok = goose_wire_postcard::decode_char(p.utf8, p.argument.lo, p.token, ws, p.payload_start);
            }
            if ok { ok = emit(p, doc, ws, false, 0); }
        }
        if ok && !p.root_complete && p.mode == 5 { ok = advance(p, graph, doc, ws); }
        if !ok { failed(p, graph, doc, ws); return FeedResult { at as u64, Status.Error }; }
        // advance has selected the next element, or closed the root. Yield
        // before entering the next descriptor, even for zero-byte units.
        if items && (p.root_complete || p.mode == 0) && doc.tokens.len > 1 &&
           ws.frames.len <= p.saved.frames + 1 {
            return FeedResult { at as u64, Status.NeedInput, true };
        }
        if p.root_complete {
            if !p.exact || final && at == input.len {
                if items {
                    if !release(p, ws) { return FeedResult { at as u64, Status.Error }; }
                    p.state = goose_wire_model::State.Complete;
                    ws.state = goose_wire_model::State.Complete;
                } else if !publish(p, graph, doc, ws) { return FeedResult { at as u64, Status.Error }; }
                return FeedResult { at as u64, Status.ValueComplete };
            }
            if at < input.len {
                fail(p, graph, doc, ws, goose_wire_error::Category.Syntax, p.offset, "trailing Postcard payload bytes");
                return FeedResult { at as u64, Status.Error };
            }
        }
        // Descriptor transitions and zero-byte children must settle even with
        // no transport bytes, including a root consisting entirely of units.
        if !p.root_complete && p.mode == 0 { continue; }
        if at == input.len { break; }
        if p.mode == 4 {
            let count = min(p.remaining, (input.len - at) as u64);
            if !goose_wire_workspace::admit_input(ws, count, p.offset) || !goose_wire_workspace::work(ws, count, p.offset) {
                failed(p, graph, doc, ws); return FeedResult { at as u64, Status.Error };
            }
            let start = at;
            at += count as i64;
            p.offset += count;
            p.remaining -= count;
            if p.token.kind == goose_wire_model::CHAR {
                // A single scalar needs at most four bytes, even if the length
                // prefix is larger. Check its exact extent on completion.
                p.utf8.append(input[start..(start + min(at - start, 4 - p.utf8.len))]);
            } else if !goose_wire_tape::append_bytes(doc, ws, input[start..at], p.offset - count, p.token.kind == goose_wire_model::TEXT) {
                failed(p, graph, doc, ws); return FeedResult { at as u64, Status.Error };
            }
            continue;
        }
        if !goose_wire_workspace::admit_input(ws, 1, p.offset) || !goose_wire_workspace::work(ws, 1, p.offset) {
            failed(p, graph, doc, ws); return FeedResult { at as u64, Status.Error };
        }
        let byte = input[at];
        at++; p.offset++;
        if p.mode == 1 {
            if p.token.kind == goose_wire_model::SOME {
                if byte > 1 { ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.start, "invalid option discriminant"); }
                else if byte == 0 { p.token.kind = goose_wire_model::NONE; ok = emit(p, doc, ws, false, 0); }
                else {
                    let count, valid = goose_wire_postcard::layout_count(graph.types[p.type_id], ws);
                    ok = valid && goose_wire_postcard::bounds(graph.types[p.type_id], count, ws, p.start) && emit(p, doc, ws, true, count);
                }
            } else if p.token.kind == goose_wire_model::BOOL && byte > 1 {
                ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.offset - 1, "invalid boolean discriminant");
            } else {
                if p.token.kind == goose_wire_model::I8 {
                    let value = goose_wire_integer::from_i64((byte as! i8) as i64);
                    p.token.a = value.lo; p.token.b = value.hi;
                } else { p.token.a = byte; }
                ok = emit(p, doc, ws, false, 0);
            }
        } else if p.mode == 2 {
            let payload = (byte & 127) as u64;
            let left = p.bits - p.shift;
            if left < 7 && payload >= (1 as u64 << left) {
                ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, p.offset - 1, "varint payload exceeds declared width");
            } else {
                let limb = goose_wire_integer::shift_left(goose_wire_integer::UInt128 { payload, 0 }, p.shift);
                p.argument.lo |= limb.lo; p.argument.hi |= limb.hi;
                if byte & 128 == 0 { ok = argument(p, graph, doc, ws); }
                else {
                    p.shift += 7;
                    if p.shift >= p.bits { ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, p.offset - 1, "varint exceeds declared byte bound"); }
                }
            }
        } else if p.mode == 3 {
            p.token.a |= (byte as u64) << p.shift;
            p.shift += 8; p.remaining--;
            if p.remaining == 0 { ok = emit(p, doc, ws, false, 0); }
        }
        if !ok { failed(p, graph, doc, ws); return FeedResult { at as u64, Status.Error }; }
    }
    if final {
        fail(p, graph, doc, ws, goose_wire_error::Category.UnexpectedEnd, p.offset, "truncated Postcard value");
        return FeedResult { at as u64, Status.Error };
    }
    p.state = goose_wire_model::State.Suspended;
    ws.state = goose_wire_model::State.Suspended;
    return FeedResult { at as u64, Status.NeedInput };
}
fn cancel(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&,
          ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.operation != p.generation || p.workspace_generation != ws.generation || p.workspace_identity != ws.identity ||
       p.owner_identity != doc.identity || p.epoch != doc.epoch {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale Postcard parser cancellation");
    }
    if p.state != goose_wire_model::State.Active && p.state != goose_wire_model::State.Suspended {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "cancel requires an active Postcard parser");
    }
    return fail(p, graph, doc, ws, goose_wire_error::Category.Cancelled, p.offset, "Postcard parsing cancelled");
}
fn reset(p: Parser&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.state == goose_wire_model::State.Active || p.state == goose_wire_model::State.Suspended {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "cancel active Postcard parsing before reset");
    }
    if p.retired || p.generation == 0xFFFFFFFFFFFFFFFF {
        p.retired = true;
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "Postcard parser generation exhausted");
    }
    if p.checkpoint && p.workspace_generation == ws.generation && p.workspace_identity == ws.identity && !release(p, ws) { return false; }
    p.generation++;
    p.state = goose_wire_model::State.Ready;
    p.offset = 0;
    p.root_end = 0;
    p.root_complete = false;
    p.mode = 0;
    p.checkpoint = false;
    p.utf8.resize(0, 0);
    return true;
}
