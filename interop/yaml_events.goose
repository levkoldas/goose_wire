import std;
import os;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.yaml;

// Event notation: https://github.com/yaml/yaml-test-suite
recursive fn event(tree: goose_wire_yaml::Syntax&, id: i64, out: u8[>..]&) {
    let node = tree.nodes[id];
    let mapping = node.kind == goose_wire_yaml::Kind.Mapping;
    if node.kind == goose_wire_yaml::Kind.Alias {
        out.append("=ALI *"); out.append(tree.bytes[node.text.start..node.text.end]); out.push('\n'); return;
    }
    if node.kind == goose_wire_yaml::Kind.Scalar { out.append("=VAL"); }
    else {
        if mapping { out.append("+MAP"); } else { out.append("+SEQ"); }
        if node.style == goose_wire_yaml::Style.Flow {
            if mapping { out.append(" {}"); } else { out.append(" []"); }
        }
    }
    if node.anchor.end != node.anchor.start { out.append(" &"); out.append(tree.bytes[node.anchor.start..node.anchor.end]); }
    if node.tag.end != node.tag.start { out.append(" <"); out.append(tree.bytes[node.tag.start..node.tag.end]); out.push('>'); }
    if node.kind == goose_wire_yaml::Kind.Scalar {
        out.push(' ');
        if node.style == goose_wire_yaml::Style.Single { out.push('\''); }
        else if node.style == goose_wire_yaml::Style.Double { out.push('"'); }
        else if node.style == goose_wire_yaml::Style.Literal { out.push('|'); }
        else if node.style == goose_wire_yaml::Style.Folded { out.push('>'); }
        else { out.push(':'); }
        for c in tree.bytes[node.text.start..node.text.end] {
            if c == '\n' { out.append("\\n"); }
            else if c == '\r' { out.append("\\r"); }
            else if c == '\t' { out.append("\\t"); }
            else if c == '\\' { out.append("\\\\"); }
            else if c == 0 { out.append("\\0"); }
            else if c == 8 { out.append("\\b"); }
            else { out.push(c); }
        }
        out.push('\n'); return;
    }
    out.push('\n');
    var child = node.first;
    while child >= 0 { event(tree, child, out); child = tree.nodes[child].sibling; }
    if mapping { out.append("-MAP\n"); } else { out.append("-SEQ\n"); }
}
fn main() {
    assert(arg_count() == 3 || arg_count() == 4);
    var input: u8[>..] = []; arg(1, input);
    var output: u8[>..] = []; arg(2, output);
    var data: u8[>..] = []; assert(read_file(input, data));
    var out: u8[>..] = [];
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var tree = goose_wire_yaml::Syntax {};
    var doc = goose_wire_tape::DocumentOwner {};
    var yaml: u8[>..<] = [];
    var mode: u8[>..] = [];
    var options = goose_wire_yaml::Options {};
    if arg_count() == 4 {
        arg(3, mode);
        if mode == "flow" { options.layout = goose_wire_yaml::Layout.Flow; }
        else if mode == "folded" { options.strings = goose_wire_yaml::StringStyle.Folded; }
        else if mode == "literal" { options.strings = goose_wire_yaml::StringStyle.Literal; }
        else { assert(mode == "block"); }
    }
    var i = 0;
    while i < data.len {
        let size = binary::u32le(data, i); i += 4;
        let end = i + size;
        assert(goose_wire_workspace::reset(ws));
        if mode.len > 0 {
            yaml.resize(0, 0);
            if goose_wire_yaml::parse_document(data[i..end], doc, ws) && goose_wire_workspace::reset(ws) &&
               goose_wire_yaml::write_value(goose_wire_tape::root(doc), yaml, ws, options) {
                assert(ws.accounting.result_bytes == yaml.len as u64 && ws.accounting.output_bytes == ws.accounting.result_bytes);
                out.append(yaml);
            } else {
                out.append("error "); format(out, ws.error.offset); out.push(' '); out.append(ws.error.detail);
            }
        } else if goose_wire_yaml::parse_syntax(data[i..end], tree, ws) {
            out.append("+STR\n");
            for doc in tree.documents {
                if doc.explicit_start { out.append("+DOC ---\n"); } else { out.append("+DOC\n"); }
                event(tree, doc.root, out);
                if doc.explicit_end { out.append("-DOC ...\n"); } else { out.append("-DOC\n"); }
            }
            out.append("-STR\n");
        } else {
            out.append("error "); format(out, ws.error.offset); out.push(' '); out.append(ws.error.detail);
        }
        out.push(0); i = end;
    }
    assert(write_file(output, out));
}
