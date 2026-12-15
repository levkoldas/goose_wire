namespace goose_wire_derive_builtin;
import std;
import .input;
import .graph;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.descriptor;

// Generator-only classification: the wire kind comes from the concrete T.
let NONZERO: u8 = 255;

// Recognition is nominal: application structs with matching names or layouts
// never acquire a serialization meaning accidentally.
fn semantic_kind(meta: goose_wire_tape::DocumentOwner&, record: u32) -> u8 {
    let origin = goose_wire_derive_input::string(meta, record, "origin");
    let kind = goose_wire_derive_input::string(meta, record, "kind");
    if kind == "enum" && origin == "goose_wire_model::Option" { return goose_wire_model::SOME; }
    if kind == "enum" && origin == "goose_wire_model::Presence" { return goose_wire_model::NEWTYPE; }
    if kind != "struct" { return 0; }
    if origin == "goose_wire_value::OrderedMap" { return goose_wire_model::MAP; }
    if origin == "goose_wire_model::Text" { return goose_wire_model::TEXT; }
    if origin == "goose_wire_model::Bytes" { return goose_wire_model::BYTES; }
    if origin == "goose_wire_model::Char" { return goose_wire_model::CHAR; }
    if origin == "goose_wire_model::NonZero" { return NONZERO; }
    if origin == "goose_wire_integer::UInt128" { return goose_wire_model::U128; }
    if origin == "goose_wire_integer::Int128" { return goose_wire_model::I128; }
    return 0;
}
fn is_builtin(meta: goose_wire_tape::DocumentOwner&, record: u32) -> bool { return semantic_kind(meta, record) != 0; }
struct MapTypes {
    key: u32 = 0xFFFFFFFF,
    value: u32 = 0xFFFFFFFF,
    entry: u32 = 0xFFFFFFFF,
    entries: u32 = 0xFFFFFFFF
}
fn field_type(meta: goose_wire_tape::DocumentOwner&, record: u32, name: const u8[:], index: i64) -> u32 {
    let fields = goose_wire_derive_input::member(meta, record, "fields");
    if goose_wire_derive_input::kind(meta, fields) != goose_wire_model::SEQUENCE { return goose_wire_derive_input::ABSENT; }
    var at = fields + 1;
    while at < meta.tokens[fields].next {
        let actual, indexed = goose_wire_derive_input::integer(meta, at, "index");
        if indexed && actual == index && goose_wire_derive_input::string(meta, at, "name") == name &&
           !goose_wire_derive_input::truth(meta, at, "padding") {
            let target, ok = goose_wire_derive_input::integer(meta, at, "type");
            if ok && target <= 0xFFFFFFFF { return target as u32; }
        }
        at = meta.tokens[at].next;
    }
    return goose_wire_derive_input::ABSENT;
}
fn field_count(meta: goose_wire_tape::DocumentOwner&, record: u32) -> u64 {
    let fields = goose_wire_derive_input::member(meta, record, "fields");
    return if goose_wire_derive_input::kind(meta, fields) == goose_wire_model::SEQUENCE { meta.tokens[fields].c } else { 0xFFFFFFFFFFFFFFFF };
}
fn argument(meta: goose_wire_tape::DocumentOwner&, record: u32, index: u32, count: u64) -> u32 {
    let args = goose_wire_derive_input::member(meta, record, "arguments");
    if goose_wire_derive_input::kind(meta, args) != goose_wire_model::SEQUENCE || meta.tokens[args].c != count { return goose_wire_derive_input::ABSENT; }
    var at = args + 1;
    for i in index { at = meta.tokens[at].next; }
    let id, ok = goose_wire_derive_input::number(meta, at);
    return if ok && id <= 0xFFFFFFFF { id as u32 } else { goose_wire_derive_input::ABSENT };
}
fn integer_kind(storage: const u8[:]) -> u8 {
    if storage == "u8" { return goose_wire_model::U8; } if storage == "u16" { return goose_wire_model::U16; }
    if storage == "u32" { return goose_wire_model::U32; } if storage == "u64" { return goose_wire_model::U64; }
    if storage == "i8" { return goose_wire_model::I8; } if storage == "i16" { return goose_wire_model::I16; }
    if storage == "i32" { return goose_wire_model::I32; } if storage == "i64" { return goose_wire_model::I64; }
    return 0;
}
fn nonzero_kind(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, record: u32) -> u8 {
    let inner = argument(meta, record, 0, 1);
    if inner >= graph.nodes.len { return 0; }
    let child = graph.nodes[inner].record;
    if goose_wire_derive_input::string(meta, child, "kind") == "integer" {
        return integer_kind(goose_wire_derive_input::string(meta, child, "storage"));
    }
    let kind = semantic_kind(meta, child);
    return if kind == goose_wire_model::I128 || kind == goose_wire_model::U128 { kind } else { 0 };
}
// ABSENT key/value means the compiler layout does not match the runtime ABI.
fn map_types(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) -> MapTypes {
    let record = graph.nodes[id].record;
    var result = MapTypes {};
    if semantic_kind(meta, record) != goose_wire_model::MAP || field_count(meta, record) != 1 { return result; }
    let key = argument(meta, record, 0, 2);
    let value = argument(meta, record, 1, 2);
    let entries = field_type(meta, record, "entries", 0);
    if key >= graph.nodes.len || value >= graph.nodes.len || entries >= graph.nodes.len { return result; }
    let array = graph.nodes[entries].record;
    if goose_wire_derive_input::string(meta, array, "kind") != "array" ||
       goose_wire_derive_input::string(meta, array, "array_kind") != "sized" { return result; }
    let entry, ok = goose_wire_derive_input::integer(meta, array, "element");
    if !ok || entry >= graph.nodes.len { return result; }
    let item = graph.nodes[entry].record;
    if goose_wire_derive_input::string(meta, item, "kind") != "struct" ||
       goose_wire_derive_input::string(meta, item, "origin") != "goose_wire_value::Entry" || field_count(meta, item) != 2 ||
       argument(meta, item, 0, 2) != key || argument(meta, item, 1, 2) != value ||
       field_type(meta, item, "key", 0) != key || field_type(meta, item, "value", 1) != value { return result; }
    return MapTypes { key, value, entry as u32, entries };
}
fn lawful_key(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    if id >= graph.nodes.len { return false; }
    let record = graph.nodes[id].record;
    let native = goose_wire_derive_input::string(meta, record, "kind");
    if native == "boolean" || native == "integer" { return true; }
    let kind = semantic_kind(meta, record);
    return kind == goose_wire_model::TEXT || kind == goose_wire_model::BYTES || kind == goose_wire_model::CHAR ||
        kind == goose_wire_model::U128 || kind == goose_wire_model::I128 || kind == NONZERO;
}
fn storage(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, expected: const u8[:]) -> bool {
    return id < graph.nodes.len && goose_wire_derive_input::string(meta, graph.nodes[id].record, "kind") == "integer" &&
        goose_wire_derive_input::string(meta, graph.nodes[id].record, "storage") == expected;
}
fn validate(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    let node = graph.nodes[id];
    let kind = semantic_kind(meta, node.record);
    if kind == 0 { return goose_wire_derive_graph::fail(graph, "expected an exact goose_wire builtin origin"); }
    let policy = node.policy;
    if policy != goose_wire_derive_input::ABSENT {
        var at = policy + 1;
        while at < side.tokens[policy].next {
            if goose_wire_derive_input::text(side, at) != "derive" { return goose_wire_derive_graph::fail(graph, "builtin scalar/map representation cannot use struct policies"); }
            at = side.tokens[at + 1].next;
        }
    }
    var valid = false;
    var key: u32 = goose_wire_derive_input::ABSENT;
    if kind == goose_wire_model::MAP {
        let types = map_types(graph, meta, id);
        key = types.key;
        valid = key != goose_wire_derive_input::ABSENT;
        if valid && !lawful_key(graph, meta, key) {
            return goose_wire_derive_graph::fail(graph, "OrderedMap default key equality requires bool, integer, NonZero, Text, Bytes, Char, Int128 or UInt128; floating/composite keys require an explicit lawful scalar or encoded-key representation adapter");
        }
    } else if kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE {
        let inner = argument(meta, node.record, 0, 1);
        let variants = goose_wire_derive_input::member(meta, node.record, "variants");
        if inner < graph.nodes.len && goose_wire_derive_input::kind(meta, variants) == goose_wire_model::SEQUENCE && meta.tokens[variants].c == 2 {
            let empty = variants + 1;
            let full = meta.tokens[empty].next;
            valid = goose_wire_derive_input::string(meta, empty, "name") == (if kind == goose_wire_model::SOME { "None" } else { "Missing" }) &&
                goose_wire_derive_input::string(meta, empty, "payload") == "unit" &&
                goose_wire_derive_input::string(meta, full, "name") == (if kind == goose_wire_model::SOME { "Some" } else { "Present" }) &&
                field_count(meta, full) == 1 && field_type(meta, full, "value", 0) == inner;
        }
    } else if kind == goose_wire_model::TEXT || kind == goose_wire_model::BYTES {
        let bytes = field_type(meta, node.record, "bytes", 0);
        if field_count(meta, node.record) == 1 && bytes < graph.nodes.len {
            let array = graph.nodes[bytes].record;
            let element, ok = goose_wire_derive_input::integer(meta, array, "element");
            valid = goose_wire_derive_input::string(meta, array, "kind") == "array" &&
                goose_wire_derive_input::string(meta, array, "array_kind") == "sized" && ok && element < graph.nodes.len && storage(graph, meta, element as u32, "u8");
        }
    } else if kind == goose_wire_model::CHAR {
        valid = field_count(meta, node.record) == 1 && storage(graph, meta, field_type(meta, node.record, "scalar", 0), "u32");
    } else if kind == NONZERO {
        if nonzero_kind(graph, meta, node.record) == 0 {
            return goose_wire_derive_graph::fail(graph, "NonZero requires a native integer, Int128 or UInt128 argument");
        }
        valid = field_count(meta, node.record) == 1 && field_type(meta, node.record, "value", 0) == argument(meta, node.record, 0, 1);
    } else {
        valid = field_count(meta, node.record) == 2 && storage(graph, meta, field_type(meta, node.record, "lo", 0), "u64") &&
            storage(graph, meta, field_type(meta, node.record, "hi", 1), "u64");
    }
    if !valid { return goose_wire_derive_graph::fail(graph, "goose_wire builtin compiler layout differs from the runtime contract"); }
    let formats = goose_wire_derive_input::member(side, 0, "formats");
    if goose_wire_derive_input::kind(side, formats) == goose_wire_model::SEQUENCE {
        var at = formats + 1;
        while at < side.tokens[formats].next {
            let format_name = goose_wire_derive_input::text(side, at);
            if (format_name == "json" || format_name == "json5" || format_name == "jsonc" || format_name == "ndjson") &&
               kind == goose_wire_model::MAP && semantic_kind(meta, graph.nodes[key].record) != goose_wire_model::TEXT {
                return goose_wire_derive_graph::fail(graph, "JSON OrderedMap keys must be goose_wire_model::Text; arbitrary typed keys require an explicit adapter");
            }
            if format_name == "msgpack" && (kind == goose_wire_model::U128 || kind == goose_wire_model::I128) {
                return goose_wire_derive_graph::fail(graph, "MessagePack cannot represent the full 128-bit builtin integer domain");
            }
            at = side.tokens[at].next;
        }
    }
    return true;
}
fn require_child(graph: goose_wire_derive_graph::Graph&, child: u32, encode: bool, pending: u32[>..<]&) -> bool {
    if encode {
        if !graph.nodes[child].serialize { return goose_wire_derive_graph::fail(graph, "serialize dependency explicitly disables serialize derivation"); }
        if !graph.nodes[child].encode_needed { graph.nodes[child].encode_needed = true; pending.push(child); }
    } else {
        if !graph.nodes[child].deserialize { return goose_wire_derive_graph::fail(graph, "deserialize dependency explicitly disables deserialize derivation"); }
        if !graph.nodes[child].decode_needed { graph.nodes[child].decode_needed = true; pending.push(child); }
    }
    return true;
}
// Call instead of following storage fields: wrapper storage is not wire data.
fn requirements(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, pending: u32[>..<]&, encode: bool = true, decode: bool = true) -> bool {
    let kind = semantic_kind(meta, graph.nodes[id].record);
    if kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE || kind == NONZERO {
        let child = argument(meta, graph.nodes[id].record, 0, 1);
        if child >= graph.nodes.len { return goose_wire_derive_graph::fail(graph, "builtin wrapper has no concrete value argument"); }
        if encode && graph.nodes[id].encode_needed && !require_child(graph, child, true, pending) { return false; }
        if decode && graph.nodes[id].decode_needed && !require_child(graph, child, false, pending) { return false; }
        return true;
    }
    if semantic_kind(meta, graph.nodes[id].record) != goose_wire_model::MAP { return true; }
    let types = map_types(graph, meta, id);
    if types.key == goose_wire_derive_input::ABSENT { return goose_wire_derive_graph::fail(graph, "invalid OrderedMap compiler layout"); }
    let node = graph.nodes[id];
    for child in [types.key, types.value] {
        if encode && node.encode_needed && !require_child(graph, child, true, pending) { return false; }
        if decode && node.decode_needed && !require_child(graph, child, false, pending) { return false; }
    }
    return true;
}
fn type_name(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    out.append(goose_wire_derive_input::string(meta, graph.nodes[id].record, "spelling"));
}
fn constructor_name(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    goose_wire_derive_input::nominal(out, meta, graph.nodes[id].record) { argument => type_name(out, graph, meta, argument); };
}
// Emit only the body of the integrator's backend-generic write_N<E>.
fn writer(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    let kind = semantic_kind(meta, graph.nodes[id].record);
    if kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE {
        let child = argument(meta, graph.nodes[id].record, 0, 1);
        out.append("    match value {\n        ");
        out.append(if kind == goose_wire_model::SOME { "None => { return goose_wire_encode::none(doc, ws); },\n" } else { "Missing => { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, \"Missing presence has no scalar encoding\"); },\n" });
        out.append("        "); out.append(if kind == goose_wire_model::SOME { "Some" } else { "Present" });
        out.append(if goose_wire_derive_input::string(meta, graph.nodes[id].record, "storage") == "variable" { " &payload => {\n" } else { " payload => {\n" });
        out.append("    let mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Variant, 1, ");
        goose_wire_derive_input::literal(out, if kind == goose_wire_model::SOME { "Some" } else { "Present" });
        out.append(") { return false; }\n    defer model_path_pop(ws, mark);\n");
        if kind == goose_wire_model::SOME { out.append("            if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0) { return false; }\n"); }
        format(out, "            if !write_", child, "(doc, ws, payload.value) { return false; }\n");
        out.append(if kind == goose_wire_model::SOME { "            return goose_wire_encode::end_compound(doc, ws);\n" } else { "            return true;\n" });
        out.append("        },\n    }\n");
    } else if kind == goose_wire_model::MAP {
        let types = map_types(graph, meta, id);
        out.append("    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, value.entries.len as u64, 0) { return false; }\n    for &entry, index in value.entries {\n    let mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Key, index as u64, ");
        out.append(if semantic_kind(meta, graph.nodes[types.key].record) == goose_wire_model::TEXT { "entry.key.bytes" } else { "\"\"" });
        out.append(") { return false; }\n    defer model_path_pop(ws, mark);\n");
        format(out, "        if !write_", types.key, "(doc, ws, entry.key) { return false; }\n        if !write_", types.value, "(doc, ws, entry.value) { return false; }\n    }\n    return goose_wire_encode::end_compound(doc, ws);\n");
    } else if kind == NONZERO {
        out.append("    if !goose_wire_model::is_nonzero(value.value) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, \"NonZero requires a nonzero integer\"); }\n");
        format(out, "    return write_", argument(meta, graph.nodes[id].record, 0, 1), "(doc, ws, value.value);\n");
    } else if kind == goose_wire_model::TEXT || kind == goose_wire_model::BYTES {
        out.append("    return goose_wire_encode::"); out.append(if kind == goose_wire_model::TEXT { "text" } else { "bytes" }); out.append("(doc, ws, value.bytes);\n");
    } else if kind == goose_wire_model::CHAR { out.append("    return goose_wire_encode::character(doc, ws, value.scalar);\n"); }
    else if kind == goose_wire_model::U128 { out.append("    return goose_wire_encode::unsigned(doc, ws, goose_wire_model::U128, value);\n"); }
    else if kind == goose_wire_model::I128 { out.append("    return goose_wire_encode::signed128(doc, ws, value);\n"); }
}
fn result_bytes(out: u8[>..]&, expression: const u8[:]) {
    out.append("    if !goose_wire_workspace::reserve_result(ws, "); out.append(expression);
    out.append(", 0) { Failure(); }\n");
}
// Emit only the body of read_N<Failure>; Failure exits the concrete root.
fn reader(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    let kind = semantic_kind(meta, graph.nodes[id].record);
    if kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE {
        let child = argument(meta, graph.nodes[id].record, 0, 1);
        if kind == goose_wire_model::SOME {
            out.append("    let token, ok = goose_wire_decode::peek(cursor, ws);\n    if !ok { Failure(); }\n    if token.kind == goose_wire_model::NONE || token.kind == goose_wire_model::NULL {\n        if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n        return ");
            constructor_name(out, graph, meta, id); out.append(".None;\n    }\n    let path_mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Variant, 1, \"Some\") { Failure(); }\n    defer model_path_pop(ws, path_mark);\n    if token.kind == goose_wire_model::SOME {\n        if token.c != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"Some requires exactly one value\"); Failure(); }\n        let index = cursor.value.index + 1;\n        if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n        return ");
            constructor_name(out, graph, meta, id); format(out, ".Some { value: read_at_", child, "(cursor, ws, index, borrowing, Failure) };\n    }\n");
        }
        if kind == goose_wire_model::NEWTYPE { out.append("    let path_mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Variant, 1, \"Present\") { Failure(); }\n    defer model_path_pop(ws, path_mark);\n"); }
        out.append("    return "); constructor_name(out, graph, meta, id);
        format(out, if kind == goose_wire_model::SOME { ".Some { value: read_" } else { ".Present { value: read_" }, child, "(cursor, ws, borrowing, Failure) };\n");
    } else if kind == goose_wire_model::MAP {
        out.append("    return "); constructor_name(out, graph, meta, id);
        format(out, " { entries: read_map_entries_", id, "(cursor, ws, borrowing, Failure) };\n");
    } else if kind == NONZERO {
        // Use the primitive body: the outer reader accounts for the result.
        format(out, "    let value, valid = goose_wire_model::nonzero(read_body_", argument(meta, graph.nodes[id].record, 0, 1), "(cursor, ws, borrowing, Failure));\n");
        out.append("    if !valid { goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.Range, \"NonZero requires a nonzero integer\"); Failure(); }\n    return value;\n");
    } else if kind == goose_wire_model::BYTES {
        out.append("    return "); constructor_name(out, graph, meta, id);
        format(out, " { bytes: read_builtin_bytes_", id, "(cursor, ws, borrowing, Failure) };\n");
    } else if kind == goose_wire_model::TEXT {
        out.append("    var text_valid = false;\n    var text_utf8 = false;\n    var text_length: u64 = 0;\n    {\n        let bytes, accepted = goose_wire_decode::text(cursor, ws);\n        text_valid = accepted;\n        if accepted {\n            text_length = bytes.len as u64;\n            if text_length <= ws.limits.string_bytes { text_utf8 = goose_wire_unicode::validate(bytes); }\n        }\n    }\n    if !text_valid { Failure(); }\n    if text_length > ws.limits.string_bytes { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"builtin string byte limit exceeded\"); Failure(); }\n    if !text_utf8 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, \"Text is not scalar UTF-8\"); Failure(); }\n");
        result_bytes(out, "text_length + 4");
        out.append("    return "); constructor_name(out, graph, meta, id); out.append(" { bytes: owned_bytes(name_at(cursor.value.owner, cursor.value.index), ws, Failure) };\n");
    } else {
        out.append("    let value, ok = goose_wire_decode::");
        out.append(if kind == goose_wire_model::CHAR { "character" } else if kind == goose_wire_model::U128 { "unsigned128" } else { "signed128" });
        out.append("(cursor, ws);\n    if !ok { Failure(); }\n    return value;\n");
    }
}
fn presence_helper(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    let kind = semantic_kind(meta, graph.nodes[id].record);
    if kind == goose_wire_model::NEWTYPE && graph.nodes[id].encode_needed {
        format(out, "fn presence_present_", id, "(value: "); type_name(out, graph, meta, id);
        out.append("&) -> bool { match value { Missing => false, _ => true } }\n\n");
    }
}
fn extra_helpers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    let kind = semantic_kind(meta, graph.nodes[id].record);
    if !graph.nodes[id].decode_needed { return; }
    if kind == goose_wire_model::BYTES { bytes_helper(out, graph, meta, id); return; }
    if kind != goose_wire_model::MAP { return; }
    let types = map_types(graph, meta, id);
    format(out, "fn read_map_entries_", id, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> ");
    type_name(out, graph, meta, types.entries);
    out.append(" {\n    let token, ok = goose_wire_decode::peek(cursor, ws);\n    if !ok { Failure(); }\n    if !goose_wire_model::associative(token.kind) { goose_wire_decode::mismatch(ws, goose_wire_model::MAP, token.kind); Failure(); }\n    if token.c > ws.limits.members || token.c > 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"OrderedMap member limit exceeded\"); Failure(); }\n    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n    var entries: (");
    type_name(out, graph, meta, types.entry); out.append(")[>..] = [];\n    var position = cursor.value.index + 1;\n    for ordinal in token.c {\n        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }\n        if position >= token.next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"OrderedMap key is missing\"); Failure(); }\n        let key_index = position;\n        let value_index = cursor.value.owner.tokens[key_index].next;\n        if value_index >= token.next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"OrderedMap value is missing\"); Failure(); }\n        position = cursor.value.owner.tokens[value_index].next;\n");
    read_entry(out, graph, meta, types);
    out.append("    }\n    if position != token.next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"OrderedMap child count mismatch\"); Failure(); }\n    return entries;\n}\n\n");
}
// Wire-distinct keys can coincide after conversion. Compare only the entries
// admitted to this map, not the source bag shared with other flatten readers.
fn read_entry(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, types: MapTypes) {
    let key_kind = semantic_kind(meta, graph.nodes[types.key].record);
    out.append("        let key_token = cursor.value.owner.tokens[key_index];\n        let key_name = if key_token.kind == goose_wire_model::TEXT { cursor.value.owner.bytes[(key_token.a as i64)..((key_token.a + key_token.b) as i64)] } else { cursor.value.owner.bytes[..0] };\n        let path_mark = ws.path.len;\n        if !model_path(ws, goose_wire_error::SegmentKind.Key, ordinal as u64, key_name) { Failure(); }\n        if key_token.kind != goose_wire_model::TEXT { goose_wire_error::describe_key(ws.path[path_mark], key_token); }\n        defer model_path_pop(ws, path_mark);\n");
    // Return the checked key directly into the entry. Storing a Text/Bytes
    // local in the constructor instead would require copying its allocation.
    out.append("        fn read_key() -> "); type_name(out, graph, meta, types.key); out.append(" {\n");
    format(out, "        let key = read_at_", types.key, "(cursor, ws, key_index, borrowing, Failure);\n");
    out.append("        for &existing in entries {\n            if !goose_wire_workspace::key_work(ws, storage_size(existing.key) as u64 + storage_size(key) as u64 + 1, 0) { Failure(); }\n            if ");
    if key_kind == goose_wire_model::U128 || key_kind == goose_wire_model::I128 {
        out.append("existing.key.lo == key.lo && existing.key.hi == key.hi");
    } else if key_kind == NONZERO {
        let inner = nonzero_kind(graph, meta, graph.nodes[types.key].record);
        out.append(if inner == goose_wire_model::I128 || inner == goose_wire_model::U128 {
            "existing.key.value.lo == key.value.lo && existing.key.value.hi == key.value.hi"
        } else { "existing.key.value == key.value" });
    } else if key_kind == goose_wire_model::TEXT || key_kind == goose_wire_model::BYTES {
        out.append("existing.key.bytes == key.bytes");
    } else { out.append("existing.key == key"); }
    out.append(" { goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, \"duplicate native OrderedMap key\"); Failure(); }\n        }\n        return key;\n        }\n        entries.push(");
    constructor_name(out, graph, meta, types.entry);
    format(out, " { key: read_key(), value: read_at_", types.value, "(cursor, ws, value_index, borrowing, Failure) });\n");
}
// DescriptorGraph MAP semantics are exactly two ordered edges: key, value.
// Native storage fields never appear in a builtin's descriptor.
fn descriptor(runtime: goose_wire_descriptor::DescriptorGraph&, item: goose_wire_descriptor::TypeDescriptor&,
              graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, ids: const u32[:]) -> bool {
    item.kind = semantic_kind(meta, graph.nodes[id].record);
    item.field_count = 0;
    item.edge_start = runtime.edges.len as u32;
    if item.kind == NONZERO {
        item.kind = nonzero_kind(graph, meta, graph.nodes[id].record);
        item.capabilities |= goose_wire_descriptor::NONZERO;
    } else if item.kind == goose_wire_model::MAP {
        let types = map_types(graph, meta, id);
        if types.key == goose_wire_derive_input::ABSENT || ids[types.key] == 0xFFFFFFFF || ids[types.value] == 0xFFFFFFFF {
            return goose_wire_derive_graph::fail(graph, "OrderedMap descriptor requires resolved key and value identities");
        }
        runtime.edges.push(ids[types.key]); runtime.edges.push(ids[types.value]);
    } else if item.kind == goose_wire_model::SOME || item.kind == goose_wire_model::NEWTYPE {
        let child = argument(meta, graph.nodes[id].record, 0, 1);
        if child >= graph.nodes.len || ids[child] == 0xFFFFFFFF { return goose_wire_derive_graph::fail(graph, "optional/presence descriptor has no concrete value edge"); }
        runtime.edges.push(ids[child]);
    }
    item.edge_count = runtime.edges.len as u32 - item.edge_start;
    return item.kind != 0;
}
fn bytes_helper(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    format(out, "fn read_builtin_bytes_", id, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> u8[] {\n");
    out.append("    let token, valid = goose_wire_decode::peek(cursor, ws);\n    if !valid { Failure(); }\n    if token.kind == goose_wire_model::SEQUENCE && goose_wire_model::json_family(cursor.value.owner.format) {\n        if token.c > ws.limits.string_bytes || token.c > 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"Bytes length limit exceeded\"); Failure(); }\n");
    result_bytes(out, "token.c + 4");
    out.append("        if !goose_wire_decode::open(cursor, ws, false) { Failure(); }\n        var result: u8[>..] = [];\n        for i in token.c {\n            let path_mark = ws.path.len;\n            if !model_path(ws, goose_wire_error::SegmentKind.Index, i as u64, \"\") { Failure(); }\n            defer model_path_pop(ws, path_mark);\n            if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }\n            let child, opened = goose_wire_decode::next_element(cursor, ws);\n            if !opened { Failure(); }\n            let byte, accepted = goose_wire_decode::unsigned(child, ws, 8);\n            if !accepted { goose_wire_decode::decorate_error(child.value, ws); Failure(); }\n            result.push(byte as u8);\n            if !goose_wire_decode::finish_child(cursor, child, ws) { Failure(); }\n        }\n        if !goose_wire_decode::close(cursor, ws) { Failure(); }\n        return result;\n    }\n    var bytes_valid = false;\n    var bytes_length: u64 = 0;\n    {\n        let bytes, accepted = goose_wire_decode::bytes(cursor, ws);\n        bytes_valid = accepted;\n        if accepted { bytes_length = bytes.len as u64; }\n    }\n    if !bytes_valid { Failure(); }\n    if bytes_length > ws.limits.string_bytes || bytes_length > 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"Bytes native length storage exceeded\"); Failure(); }\n");
    result_bytes(out, "bytes_length + 4");
    out.append("    return owned_bytes(name_at(cursor.value.owner, cursor.value.index), ws, Failure);\n}\n\n");
}
