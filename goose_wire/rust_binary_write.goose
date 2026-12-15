namespace goose_wire_rust_binary_write;
import std;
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
import rust_binary;

// The counting sink shares all schema, ordering, scalar and length checks.
// It never emits or charges output bytes, nor copies payloads.
struct Size { len: i64 = 0 }
fn admit(ws: goose_wire_workspace::DecodeWorkspace&, out: Size&, n: u64, limit: u64) -> bool {
    if !goose_wire_workspace::admit_extent(ws, out.len as u64, n, min(limit, ws.limits.output_bytes), out.len as u64, "encoded size exceeds limit") ||
       !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, n, out.len as u64) { return false; }
    out.len += n as i64;
    return true;
}
fn admit(ws: goose_wire_workspace::DecodeWorkspace&, out: u8[>..<]&, n: u64, limit: u64) -> bool {
    let offset = ws.accounting.output_bytes;
    return goose_wire_workspace::admit_extent(ws, offset, n, limit, offset, "configured byte limit exceeded") &&
        goose_wire_workspace::admit_native_bytes(ws, out.len as u64, n, offset) &&
        goose_wire_workspace::admit_output(ws, n, offset) && goose_wire_workspace::reserve_result(ws, n, offset);
}
fn write_word<T>(bits: goose_wire_integer::UInt128, natural: u32, variable: bool, config: goose_wire_rust_binary_schema::Config,
                 out: T&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let width = if variable { goose_wire_rust_binary::minimal_width(bits) } else { natural };
    let marker = variable && width > 1;
    if !admit(ws, out, width as u64 + (if marker { 1 } else { 0 }), config.size_limit) { return false; }
    const if !same<T, Size> {
        if marker { out.push(if width == 2 { 251 } else if width == 4 { 252 } else if width == 8 { 253 } else { 254 }); }
        for i in width {
            let pos = if config.big_endian { width - 1 - i } else { i };
            let limb = if pos < 8 { bits.lo } else { bits.hi };
            out.push(((limb >> ((pos % 8) * 8)) & 255) as u8);
        }
    }
    return true;
}
fn emit<T>(token: goose_wire_model::Token, item: const goose_wire_descriptor::TypeDescriptor&, doc: goose_wire_tape::DocumentOwner&,
           out: T&, ws: goose_wire_workspace::DecodeWorkspace&, config: goose_wire_rust_binary_schema::Config) -> bool {
    let k = item.kind;
    let borsh = config.format == goose_wire_model::Format.Borsh;
    let width = goose_wire_rust_binary_schema::width(item, borsh);
    let variable = goose_wire_rust_binary_schema::variable(config, width, k);
    if k == goose_wire_model::CHAR {
        // https://docs.rs/crate/bincode/2.0.1/source/src/enc/impls.rs
        var bytes: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(bytes, token.a as u32) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, out.len as u64, "invalid char"); }
        if !goose_wire_rust_binary_schema::bounds(item, bytes.len as u64, ws, out.len as u64) || !admit(ws, out, bytes.len as u64, config.size_limit) { return false; }
        const if !same<T, Size> { out.append(bytes); }
        return true;
    }
    if k == goose_wire_model::TEXT || k == goose_wire_model::BYTES {
        if !goose_wire_model::within(token.a, token.b, doc.bytes.len as u64) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, out.len as u64, "invalid byte span");
        }
        let bytes = doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
        if k == goose_wire_model::TEXT && !goose_wire_unicode::validate_text(bytes, ws) { return false; }
        if width != 0 && !write_word(goose_wire_integer::from_u64(token.b), width, variable, config, out, ws) { return false; }
        if !admit(ws, out, token.b, config.size_limit) { return false; }
        const if !same<T, Size> {
            var i: i64 = 0;
            while i < bytes.len {
                let n = min(256, bytes.len - i);
                out.append(bytes[i..(i + n)]);
                i += n;
                if !goose_wire_workspace::cancellation_probe(ws, n as u64, out.len as u64) { return false; }
            }
        }
        return true;
    }
    if width == 0 { return true; }
    var bits = goose_wire_integer::UInt128 { token.a, token.b };
    if k == goose_wire_model::SOME { bits.lo = if token.kind == goose_wire_model::SOME { 1 } else { 0 }; }
    else if k == goose_wire_model::ENUM { bits = goose_wire_integer::from_u64(goose_wire_rust_binary_schema::tag(item, token.a, borsh)); }
    else if k == goose_wire_model::MAP || k == goose_wire_model::SEQUENCE { bits = goose_wire_integer::from_u64(token.c); }
    else if variable && goose_wire_postcard::signed_kind(k) { bits = goose_wire_integer::zigzag_encode(goose_wire_integer::Int128 { token.a, token.b }); }
    return write_word(bits, width, variable, config, out, ws);
}
fn walk<T>(root: goose_wire_tape::ValueRef, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32, out: T&, ws: goose_wire_workspace::DecodeWorkspace&,
        config: goose_wire_rust_binary_schema::Config, planning: bool) -> bool {
    var index = root.index;
    var id = root_type;
    let end = root.owner.tokens[index].next;
    let base = ws.frames.len;
    loop {
        let at = ws.accounting.output_bytes;
        if !goose_wire_workspace::work(ws, 1, at) { return false; }
        if index >= end || end > root.owner.tokens.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, at, "child escapes model subtree"); }
        let item = graph.types[id];
        var token = root.owner.tokens[index];
        let frame_type, ok = goose_wire_rust_binary_schema::resolve(graph, item, token, ws, at, true);
        if !ok { return false; }
        if planning {
            if goose_wire_rust_binary_schema::ordered(item) && token.c > 1 && !goose_wire_rust_binary_order::remember(ws, index) { return false; }
        } else if !emit(token, item, root.owner, out, ws, config) { return false; }
        if goose_wire_model::compound(token.kind) {
            if !goose_wire_rust_binary_schema::push(ws, index, token, frame_type, at) { return false; }
        } else if token.next != index + 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, at, "scalar has descendants"); }
        index++;
        if !goose_wire_workspace::cancellation_probe(ws, 1, at) { return false; }
        while ws.frames.len > base {
            let frame = ws.frames[ws.frames.len - 1];
            if frame.count == 0 {
                let parent = root.owner.tokens[frame.token];
                if !planning && ws.slots.len != 0 && (frame.kind == goose_wire_model::MAP || frame.kind == goose_wire_model::SEQUENCE &&
                   goose_wire_rust_binary_schema::ordered(graph.types[frame.mark as u32])) {
                    // Sorted visitation does not necessarily finish at the
                    // physically last child. Natural order was checked in plan.
                    index = parent.next;
                } else if index != parent.next { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, at, "unexpected model children"); }
                ws.frames.pop();
                if !goose_wire_workspace::release_scratch(ws, 30, at) || !goose_wire_workspace::work(ws, 1, at) { return false; }
                continue;
            }
            if !planning && ws.slots.len != 0 {
                let child, valid = goose_wire_rust_binary_order::child(ws, frame.token, frame.kind, frame.position, index);
                if !valid { return false; }
                index = child;
            }
            let next, valid = goose_wire_rust_binary_schema::child(graph, root.owner, ws, true, index, at);
            if !valid { return false; }
            id = next;
            break;
        }
        if ws.frames.len == base { return true; }
    }
}
fn write_value<T>(root: goose_wire_tape::ValueRef, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
                  out: T&, ws: goose_wire_workspace::DecodeWorkspace&, config: goose_wire_rust_binary_schema::Config) -> bool {
    if !goose_wire_workspace::begin(ws, config.format, ws.limits, goose_wire_rust_binary::profile(config)) { return false; }
    if !goose_wire_tape::valid(root) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale Rust binary model reference"); }
    let start = out.len;
    let result = ws.accounting.result_bytes;
    let saved = goose_wire_workspace::mark(ws);
    var plan = false;
    var ok = goose_wire_rust_binary_schema::validate(graph, root_type, ws, plan);
    if ok && plan {
        ok = walk(root, graph, root_type, out, ws, config, true) && goose_wire_rust_binary_order::prepare(root.owner, ws);
    }
    if ok { ok = walk(root, graph, root_type, out, ws, config, false); }
    if !ok { goose_wire_postcard::attach_path(root.owner, graph, ws); }
    if !goose_wire_workspace::restore(ws, saved) || !ok {
        const if same<T, Size> { out.len = start; } else {
            out.resize(start, 0);
            if !goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - result, 0) { return false; }
        }
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn encoded_size(root: goose_wire_tape::ValueRef, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
                ws: goose_wire_workspace::DecodeWorkspace&, config: goose_wire_rust_binary_schema::Config) -> u64, bool {
    var sink = Size {};
    let ok = write_value(root, graph, root_type, sink, ws, config);
    return sink.len as u64, ok;
}
