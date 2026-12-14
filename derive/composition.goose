// Typed adapter trees: design revision 2 section 20 and serde_with's structural
// adapter composition (https://docs.rs/serde_with/latest/serde_with/).
// RFC 4648 validation is delegated to goose_wire_adapters, never reimplemented here.
namespace goose_wire_derive_composition;
import std;
import .input;
import .graph;
import .policy;
import .builtin;
import .conversion;
import .source_map;
import .borrowed;
import .emit;
import .descriptors;
import .diagnostics;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.integer;

fn discriminant(side: goose_wire_tape::DocumentOwner&, object: u32, key: const u8[:]) -> i64, bool {
    let at = goose_wire_derive_input::member(side, object, key);
    if goose_wire_derive_input::kind(side, at) != goose_wire_model::DECIMAL { return 0, false; }
    let token = side.tokens[at];
    let wide, ok = goose_wire_integer::parse_signed_decimal(side.bytes[(token.a as i64)..((token.a + token.b) as i64)]);
    if !ok { return 0, false; }
    return goose_wire_integer::to_i64(wide);
}
fn signed_literal(out: u8[>..]&, value: i64) {
    if value == -0x7FFFFFFFFFFFFFFF - 1 { out.append("(-9223372036854775807 - 1)"); }
    else { format(out, value); }
}

let RANGE_CHECK: u64 = 1;
let TEXT_CHECK: u64 = 2;
let ENUM_CHECK: u64 = 4;
let CUSTOM_CHECK: u64 = 8;
struct Summary {
    kind: u8 = 0,
    fidelity: u8 = 0,
    ownership: u8 = 1,
    replayable: bool = true,
    runtime_checks: u64 = 0,
    injectivity: goose_wire_model::Injectivity = goose_wire_model::Injectivity.Proven
}
struct SummaryDependency { child: u32, parent: u32 }
root struct NativeFacts {
    values: Summary[>..<] = [],
    dependencies: SummaryDependency[>..<] = [],
    offsets: u32[>..<] = [],
    reverse: u32[>..<] = [],
    positions: u32[>..<] = [],
    pending: u32[>..<] = [],
    queued: bool[>..<] = [],
    encode_kinds: u8[>..<] = [],
    decode_kinds: u8[>..<] = [],
    meta_identity: u64 = 0,
    meta_epoch: u64 = 0,
    side_identity: u64 = 0,
    side_epoch: u64 = 0,
    dependency_count: i64 = -1
}
fn native_summary(cache: NativeFacts&, id: u32) -> Summary { return cache.values[id]; }
fn merge_summary(result: Summary&, nested: Summary) {
    result.fidelity = max(result.fidelity, nested.fidelity);
    result.runtime_checks |= nested.runtime_checks;
    result.ownership |= nested.ownership;
    result.replayable = result.replayable && nested.replayable;
    result.injectivity = merge_injectivity(result.injectivity, nested.injectivity);
}
fn merge_injectivity(left: goose_wire_model::Injectivity, right: goose_wire_model::Injectivity) -> goose_wire_model::Injectivity {
    if left == goose_wire_model::Injectivity.Noninjective || right == goose_wire_model::Injectivity.Noninjective { return goose_wire_model::Injectivity.Noninjective; }
    if left == goose_wire_model::Injectivity.Unknown || right == goose_wire_model::Injectivity.Unknown { return goose_wire_model::Injectivity.Unknown; }
    return goose_wire_model::Injectivity.Proven;
}
fn selected(side: goose_wire_tape::DocumentOwner&, policy: u32) -> bool {
    return goose_wire_derive_input::member(side, policy, "as") != goose_wire_derive_input::ABSENT;
}
fn fail(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, record: u32, message: const u8[:]) -> bool {
    if graph.error.len != 0 { return false; }
    graph.error.append("adapter composition: "); graph.error.append(message);
    goose_wire_derive_diagnostics::native_source(graph.error, meta, record);
    return false;
}
fn kind(side: goose_wire_tape::DocumentOwner&, at: u32) -> const u8[:] { return goose_wire_derive_input::string(side, at, "kind"); }
fn child(side: goose_wire_tape::DocumentOwner&, at: u32, key: const u8[:] = "item") -> u32 { return goose_wire_derive_input::member(side, at, key); }
fn scalar(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    if id >= graph.nodes.len { return false; }
    let record = graph.nodes[id].record;
    let bits, ok = goose_wire_derive_input::integer(meta, record, "bits");
    let storage = goose_wire_derive_input::string(meta, record, "storage");
    var native = false;
    for name in ["u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64"] { if storage == name { native = true; } }
    return native && goose_wire_derive_input::string(meta, record, "kind") == "integer" && ok && (bits == 8 || bits == 16 || bits == 32 || bits == 64);
}
fn element(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) -> u32 {
    let value, ok = goose_wire_derive_input::integer(meta, graph.nodes[id].record, "element");
    return if ok && value < graph.nodes.len { value as u32 } else { goose_wire_derive_input::ABSENT };
}
fn byte_storage_type(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) -> u32 {
    let record = graph.nodes[id].record;
    return if goose_wire_derive_builtin::semantic_kind(meta, record) == goose_wire_model::BYTES { goose_wire_derive_builtin::field_type(meta, record, "bytes", 0) } else { id };
}
fn bytes_type(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    let storage = byte_storage_type(graph, meta, id);
    if storage >= graph.nodes.len { return false; }
    let record = graph.nodes[storage].record;
    let item = element(graph, meta, storage);
    return goose_wire_derive_input::string(meta, record, "kind") == "array" && item < graph.nodes.len && goose_wire_derive_builtin::storage(graph, meta, item, "u8");
}
fn text_type(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&) -> u32 {
    for node, id in graph.nodes { if goose_wire_derive_builtin::semantic_kind(meta, node.record) == goose_wire_model::TEXT { return id as u32; } }
    return goose_wire_derive_input::ABSENT;
}
fn numeric_type(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, at: u32) -> u32 {
    return goose_wire_derive_conversion::type_id(graph, meta, goose_wire_derive_input::string(side, at, "type"));
}
fn callable(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, at: u32, id: u32, record: u32, encode: bool) -> u32 {
    let text = text_type(graph, meta);
    return goose_wire_derive_conversion::resolve(graph, meta, side, id, goose_wire_derive_input::string(side, at, if encode { "display" } else { "parse" }),
        if encode { id } else { text }, if encode { text } else { id }, if encode { 4 } else { 1 },
        goose_wire_derive_input::member(side, at, if encode { "display" } else { "parse" }), record, encode);
}
fn keys(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, record: u32, at: u32, allowed: const u8[:][:]) -> bool {
    if goose_wire_derive_input::kind(side, at) != goose_wire_model::MAP { return fail(graph, meta, record, "each node must be an object with a kind"); }
    var position = at + 1;
    while position < side.tokens[at].next {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        var found = false;
        for key in allowed { if goose_wire_derive_input::text(side, position) == key { found = true; } }
        if !found { return fail(graph, meta, record, "unknown key for selected adapter node"); }
        position = side.tokens[position + 1].next;
    }
    return true;
}
recursive fn validate_node(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, record: u32, at: u32, id: u32, depth: u32 = 0) -> bool {
    if !goose_wire_derive_graph::charge(graph) { return false; }
    if depth >= 64 || id >= graph.nodes.len { return fail(graph, meta, record, "tree exceeds 64 levels or contains an unresolved type"); }
    let node = graph.nodes[id].record;
    let name = kind(side, at);
    if name == "identity" { return keys(graph, meta, side, record, at, ["kind"]); }
    if name == "optional" || name == "tagged_option" {
        let valid_keys = if name == "optional" {
            keys(graph, meta, side, record, at, ["kind", "item"])
        } else { keys(graph, meta, side, record, at, ["kind", "item", "none", "some"]) };
        if !valid_keys { return false; }
        if goose_wire_derive_builtin::semantic_kind(meta, node) != goose_wire_model::SOME { return fail(graph, meta, record, "optional/tagged_option requires the compiler-resolved goose_wire_model::Option type"); }
        if name == "tagged_option" {
            let none = goose_wire_derive_input::string(side, at, "none"); let some = goose_wire_derive_input::string(side, at, "some");
            if none.len == 0 || some.len == 0 || none == some { return fail(graph, meta, record, "tagged_option requires distinct nonempty none/some tags"); }
        }
        return validate_node(graph, meta, side, record, child(side, at), goose_wire_derive_builtin::argument(meta, node, 0, 1), depth + 1);
    }
    if name == "sequence" {
        if !keys(graph, meta, side, record, at, ["kind", "item"]) { return false; }
        if goose_wire_derive_input::string(meta, node, "kind") != "array" { return fail(graph, meta, record, "sequence requires an array, not Text or Bytes"); }
        return validate_node(graph, meta, side, record, child(side, at), element(graph, meta, id), depth + 1);
    }
    if name == "map" {
        if !keys(graph, meta, side, record, at, ["kind", "key", "value"]) { return false; }
        let types = goose_wire_derive_builtin::map_types(graph, meta, id);
        if types.key >= graph.nodes.len { return fail(graph, meta, record, "map requires compiler-resolved goose_wire_value::OrderedMap<K,V>"); }
        if !goose_wire_derive_builtin::lawful_key(graph, meta, types.key) { return fail(graph, meta, record, "map requires a lawful native scalar/Text/Bytes key equality; use an explicit scalar or encoded-key representation"); }
        return validate_node(graph, meta, side, record, child(side, at, "key"), types.key, depth + 1) && validate_node(graph, meta, side, record, child(side, at, "value"), types.value, depth + 1);
    }
    if name == "tuple" {
        if !keys(graph, meta, side, record, at, ["kind", "items"]) { return false; }
        let items = child(side, at, "items"); let fields = goose_wire_derive_input::member(meta, node, "fields");
        if goose_wire_derive_input::string(meta, node, "kind") != "struct" || goose_wire_derive_builtin::is_builtin(meta, node) || goose_wire_derive_input::kind(side, items) != goose_wire_model::SEQUENCE || goose_wire_derive_input::kind(meta, fields) != goose_wire_model::SEQUENCE || side.tokens[items].c != meta.tokens[fields].c { return fail(graph, meta, record, "tuple requires one adapter for every declared struct field in declaration order"); }
        var item = items + 1; var field = fields + 1;
        while field < meta.tokens[fields].next {
            let target, ok = goose_wire_derive_input::integer(meta, field, "type");
            if !ok || goose_wire_derive_input::truth(meta, field, "padding") || !validate_node(graph, meta, side, record, item, target as u32, depth + 1) { return fail(graph, meta, record, "tuple field has no accessible compiler type"); }
            field = meta.tokens[field].next; item = side.tokens[item].next;
        }
        return true;
    }
    if name == "bytes" {
        if !keys(graph, meta, side, record, at, ["kind"]) { return false; }
        return bytes_type(graph, meta, id) || fail(graph, meta, record, "bytes requires explicit Bytes or an array of u8");
    }
    if name == "base64" || name == "hex" {
        let valid_keys = if name == "base64" {
            keys(graph, meta, side, record, at, ["kind", "item", "alphabet", "padding"])
        } else { keys(graph, meta, side, record, at, ["kind", "item", "case"]) };
        if !valid_keys { return false; }
        if name == "base64" {
            let alphabet = goose_wire_derive_input::string(side, at, "alphabet"); let padding = goose_wire_derive_input::string(side, at, "padding");
            if (alphabet != "standard" && alphabet != "url_safe") || (padding != "padded" && padding != "unpadded") { return fail(graph, meta, record, "base64 requires explicit standard/url_safe alphabet and padded/unpadded padding"); }
        } else {
            let policy = goose_wire_derive_input::string(side, at, "case");
            if policy != "lower" && policy != "insensitive" { return fail(graph, meta, record, "hex requires explicit lower/insensitive input policy"); }
        }
        if kind(side, child(side, at)) != "bytes" { return fail(graph, meta, record, "base64/hex input model must be Bytes; wrap a bytes node explicitly"); }
        return validate_node(graph, meta, side, record, child(side, at), id, depth + 1);
    }
    if name == "text_integer" {
        if !keys(graph, meta, side, record, at, ["kind", "radix", "plus", "leading_zeros", "uppercase"]) { return false; }
        if !scalar(graph, meta, id) { return fail(graph, meta, record, "text_integer requires a native signed/unsigned integer"); }
        let radix, ok = goose_wire_derive_input::integer(side, at, "radix");
        let zero = goose_wire_derive_input::string(side, at, "leading_zeros");
        if !ok || radix < 2 || radix > 36 || (zero != "canonical" && zero != "allow") || goose_wire_derive_input::kind(side, child(side, at, "plus")) != goose_wire_model::BOOL || goose_wire_derive_input::kind(side, child(side, at, "uppercase")) != goose_wire_model::BOOL { return fail(graph, meta, record, "text_integer requires radix 2..36, plus/uppercase booleans and canonical/allow leading_zeros"); }
        return true;
    }
    if name == "checked_numeric" {
        if !keys(graph, meta, side, record, at, ["kind", "type"]) { return false; }
        return (scalar(graph, meta, id) && scalar(graph, meta, numeric_type(graph, meta, side, at))) || fail(graph, meta, record, "checked_numeric requires resolved native integer input/output identities");
    }
    if name == "display_text" {
        if !keys(graph, meta, side, record, at, ["kind", "display", "parse"]) { return false; }
        if text_type(graph, meta) >= graph.nodes.len { return fail(graph, meta, record, "display_text needs exported goose_wire_model::Text wire type"); }
        if callable(graph, meta, side, at, id, record, true) == goose_wire_derive_input::ABSENT || callable(graph, meta, side, at, id, record, false) == goose_wire_derive_input::ABSENT { return false; }
        return true;
    }
    if name == "integer_enum" {
        if !keys(graph, meta, side, record, at, ["kind", "discriminants", "fallback"]) { return false; }
        let variants = goose_wire_derive_input::member(meta, node, "variants"); let values = child(side, at, "discriminants");
        if goose_wire_derive_input::string(meta, node, "kind") != "enum" || goose_wire_derive_input::kind(side, values) != goose_wire_model::MAP || side.tokens[values].c != meta.tokens[variants].c { return fail(graph, meta, record, "integer_enum requires an explicit discriminant for every declared unit variant"); }
        var variant = variants + 1; var fallback_found = !selected_fallback(side, at);
        while variant < meta.tokens[variants].next {
            let variant_name = goose_wire_derive_input::string(meta, variant, "name");
            let value, ok = discriminant(side, values, variant_name);
            if !ok || goose_wire_derive_input::string(meta, variant, "payload") != "unit" { return fail(graph, meta, record, "integer_enum discriminants must be i64 values for compiler-declared unit variants"); }
            if variant_name == goose_wire_derive_input::string(side, at, "fallback") { fallback_found = true; }
            var other = meta.tokens[variant].next;
            while other < meta.tokens[variants].next {
                let next, found = discriminant(side, values, goose_wire_derive_input::string(meta, other, "name"));
                if found && value == next { return fail(graph, meta, record, "integer_enum discriminants must be unique"); }
                other = meta.tokens[other].next;
            }
            variant = meta.tokens[variant].next;
        }
        return fallback_found || fail(graph, meta, record, "integer_enum fallback must name a declared unit variant");
    }
    if name == "text_or_binary" {
        if !keys(graph, meta, side, record, at, ["kind", "text", "binary"]) || !validate_node(graph, meta, side, record, child(side, at, "text"), id, depth + 1) || !validate_node(graph, meta, side, record, child(side, at, "binary"), id, depth + 1) { return false; }
        return node_kind(graph, meta, side, child(side, at, "text"), id, true, goose_wire_descriptor::MappingContext { format: goose_wire_model::Format.JSON, profile: goose_wire_descriptor::JSON_NORMAL }) == goose_wire_model::TEXT || fail(graph, meta, record, "text_or_binary human-readable branch must produce the Text model");
    }
    return fail(graph, meta, record, "unknown or missing adapter node kind");
}
fn selected_fallback(side: goose_wire_tape::DocumentOwner&, at: u32) -> bool { return child(side, at, "fallback") != goose_wire_derive_input::ABSENT; }
fn validate_field(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field) -> bool {
    if !selected(side, field.policy) { return true; }
    for key in ["wire", "with", "serialize_with", "deserialize_with", "borrow", "flatten"] {
        if child(side, field.policy, key) != goose_wire_derive_input::ABSENT { return fail(graph, meta, field.record, "as conflicts with wire/with/hooks/borrow/flatten policies"); }
    }
    return validate_node(graph, meta, side, field.record, child(side, field.policy, "as"), field.type_id);
}
recursive fn require_node(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, at: u32, id: u32, pending: u32[>..<]&, encode: bool) -> bool {
    let name = kind(side, at); let record = graph.nodes[id].record;
    if name == "identity" { return goose_wire_derive_builtin::require_child(graph, id, encode, pending); }
    if name == "optional" || name == "tagged_option" { return require_node(graph, meta, side, child(side, at), goose_wire_derive_builtin::argument(meta, record, 0, 1), pending, encode); }
    if name == "sequence" { return require_node(graph, meta, side, child(side, at), element(graph, meta, id), pending, encode); }
    if name == "map" {
        let types = goose_wire_derive_builtin::map_types(graph, meta, id);
        return require_node(graph, meta, side, child(side, at, "key"), types.key, pending, encode) && require_node(graph, meta, side, child(side, at, "value"), types.value, pending, encode);
    }
    if name == "tuple" {
        let fields = goose_wire_derive_input::member(meta, record, "fields"); var field = fields + 1; var item = child(side, at, "items") + 1;
        while field < meta.tokens[fields].next {
            let target, ok = goose_wire_derive_input::integer(meta, field, "type");
            if !ok || !require_node(graph, meta, side, item, target as u32, pending, encode) { return false; }
            field = meta.tokens[field].next; item = side.tokens[item].next;
        }
    }
    if name == "text_or_binary" { return require_node(graph, meta, side, child(side, at, "text"), id, pending, encode) && require_node(graph, meta, side, child(side, at, "binary"), id, pending, encode); }
    return true;
}
fn requirements(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field, pending: u32[>..<]&, encode: bool, decode: bool) -> bool {
    if !selected(side, field.policy) { return true; }
    let at = child(side, field.policy, "as");
    return (!encode || !field.serialize || require_node(graph, meta, side, at, field.type_id, pending, true)) && (!decode || !field.deserialize || require_node(graph, meta, side, at, field.type_id, pending, false));
}
// Replay follows only delegated native codecs. Replaced container codecs never
// execute their defaults or hooks, so their effects must not enter this walk.
recursive fn replay_node(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, at: u32, id: u32, pending: u32[>..]&, seen: bool[>..]&) -> bool {
    if !goose_wire_derive_graph::charge(graph) { return false; }
    if id >= graph.nodes.len { return goose_wire_derive_graph::fail(graph, "composition replay dependency has no resolved compiler type"); }
    let name = kind(side, at); let record = graph.nodes[id].record;
    if name == "identity" {
        if !seen[id] { seen[id] = true; pending.push(id); }
        return true;
    }
    if name == "optional" || name == "tagged_option" {
        return replay_node(graph, meta, side, child(side, at), goose_wire_derive_builtin::argument(meta, record, 0, 1), pending, seen);
    }
    if name == "sequence" { return replay_node(graph, meta, side, child(side, at), element(graph, meta, id), pending, seen); }
    if name == "map" {
        let types = goose_wire_derive_builtin::map_types(graph, meta, id);
        return replay_node(graph, meta, side, child(side, at, "key"), types.key, pending, seen) && replay_node(graph, meta, side, child(side, at, "value"), types.value, pending, seen);
    }
    if name == "tuple" {
        let fields = goose_wire_derive_input::member(meta, record, "fields");
        var field = fields + 1; var item = child(side, at, "items") + 1;
        while field < meta.tokens[fields].next {
            let target, ok = goose_wire_derive_input::integer(meta, field, "type");
            if !ok || !replay_node(graph, meta, side, item, target as u32, pending, seen) { return false; }
            field = meta.tokens[field].next; item = side.tokens[item].next;
        }
    }
    if name == "text_or_binary" {
        return replay_node(graph, meta, side, child(side, at, "text"), id, pending, seen) && replay_node(graph, meta, side, child(side, at, "binary"), id, pending, seen);
    }
    return true;
}
fn replay_dependencies(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field, pending: u32[>..]&, seen: bool[>..]&) -> bool {
    if !selected(side, field.policy) { return true; }
    if seen.len != graph.nodes.len { return goose_wire_derive_graph::fail(graph, "composition replay visited set must match compiler type graph"); }
    return replay_node(graph, meta, side, child(side, field.policy, "as"), field.type_id, pending, seen);
}
fn native_kind(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) -> u8 {
    let record = graph.nodes[id].record; let builtin = goose_wire_derive_builtin::semantic_kind(meta, record);
    if builtin == goose_wire_derive_builtin::NONZERO { return goose_wire_derive_builtin::nonzero_kind(graph, meta, record); }
    if builtin != 0 { return builtin; }
    let name = goose_wire_derive_input::string(meta, record, "kind");
    if name == "integer" {
        let bits, ok = goose_wire_derive_input::integer(meta, record, "bits"); let signed = goose_wire_derive_input::truth(meta, record, "signed");
        return if signed { if bits == 8 { goose_wire_model::I8 } else if bits == 16 { goose_wire_model::I16 } else if bits == 32 { goose_wire_model::I32 } else { goose_wire_model::I64 } } else { if bits == 8 { goose_wire_model::U8 } else if bits == 16 { goose_wire_model::U16 } else if bits == 32 { goose_wire_model::U32 } else { goose_wire_model::U64 } };
    }
    if name == "array" || name == "slice" { return goose_wire_model::SEQUENCE; }
    if name == "reference" { return if goose_wire_derive_input::truth(meta, record, "optional") { goose_wire_model::SOME } else { goose_wire_model::NEWTYPE }; }
    if name == "unit" { return goose_wire_model::UNIT; }
    if name == "enum" { return goose_wire_model::ENUM; }
    if name == "boolean" { return goose_wire_model::BOOL; }
    if name == "float" { return if goose_wire_derive_input::string(meta, record, "storage") == "f32" { goose_wire_model::F32 } else { goose_wire_model::F64 }; }
    return if name == "struct" { goose_wire_model::STRUCT } else { 0 };
}
// Native facts form a finite monotone lattice. The reverse worklist propagates
// changes directly to consumers, including identity leaves inside field trees.
// Ordinary recursive models start Proven; only actual loss/opacity lowers it.
fn replay_effect(side: goose_wire_tape::DocumentOwner&, name: const u8[:]) -> bool {
    return name.len == 0 || goose_wire_derive_input::string(side, goose_wire_derive_input::member(side, 0, "effects"), name) == "replayable";
}
fn native_wire_kind(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, encode: bool) -> u8 {
    var current = id;
    for step in graph.nodes.len {
        let node = graph.nodes[current];
        if goose_wire_derive_conversion::replaces(side, node.policy, encode) {
            current = goose_wire_derive_conversion::wire_type(graph, meta, side, current, encode);
            if current >= graph.nodes.len { return 0; }
            continue;
        }
        if goose_wire_derive_input::truth(side, node.policy, "transparent") { return goose_wire_model::NEWTYPE; }
        return native_kind(graph, meta, current);
    }
    return 0;
}
fn native_kind_table(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, encode: bool, kinds: u8[>..<]&, pending: u32[>..<]&, done: bool[>..<]&) -> bool {
    if kinds.len == graph.nodes.len { return true; }
    var complete = false;
    defer { if !complete { kinds.resize(0, 0); } }
    kinds.resize(graph.nodes.len, 0);
    done.resize(0, false); done.resize(graph.nodes.len, false);
    for node, index in graph.nodes {
        if !node.reachable || done[index] { continue; }
        pending.resize(0, 0);
        var current = index as u32; var model_kind: u8 = 0; var resolved = false;
        for step in graph.nodes.len + 1 {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            if done[current] { model_kind = kinds[current]; resolved = true; break; }
            pending.push(current);
            let item = graph.nodes[current];
            if goose_wire_derive_conversion::replaces(side, item.policy, encode) {
                current = goose_wire_derive_conversion::wire_type(graph, meta, side, current, encode);
                if current >= graph.nodes.len { return goose_wire_derive_graph::fail(graph, "native summary conversion has no resolved wire type"); }
            } else {
                model_kind = if goose_wire_derive_input::truth(side, item.policy, "transparent") { goose_wire_model::NEWTYPE } else { native_kind(graph, meta, current) };
                resolved = true; break;
            }
        }
        if !resolved { return goose_wire_derive_graph::fail(graph, "native summary conversion dependency cycle"); }
        for id in pending { kinds[id] = model_kind; done[id] = true; }
    }
    complete = true;
    return true;
}
recursive fn node_kind(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, at: u32, id: u32, encode: bool, context: goose_wire_descriptor::MappingContext, depth: u32 = 0) -> u8 {
    if depth >= 64 { return 0; }
    let name = kind(side, at);
    if name == "identity" { return native_wire_kind(graph, meta, side, id, encode); }
    if name == "text_or_binary" { return node_kind(graph, meta, side, child(side, at, if goose_wire_descriptor::is_human_readable(context) { "text" } else { "binary" }), id, encode, context, depth + 1); }
    if name == "optional" { return goose_wire_model::SOME; }
    if name == "sequence" { return goose_wire_model::SEQUENCE; }
    if name == "map" || name == "tagged_option" { return goose_wire_model::MAP; }
    if name == "tuple" { return goose_wire_model::TUPLE; }
    if name == "bytes" { return goose_wire_model::BYTES; }
    if name == "integer_enum" { return goose_wire_model::I64; }
    if name == "checked_numeric" { return native_kind(graph, meta, numeric_type(graph, meta, side, at)); }
    if name == "text_integer" || name == "base64" || name == "hex" || name == "display_text" { return goose_wire_model::TEXT; }
    return 0;
}
fn summary_dependency(graph: goose_wire_derive_graph::Graph&, cache: NativeFacts&, parent: u32, target: u32) -> bool {
    if target >= graph.nodes.len { return goose_wire_derive_graph::fail(graph, "native summary has an unresolved dependency"); }
    cache.dependencies.push(SummaryDependency { target, parent });
    return goose_wire_derive_graph::charge(graph);
}
recursive fn tree_dependencies(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, cache: NativeFacts&, parent: u32, at: u32, id: u32) -> bool {
    if !goose_wire_derive_graph::charge(graph) { return false; }
    let name = kind(side, at); let record = graph.nodes[id].record;
    if name == "identity" { return summary_dependency(graph, cache, parent, id); }
    if name == "optional" || name == "tagged_option" || name == "sequence" {
        return tree_dependencies(graph, meta, side, cache, parent, child(side, at), if name == "sequence" { element(graph, meta, id) } else { goose_wire_derive_builtin::argument(meta, record, 0, 1) });
    }
    if name == "map" {
        let types = goose_wire_derive_builtin::map_types(graph, meta, id);
        return tree_dependencies(graph, meta, side, cache, parent, child(side, at, "key"), types.key) && tree_dependencies(graph, meta, side, cache, parent, child(side, at, "value"), types.value);
    }
    if name == "tuple" {
        let fields = goose_wire_derive_input::member(meta, record, "fields"); var field = fields + 1; var item = child(side, at, "items") + 1;
        while field < meta.tokens[fields].next {
            let target, ok = goose_wire_derive_input::integer(meta, field, "type");
            if !ok || !tree_dependencies(graph, meta, side, cache, parent, item, target as u32) { return false; }
            field = meta.tokens[field].next; item = side.tokens[item].next;
        }
    }
    if name == "text_or_binary" { return tree_dependencies(graph, meta, side, cache, parent, child(side, at, "text"), id) && tree_dependencies(graph, meta, side, cache, parent, child(side, at, "binary"), id); }
    return true;
}
fn native_field_dependencies(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, cache: NativeFacts&, parent: u32, record: u32, policy: u32) -> bool {
    let fields = goose_wire_derive_input::member(meta, record, "fields");
    if goose_wire_derive_input::kind(meta, fields) != goose_wire_model::SEQUENCE { return true; }
    var field = fields + 1;
    while field < meta.tokens[fields].next {
        if !goose_wire_derive_input::truth(meta, field, "padding") {
            let target, ok = goose_wire_derive_input::integer(meta, field, "type");
            if !ok || !summary_dependency(graph, cache, parent, target as u32) { return false; }
            let rule = goose_wire_derive_input::member(side, goose_wire_derive_input::member(side, policy, "fields"), goose_wire_derive_input::string(meta, field, "name"));
            if selected(side, rule) && !tree_dependencies(graph, meta, side, cache, parent, child(side, rule, "as"), target as u32) { return false; }
        }
        field = meta.tokens[field].next;
    }
    return true;
}
fn native_field_summary(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, record: u32, policy: u32, type_id: u32, encode: bool, cache: NativeFacts&, context: goose_wire_descriptor::MappingContext) -> Summary {
    var result = cache.values[type_id];
    let hook = goose_wire_derive_policy::hook(side, policy, if encode { "serialize_with" } else { "deserialize_with" });
    if selected(side, policy) { result = node_summary(graph, meta, side, child(side, policy, "as"), type_id, encode, cache, context); }
    else if hook.len != 0 {
        let wire = goose_wire_derive_policy::registered_wire_type(graph, meta, side, policy);
        let fidelity = goose_wire_derive_input::string(side, goose_wire_derive_policy::registration(side, policy), "fidelity");
        result.kind = if wire < cache.values.len { cache.values[wire].kind } else { 0 };
        result.injectivity = goose_wire_model::Injectivity.Unknown;
        result.fidelity = if wire >= cache.values.len { 2 } else if fidelity == "exact" { 0 } else if fidelity == "approximate" { 1 } else { 2 };
        result.runtime_checks = CUSTOM_CHECK;
        result.replayable = replay_effect(side, hook);
    } else if goose_wire_derive_input::string(side, policy, "wire").len != 0 {
        result = Summary { kind: if goose_wire_derive_input::string(side, policy, "wire") == "text" { goose_wire_model::TEXT } else { goose_wire_model::BYTES }, ownership: graph.nodes[type_id].ownership };
    }
    if goose_wire_derive_input::truth(side, policy, "skip") || goose_wire_derive_input::truth(side, policy, if encode { "skip_serializing" } else { "skip_deserializing" }) ||
       goose_wire_derive_input::truth(side, policy, "flatten") || goose_wire_derive_input::truth(side, policy, "capture") ||
       (encode && goose_wire_derive_input::string(side, policy, "skip_serializing_if").len != 0) {
        result.injectivity = goose_wire_model::Injectivity.Unknown;
    }
    if encode { result.replayable = result.replayable && replay_effect(side, goose_wire_derive_input::string(side, policy, "skip_serializing_if")); }
    else {
        let declared = goose_wire_derive_input::member(meta, record, "default");
        let name = goose_wire_derive_input::string(side, policy, "default");
        result.replayable = result.replayable && replay_effect(side, if name.len != 0 { name } else { goose_wire_derive_input::string(meta, declared, "helper_name") });
    }
    return result;
}
fn native_fields_summary(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, cache: NativeFacts&, record: u32, policy: u32, encode: bool, context: goose_wire_descriptor::MappingContext, result: Summary&) {
    let fields = goose_wire_derive_input::member(meta, record, "fields");
    if goose_wire_derive_input::kind(meta, fields) != goose_wire_model::SEQUENCE { return; }
    var field = fields + 1;
    while field < meta.tokens[fields].next {
        if goose_wire_derive_input::truth(meta, field, "padding") { field = meta.tokens[field].next; continue; }
        let target, ok = goose_wire_derive_input::integer(meta, field, "type");
        assert(ok && target < cache.values.len);
        let rule = goose_wire_derive_input::member(side, goose_wire_derive_input::member(side, policy, "fields"), goose_wire_derive_input::string(meta, field, "name"));
        merge_summary(result, native_field_summary(graph, meta, side, field, rule, target as u32, encode, cache, context));
        field = meta.tokens[field].next;
    }
}
fn native_body_summary(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, encode: bool, cache: NativeFacts&, context: goose_wire_descriptor::MappingContext) -> Summary {
    let node = graph.nodes[id]; let record = node.record;
    var result = Summary { kind: cache.values[id].kind, ownership: node.ownership };
    if goose_wire_derive_conversion::replaces(side, node.policy, encode) {
        let fidelity = goose_wire_derive_input::string(side, goose_wire_derive_conversion::rule(side, node.policy, encode), "fidelity");
        result.injectivity = goose_wire_model::Injectivity.Unknown;
        result.fidelity = if fidelity == "exact" { 0 } else if fidelity == "approximate" { 1 } else { 2 };
        result.runtime_checks = CUSTOM_CHECK;
        let call = goose_wire_derive_conversion::call_name(side, node.policy, encode);
        result.replayable = call.len != 0 && replay_effect(side, call);
        return result;
    }
    let builtin = goose_wire_derive_builtin::semantic_kind(meta, record);
    let kind = goose_wire_derive_input::string(meta, record, "kind");
    if builtin == goose_wire_model::SOME || builtin == goose_wire_model::NEWTYPE {
        let target = goose_wire_derive_builtin::argument(meta, record, 0, 1);
        assert(target < cache.values.len);
        let nested = cache.values[target]; merge_summary(result, nested);
        if builtin == goose_wire_model::SOME { result.injectivity = goose_wire_descriptor::optional_injectivity(context, nested.kind, nested.injectivity); }
    } else if builtin == goose_wire_model::MAP {
        let types = goose_wire_derive_builtin::map_types(graph, meta, id);
        assert(types.key < cache.values.len && types.value < cache.values.len);
        merge_summary(result, cache.values[types.key]); merge_summary(result, cache.values[types.value]);
    } else if builtin != 0 { return result; }
    else if kind == "array" || kind == "slice" || kind == "reference" {
        let target, ok = goose_wire_derive_input::integer(meta, record, if kind == "reference" { "pointee" } else { "element" });
        assert(ok && target < cache.values.len);
        let nested = cache.values[target]; merge_summary(result, nested);
        if kind == "reference" && goose_wire_derive_input::truth(meta, record, "optional") { result.injectivity = goose_wire_descriptor::optional_injectivity(context, nested.kind, nested.injectivity); }
    } else if kind == "struct" { native_fields_summary(graph, meta, side, cache, record, node.policy, encode, context, result); }
    else if kind == "enum" {
        let variants = goose_wire_derive_input::member(meta, record, "variants"); var variant = variants + 1;
        while variant < meta.tokens[variants].next {
            let policy = goose_wire_derive_input::member(side, goose_wire_derive_input::member(side, node.policy, "variants"), goose_wire_derive_input::string(meta, variant, "name"));
            if goose_wire_derive_policy::hook(side, policy, if encode { "serialize_with" } else { "deserialize_with" }).len != 0 {
                merge_summary(result, native_field_summary(graph, meta, side, variant, policy, id, encode, cache, context));
            } else { native_fields_summary(graph, meta, side, cache, variant, policy, encode, context, result); }
            variant = meta.tokens[variant].next;
        }
        if goose_wire_derive_input::truth(side, node.policy, "untagged") { result.injectivity = merge_injectivity(result.injectivity, goose_wire_model::Injectivity.Unknown); }
    }
    if !encode { result.replayable = result.replayable && replay_effect(side, goose_wire_derive_input::string(side, node.policy, "default")); }
    if result.kind == 0 { result.injectivity = goose_wire_model::Injectivity.Unknown; result.fidelity = 2; }
    result.injectivity = goose_wire_descriptor::scalar_injectivity(context, result.kind, result.injectivity);
    return result;
}
fn native_summaries(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, encode: bool, cache: NativeFacts&, context: goose_wire_descriptor::MappingContext) -> bool {
    // Metadata and resolved policies are immutable throughout a cache's use.
    // Retain CSR storage across direction/profile passes; rebuild on owner reuse.
    let rebuild = cache.meta_identity != meta.identity || cache.meta_epoch != meta.epoch ||
        cache.side_identity != side.identity || cache.side_epoch != side.epoch || cache.dependency_count != graph.nodes.len;
    cache.values.resize(0, Summary {});
    if rebuild {
        cache.dependencies.resize(0, SummaryDependency { 0, 0 });
        cache.offsets.resize(0, 0); cache.reverse.resize(0, 0); cache.positions.resize(0, 0);
        cache.encode_kinds.resize(0, 0); cache.decode_kinds.resize(0, 0);
    }
    if encode {
        if !native_kind_table(graph, meta, side, true, cache.encode_kinds, cache.pending, cache.queued) { return false; }
    } else {
        if !native_kind_table(graph, meta, side, false, cache.decode_kinds, cache.pending, cache.queued) { return false; }
    }
    cache.pending.resize(0, 0); cache.queued.resize(0, false);
    for node, index in graph.nodes {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let id = index as u32;
        cache.values.push(Summary { kind: if encode { cache.encode_kinds[id] } else { cache.decode_kinds[id] }, ownership: node.ownership });
        cache.queued.push(node.reachable);
        if node.reachable { cache.pending.push(id); }
        if !rebuild { continue; }
        cache.offsets.push(0); cache.positions.push(0);
        if !node.reachable { continue; }
        let record = node.record; let kind = goose_wire_derive_input::string(meta, record, "kind");
        let builtin = goose_wire_derive_builtin::semantic_kind(meta, record);
        if builtin == goose_wire_model::SOME || builtin == goose_wire_model::NEWTYPE {
            if !summary_dependency(graph, cache, id, goose_wire_derive_builtin::argument(meta, record, 0, 1)) { return false; }
        } else if builtin == goose_wire_model::MAP {
            let types = goose_wire_derive_builtin::map_types(graph, meta, id);
            if !summary_dependency(graph, cache, id, types.key) || !summary_dependency(graph, cache, id, types.value) { return false; }
        } else if builtin != 0 { continue; }
        else if kind == "array" || kind == "slice" || kind == "reference" {
            let target, ok = goose_wire_derive_input::integer(meta, record, if kind == "reference" { "pointee" } else { "element" });
            if !ok || !summary_dependency(graph, cache, id, target as u32) { return false; }
        } else if kind == "struct" {
            if !native_field_dependencies(graph, meta, side, cache, id, record, node.policy) { return false; }
        } else if kind == "enum" {
            let variants = goose_wire_derive_input::member(meta, record, "variants"); var variant = variants + 1;
            while variant < meta.tokens[variants].next {
                let policy = goose_wire_derive_input::member(side, goose_wire_derive_input::member(side, node.policy, "variants"), goose_wire_derive_input::string(meta, variant, "name"));
                if !native_field_dependencies(graph, meta, side, cache, id, variant, policy) { return false; }
                variant = meta.tokens[variant].next;
            }
        }
    }
    if rebuild {
        for edge in cache.dependencies { cache.positions[edge.child]++; }
        var total: u32 = 0;
        for count, index in cache.positions { cache.offsets[index] = total; total += count; cache.positions[index] = cache.offsets[index]; }
        cache.offsets.push(total); cache.reverse.resize(total as i64, 0);
        for edge in cache.dependencies { cache.reverse[cache.positions[edge.child]] = edge.parent; cache.positions[edge.child]++; }
        cache.meta_identity = meta.identity; cache.meta_epoch = meta.epoch;
        cache.side_identity = side.identity; cache.side_epoch = side.epoch; cache.dependency_count = graph.nodes.len;
    }
    var next: i64 = 0;
    while next < cache.pending.len {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let id = cache.pending[next]; next++; cache.queued[id] = false;
        let value = native_body_summary(graph, meta, side, id, encode, cache, context);
        if value == cache.values[id] { continue; }
        cache.values[id] = value;
        for position in (cache.offsets[id] as i64)..(cache.offsets[id + 1] as i64) {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            let parent = cache.reverse[position];
            if !cache.queued[parent] { cache.queued[parent] = true; cache.pending.push(parent); }
        }
    }
    return true;
}
recursive fn node_summary(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, at: u32, id: u32, encode: bool, cache: NativeFacts&, context: goose_wire_descriptor::MappingContext) -> Summary {
    let name = kind(side, at); let record = graph.nodes[id].record;
    let human_readable = goose_wire_descriptor::is_human_readable(context);
    var result = Summary { kind: native_kind(graph, meta, id) };
    if name == "identity" { return native_summary(cache, id); }
    if name == "text_integer" || name == "base64" || name == "hex" || name == "display_text" { result.kind = goose_wire_model::TEXT; result.fidelity = if name == "display_text" { 2 } else { 1 }; result.runtime_checks = if name == "display_text" { CUSTOM_CHECK } else { TEXT_CHECK | RANGE_CHECK }; }
    if name == "display_text" {
        let effects = goose_wire_derive_input::member(side, 0, "effects");
        result.replayable = goose_wire_derive_input::string(side, effects, goose_wire_derive_input::string(side, at, if encode { "display" } else { "parse" })) == "replayable";
        result.injectivity = goose_wire_model::Injectivity.Unknown;
        if !encode { result.ownership = graph.nodes[id].ownership; }
    }
    if name == "checked_numeric" { result.kind = native_kind(graph, meta, numeric_type(graph, meta, side, at)); result.fidelity = 1; result.runtime_checks = RANGE_CHECK; }
    if name == "bytes" { result.kind = goose_wire_model::BYTES; }
    if name == "integer_enum" { result.kind = goose_wire_model::I64; result.fidelity = 1; result.runtime_checks = ENUM_CHECK; }
    if name == "integer_enum" && !encode && selected_fallback(side, at) { result.injectivity = goose_wire_model::Injectivity.Noninjective; }
    if !encode && ((name == "hex" && goose_wire_derive_input::string(side, at, "case") == "insensitive") || (name == "text_integer" && (goose_wire_derive_input::truth(side, at, "plus") || goose_wire_derive_input::truth(side, at, "uppercase") || goose_wire_derive_input::string(side, at, "leading_zeros") == "allow"))) { result.injectivity = goose_wire_model::Injectivity.Noninjective; }
    if name == "optional" || name == "tagged_option" || name == "sequence" {
        let nested = node_summary(graph, meta, side, child(side, at), if name == "sequence" { element(graph, meta, id) } else { goose_wire_derive_builtin::argument(meta, record, 0, 1) }, encode, cache, context);
        result = nested; result.kind = if name == "sequence" { goose_wire_model::SEQUENCE } else if name == "optional" { goose_wire_model::SOME } else { goose_wire_model::MAP };
        result.ownership |= goose_wire_descriptor::OWNED;
        if name == "tagged_option" { result.fidelity = max(result.fidelity, 1 as u8); result.runtime_checks |= ENUM_CHECK; }
        if name == "optional" { result.injectivity = goose_wire_descriptor::optional_injectivity(context, nested.kind, nested.injectivity); }
    }
    if name == "map" || name == "tuple" || name == "text_or_binary" {
        result.kind = if name == "map" { goose_wire_model::MAP } else if name == "tuple" { goose_wire_model::TUPLE } else { goose_wire_model::TEXT };
        if name == "map" {
            let types = goose_wire_derive_builtin::map_types(graph, meta, id);
            for key, index in ["key", "value"] {
                let nested = node_summary(graph, meta, side, child(side, at, key), if index == 0 { types.key } else { types.value }, encode, cache, context);
                result.fidelity = max(result.fidelity, nested.fidelity); result.runtime_checks |= nested.runtime_checks; result.ownership |= nested.ownership; result.replayable = result.replayable && nested.replayable;
                result.injectivity = merge_injectivity(result.injectivity, nested.injectivity);
            }
        } else if name == "tuple" {
            let fields = goose_wire_derive_input::member(meta, record, "fields"); var field = fields + 1; var item = child(side, at, "items") + 1;
            while field < meta.tokens[fields].next {
                let target, ok = goose_wire_derive_input::integer(meta, field, "type");
                let nested = node_summary(graph, meta, side, item, target as u32, encode, cache, context);
                result.fidelity = max(result.fidelity, nested.fidelity); result.runtime_checks |= nested.runtime_checks; result.ownership |= nested.ownership; result.replayable = result.replayable && nested.replayable;
                result.injectivity = merge_injectivity(result.injectivity, nested.injectivity);
                field = meta.tokens[field].next; item = side.tokens[item].next;
            }
        } else {
            result = node_summary(graph, meta, side, child(side, at, if human_readable { "text" } else { "binary" }), id, encode, cache, context);
            let other = node_summary(graph, meta, side, child(side, at, if human_readable { "binary" } else { "text" }), id, encode, cache, context);
            result.replayable = result.replayable && other.replayable;
        }
    }
    result.injectivity = goose_wire_descriptor::scalar_injectivity(context, result.kind, result.injectivity);
    return result;
}
fn summary(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field, encode: bool, cache: NativeFacts&, context: goose_wire_descriptor::MappingContext) -> Summary {
    return node_summary(graph, meta, side, child(side, field.policy, "as"), field.type_id, encode, cache, context);
}
fn mapping_name(context: goose_wire_descriptor::MappingContext) -> const u8[:] {
    match context.format { Model => "model", JSON => "json", CBOR => "cbor", MessagePack => "messagepack", Postcard => "postcard" }
}
fn synthetic(runtime: goose_wire_descriptor::DescriptorGraph&, field: u32, at: u32, kind_value: u8, encode: bool, context: goose_wire_descriptor::MappingContext) -> u32 {
    let id = runtime.types.len as u32; let offset = runtime.strings.len as u64;
    format(runtime.strings, "composition::", field, "::", at, "::", kind_value, if encode { "::out::" } else { "::in::" }, mapping_name(context), "::", context.profile, if context.model_human_readable { "::human" } else { "::binary" });
    runtime.types.push(goose_wire_descriptor::TypeDescriptor { id: id, kind: kind_value, name_offset: offset, name_length: runtime.strings.len as u64 - offset });
    return id;
}
recursive fn descriptor_node(runtime: goose_wire_descriptor::DescriptorGraph&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: u32, at: u32, id: u32, encode: bool, native_ids: const u32[:], cache: NativeFacts&, context: goose_wire_descriptor::MappingContext) -> u32 {
    let name = kind(side, at); let record = graph.nodes[id].record;
    let human_readable = goose_wire_descriptor::is_human_readable(context);
    if name == "identity" { return native_ids[id]; }
    if name == "text_or_binary" { return descriptor_node(runtime, graph, meta, side, field, child(side, at, if human_readable { "text" } else { "binary" }), id, encode, native_ids, cache, context); }
    let result = synthetic(runtime, field, at, node_summary(graph, meta, side, at, id, encode, cache, context).kind, encode, context);
    var count: u32 = 0;
    if name == "optional" || name == "sequence" { count = 1; }
    else if name == "tagged_option" || name == "map" { count = 2; }
    else if name == "tuple" { count = meta.tokens[goose_wire_derive_input::member(meta, record, "fields")].c as u32; }
    // Reserve this node's contiguous edge range before descending. Recursive
    // children append elsewhere; only fixed indices cross recursive cycles.
    // Contiguous adjacency ranges (CSR style), O(nodes + edges) construction:
    // https://www.boost.org/doc/libs/latest/libs/graph/doc/compressed_sparse_row.html
    let start = runtime.edges.len;
    runtime.edges.resize(start + count, 0);
    runtime.types[result].edge_start = start as u32;
    runtime.types[result].edge_count = count;
    if name == "optional" || name == "sequence" || name == "tagged_option" {
        let nested = descriptor_node(runtime, graph, meta, side, field, child(side, at), if name == "sequence" { element(graph, meta, id) } else { goose_wire_derive_builtin::argument(meta, record, 0, 1) }, encode, native_ids, cache, context);
        if name == "tagged_option" {
            let optional = synthetic(runtime, field, at, goose_wire_model::SOME, encode, context);
            runtime.types[optional].edge_start = runtime.edges.len as u32;
            runtime.types[optional].edge_count = 1;
            runtime.edges.push(nested);
            runtime.types[optional].ownership = goose_wire_descriptor::OWNED | runtime.types[nested].ownership;
            runtime.types[optional].injectivity = goose_wire_descriptor::optional_injectivity(context, runtime.types[nested].kind, runtime.types[nested].injectivity);
            runtime.edges[start] = synthetic(runtime, field, at, goose_wire_model::TEXT, encode, context);
            runtime.edges[start + 1] = optional;
            runtime.types[result].min_length = 1; runtime.types[result].max_length = 1;
        } else { runtime.edges[start] = nested; }
        if name == "sequence" { goose_wire_derive_descriptors::bounds(runtime.types[result], meta, record); }
    } else if name == "bytes" {
        let storage = byte_storage_type(graph, meta, id);
        assert(storage < graph.nodes.len);
        goose_wire_derive_descriptors::bounds(runtime.types[result], meta, graph.nodes[storage].record);
    } else if name == "map" {
        let types = goose_wire_derive_builtin::map_types(graph, meta, id);
        let key = descriptor_node(runtime, graph, meta, side, field, child(side, at, "key"), types.key, encode, native_ids, cache, context);
        runtime.edges[start] = key;
        let value = descriptor_node(runtime, graph, meta, side, field, child(side, at, "value"), types.value, encode, native_ids, cache, context);
        runtime.edges[start + 1] = value;
    } else if name == "tuple" {
        let fields = goose_wire_derive_input::member(meta, record, "fields");
        var current = fields + 1; var item = child(side, at, "items") + 1; var index: i64 = 0;
        while current < meta.tokens[fields].next {
            let target, ok = goose_wire_derive_input::integer(meta, current, "type");
            let nested = descriptor_node(runtime, graph, meta, side, field, item, target as u32, encode, native_ids, cache, context);
            runtime.edges[start + index] = nested; index++;
            current = meta.tokens[current].next; item = side.tokens[item].next;
        }
        runtime.types[result].arity = count;
    }
    let facts = node_summary(graph, meta, side, at, id, encode, cache, context);
    runtime.types[result].injectivity = facts.injectivity;
    runtime.types[result].ownership = facts.ownership;
    return result;
}
fn descriptor(runtime: goose_wire_descriptor::DescriptorGraph&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field, encode: bool, native_ids: const u32[:], cache: NativeFacts&, context: goose_wire_descriptor::MappingContext) -> u32 {
    return descriptor_node(runtime, graph, meta, side, field.record, child(side, field.policy, "as"), field.type_id, encode, native_ids, cache, context);
}

fn type_name(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) { goose_wire_derive_builtin::type_name(out, graph, meta, id); }
fn constructor(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) { goose_wire_derive_builtin::constructor_name(out, graph, meta, id); }
fn name(out: u8[>..]&, prefix: const u8[:], field: u32, at: u32) { format(out, "composition_", prefix, "_", field, "_", at); }
fn write_call(out: u8[>..]&, field: u32, at: u32, value: const u8[:]) {
    out.append("if !"); name(out, "write", field, at); out.append("(doc, ws, "); out.append(value); out.append(") { return false; }\n");
}
fn read_call(out: u8[>..]&, field: u32, at: u32) { name(out, "element", field, at); out.append("(cursor, ws, position, borrowing, Failure)"); }
fn bytes_value(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, record: u32) {
    out.append(if goose_wire_derive_builtin::semantic_kind(meta, record) == goose_wire_model::BYTES { "value.bytes" } else { "value" });
}
fn base64_profile(out: u8[>..]&, side: goose_wire_tape::DocumentOwner&, at: u32) {
    out.append("goose_wire_adapters::Base64Profile { alphabet: goose_wire_adapters::Base64Alphabet.");
    out.append(if goose_wire_derive_input::string(side, at, "alphabet") == "standard" { "Standard" } else { "URLSafe" });
    out.append(", padded: "); out.append(if goose_wire_derive_input::string(side, at, "padding") == "padded" { "true" } else { "false" }); out.append(" }");
}
fn integer_profile(out: u8[>..]&, side: goose_wire_tape::DocumentOwner&, at: u32) {
    let radix, ok = goose_wire_derive_input::integer(side, at, "radix");
    format(out, "goose_wire_adapters::IntegerTextProfile { radix: ", radix, ", allow_plus: ", if goose_wire_derive_input::truth(side, at, "plus") { "true" } else { "false" }, ", leading_zeros: goose_wire_adapters::LeadingZeros.");
    out.append(if goose_wire_derive_input::string(side, at, "leading_zeros") == "canonical" { "Canonical" } else { "Allow" });
    out.append(", uppercase_input: "); out.append(if goose_wire_derive_input::truth(side, at, "uppercase") { "true" } else { "false" }); out.append(" }");
}
fn numeric_cast(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, input: const u8[:], failure: const u8[:]) {
    out.append("    let converted, fits = goose_wire_integer::to_"); out.append(goose_wire_derive_input::string(meta, graph.nodes[id].record, "storage")); out.push('('); out.append(input); out.append(");\n    if !fits { goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, \"adapter integer range exceeded\"); "); out.append(failure); out.append(" }\n");
}
fn integer_wide(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, record: u32, input: const u8[:]) {
    out.append("goose_wire_integer::from_"); out.append(if goose_wire_derive_input::truth(meta, record, "signed") { "i64" } else { "u64" }); out.push('('); out.append(input); out.append(if goose_wire_derive_input::truth(meta, record, "signed") { " as i64)" } else { " as u64)" });
}
fn write_path_begin(out: u8[>..]&, segment: const u8[:], index: const u8[:], label: const u8[:], dynamic_label: bool = false) {
    out.append("    {\n    let path_mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.");
    out.append(segment); out.append(", "); out.append(index); out.append(", ");
    if dynamic_label { out.append(label); } else { goose_wire_derive_input::literal(out, label); }
    out.append(") { return false; }\n    defer model_path_pop(ws, path_mark);\n");
}
fn write_path_end(out: u8[>..]&) { out.append("    }\n"); }
fn write_body(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: u32, at: u32, id: u32) {
    let node = graph.nodes[id].record; let k = kind(side, at);
    if k == "identity" { format(out, "    return write_", id, "(doc, ws, value);\n"); }
    else if k == "text_or_binary" {
        out.append("    if goose_wire_encode::is_human_readable(doc) { return "); name(out, "write", field, child(side, at, "text")); out.append("(doc, ws, value); }\n    return "); name(out, "write", field, child(side, at, "binary")); out.append("(doc, ws, value);\n");
    } else if k == "bytes" { out.append("    return goose_wire_encode::bytes(doc, ws, "); bytes_value(out, meta, node); out.append(");\n"); }
    else if k == "base64" || k == "hex" {
        out.append("    var text: u8[>..] = [];\n    let output_mark = ws.accounting.output_bytes;\n    let converted = goose_wire_adapters::"); out.append(if k == "base64" { "base64_encode" } else { "hex_encode" }); out.append("(text, "); bytes_value(out, meta, node); out.append(", ws");
        if k == "base64" { out.append(", "); base64_profile(out, side, at); }
        out.append(");\n    ws.accounting.output_bytes = output_mark;\n    if !converted { return false; }\n    return goose_wire_encode::text(doc, ws, text);\n");
    } else if k == "text_integer" {
        out.append("    var text: u8[>..] = [];\n    let output_mark = ws.accounting.output_bytes;\n    let converted = goose_wire_adapters::"); out.append(if goose_wire_derive_input::truth(meta, node, "signed") { "signed_text_encode" } else { "unsigned_text_encode" }); out.append("(text, "); integer_wide(out, meta, node, "value");
        let radix, ok = goose_wire_derive_input::integer(side, at, "radix"); format(out, ", ws, ", radix, ");\n    ws.accounting.output_bytes = output_mark;\n    if !converted { return false; }\n    return goose_wire_encode::text(doc, ws, text);\n");
    } else if k == "checked_numeric" {
        let wire = numeric_type(graph, meta, side, at);
        out.append("    let wide = "); integer_wide(out, meta, node, "value"); out.append(";\n"); numeric_cast(out, graph, meta, wire, "wide", "return false;");
        out.append("    return goose_wire_encode::"); out.append(if goose_wire_derive_input::truth(meta, graph.nodes[wire].record, "signed") { "signed" } else { "unsigned" }); out.append("(doc, ws, goose_wire_model::");
        for c in goose_wire_derive_input::string(meta, graph.nodes[wire].record, "storage") { out.push(goose_wire_derive_policy::upper(c)); }
        out.append(", "); if goose_wire_derive_input::truth(meta, graph.nodes[wire].record, "signed") { out.append("converted as i64"); } else { integer_wide(out, meta, graph.nodes[wire].record, "converted"); } out.append(");\n");
    } else if k == "display_text" {
        let call = callable(graph, meta, side, at, id, field, true);
        goose_wire_derive_conversion::callback_guard(out);
        out.append(if goose_wire_derive_conversion::reference_result(graph, meta, call) { "    let text .= " } else { "    let text = " });
        out.append(goose_wire_derive_input::string(meta, call, "name")); out.append("(value);\n    if ws.error.category != goose_wire_error::Category.None { return false; }\n    if !goose_wire_unicode::validate(text.bytes) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, \"display produced invalid UTF-8\"); }\n    return goose_wire_encode::text(doc, ws, text.bytes);\n");
    } else if k == "optional" || k == "tagged_option" {
        out.append("    match value {\n        None => {\n");
        write_path_begin(out, "Variant", "0", "None");
        if k == "optional" { out.append("            return goose_wire_encode::none(doc, ws);\n"); }
        else {
            out.append("            if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, 1, 0) { return false; }\n            if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, at, "none")); out.append(") || !goose_wire_encode::none(doc, ws) { return false; }\n            return goose_wire_encode::end_compound(doc, ws);\n");
        }
        write_path_end(out);
        out.append("        },\n        Some"); out.append(if goose_wire_derive_input::string(meta, node, "storage") == "variable" { " &payload => {\n" } else { " payload => {\n" });
        write_path_begin(out, "Variant", "1", "Some");
        out.append(if k == "optional" { "            if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0) { return false; }\n" } else { "            if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, 1, 0) { return false; }\n" });
        if k == "tagged_option" { out.append("            if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, at, "some")); out.append(") || !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0) { return false; }\n"); }
        out.append("            "); write_call(out, field, child(side, at), "payload.value");
        if k == "tagged_option" { out.append("            if !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); }
        out.append("            return goose_wire_encode::end_compound(doc, ws);\n"); write_path_end(out); out.append("        },\n    }\n");
    } else if k == "sequence" {
        out.append("    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, value.len as u64, 0) { return false; }\n    for &item, index in value {\n");
        write_path_begin(out, "Index", "index as u64", ""); write_call(out, field, child(side, at), "item"); write_path_end(out);
        out.append("    }\n    return goose_wire_encode::end_compound(doc, ws);\n");
    } else if k == "map" {
        out.append("    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, value.entries.len as u64, 0) { return false; }\n    for &entry, index in value.entries {\n");
        let types = goose_wire_derive_builtin::map_types(graph, meta, id);
        let text_key = goose_wire_derive_builtin::semantic_kind(meta, graph.nodes[types.key].record) == goose_wire_model::TEXT;
        let label = if text_key { "entry.key.bytes" } else { "" };
        write_path_begin(out, "Key", "index as u64", label, text_key); write_call(out, field, child(side, at, "key"), "entry.key"); write_path_end(out);
        write_path_begin(out, "Key", "index as u64", label, text_key); write_call(out, field, child(side, at, "value"), "entry.value"); write_path_end(out);
        out.append("    }\n    return goose_wire_encode::end_compound(doc, ws);\n");
    } else if k == "tuple" {
        let fields = goose_wire_derive_input::member(meta, node, "fields"); var current = fields + 1; var item = child(side, at, "items") + 1; var ordinal: u64 = 0;
        format(out, "    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::TUPLE, true, ", meta.tokens[fields].c, ", 0) { return false; }\n");
        while current < meta.tokens[fields].next {
            var value: u8[>..] = []; value.append("value."); value.append(goose_wire_derive_input::string(meta, current, "name"));
            var index: u8[>..] = []; format(index, ordinal);
            write_path_begin(out, "Index", index, goose_wire_derive_input::string(meta, current, "name")); write_call(out, field, item, value); write_path_end(out);
            current = meta.tokens[current].next; item = side.tokens[item].next; ordinal++;
        }
        out.append("    return goose_wire_encode::end_compound(doc, ws);\n");
    } else if k == "integer_enum" {
        let variants = goose_wire_derive_input::member(meta, node, "variants"); let values = child(side, at, "discriminants"); var variant = variants + 1; var ordinal: u64 = 0;
        out.append("    match value {\n");
        while variant < meta.tokens[variants].next {
            let variant_name = goose_wire_derive_input::string(meta, variant, "name"); let value, ok = discriminant(side, values, variant_name);
            out.append("        "); out.append(variant_name); out.append(" => {\n");
            var index: u8[>..] = []; format(index, ordinal);
            write_path_begin(out, "Variant", index, variant_name);
            out.append("            return goose_wire_encode::signed(doc, ws, goose_wire_model::I64, "); signed_literal(out, value); out.append(");\n");
            write_path_end(out); out.append("        },\n"); variant = meta.tokens[variant].next; ordinal++;
        }
        out.append("    }\n");
    }
}
fn bytes_result(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    let value = "decoded";
    let node = graph.nodes[id].record; let builtin = goose_wire_derive_builtin::semantic_kind(meta, node) == goose_wire_model::BYTES;
    let storage = byte_storage_type(graph, meta, id);
    assert(storage < graph.nodes.len);
    goose_wire_derive_emit::length_check(out, meta, graph.nodes[storage].record, "decoded.len as u64");
    if builtin { out.append("    return "); constructor(out, graph, meta, id); out.append(" { bytes: "); out.append(value); out.append(" };\n"); return; }
    let array = goose_wire_derive_input::string(meta, node, "array_kind"); let extent, ok = goose_wire_derive_input::integer(meta, node, "extent");
    if ok && (array == "fixed" || array == "limited") { out.append("    if "); out.append(value); format(out, ".len ", if array == "fixed" { "!=" } else { ">" }, " ", extent, " { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"byte adapter extent mismatch\"); Failure(); }\n"); }
    if array == "fixed" {
        out.append("    return ["); for i in extent { if i != 0 { out.append(", "); } out.append(value); format(out, "[", i, "]"); } out.append("];\n");
    } else if array == "limited" {
        out.append("    var result: "); type_name(out, graph, meta, id); out.append(" = [];\n    result.append("); out.append(value); out.append(");\n    return result;\n");
    } else { out.append("    return "); out.append(value); out.append(";\n"); }
}
fn read_body(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: u32, at: u32, id: u32) {
    let node = graph.nodes[id].record; let k = kind(side, at);
    if k == "identity" { format(out, "    return read_", id, "(cursor, ws, borrowing, Failure);\n"); return; }
    if k == "text_or_binary" {
        out.append("    if goose_wire_decode::is_human_readable(cursor) { return "); name(out, "read", field, child(side, at, "text")); out.append("(cursor, ws, borrowing, Failure); }\n    return "); name(out, "read", field, child(side, at, "binary")); out.append("(cursor, ws, borrowing, Failure);\n"); return;
    }
    if k == "base64" || k == "hex" || k == "text_integer" || k == "display_text" {
        out.append("    let text, ok = goose_wire_decode::text(cursor, ws);\n    if !ok { Failure(); }\n");
        if k == "base64" || k == "hex" {
            out.append("    var decoded: u8[>..] = [];\n    if !goose_wire_adapters::"); out.append(if k == "base64" { "base64_decode" } else { "hex_decode" }); out.append("(decoded, text, ws, ");
            if k == "base64" { base64_profile(out, side, at); } else { out.append("goose_wire_adapters::HexCase."); out.append(if goose_wire_derive_input::string(side, at, "case") == "lower" { "Lowercase" } else { "CaseInsensitive" }); }
            out.append(") { Failure(); }\n"); bytes_result(out, graph, meta, id); return;
        }
        if k == "display_text" {
            let call = callable(graph, meta, side, at, id, field, false);
            goose_wire_derive_builtin::result_bytes(out, "text.len as u64 + 4");
            out.append("    let owned = goose_wire_model::Text { bytes: owned_bytes(text, ws, Failure) };\n");
            goose_wire_derive_conversion::callback_guard(out, true);
            out.append("    let parsed = "); out.append(goose_wire_derive_input::string(meta, call, "name")); out.append("(owned);\n    if ws.error.category != goose_wire_error::Category.None { Failure(); }\n    match parsed {\n        None => { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, \"parse text adapter rejected input\"); Failure(); },\n        Some"); out.append(if goose_wire_derive_input::string(meta, node, "placement") == "fixed" { " payload => { return payload.value; },\n" } else { " &payload => { if !goose_wire_workspace::reserve_result(ws, storage_size(payload.value) as u64, 0) { Failure(); } return copy(payload.value); },\n" }); out.append("    }\n"); return;
        }
        let signed = goose_wire_derive_input::truth(meta, node, "signed");
        out.append("    let wide, accepted = goose_wire_adapters::"); out.append(if signed { "signed_text" } else { "unsigned_text" }); out.append("(text, ws, ");
        if signed { out.append("goose_wire_integer::Int128 { 0, 0x8000000000000000 }, goose_wire_integer::Int128 { 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF }, "); }
        else { out.append("goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF }, "); }
        integer_profile(out, side, at); out.append(");\n    if !accepted { Failure(); }\n"); numeric_cast(out, graph, meta, id, "wide", "Failure();"); out.append("    return converted;\n"); return;
    }
    if k == "checked_numeric" {
        let wire = numeric_type(graph, meta, side, at); let wire_node = graph.nodes[wire].record; let bits, ok = goose_wire_derive_input::integer(meta, wire_node, "bits"); let signed = goose_wire_derive_input::truth(meta, wire_node, "signed");
        out.append("    let wire, ok = goose_wire_decode::"); out.append(if signed { "signed" } else { "unsigned" }); format(out, "(cursor, ws, ", bits, ");\n    if !ok { Failure(); }\n    let wide = "); integer_wide(out, meta, wire_node, "wire"); out.append(";\n"); numeric_cast(out, graph, meta, id, "wide", "Failure();"); out.append("    return converted;\n"); return;
    }
    if k == "integer_enum" {
        out.append("    let value, ok = goose_wire_decode::signed(cursor, ws, 64);\n    if !ok { Failure(); }\n");
        let variants = goose_wire_derive_input::member(meta, node, "variants"); let values = child(side, at, "discriminants"); var variant = variants + 1;
        while variant < meta.tokens[variants].next {
            let variant_name = goose_wire_derive_input::string(meta, variant, "name"); let value, ok = discriminant(side, values, variant_name);
            out.append("    if value == "); signed_literal(out, value); out.append(" { return "); constructor(out, graph, meta, id); out.push('.'); out.append(variant_name); out.append("; }\n"); variant = meta.tokens[variant].next;
        }
        if selected_fallback(side, at) { out.append("    return "); constructor(out, graph, meta, id); out.push('.'); out.append(goose_wire_derive_input::string(side, at, "fallback")); out.append(";\n"); }
        else { out.append("    goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"unknown integer enum discriminant\"); Failure();\n"); }
        return;
    }
    out.append("    let token, ok = goose_wire_decode::peek(cursor, ws);\n    if !ok { Failure(); }\n");
    if k == "bytes" {
        out.append("    var decoded: u8[>..] = [];\n    if token.kind == goose_wire_model::SEQUENCE && cursor.value.owner.format == goose_wire_model::Format.JSON {\n        if token.c > ws.limits.string_bytes || token.c > 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"byte array limit exceeded\"); Failure(); }\n        if !goose_wire_workspace::reserve_result(ws, token.c + 4, 0) || !goose_wire_decode::open(cursor, ws, false) { Failure(); }\n        for i in token.c {\n            let item, opened = goose_wire_decode::next_element(cursor, ws);\n            if !opened { Failure(); }\n            let byte, accepted = goose_wire_decode::unsigned(item, ws, 8);\n            if !accepted { Failure(); }\n            decoded.push(byte as u8);\n            if !goose_wire_decode::finish_child(cursor, item, ws) { Failure(); }\n        }\n        if !goose_wire_decode::close(cursor, ws) { Failure(); }\n    } else {\n        let bytes, accepted = goose_wire_decode::bytes(cursor, ws);\n        if !accepted || !goose_wire_workspace::reserve_result(ws, bytes.len as u64 + 4, 0) { Failure(); }\n        decoded.append(bytes);\n    }\n"); bytes_result(out, graph, meta, id); return;
    }
    if k == "optional" || k == "tagged_option" {
        if k == "optional" {
            out.append("    if token.kind == goose_wire_model::NONE || token.kind == goose_wire_model::NULL {\n        if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n        return "); constructor(out, graph, meta, id); out.append(".None;\n    }\n    var position = cursor.value.index;\n    if token.kind == goose_wire_model::SOME {\n        if token.c != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"Some requires one value\"); Failure(); }\n        position++;\n        if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n    } else {\n        if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n    }\n");
        } else {
            out.append("    if !goose_wire_model::associative(token.kind) || token.c != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"tagged option requires one entry\"); Failure(); }\n    var position = cursor.value.index + 1;\n    let tag_cursor = field_cursor(cursor, ws, position, Failure);\n    let tag, accepted = goose_wire_decode::text(tag_cursor, ws);\n    if !accepted { Failure(); }\n    position = cursor.value.owner.tokens[position].next;\n    let payload = cursor.value.owner.tokens[position];\n    if tag == "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, at, "none")); out.append(" {\n        if payload.kind != goose_wire_model::NONE && payload.kind != goose_wire_model::NULL { goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, \"none tag requires empty option\"); Failure(); }\n        if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n        return "); constructor(out, graph, meta, id); out.append(".None;\n    }\n    if tag != "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, at, "some")); out.append(" { goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"unknown tagged option tag\"); Failure(); }\n    if payload.kind == goose_wire_model::NONE { goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, \"some tag requires nonempty option\"); Failure(); }\n    if payload.kind == goose_wire_model::SOME {\n        if payload.c != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"tagged Some requires one value\"); Failure(); }\n        position++;\n    }\n    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n");
        }
        out.append("    return "); constructor(out, graph, meta, id); out.append(".Some { value: "); read_call(out, field, child(side, at)); out.append(" };\n"); return;
    }
    if k == "map" { out.append("    if !goose_wire_model::associative(token.kind) { goose_wire_decode::mismatch(ws, goose_wire_model::MAP, token.kind); Failure(); }\n"); }
    else { out.append("    if token.kind != goose_wire_model::SEQUENCE && token.kind != goose_wire_model::TUPLE { goose_wire_decode::mismatch(ws, goose_wire_model::SEQUENCE, token.kind); Failure(); }\n"); }
    out.append("    if token.c > ws.limits.members || token.c > 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"adapter compound length exceeded\"); Failure(); }\n");
    if k == "tuple" {
        let fields = goose_wire_derive_input::member(meta, node, "fields"); format(out, "    if token.c != ", meta.tokens[fields].c, " { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"tuple arity mismatch\"); Failure(); }\n");
    } else if k == "sequence" {
        let array = goose_wire_derive_input::string(meta, node, "array_kind"); let extent, ok = goose_wire_derive_input::integer(meta, node, "extent");
        if ok && (array == "fixed" || array == "limited") { format(out, "    if token.c ", if array == "fixed" { "!=" } else { ">" }, " ", extent, " { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"sequence extent mismatch\"); Failure(); }\n"); }
        if array == "sized" {
            let storage = goose_wire_derive_input::string(meta, node, "length_storage");
            let maximum: u64 = if storage == "u8" { 255 } else if storage == "u16" { 65535 } else if storage == "u32" { 4294967295 } else { 0x7FFFFFFFFFFFFFFF };
            format(out, "    if token.c > ", maximum, " { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"sequence native length exceeded\"); Failure(); }\n");
        }
    }
    out.append("    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n    var position = cursor.value.index + 1;\n");
    if k == "tuple" {
        out.append("    return "); constructor(out, graph, meta, id); out.append(" {\n"); let fields = goose_wire_derive_input::member(meta, node, "fields"); var current = fields + 1; var item = child(side, at, "items") + 1;
        while current < meta.tokens[fields].next { out.append("        "); out.append(goose_wire_derive_input::string(meta, current, "name")); out.append(": "); read_call(out, field, item); out.append(",\n"); current = meta.tokens[current].next; item = side.tokens[item].next; }
        out.append("    };\n");
    } else if k == "sequence" {
        let array = goose_wire_derive_input::string(meta, node, "array_kind"); let extent, ok = goose_wire_derive_input::integer(meta, node, "extent");
        if array == "fixed" { out.append("    return [\n"); for i in extent { out.append("        "); read_call(out, field, child(side, at)); out.append(",\n"); } out.append("    ];\n"); }
        else {
            out.append("    var result: "); if array == "limited" { type_name(out, graph, meta, id); } else { out.append("("); type_name(out, graph, meta, element(graph, meta, id)); out.append(")[>..]"); }
            out.append(" = [];\n    for i in token.c {\n        result.push("); read_call(out, field, child(side, at)); out.append(");\n    }\n    if position != token.next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"sequence child count mismatch\"); Failure(); }\n    return result;\n");
        }
    } else if k == "map" {
        let types = goose_wire_derive_builtin::map_types(graph, meta, id);
        out.append("    var entries: ("); type_name(out, graph, meta, types.entry); out.append(")[>..] = [];\n    for i in token.c {\n        let key"); out.append(if goose_wire_derive_input::string(meta, graph.nodes[types.key].record, "placement") == "fixed" { " = " } else { " .= " }); read_call(out, field, child(side, at, "key")); out.append(";\n        for &existing in entries {\n            if !goose_wire_workspace::work(ws, storage_size(existing.key) as u64 + storage_size(key) as u64 + 1, 0) { Failure(); }\n            if existing.key == key { goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, \"converted map keys collide\"); Failure(); }\n        }\n        entries.push("); constructor(out, graph, meta, types.entry); out.append(" { key: key, value: "); read_call(out, field, child(side, at, "value")); out.append(" });\n    }\n    if position != token.next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"map child count mismatch\"); Failure(); }\n    return "); constructor(out, graph, meta, id); out.append(" { entries: entries };\n");
    }
}
recursive fn emit_node(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: u32, at: u32, id: u32, encode: bool, decode: bool) {
    let k = kind(side, at); let node = graph.nodes[id].record;
    if k == "optional" || k == "tagged_option" || k == "sequence" {
        emit_node(out, graph, meta, side, field, child(side, at), if k == "sequence" { element(graph, meta, id) } else { goose_wire_derive_builtin::argument(meta, node, 0, 1) }, encode, decode);
    } else if k == "map" {
        let types = goose_wire_derive_builtin::map_types(graph, meta, id);
        emit_node(out, graph, meta, side, field, child(side, at, "key"), types.key, encode, decode); emit_node(out, graph, meta, side, field, child(side, at, "value"), types.value, encode, decode);
    } else if k == "tuple" {
        let fields = goose_wire_derive_input::member(meta, node, "fields"); var current = fields + 1; var item = child(side, at, "items") + 1;
        while current < meta.tokens[fields].next { let target, ok = goose_wire_derive_input::integer(meta, current, "type"); emit_node(out, graph, meta, side, field, item, target as u32, encode, decode); current = meta.tokens[current].next; item = side.tokens[item].next; }
    } else if k == "text_or_binary" {
        emit_node(out, graph, meta, side, field, child(side, at, "text"), id, encode, decode); emit_node(out, graph, meta, side, field, child(side, at, "binary"), id, encode, decode);
    }
    if encode {
        out.append("fn "); name(out, "write", field, at); out.append("<E>(doc: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: "); type_name(out, graph, meta, id); out.append("&) -> bool {\n"); write_body(out, graph, meta, side, field, at, id); out.append("}\n\n");
    }
    if decode {
        out.append("fn "); name(out, "read", field, at);
        out.append("<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> "); type_name(out, graph, meta, id);
        out.append(" {\n");
        goose_wire_derive_borrowed::read_begin(out);
        out.append("    fn failed() {\n        goose_wire_decode::decorate_error(cursor.value, ws);\n");
        goose_wire_derive_borrowed::read_failure(out);
        out.append("        Failure();\n    }\n    let value = ");
        name(out, "body", field, at); out.append("(cursor, ws, borrowing, failed);\n");
        goose_wire_derive_borrowed::read_finish(out, (graph.nodes[id].ownership & 6) != 0);
        out.append("}\nfn ");
        name(out, "body", field, at); out.append("<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> "); type_name(out, graph, meta, id);
        out.append(" {\n"); read_body(out, graph, meta, side, field, at, id); out.append("}\nfn ");
        name(out, "element", field, at); out.append("<Failure>(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, position: u32&, borrowing: goose_wire_borrowed::Context) -> "); type_name(out, graph, meta, id);
        out.append(" {\n    let index = position;\n    if index >= parent.value.owner.tokens[parent.value.index].next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"adapter child is missing\"); Failure(); }\n    position = parent.value.owner.tokens[index].next;\n    let cursor = field_cursor(parent, ws, index, Failure);\n    return ");
        name(out, "read", field, at); out.append("(cursor, ws, borrowing, Failure);\n}\n\n");
    }
}
fn helpers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field, index: u32, encode: bool, decode: bool) {
    goose_wire_derive_source_map::marker(out, field.record);
    let at = child(side, field.policy, "as");
    emit_node(out, graph, meta, side, index, at, field.type_id, encode && field.serialize, decode && field.deserialize);
    if encode && field.serialize { format(out, "fn composition_write_", index, "<E>(doc: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: "); type_name(out, graph, meta, field.type_id); out.append("&) -> bool { return "); name(out, "write", index, at); out.append("(doc, ws, value); }\n"); }
    if decode && field.deserialize { format(out, "fn composition_read_", index, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> "); type_name(out, graph, meta, field.type_id); out.append(" { return "); name(out, "read", index, at); out.append("(cursor, ws, borrowing, Failure); }\n"); }
    goose_wire_derive_source_map::clear(out);
}
