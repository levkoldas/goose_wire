import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.xml;
import goose_wire.adapters;
namespace x = goose_wire_xml;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

fn part(trace: u8[>..]&, text: const u8[:]) {
    trace.push(' ');
    for b in text {
        trace.push(goose_wire_adapters::hex_symbol(b >> 4));
        trace.push(goose_wire_adapters::hex_symbol(b & 15));
    }
}
fn expanded(trace: u8[>..]&, doc: t::DocumentOwner&, i: i64) {
    part(trace, x::data(doc, i + 2));
    part(trace, x::data(doc, i + 1)[(doc.tokens[i + 1].c as i64)..]);
}
fn events(trace: u8[>..]&, doc: t::DocumentOwner&) {
    var stack: u32[>..<] = [];
    var i: i64 = 1;
    loop {
        while stack.len > 0 && stack[stack.len - 1] == i {
            stack.pop(); trace.append("E\n");
        }
        if i == doc.tokens.len { break; }
        let token = doc.tokens[i];
        if token.flags == x::ELEMENT {
            trace.push('S'); expanded(trace, doc, i); trace.push('\n');
            stack.push(token.next); i += 3; continue;
        }
        if token.flags == x::ENTITY { i += 2; continue; }
        if x::attribute_kind(token.flags) && x::data(doc, i + 2) != x::XMLNS_URI {
            trace.push('A'); expanded(trace, doc, i); part(trace, x::data(doc, i + 3)); trace.push('\n');
        } else if token.flags == x::PI {
            trace.push('P'); part(trace, x::data(doc, i + 1)); part(trace, x::data(doc, i + 2)); trace.push('\n');
        } else if token.flags == x::COMMENT || token.flags == x::CDATA || token.flags == x::TEXT && stack.len > 0 {
            trace.push(if token.flags == x::COMMENT { 'C' } else if token.flags == x::CDATA { 'D' } else { 'T' });
            part(trace, x::data(doc, i)); trace.push('\n');
        }
        i = token.next;
    }
}
fn main() {
    assert(arg_count() == 4);
    var source: u8[>..] = []; arg(1, source);
    var output: u8[>..] = []; arg(2, output);
    var event_path: u8[>..] = []; arg(3, event_path);
    var input: u8[>..] = []; assert(read_file(source, input));
    var doc = t::DocumentOwner {}; var ws = w::DecodeWorkspace {};
    if !x::parse_document(input, doc, ws) {
        assert(!doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
        print(goose_wire_error::name(ws.error.category), ": ", ws.error.detail, " at ", ws.error.offset);
        return;
    }
    var trace: u8[>..] = []; events(trace, doc); assert(write_file(event_path, trace));
    assert(w::reset(ws)); var out: u8[>..<] = [];
    assert(x::write_document(doc, out, ws)); assert(write_file(output, out));
}
