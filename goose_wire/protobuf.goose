namespace goose_wire_protobuf;
import std;
import model;
import error;
import workspace;
import tape;
import protobuf_wire;
import protobuf_schema;
import protobuf_compile;
import protobuf_decode;
import protobuf_encode;
import protobuf_model;

// Protobuf is not self-describing. Both directions require the same linked
// schema and fully qualified root message (without a leading dot).
struct Options { schema: Schema&, name: const u8[:] }
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: Options) -> bool {
    return decode_exact(input, options.schema, options.name, doc, ws);
}
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options) -> bool {
    return encode(root, options.schema, options.name, out, ws);
}

// A deliberately stricter contract than mere wire-type compatibility: neither
// reuse nor renumber names, lose a presence bit, retarget a child, silently
// change defaults, or introduce a required field. Packed/expanded changes are
// safe. See https://protobuf.dev/programming-guides/proto3/#updating .
fn compatible(previous: Schema&, next: Schema&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !begin(ws) { return false; }
    if !previous.ready || !next.ready { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected linked protobuf schemas"); }
    for before, old_id in previous.types {
        let id = lookup(next, text(previous, before.name), ws);
        if id < 0 { return mismatch(ws, before.name.start, "removed protobuf type"); }
        let after = next.types[id];
        if before.enumeration != after.enumeration || before.enumeration && (before.closed != after.closed || before.initial != after.initial) {
            return mismatch(ws, before.name.start, "changed protobuf type or enum default");
        }
        for i in before.count {
            let f = descriptor(previous, old_id, i);
            let name = text(previous, f.name);
            let by_name = find_name(next, id, name, ws);
            let by_number = find_number(next, id, f.number);
            if by_name < 0 && by_number < 0 {
                let number: i64 = if before.enumeration { f.number as! i32 } else { f.number };
                if f.presence == Presence.Required || !in_range(next, id, "", number, false, ws) {
                    return mismatch(ws, f.name.start, "removed required or unreserved protobuf field");
                }
                continue;
            }
            if by_name < 0 || descriptor(next, id, by_name).number != f.number {
                return mismatch(ws, f.name.start, "protobuf name or field number reused");
            }
            let g = descriptor(next, id, by_name);
            if f.kind != g.kind || f.key != g.key || f.presence != g.presence ||
               text(previous, f.oneof) != text(next, g.oneof) || text(previous, f.default_literal) != text(next, g.default_literal) ||
               f.target >= 0 && (g.target < 0 || text(previous, previous.types[f.target].name) != text(next, next.types[g.target].name)) ||
               (f.kind == Kind.String || f.key == Kind.String) && f.utf8 != g.utf8 {
                return mismatch(ws, f.name.start, "incompatible protobuf field definition");
            }
        }
        for i in after.count {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            let g = descriptor(next, id, i);
            let number: i64 = if after.enumeration { g.number as! i32 } else { g.number };
            if g.presence == Presence.Required && find_number(previous, old_id, g.number) < 0 ||
               in_range(previous, old_id, text(next, g.name), number, false, ws) {
                return mismatch(ws, g.name.start, "new required field or reused protobuf reservation");
            }
        }
    }
    if !goose_wire_workspace::work(ws, 1, 0) { return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}

// https://protobuf.dev/programming-guides/techniques/#streaming
// One varint-delimited frame per operation. Feed consumes no part of the next
// frame; the caller resets the workspace and begins a new frame. A contiguous
// payload is decoded directly; only split bodies need an owned spool.
enum Status { NeedInput, Complete, Error }
root struct FrameReader {
    owner: u64 = 0, generation: u64 = 0, identity: u64 = 0, type_id: i64 = -1,
    size: u64 = 0, shift: u32 = 0, header: bool = true, active: bool = false,
    schema: u64 = 0, bytes: u8[>..<] = []
}
fn start_frame(reader: FrameReader&, s: Schema&, name: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if reader.active && (reader.owner != ws.identity || reader.generation == ws.generation) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "protobuf frame already active");
    }
    if !begin(ws) { return false; }
    let id = root_id(s, name, ws);
    if id < 0 { return false; }
    let identity = goose_wire_model::issue_identity();
    if identity == 0 { return limit(ws, 0, "protobuf frame identity exhausted"); }
    reader.owner = ws.identity; reader.generation = ws.generation; reader.identity = identity;
    reader.type_id = id; reader.schema = s.identity; reader.size = 0; reader.shift = 0;
    reader.header = true; reader.active = true; reader.bytes.resize(0, 0);
    ws.options_id = identity;
    ws.state = goose_wire_model::State.Suspended;
    return true;
}
fn feed(reader: FrameReader&, input: const u8[:], final: bool, s: Schema&, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> i64, Status {
    if !reader.active || reader.owner != ws.identity {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid protobuf frame reader");
        return 0, Status.Error;
    }
    if !goose_wire_workspace::resume(ws, reader.generation, reader.identity) { return 0, Status.Error; }
    defer {
        if ws.state != goose_wire_model::State.Suspended {
            reader.active = false;
            let n = reader.bytes.len;
            reader.bytes.resize(0, 0);
            assert(goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool, n as u64, 0));
        }
    }
    if !s.ready || reader.schema != s.identity || reader.type_id < 0 || reader.type_id >= s.types.len {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "protobuf schema changed during frame");
        return 0, Status.Error;
    }
    if !goose_wire_workspace::work(ws, 1, 0) { return 0, Status.Error; }
    var at: i64 = 0;
    while reader.header && at < input.len {
        if !goose_wire_workspace::work(ws, 1, at as u64) || !goose_wire_workspace::admit_input(ws, 1, at as u64) { return at, Status.Error; }
        let byte = input[at]; at++;
        if reader.shift == 28 && byte > 7 {
            syntax(ws, at - 1, "invalid protobuf frame length"); return at, Status.Error;
        }
        reader.size |= ((byte & 127) as u64) << reader.shift;
        reader.shift += 7;
        reader.header = byte >= 128;
    }
    if !reader.header {
        let remaining = reader.size as i64 - reader.bytes.len;
        let n = min(input.len - at, remaining);
        if !goose_wire_workspace::admit_extent(ws, ws.accounting.input_bytes, remaining as u64, ws.limits.input_bytes, 0, "protobuf frame too large") ||
           !goose_wire_workspace::admit_input(ws, n as u64, at as u64) { return at, Status.Error; }
        if n == remaining && reader.bytes.len == 0 {
            if !decode_body(input[at..at + n], s, reader.type_id, doc, ws) { return at + n, Status.Error; }
            at += n;
        } else {
            let stop = at + n;
            while at < stop {
                let end = at + min(256, stop - at);
                let amount = (end - at) as u64;
                if !goose_wire_workspace::work(ws, amount, at as u64) ||
                   !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, amount, at as u64) { return at, Status.Error; }
                reader.bytes.append(input[at..end]); at = end;
                if !goose_wire_workspace::cancellation_probe(ws, amount, at as u64) { return at, Status.Error; }
            }
            if n == remaining && !decode_body(reader.bytes, s, reader.type_id, doc, ws) { return at, Status.Error; }
        }
        if n == remaining {
            ws.state = goose_wire_model::State.Complete;
            return at, Status.Complete;
        }
    }
    if final { truncated(ws, at); return at, Status.Error; }
    ws.state = goose_wire_model::State.Suspended;
    return at, Status.NeedInput;
}
