import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.workspace;
import .input;
import .source_map;

struct Expected {
    start: i64,
    end: i64,
    record: u32 = goose_wire_derive_input::ABSENT
}
fn setup(meta: goose_wire_tape::DocumentOwner&) {
    // Controls, quotes, backslashes and UTF-8 exercise JSON-safe source paths.
    let metadata = """{"type":{"source":{"file":"models\\path\"line\n\u0001-é.goose","line":7,"column":2}},"field":{"source":{"file":"field.goose","line":11,"column":9}},"helper":{"source":{"file":"helper.goose","line":23,"column":1}},"missing":{},"incomplete":{"source":{"file":"unknown.goose","line":0,"column":1}}}""";
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(metadata, meta, ws));
}
fn check(generated: const u8[:], meta: goose_wire_tape::DocumentOwner&, expected: const Expected[:]) {
    var out: u8[>..] = [];
    out.append("prefix");
    goose_wire_derive_source_map::manifest(out, generated, meta);
    var repeated: u8[>..] = [];
    goose_wire_derive_source_map::manifest(repeated, generated, meta);
    assert(out[..6] == "prefix" && out[6..] == repeated);
    var mapping = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(out[6..], mapping, ws));
    assert(mapping.tokens[0].kind == goose_wire_model::SEQUENCE);
    assert(mapping.tokens[0].c == expected.len as u64);
    var at: u32 = 1;
    var next_line: i64 = 1;
    for wanted in expected {
        assert(wanted.start == next_line && wanted.end >= wanted.start);
        let start, start_ok = goose_wire_derive_input::integer(mapping, at, "generated_start");
        let end, end_ok = goose_wire_derive_input::integer(mapping, at, "generated_end");
        assert(start_ok && end_ok && start == wanted.start && end == wanted.end);
        if wanted.record == goose_wire_derive_input::ABSENT {
            assert(goose_wire_derive_input::string(mapping, at, "origin") == "generated-runtime");
            assert(goose_wire_derive_input::member(mapping, at, "source") == goose_wire_derive_input::ABSENT);
            assert(goose_wire_derive_input::member(mapping, at, "record") == goose_wire_derive_input::ABSENT);
        } else {
            assert(goose_wire_derive_input::string(mapping, at, "origin") == "native");
            let record, record_ok = goose_wire_derive_input::integer(mapping, at, "record");
            assert(record_ok && record == wanted.record as i64);
            let source = goose_wire_derive_input::member(mapping, at, "source");
            let original = goose_wire_derive_input::member(meta, wanted.record, "source");
            assert(goose_wire_derive_input::string(mapping, source, "file") == goose_wire_derive_input::string(meta, original, "file"));
            for key in ["line", "column"] {
                let actual, actual_ok = goose_wire_derive_input::integer(mapping, source, key);
                let native, native_ok = goose_wire_derive_input::integer(meta, original, key);
                assert(actual_ok && native_ok && actual == native);
            }
        }
        next_line = wanted.end + 1;
        at = mapping.tokens[at].next;
    }
    assert(at == mapping.tokens[0].next);
    var lines: i64 = 0;
    for c, index in generated { if c == '\n' || index == generated.len - 1 { lines++; } }
    assert(next_line == lines + 1);
}
fn test_marker_api() {
    var out: u8[>..] = [];
    out.append("code");
    goose_wire_derive_source_map::marker(out, 42);
    goose_wire_derive_source_map::clear(out);
    goose_wire_derive_source_map::marker(out, 0);
    assert(out == "code\n// goose_wire-source:42\n// goose_wire-source:end\n// goose_wire-source:0\n");
    var empty: u8[>..] = [];
    goose_wire_derive_source_map::clear(empty);
    assert(empty == "// goose_wire-source:end\n");
}
fn test_ranges() {
    var meta = goose_wire_tape::DocumentOwner {}; setup(meta);
    let type_record = goose_wire_derive_input::member(meta, 0, "type");
    let field = goose_wire_derive_input::member(meta, 0, "field");
    var generated: u8[>..] = [];
    generated.append("import std;\n");
    goose_wire_derive_source_map::marker(generated, type_record);
    generated.append("fn value() {\n    return 1;\n}\n");
    goose_wire_derive_source_map::marker(generated, field);
    generated.append("let field = 1;\n");
    goose_wire_derive_source_map::clear(generated);
    generated.append("runtime tail");
    let expected: Expected[5] = [Expected { 1, 2 }, Expected { 3, 5, type_record }, Expected { 6, 6 }, Expected { 7, 7, field }, Expected { 8, 9 }];
    check(generated, meta, expected);
}
fn test_empty_and_line_endings() {
    var meta = goose_wire_tape::DocumentOwner {}; setup(meta);
    let none: Expected[0] = [];
    let one: Expected[1] = [Expected { 1, 1 }];
    let two: Expected[1] = [Expected { 1, 2 }];
    check("", meta, none);
    check("\n", meta, one);
    check("unterminated", meta, one);
    check("terminated\n", meta, one);
    check("\r\n", meta, one);
    check("\n\n", meta, two);
    check("line\r\nlast", meta, two);
    let record = goose_wire_derive_input::member(meta, 0, "type");
    var generated: u8[>..] = [];
    format(generated, "// goose_wire-source:", record, "\r\nvalue\r\n// goose_wire-source:end");
    let marked: Expected[3] = [Expected { 1, 1 }, Expected { 2, 2, record }, Expected { 3, 3 }];
    check(generated, meta, marked);
}
fn test_lexical_boundaries() {
    var meta = goose_wire_tape::DocumentOwner {}; setup(meta);
    let record = goose_wire_derive_input::member(meta, 0, "type");
    var generated: u8[>..] = [];
    goose_wire_derive_source_map::marker(generated, record);
    generated.append("let text = \"\"\"\n// goose_wire-source:end\n// goose_wire-source:4294967295\n\"\"\";\n");
    generated.append("let escaped = \"\\\"// goose_wire-source:end\\\\\";\n");
    generated.append("let apostrophe = '\\\'';\nlet quoted = '\"';\n");
    generated.append("/* outer\n// goose_wire-source:end\n/* inner\n// goose_wire-source:end\n*/\n*/\n");
    generated.append("    // goose_wire-source:end\nlet x = 1; // goose_wire-source:end\n");
    generated.append("// goose_wire-source:end trailing\n// goose_wire-source:\n// goose_wire-source:-1\n// goose_wire-source:4294967296\n// goose_wire-source:1x\n");
    goose_wire_derive_source_map::clear(generated);
    generated.append("runtime");
    // The indented standalone marker at line 15 is formatter-valid; inline,
    // quoted and block-comment markers above remain ordinary source content.
    let expected: Expected[3] = [Expected { 1, 1 }, Expected { 2, 14, record }, Expected { 15, 23 }];
    check(generated, meta, expected);
}
fn test_origin_switches() {
    var meta = goose_wire_tape::DocumentOwner {}; setup(meta);
    let outer = goose_wire_derive_input::member(meta, 0, "type");
    let helper = goose_wire_derive_input::member(meta, 0, "helper");
    var generated: u8[>..] = [];
    goose_wire_derive_source_map::marker(generated, outer);       // 1
    generated.append("type\n");                            // 2
    goose_wire_derive_source_map::marker(generated, helper);      // 3
    generated.append("helper\n");                          // 4
    goose_wire_derive_source_map::marker(generated, outer);       // 5
    generated.append("type again\n");                      // 6
    goose_wire_derive_source_map::clear(generated);               // 7
    goose_wire_derive_source_map::clear(generated);               // 8
    goose_wire_derive_source_map::marker(generated, outer);       // 9
    goose_wire_derive_source_map::marker(generated, outer);       // 10
    generated.append("type final");                        // 11
    let expected: Expected[8] = [Expected { 1, 1 }, Expected { 2, 2, outer }, Expected { 3, 3 }, Expected { 4, 4, helper }, Expected { 5, 5 }, Expected { 6, 6, outer }, Expected { 7, 10 }, Expected { 11, 11, outer }];
    check(generated, meta, expected);
}
fn test_runtime_records() {
    var meta = goose_wire_tape::DocumentOwner {}; setup(meta);
    var generated: u8[>..] = [];
    for record in [goose_wire_derive_input::member(meta, 0, "missing"), goose_wire_derive_input::member(meta, 0, "incomplete"), 0xFFFFFFFE as u32, goose_wire_derive_input::ABSENT] {
        goose_wire_derive_source_map::marker(generated, record);
        generated.append("generated helper\n");
    }
    let expected: Expected[1] = [Expected { 1, 8 }];
    check(generated, meta, expected);
}
fn main() {
    test_marker_api();
    test_ranges();
    test_empty_and_line_endings();
    test_lexical_boundaries();
    test_origin_switches();
    test_runtime_records();
    print("native generated-source map cases complete");
}
