namespace goose_wire_derive_diagnostics;
import std;
import .input;
import .graph;
import goose_wire.tape;

// Native records and original policy tokens, never decoded-string offsets.
struct Site {
    type_record: u32 = 0xFFFFFFFF,
    record: u32 = 0xFFFFFFFF,
    parent_record: u32 = 0xFFFFFFFF,
    policy_token: u32 = 0xFFFFFFFF
}
// Call before validation. Own the original bytes so diagnostics outlive input buffers.
fn context(graph: goose_wire_derive_graph::Graph&, source: const u8[:], path: const u8[:]) {
    graph.policy_source.resize(0, 0); graph.policy_source.append(source);
    graph.policy_path.resize(0, 0); graph.policy_path.append(path);
}
fn native_source(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, record: u32) {
    let source = goose_wire_derive_input::member(meta, record, "source");
    let declaration = goose_wire_derive_input::member(meta, record, "declaration");
    // Nominal types carry their declaration separately from an instantiation site.
    let at = if goose_wire_derive_input::string(meta, declaration, "file").len != 0 { declaration } else { source };
    let file = goose_wire_derive_input::string(meta, at, "file");
    if file.len == 0 { return; }
    out.append("; native "); out.append(file);
    let line, line_ok = goose_wire_derive_input::integer(meta, at, "line");
    let column, column_ok = goose_wire_derive_input::integer(meta, at, "column");
    if line_ok && line > 0 {
        format(out, ":", line);
        if column_ok && column > 0 { format(out, ":", column); }
    }
}
fn policy_source(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, side: goose_wire_tape::DocumentOwner&, token: u32) {
    if token == goose_wire_derive_input::ABSENT || token as i64 >= side.spans.len { return; }
    let span = side.spans[token];
    out.append("; policy ");
    if graph.policy_path.len != 0 { out.append(graph.policy_path); }
    if graph.policy_source.len != 0 && side.source_length == graph.policy_source.len as u64 && span.start < graph.policy_source.len as u64 {
        var line: u64 = 1; var column: u64 = 1;
        for c in graph.policy_source[..(span.start as i64)] {
            if c == '\n' { line++; column = 1; } else { column++; }
        }
        if graph.policy_path.len != 0 { out.push(':'); }
        format(out, line, ":", column, " ");
    } else if graph.policy_path.len != 0 { out.push(' '); }
    format(out, "bytes ", span.start, "..", span.end);
}
fn site(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, value: Site) {
    out.append(goose_wire_derive_input::string(meta, value.type_record, "spelling"));
    if value.parent_record != goose_wire_derive_input::ABSENT && value.parent_record != value.type_record && value.parent_record != value.record {
        out.append("::"); out.append(goose_wire_derive_input::string(meta, value.parent_record, "name"));
    }
    if value.record != value.type_record {
        let name = goose_wire_derive_input::string(meta, value.record, "name");
        if name.len != 0 { out.append("::"); out.append(name); }
    }
    native_source(out, meta, value.record);
    policy_source(out, graph, side, value.policy_token);
}
fn fail_two(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&,
            message: const u8[:], first: Site, second: Site) -> bool {
    if graph.error.len != 0 { return false; }
    graph.error.append(message); graph.error.append("; first: ");
    site(graph.error, graph, meta, side, first);
    graph.error.append("; second: "); site(graph.error, graph, meta, side, second);
    return false;
}
