namespace goose_wire_rust_binary;
import std;
import binary;
import model;
import descriptor;
import error;
import workspace;
import tape;
import integer;
import unicode;
import postcard;
import rust_binary_schema;
import rust_binary_order;

// References: https://docs.rs/bincode/2.0.1/bincode/spec/index.html
// https://borsh.io/#specification and https://docs.rs/crate/borsh/1.9.0/source/src/de/mod.rs
// One explicit descriptor stack. A split only retains the current atomic field
// (<=16 bytes); payload fragments are copied exactly once into their owner.
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
enum Phase { Enter, Marker, Word, Char, Payload, Done }
root struct Parser {
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    descriptor: goose_wire_descriptor::DescriptorGraph? = null,
    config: goose_wire_rust_binary_schema::Config = goose_wire_rust_binary_schema::Config { goose_wire_model::Format.Bincode },
    workspace: u64 = 0, generation: u64 = 0, owner: u64 = 0, epoch: u64 = 0,
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    exact: bool = true,
    saved_exact: bool = true,
    saved_limit: u64 = 0xFFFFFFFFFFFFFFFF,
    type_id: u32 = 0,
    offset: u64 = 0,
    start: u64 = 0,
    phase: Phase = Phase.Enter,
    token: goose_wire_model::Token = goose_wire_model::Token { 0 },
    atom: u8[..16] = [],
    width: u32 = 0,
    remaining: u64 = 0
}
fn profile(config: goose_wire_rust_binary_schema::Config) -> u64 {
    var id: u64 = 0;
    if config.big_endian { id |= 1; }
    if config.variable { id |= 2; }
    if config.minimal { id |= 4; }
    return id;
}
fn abort(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    p.state = ws.state;
    if p.descriptor .== graph { goose_wire_postcard::attach_path(doc, graph, ws); }
    if !goose_wire_workspace::restore(ws, p.saved) || !goose_wire_tape::reset(doc, ws) { return false; }
    return false;
}
// The caller leases the graph, workspace and document exclusively from begin
// through completion or cancellation. No borrowed transport buffer survives feed.
fn begin(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&, exact: bool, config: goose_wire_rust_binary_schema::Config) -> bool {
    if p.state == goose_wire_model::State.Active || p.state == goose_wire_model::State.Suspended {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "parser already active");
    }
    if !goose_wire_workspace::begin(ws, config.format, ws.limits, profile(config)) ||
       !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Model, type_id) { return false; }
    p.descriptor .= graph;
    p.workspace = ws.identity; p.generation = ws.generation;
    p.owner = doc.identity; p.epoch = doc.epoch;
    p.config = config; p.exact = exact; p.type_id = type_id;
    p.saved_exact = exact; p.saved_limit = config.size_limit;
    p.saved = goose_wire_workspace::mark(ws); p.limits = ws.limits;
    p.offset = 0; p.phase = Phase.Enter;
    var plan = false;
    if !goose_wire_rust_binary_schema::validate(graph, type_id, ws, plan) { return abort(p, graph, doc, ws); }
    p.state = goose_wire_model::State.Active;
    return true;
}
fn bound(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    p.workspace == ws.identity && p.generation == ws.generation && p.owner == doc.identity && p.epoch == doc.epoch &&
    p.descriptor .== graph && !doc.published && p.limits == ws.limits && p.config.format == ws.format && profile(p.config) == ws.options_id &&
    p.exact == p.saved_exact && p.config.size_limit == p.saved_limit &&
    p.state == ws.state && (p.state == goose_wire_model::State.Active || p.state == goose_wire_model::State.Suspended)
}
fn stale(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale Rust binary parser operation");
    if p.workspace == ws.identity && p.generation == ws.generation && p.owner == doc.identity && p.epoch == doc.epoch &&
       !doc.published && (p.state == goose_wire_model::State.Active || p.state == goose_wire_model::State.Suspended) {
        return abort(p, graph, doc, ws);
    }
    return false;
}
fn cancel(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !bound(p, graph, doc, ws) { return stale(p, graph, doc, ws); }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, p.offset, "Rust binary parse cancelled");
    return abort(p, graph, doc, ws);
}
fn admit(p: Parser&, ws: goose_wire_workspace::DecodeWorkspace&, n: u64) -> bool {
    if !goose_wire_workspace::admit_extent(ws, p.offset, n, p.config.size_limit, p.offset, "configured byte limit exceeded") ||
       !goose_wire_workspace::work(ws, n, p.offset) || !goose_wire_workspace::admit_input(ws, n, p.offset) { return false; }
    p.offset += n;
    return true;
}
fn enter(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::work(ws, 1, p.offset) { return false; }
    let item = graph.types[p.type_id];
    let kind = item.kind;
    p.start = p.offset;
    p.token = goose_wire_model::Token { kind: kind, a: if goose_wire_rust_binary_schema::named(kind) { item.id } else { 0 } };
    p.width = goose_wire_rust_binary_schema::width(item, p.config.format == goose_wire_model::Format.Borsh);
    p.atom.resize(0, 0);
    if kind == goose_wire_model::CHAR {
        if p.config.format == goose_wire_model::Format.Borsh { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, p.offset, "Borsh has no char type"); }
        p.phase = Phase.Char;
    } else if goose_wire_rust_binary_schema::variable(p.config, p.width, kind) { p.phase = Phase.Marker; }
    else { p.phase = Phase.Word; }
    return true;
}
fn minimal_width(value: goose_wire_integer::UInt128) -> u32 {
    if value.hi != 0 { return 16; }
    if value.lo > 0xFFFFFFFF { return 8; }
    if value.lo > 0xFFFF { return 4; }
    if value.lo >= 251 { return 2; }
    return 1;
}
// bincode 2.0.1 accepts widened markers up to the declared type's width:
// https://docs.rs/crate/bincode/2.0.1/source/src/varint/decode_unsigned.rs
fn marker(p: Parser&, first: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.phase == Phase.Marker {
        if first < 251 { p.width = 1; p.atom.push(first); }
        else {
            let width = (2 as u32) << (first - 251);
            if first == 255 || width > p.width { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, p.start, "invalid or over-wide bincode varint marker"); }
            p.width = width;
        }
    } else {
        // Despite the prose spec's u32 claim, the official crate uses one
        // bare UTF-8 scalar in ALL profiles, with no length prefix.
        // https://docs.rs/crate/bincode/2.0.1/source/src/de/impls.rs
        if first < 128 { p.width = 1; }
        else if first >= 0xC2 && first <= 0xDF { p.width = 2; }
        else if first >= 0xE0 && first <= 0xEF { p.width = 3; }
        else if first >= 0xF0 && first <= 0xF4 { p.width = 4; }
        else { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, p.start, "invalid UTF-8 char leader"); }
        p.atom.push(first);
    }
    p.phase = Phase.Word;
    return true;
}
fn word(data: const u8[:], big: bool) -> goose_wire_integer::UInt128 {
    var value = goose_wire_integer::UInt128 { 0, 0 };
    if data.len == 1 { value.lo = data[0]; }
    else if data.len == 2 { value.lo = if big { binary::u16be(data, 0) } else { binary::u16le(data, 0) }; }
    else if data.len == 4 { value.lo = if big { binary::u32be(data, 0) } else { binary::u32le(data, 0) }; }
    else if data.len == 8 { value.lo = if big { binary::u64be(data, 0) } else { binary::u64le(data, 0) }; }
    else if data.len == 16 {
        if big { value.hi = binary::u64be(data, 0); value.lo = binary::u64be(data, 8); }
        else { value.lo = binary::u64le(data, 0); value.hi = binary::u64le(data, 8); }
    }
    return value;
}
fn interpret(p: Parser&, data: const u8[:], item: const goose_wire_descriptor::TypeDescriptor&,
             doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let k = item.kind;
    if k == goose_wire_model::CHAR {
        return goose_wire_rust_binary_schema::bounds(item, p.width, ws, p.start) && goose_wire_postcard::decode_char(data, p.width, p.token, ws, p.start);
    }
    let bits = word(data, p.config.big_endian);
    let borsh = p.config.format == goose_wire_model::Format.Borsh;
    let natural = goose_wire_rust_binary_schema::width(item, borsh);
    let variable = goose_wire_rust_binary_schema::variable(p.config, natural, k);
    if variable && p.config.minimal && minimal_width(bits) != p.width {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.start, "non-minimal bincode integer");
    }
    if k == goose_wire_model::BOOL || k == goose_wire_model::SOME {
        if bits.lo > 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.start, "invalid bool or option discriminant"); }
        if k == goose_wire_model::BOOL { p.token.a = bits.lo; }
        else if bits.lo == 0 { p.token.kind = goose_wire_model::NONE; }
    } else if goose_wire_postcard::signed_kind(k) {
        if variable {
            let signed = goose_wire_integer::zigzag_decode(bits);
            p.token.a = signed.lo; p.token.b = signed.hi;
        } else {
            let shift = 128 - natural * 8;
            let signed = goose_wire_integer::shift_right(goose_wire_integer::shift_left(goose_wire_integer::Int128 { bits.lo, bits.hi }, shift), shift);
            p.token.a = signed.lo; p.token.b = signed.hi;
        }
    } else if goose_wire_postcard::integer_kind(k) || k == goose_wire_model::F32 || k == goose_wire_model::F64 {
        p.token.a = bits.lo; p.token.b = bits.hi;
    } else if k == goose_wire_model::ENUM { p.token.a = goose_wire_rust_binary_schema::tag(item, bits.lo, borsh); }
    else if k == goose_wire_model::SEQUENCE || k == goose_wire_model::MAP {
        p.token.c = if goose_wire_rust_binary_schema::fixed(item) { item.min_length } else { bits.lo };
    } else if k == goose_wire_model::TEXT || k == goose_wire_model::BYTES {
        let n = if goose_wire_rust_binary_schema::fixed(item) { item.min_length } else { bits.lo };
        if !goose_wire_rust_binary_schema::bounds(item, n, ws, p.start) ||
           !goose_wire_workspace::admit_extent(ws, p.offset, n, min(p.config.size_limit, ws.limits.input_bytes), p.start, "payload exceeds input byte limit") ||
           !goose_wire_tape::admit_byte_count(doc.bytes.len as u64, n, ws, p.start) { return false; }
        // Reject an impossible payload as soon as its prefix arrives, even
        // when the transport has not yet supplied a single byte of its body.
        let metadata = if k == goose_wire_model::TEXT && n != 0 { goose_wire_tape::text_region_growth(doc) } else { 0 };
        if !goose_wire_workspace::admit_extent(ws, ws.accounting.result_bytes, n + metadata + 48, ws.limits.result_bytes,
                p.start, "payload exceeds result byte limit") { return false; }
        p.token.a = doc.bytes.len as u64; p.token.b = n;
        p.remaining = n; p.phase = Phase.Payload;
    }
    return true;
}
fn emit(p: Parser&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let item = graph.types[p.type_id];
    let frame_type, valid = goose_wire_rust_binary_schema::resolve(graph, item, p.token, ws, p.start, false);
    if !valid { return false; }
    // A count may fit the tape but already be impossible on the wire.
    // Divide first: neither count * width nor key + value need fit u64.
    // Only inspect immediate edges; Bincode permits zero-byte elements.
    if p.token.c != 0 && (item.kind == goose_wire_model::MAP || item.kind == goose_wire_model::SEQUENCE) {
        let borsh = p.config.format == goose_wire_model::Format.Borsh;
        var budget = (min(p.config.size_limit, ws.limits.input_bytes) - p.offset) / p.token.c;
        for i in item.edge_count {
            let child = graph.types[graph.edges[item.edge_start + i]];
            let width = goose_wire_rust_binary_schema::width(child, borsh);
            var minimum: u64 = if goose_wire_rust_binary_schema::variable(p.config, width, child.kind) || child.kind == goose_wire_model::CHAR { 1 } else { width };
            if child.kind == goose_wire_model::BYTES || child.kind == goose_wire_model::TEXT {
                if child.min_length > budget {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, p.start, "collection exceeds input byte limit");
                }
                budget -= child.min_length;
            } else if borsh && i == 0 && !goose_wire_rust_binary_schema::fixed(item) {
                // resolve has proved the dynamic element or key is nonempty.
                minimum = max(minimum, 1);
            }
            if minimum > budget {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, p.start, "collection exceeds input byte limit");
            }
            budget -= minimum;
        }
    }
    // Each immediate child needs at least one token plus its source span.
    // Bound even zero-byte Bincode elements before starting their loop.
    let minimum = 1 + goose_wire_rust_binary_order::children(p.token);
    if !goose_wire_tape::admit_token_count(doc.tokens.len as u64, minimum, ws, p.start) ||
       !goose_wire_workspace::admit_extent(ws, ws.accounting.result_bytes, minimum * 48, ws.limits.result_bytes, p.start, "value exceeds result byte limit") { return false; }
    let index = doc.tokens.len as u32;
    p.token.next = index + 1;
    if !goose_wire_tape::append_span(doc, ws, p.token, p.start, p.offset) { return false; }
    if goose_wire_model::compound(p.token.kind) {
        if !goose_wire_rust_binary_schema::push(ws, index, p.token, frame_type, p.start) { return false; }
        if p.config.format == goose_wire_model::Format.Borsh && p.token.c > 1 && goose_wire_rust_binary_schema::ordered(item) {
            if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, p.start) { return false; }
            ws.indices.push(0);
            ws.frames[ws.frames.len - 1].state = 1;
        }
    }
    var completed = index;
    while ws.frames.len > p.saved.frames {
        let frame = ws.frames[ws.frames.len - 1];
        // Reject a duplicate or decreasing key before reading its value.
        // Only the previous key's tape index survives a transport boundary.
        if frame.state == 1 && frame.position != 0 && (frame.kind != goose_wire_model::MAP || frame.position % 2 == 1) {
            let previous = ws.indices[ws.indices.len - 1];
            if previous != 0 && !goose_wire_rust_binary_order::ascending(doc, ws, previous, completed, doc.spans[completed].start) { return false; }
            ws.indices[ws.indices.len - 1] = completed;
        }
        if frame.count != 0 {
            var unused: u32 = 0;
            let next, ok = goose_wire_rust_binary_schema::child(graph, doc, ws, false, unused, p.offset);
            if !ok { return false; }
            p.type_id = next; p.phase = Phase.Enter;
            return true;
        }
        doc.tokens[frame.token].next = doc.tokens.len as u32;
        if !goose_wire_tape::close_span(doc, ws, frame.token, p.offset) || !goose_wire_workspace::work(ws, 1, p.offset) { return false; }
        if frame.state == 1 {
            ws.indices.pop();
            if !goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, p.offset) { return false; }
        }
        completed = frame.token;
        ws.frames.pop();
        if !goose_wire_workspace::release_scratch(ws, 30, p.offset) { return false; }
    }
    p.phase = Phase.Done;
    return true;
}
fn consume(p: Parser&, input: const u8[:], at: i64&, graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&,
           ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    while p.phase != Phase.Done {
        if p.phase == Phase.Enter && !enter(p, graph, ws) { return false; }
        if p.phase == Phase.Marker || p.phase == Phase.Char {
            if at == input.len { return true; }
            if !admit(p, ws, 1) { return false; }
            let first = input[at]; at++;
            if !marker(p, first, ws) { return false; }
        }
        if p.phase == Phase.Word {
            let needed = p.width - p.atom.len;
            let n = min(needed, input.len - at);
            if n > 0 && !admit(p, ws, n as u64) { return false; }
            let start = at; at += n;
            if p.atom.len == 0 && n == needed {
                if !interpret(p, input[start..at], graph.types[p.type_id], doc, ws) { return false; }
            } else {
                p.atom.append(input[start..at]);
                if n < needed { return true; }
                if !interpret(p, p.atom, graph.types[p.type_id], doc, ws) { return false; }
            }
        }
        if p.phase == Phase.Payload {
            let n = min(p.remaining, (input.len - at) as u64);
            let text = p.token.kind == goose_wire_model::TEXT;
            if n != 0 {
                if !admit(p, ws, n) { return false; }
                let start = at; at += n as i64;
                if !goose_wire_tape::append_bytes(doc, ws, input[start..at], p.offset - n, text) { return false; }
                p.remaining -= n;
            }
            if p.remaining > 0 { return true; }
            if text && !goose_wire_unicode::validate_text(doc.bytes[(p.token.a as i64)..], ws, p.offset - p.token.b) { return false; }
        }
        if !emit(p, graph, doc, ws) || !goose_wire_workspace::cancellation_probe(ws, 1, p.offset) { return false; }
    }
    return true;
}
fn feed(p: Parser&, input: const u8[:], final: bool, graph: goose_wire_descriptor::DescriptorGraph&,
        doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    if !bound(p, graph, doc, ws) {
        stale(p, graph, doc, ws);
        return FeedResult { 0, Status.Error };
    }
    p.state = goose_wire_model::State.Active;
    ws.state = goose_wire_model::State.Active;
    var at: i64 = 0;
    var ok = goose_wire_workspace::work(ws, 1, p.offset) && consume(p, input, at, graph, doc, ws);
    if ok && p.phase == Phase.Done && p.exact && at != input.len {
        ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.offset, "trailing payload bytes");
    } else if ok && p.phase != Phase.Done && final {
        ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, p.offset, "truncated Rust binary value");
    } else if ok && p.phase == Phase.Done && (!p.exact || final) {
        doc.source_length = p.offset;
        doc.validation_flags = goose_wire_tape::VALID_SYNTAX;
        if p.config.format == goose_wire_model::Format.Borsh { doc.validation_flags |= goose_wire_tape::VALID_DUPLICATE_KEYS; }
        ok = goose_wire_workspace::restore(ws, p.saved) && goose_wire_tape::finalize(doc, ws);
        if ok {
            p.state = goose_wire_model::State.Complete;
            ws.state = goose_wire_model::State.Complete;
            return FeedResult { at as u64, Status.ValueComplete };
        }
    }
    if !ok {
        abort(p, graph, doc, ws);
        return FeedResult { at as u64, Status.Error };
    }
    p.state = goose_wire_model::State.Suspended;
    ws.state = goose_wire_model::State.Suspended;
    return FeedResult { at as u64, Status.NeedInput };
}
fn parse(input: const u8[:], graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&, exact: bool, config: goose_wire_rust_binary_schema::Config) -> u64, bool {
    var p = Parser {};
    if !begin(p, graph, root_type, doc, ws, exact, config) { return 0, false; }
    let result = feed(p, input, true, graph, doc, ws);
    return result.consumed, result.status == Status.ValueComplete;
}
