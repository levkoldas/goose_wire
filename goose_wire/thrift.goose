namespace goose_wire_thrift;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace a = goose_wire_tape;
namespace frame = goose_wire_framing;
import std;
import model;
import workspace;
import error;
import tape;
import unicode;
import framing;
import thrift_codec;
import thrift_defaults;

// https://github.com/apache/thrift/blob/master/doc/specs/thrift-rpc.md
// The published document root is the payload. The method name is owned by
// that document too, never a borrowed slice into mutable transport storage.
struct Message { kind: u8 = 0, sequence: i32 = 0, name_length: i64 = 0, owner: u64 = 0, epoch: u64 = 0 }
fn method_name(doc: a::DocumentOwner&, msg: Message, ws: w::DecodeWorkspace&) -> const u8[:], bool {
    if !doc.published || doc.identity != msg.owner || doc.epoch != msg.epoch || msg.name_length < 0 || msg.name_length > doc.bytes.len {
        return doc.bytes[..0], w::fail(ws, e::Category.APIState, 0, "stale Thrift message");
    }
    return doc.bytes[..msg.name_length], true;
}
fn message_type(k: u8) -> bool { return k >= CALL && k <= ONEWAY; }
fn read_header(input: const u8[:], r: Reader&, doc: a::DocumentOwner&, msg: Message&, strict: bool) -> bool {
    if r.protocol == Protocol.Compact {
        let tag, ok = fixed(input, r, 2);
        if !ok || tag & 0xFF1F != 0x8201 { return bad(r, "invalid Compact protocol id or version"); }
        msg.kind = (tag & 255) as u8 >> 5;
        let sequence, valid = read_varint(input, r, 32);
        if !valid || !read_payload(input, r, doc, STRING, false, true) { return false; }
        msg.sequence = sequence as! i32;
    } else if r.protocol == Protocol.Binary {
        let head, ok = fixed(input, r, 4);
        if !ok { return false; }
        if head & 0x80000000 != 0 {
            if head & 0xFFFF0000 != 0x80010000 { return bad(r, "invalid Binary protocol version"); }
            msg.kind = head as! u8;
            if !read_payload(input, r, doc, STRING, false, true) { return false; }
        } else {
            if strict { return bad(r, "expected versioned Binary message"); }
            let start = r.at;
            if !w::admit_extent(r.ws, 0, head, r.ws.limits.string_bytes, start as u64, "Thrift method name limit") || !advance(input, r, head) ||
               !goose_wire_unicode::validate_text(input[start..r.at], r.ws, start as u64) || !a::append_bytes(doc, r.ws, input[start..r.at], start as u64, true) { return false; }
            let kind, valid = octet(input, r);
            if !valid { return false; }
            msg.kind = kind;
        }
        let sequence, valid = read_integer(input, r, I32);
        if !valid { return false; }
        msg.sequence = sequence as i32;
    } else {
        if !syntax(input, r, '[') { return false; }
        let version, ok = read_integer(input, r, I32);
        if !ok || version != 1 { return bad(r, "invalid TJSON version"); }
        if !syntax(input, r, ',') || !read_payload(input, r, doc, STRING, false, true) || !syntax(input, r, ',') { return false; }
        let kind, good = read_integer(input, r, BYTE);
        if !good || !syntax(input, r, ',') { return false; }
        msg.kind = kind as! u8;
        let sequence, valid = read_integer(input, r, I32);
        if !valid || !syntax(input, r, ',') { return false; }
        msg.sequence = sequence as i32;
    }
    msg.name_length = doc.bytes.len;
    return message_type(msg.kind) || bad(r, "invalid Thrift message type");
}
fn write_header(p: Writer&, name: const u8[:], kind: u8, sequence: i32, strict: bool) -> bool {
    if !message_type(kind) { return mismatch(p.ws, 0, "invalid Thrift message type"); }
    if !goose_wire_unicode::validate_text(name, p.ws) { return false; }
    if p.protocol == Protocol.Compact {
        return put(p, 0x82) && put(p, (kind << 5) | 1) && write_varint(p, sequence as! u32) && write_binary(p, name);
    }
    if p.protocol == Protocol.Binary {
        return (!strict || put_fixed(p, 0x80010000 as u64 | kind, 4)) && write_binary(p, name) && (strict || put(p, kind)) && write_integer(p, I32, sequence);
    }
    return emit(p, "[1,") && write_payload(p, STRING, name, true) && put(p, ',') && write_integer(p, BYTE, kind) &&
        put(p, ',') && write_integer(p, I32, sequence) && put(p, ',');
}
fn root_id(s: Schema&, type_name: const u8[:], method: const u8[:], kind: u8, ws: w::DecodeWorkspace&) -> i64, bool {
    if !s.published {
        if type_name.len != 0 || s.types.len != 0 { return RAW, w::fail(ws, e::Category.APIState, 0, "unpublished Thrift schema"); }
        return RAW, true;
    }
    if kind == EXCEPTION { return s.application_exception, true; }
    let id, ok = find_type(s, type_name, Span {}, ws);
    if !ok { return RAW, false; }
    if kind == 0 {
        if s.types[id].shape == Shape.Service { return RAW, mismatch(ws, 0, "expected a Thrift value type"); }
        return id, true;
    }
    if s.types[id].shape != Shape.Service { return RAW, mismatch(ws, 0, "expected a Thrift service"); }
    var start: i64 = 0;
    for c, i in method {
        if !w::key_work(ws, 1, 0) { return RAW, false; }
        if c == ':' {
            if method[..i] != type_name { return RAW, mismatch(ws, 0, "wrong multiplexed service"); }
            start = i + 1; break;
        }
    }
    var owner = id;
    while owner != RAW {
        if !w::work(ws, 1, 0) { return RAW, false; }
        let t = s.types[owner];
        for i in t.start..(t.start + t.count) {
            let fn_def = s.methods[i];
            if !w::key_work(ws, method.len as u64 + 1, 0) { return RAW, false; }
            if spelling(s, fn_def.name) == method[start..] {
                if fn_def.oneway != (kind == ONEWAY) { return RAW, mismatch(ws, 0, "invalid oneway message type"); }
                return if kind == REPLY { fn_def.result } else { fn_def.args }, true;
            }
        }
        owner = t.value;
    }
    return RAW, w::fail(ws, e::Category.UnknownField, 0, "unknown Thrift service method");
}
fn read_body(input: const u8[:], r: Reader&, doc: a::DocumentOwner&, s: Schema&, name: const u8[:],
             envelope: bool, msg: Message&, options: Options, exact: bool) -> bool {
    if !a::begin(doc, r.ws, m::Domain.Wire, r.ws.options_id) { return false; }
    if envelope && !read_header(input, r, doc, msg, options.strict_read) { return false; }
    let id, valid = root_id(s, name, doc.bytes[..msg.name_length], msg.kind, r.ws);
    if !valid { return false; }
    let kind = if id == RAW { STRUCT } else { s.types[id].kind };
    if !decode_node(input, r, doc, s, id, Field { kind }, options.unknown) || (envelope && !separator(input, r, ']')) ||
       (r.protocol == Protocol.JSON && !skip_space(input, r)) { return false; }
    if exact && r.at != input.len { return bad(r, "trailing Thrift bytes"); }
    doc.source_length = r.at as u64;
    doc.validation_flags = a::VALID_SYNTAX;
    return a::finalize(doc, r.ws);
}
fn parse_active(input: const u8[:], r: Reader&, doc: a::DocumentOwner&, s: Schema&, name: const u8[:],
                envelope: bool, msg: Message&, options: Options, exact: bool) -> bool {
    let saved = w::mark(r.ws);
    var result = Message {};
    let ok = read_body(input, r, doc, s, name, envelope, result, options, exact);
    if !w::restore(r.ws, saved) || !ok { a::reset(doc, r.ws); return false; }
    result.owner = doc.identity; result.epoch = doc.epoch;
    msg = result;
    r.ws.state = m::State.Complete;
    return true;
}
fn profile(options: Options) -> u64 {
    var id: u64 = if options.protocol == Protocol.Binary { 1 } else if options.protocol == Protocol.Compact { 2 } else { 3 };
    if options.strict_read { id |= 4; }
    if options.strict_write { id |= 8; }
    if options.unknown == Unknown.Preserve { id |= 16; }
    if options.unknown == Unknown.Reject { id |= 32; }
    return id;
}
fn parse_next(input: const u8[:], s: Schema&, name: const u8[:], doc: a::DocumentOwner&, ws: w::DecodeWorkspace&,
              envelope: bool, msg: Message&, options: Options = Options {}, exact: bool = false) -> u64, bool {
    if !w::begin(ws, m::Format.Thrift, ws.limits, profile(options)) { return 0, false; }
    var r = Reader { ws, options.protocol };
    if !parse_active(input, r, doc, s, name, envelope, msg, options, exact) { return 0, false; }
    return r.at as u64, true;
}
fn parse_document(input: const u8[:], s: Schema&, name: const u8[:], doc: a::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var msg = Message {};
    let count, ok = parse_next(input, s, name, doc, ws, false, msg, options, true);
    return ok;
}
fn parse_document(input: const u8[:], doc: a::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var s = Schema {};
    return parse_document(input, s, "", doc, ws, options);
}
fn parse_message(input: const u8[:], s: Schema&, service_name: const u8[:], msg: Message&, doc: a::DocumentOwner&,
                 ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    let count, ok = parse_next(input, s, service_name, doc, ws, true, msg, options, true);
    return ok;
}
fn parse_message(input: const u8[:], msg: Message&, doc: a::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var s = Schema {};
    return parse_message(input, s, "", msg, doc, ws, options);
}
fn output(root: a::ValueRef, s: Schema&, name: const u8[:], method: const u8[:], kind: u8, sequence: i32,
          out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options, framed: bool, envelope: bool) -> bool {
    if !w::begin(ws, m::Format.Thrift, ws.limits, profile(options)) { return false; }
    if envelope && !message_type(kind) { return mismatch(ws, 0, "expected Thrift message type"); }
    let token, valid = a::read(root, ws);
    if !valid { return false; }
    let id, bound = root_id(s, name, method, kind, ws);
    if !bound { return false; }
    let start = out.len;
    let saved = w::mark(ws);
    let before = ws.accounting.result_bytes;
    var p = Writer { out, ws, options.protocol, true };
    let k = if id == RAW { STRUCT } else { s.types[id].kind };
    let ok = (!framed || put_fixed(p, 0, 4)) && (kind == 0 || write_header(p, method, kind, sequence, options.strict_write)) &&
        encode_node(p, root.owner, root.index, s, id, k, options.unknown, 0) && (kind == 0 || punctuation(p, ']'));
    let oversized = ok && framed && out.len - start - 4 > 0x7FFFFFFF;
    if oversized { w::fail(ws, e::Category.InvalidLength, 0, "Thrift frame exceeds i32"); }
    if !w::restore(ws, saved) || !ok || oversized {
        out.resize(start, 0);
        w::release_result(ws, ws.accounting.result_bytes - before, 0);
        return false;
    }
    if framed {
        let size = out.len - start - 4;
        for i in 4 { out[start + i] = (size >> ((3 - i) * 8)) as! u8; }
    }
    ws.state = m::State.Complete;
    return true;
}
fn write_value(root: a::ValueRef, s: Schema&, name: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    return output(root, s, name, "", 0, 0, out, ws, options, false, false);
}
fn write_value(root: a::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var s = Schema {};
    return write_value(root, s, "", out, ws, options);
}
// A static binding for goose_wire_api::to_document_bytes and generated model
// writers. No reflection, generated IDL code or runtime registry is required.
struct Binding { schema: Schema&, name: const u8[:], options: Options = Options {} }
fn write_value(root: a::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, binding: Binding) -> bool {
    return write_value(root, binding.schema, binding.name, out, ws, binding.options);
}
fn parse_document(input: const u8[:], doc: a::DocumentOwner&, ws: w::DecodeWorkspace&, binding: Binding) -> bool {
    return parse_document(input, binding.schema, binding.name, doc, ws, binding.options);
}
fn write_message(root: a::ValueRef, s: Schema&, service_name: const u8[:], method: const u8[:], kind: u8, sequence: i32,
                 out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}, framed: bool = false) -> bool {
    return output(root, s, service_name, method, kind, sequence, out, ws, options, framed, true);
}
fn write_message(root: a::ValueRef, method: const u8[:], kind: u8, sequence: i32, out: u8[>..<]&, ws: w::DecodeWorkspace&,
                 options: Options = Options {}, framed: bool = false) -> bool {
    var s = Schema {};
    return write_message(root, s, "", method, kind, sequence, out, ws, options, framed);
}
// TFramedTransport incremental receive. Supply the retained, append-only frame
// prefix. NeedInput never rescans, preallocates the declared size, or publishes
// a partial result. Reset the workspace between completed messages.
struct FrameReader { scan: frame::Reader = frame::Reader {}, identity: u64 = 0, generation: u64 = 0 }
fn read_frame(input: const u8[:], final: bool, stream: FrameReader&, s: Schema&, service_name: const u8[:], msg: Message&,
              doc: a::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> frame::Status {
    if stream.identity == 0 {
        if !w::begin(ws, m::Format.Thrift, ws.limits, profile(options)) { return frame::Status.Error; }
        stream.identity = ws.identity; stream.generation = ws.generation;
    } else if stream.identity != ws.identity || !w::resume(ws, stream.generation, profile(options)) {
        w::fail(ws, e::Category.APIState, 0, "stale Thrift receive operation"); return frame::Status.Error;
    }
    var record = frame::Record {};
    let status = frame::length_next(input, stream.scan, final, min(0x7FFFFFFF, ws.limits.input_bytes), record, ws);
    if status == frame::Status.NeedInput { ws.state = m::State.Suspended; return status; }
    stream.identity = 0;
    if status == frame::Status.End { ws.state = m::State.Complete; return status; }
    if status == frame::Status.Error { return status; }
    var r = Reader { ws: ws, protocol: options.protocol, prepaid: true };
    if !parse_active(input[record.start..record.end], r, doc, s, service_name, true, msg, options, true) { return frame::Status.Error; }
    return frame::Status.Record;
}
