namespace goose_wire_derive_policy;
import std;
import .input;
import .graph;
import .builtin;
import .capture;
import .conversion;
import .diagnostics;
import goose_wire.model;
import goose_wire.tape;

struct Field {
    record: u32,
    policy: u32,
    type_id: u32,
    index: u32,
    output_start: u32,
    output_size: u32,
    input_start: u32,
    input_size: u32,
    serialize: bool = true,
    deserialize: bool = true,
    container_default: bool = false,
    flatten: bool = false,
    presence: bool = false,
    auto_missing: bool = false,
    capture: bool = false,
    site: goose_wire_derive_diagnostics::Site = goose_wire_derive_diagnostics::Site {},
    input_token: u32 = 0xFFFFFFFF
}
struct Accepted {
    start: u32, size: u32, field: u32,
    site: goose_wire_derive_diagnostics::Site = goose_wire_derive_diagnostics::Site {}
}
struct Shape {
    record: u32,
    policy: u32,
    type_id: u32,
    variant: i64 = -1,
    field_start: u32 = 0,
    field_count: u32 = 0,
    name_start: u32 = 0,
    name_count: u32 = 0,
    transparent: bool = false,
    deny_unknown: bool = false,
    payload_kind: u8 = goose_wire_model::STRUCT
}
root struct Plan {
    shapes: Shape[>..<] = [],
    fields: Field[>..<] = [],
    accepted: Accepted[>..<] = [],
    strings: u8[>..] = []
}
fn variant_kind(shape: Shape) -> u8 {
    return if shape.payload_kind == goose_wire_model::NEWTYPE { goose_wire_model::VARIANT_NEWTYPE }
        else if shape.payload_kind == goose_wire_model::TUPLE { goose_wire_model::VARIANT_TUPLE }
        else { goose_wire_model::VARIANT_STRUCT };
}
fn span(plan: Plan&, start: u32, size: u32) -> const u8[:] { plan.strings[(start as i64)..((start + size) as i64)] }
fn upper(c: u8) -> u8 { if c >= 'a' && c <= 'z' { c - 32 } else { c } }
fn lower(c: u8) -> u8 { if c >= 'A' && c <= 'Z' { c + 32 } else { c } }
// Serde treats fields and variants differently; this is not acronym splitting.
// https://github.com/serde-rs/serde/blob/master/serde_derive/src/internals/case.rs
fn rename(out: u8[>..]&, original: const u8[:], convention: const u8[:], variant: bool) -> bool {
    if convention.len == 0 { out.append(original); return true; }
    if convention != "lowercase" && convention != "UPPERCASE" && convention != "PascalCase" &&
       convention != "camelCase" && convention != "snake_case" && convention != "SCREAMING_SNAKE_CASE" &&
       convention != "kebab-case" && convention != "SCREAMING-KEBAB-CASE" { return false; }
    for c in original { if c >= 128 { return false; } }
    if variant {
        if convention == "PascalCase" { out.append(original); return true; }
        for c, index in original {
            if convention == "lowercase" { out.push(lower(c)); }
            else if convention == "UPPERCASE" { out.push(upper(c)); }
            else if convention == "camelCase" { out.push(if index == 0 { lower(c) } else { c }); }
            else {
                if index > 0 && c >= 'A' && c <= 'Z' { out.push(if convention == "kebab-case" || convention == "SCREAMING-KEBAB-CASE" { '-' } else { '_' }); }
                out.push(if convention == "SCREAMING_SNAKE_CASE" || convention == "SCREAMING-KEBAB-CASE" { upper(c) } else { lower(c) });
            }
        }
    } else {
        let start = out.len;
        var next_upper = convention == "PascalCase" || convention == "camelCase";
        for c in original {
            if convention == "lowercase" || convention == "snake_case" { out.push(c); }
            else if convention == "UPPERCASE" || convention == "SCREAMING_SNAKE_CASE" { out.push(upper(c)); }
            else if convention == "kebab-case" { out.push(if c == '_' { '-' } else { c }); }
            else if convention == "SCREAMING-KEBAB-CASE" { out.push(if c == '_' { '-' } else { upper(c) }); }
            else if c == '_' { next_upper = true; }
            else { out.push(if next_upper { upper(c) } else { c }); next_upper = false; }
        }
        if convention == "camelCase" && out.len > start { out[start] = lower(out[start]); }
    }
    return true;
}
fn directional(doc: goose_wire_tape::DocumentOwner&, object: u32, key: const u8[:], encode: bool) -> const u8[:] {
    let at = goose_wire_derive_input::member(doc, object, key);
    if goose_wire_derive_input::kind(doc, at) == goose_wire_model::TEXT { return goose_wire_derive_input::text(doc, at); }
    return goose_wire_derive_input::string(doc, at, if encode { "serialize" } else { "deserialize" });
}
fn specified(doc: goose_wire_tape::DocumentOwner&, object: u32, key: const u8[:], encode: bool) -> bool {
    let at = goose_wire_derive_input::member(doc, object, key);
    return goose_wire_derive_input::kind(doc, at) == goose_wire_model::TEXT ||
        goose_wire_derive_input::member(doc, at, if encode { "serialize" } else { "deserialize" }) != goose_wire_derive_input::ABSENT;
}
fn directional_token(doc: goose_wire_tape::DocumentOwner&, object: u32, key: const u8[:], encode: bool) -> u32 {
    let at = goose_wire_derive_input::member(doc, object, key);
    return if goose_wire_derive_input::kind(doc, at) == goose_wire_model::TEXT { at }
        else { goose_wire_derive_input::member(doc, at, if encode { "serialize" } else { "deserialize" }) };
}
fn name_token(side: goose_wire_tape::DocumentOwner&, field_policy: u32, policy: u32,
              parent_policy: u32, variant: i64, encode: bool) -> u32 {
    let explicit = directional_token(side, field_policy, "rename", encode);
    if explicit != goose_wire_derive_input::ABSENT { return explicit; }
    let convention = directional_token(side, policy, "rename_all", encode);
    if convention != goose_wire_derive_input::ABSENT { return convention; }
    if variant >= 0 {
        let inherited = directional_token(side, parent_policy, "rename_all_fields", encode);
        if inherited != goose_wire_derive_input::ABSENT { return inherited; }
    }
    return if field_policy != goose_wire_derive_input::ABSENT { field_policy }
        else if policy != goose_wire_derive_input::ABSENT { policy } else { parent_policy };
}
fn field_site(field: Field, encode: bool) -> goose_wire_derive_diagnostics::Site {
    var result = field.site;
    if !encode { result.policy_token = field.input_token; }
    return result;
}
fn registration(side: goose_wire_tape::DocumentOwner&, policy: u32) -> u32 {
    let name = goose_wire_derive_input::string(side, policy, "with");
    return goose_wire_derive_input::member(side, goose_wire_derive_input::member(side, 0, "adapters"), name);
}
fn hook(side: goose_wire_tape::DocumentOwner&, policy: u32, direction: const u8[:]) -> const u8[:] {
    let direct = goose_wire_derive_input::string(side, policy, direction);
    if goose_wire_derive_input::member(side, policy, direction) != goose_wire_derive_input::ABSENT { return direct; }
    return goose_wire_derive_input::string(side, registration(side, policy), if direction == "serialize_with" { "serialize" } else { "deserialize" });
}
fn registered_wire_type(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
                        side: goose_wire_tape::DocumentOwner&, policy: u32) -> u32 {
    let name = goose_wire_derive_input::string(side, registration(side, policy), "wire_type");
    if name.len == 0 { return goose_wire_derive_input::ABSENT; }
    for node, id in graph.nodes {
        if node.reachable && goose_wire_derive_input::string(meta, node.record, "spelling") == name { return id as u32; }
    }
    return goose_wire_derive_input::ABSENT;
}
fn allowed(graph: goose_wire_derive_graph::Graph&, doc: goose_wire_tape::DocumentOwner&, object: u32,
           keys: const u8[:][:]) -> bool {
    if object == goose_wire_derive_input::ABSENT { return true; }
    if goose_wire_derive_input::kind(doc, object) != goose_wire_model::MAP { return goose_wire_derive_graph::fail(graph, "goose_wire policy must be an object"); }
    var at = object + 1;
    while at < doc.tokens[object].next {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let key = goose_wire_derive_input::text(doc, at);
        var known = false;
        for candidate in keys { if candidate == key { known = true; } }
        if !known {
            graph.error.append("unknown goose_wire policy: "); graph.error.append(key);
            return false;
        }
        at = doc.tokens[at + 1].next;
    }
    return true;
}
fn borrowing_argument(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, callable: u32) -> bool {
    let id = goose_wire_derive_conversion::item_type(graph, meta, callable, "arguments", 2);
    if id >= graph.nodes.len { return false; }
    let record = graph.nodes[id].record;
    return goose_wire_derive_input::string(meta, record, "kind") == "enum" &&
        goose_wire_derive_input::string(meta, record, "origin") == "goose_wire_borrowed::Context";
}
fn callable(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
            side: goose_wire_tape::DocumentOwner&, policy: u32, key: const u8[:], args: i64,
            result_type: i64 = -1, checked_option: bool = false) -> bool {
    let at = goose_wire_derive_input::member(side, policy, key);
    if at == goose_wire_derive_input::ABSENT { return true; }
    let name = goose_wire_derive_input::text(side, at);
    if !goose_wire_derive_input::identifier(name, true) { return goose_wire_derive_graph::fail(graph, "callable policy requires a qualified compiler-exported function name, never source code"); }
    let native_borrows = checked_option && result_type >= 0 && (graph.nodes[result_type].ownership & 6) != 0;
    let expected_args = if native_borrows { args + 1 } else { args };
    let callables = goose_wire_derive_input::member(meta, 0, "callables");
    if goose_wire_derive_input::kind(meta, callables) != goose_wire_model::SEQUENCE { return goose_wire_derive_graph::fail(graph, "export required policy functions with describe-types --callable"); }
    var found = false;
    var item = callables + 1;
    while item < meta.tokens[callables].next {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        if goose_wire_derive_input::string(meta, item, "name") == name {
            let parameters = goose_wire_derive_input::member(meta, item, "arguments");
            let results = goose_wire_derive_input::member(meta, item, "results");
            if goose_wire_derive_input::kind(meta, parameters) == goose_wire_model::SEQUENCE &&
               meta.tokens[parameters].c as i64 == expected_args &&
               (!native_borrows || borrowing_argument(graph, meta, item)) &&
               goose_wire_derive_input::kind(meta, results) == goose_wire_model::SEQUENCE && meta.tokens[results].c == 1 {
                let result, valid = goose_wire_derive_input::number(meta, results + 1);
                if valid && result < graph.nodes.len &&
                   (if checked_option { option_result(graph, meta, result as u32, result_type) }
                    else if result_type == -2 { true } else if result_type < 0 { goose_wire_derive_input::string(meta, graph.nodes[result].record, "kind") == "boolean" } else { result == result_type }) {
                    found = true;
                }
            }
        }
        item = meta.tokens[item].next;
    }
    if !found && native_borrows { return goose_wire_derive_graph::fail(graph, "native borrowed deserialize hooks require (cursor,workspace,borrowing:goose_wire_borrowed::Context) -> goose_wire_model::Option<field type>"); }
    if !found && checked_option { return goose_wire_derive_graph::fail(graph, "deserialize hooks must return goose_wire_model::Option<field type>; None reports failure without constructing an invalid field value"); }
    if !found { return goose_wire_derive_graph::fail(graph, "policy callable is absent from compiler export or has an incompatible argument/result signature"); }
    return true;
}
fn codecs(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
          side: goose_wire_tape::DocumentOwner&, policy: u32, target: i64) -> bool {
    if !callable(graph, meta, side, policy, "serialize_with", 3) ||
       !callable(graph, meta, side, policy, "deserialize_with", 2, target, true) { return false; }
    let paired = goose_wire_derive_input::member(side, policy, "with");
    if paired == goose_wire_derive_input::ABSENT { return true; }
    let registered = registration(side, policy);
    if !goose_wire_derive_input::identifier(goose_wire_derive_input::text(side, paired), true) || registered == goose_wire_derive_input::ABSENT {
        return goose_wire_derive_graph::fail(graph, "with requires a declared qualified adapter registration");
    }
    if goose_wire_derive_input::member(side, policy, "serialize_with") != goose_wire_derive_input::ABSENT ||
       goose_wire_derive_input::member(side, policy, "deserialize_with") != goose_wire_derive_input::ABSENT {
        return goose_wire_derive_graph::fail(graph, "with conflicts with directional replacement codecs");
    }
    return callable(graph, meta, side, registered, "serialize", 3) &&
           callable(graph, meta, side, registered, "deserialize", 2, target, true);
}
fn rule_type(graph: goose_wire_derive_graph::Graph&, side: goose_wire_tape::DocumentOwner&, policy: u32,
             key: const u8[:], kind: u8) -> bool {
    let at = goose_wire_derive_input::member(side, policy, key);
    if at != goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(side, at) != kind {
        return goose_wire_derive_graph::fail(graph, "goose_wire policy has the wrong JSON value type");
    }
    return true;
}
fn naming(graph: goose_wire_derive_graph::Graph&, side: goose_wire_tape::DocumentOwner&, policy: u32) -> bool {
    for key in ["rename", "rename_all", "rename_all_fields"] {
        let at = goose_wire_derive_input::member(side, policy, key);
        if at == goose_wire_derive_input::ABSENT { continue; }
        if goose_wire_derive_input::kind(side, at) == goose_wire_model::MAP {
            if !allowed(graph, side, at, ["serialize", "deserialize"]) ||
               !rule_type(graph, side, at, "serialize", goose_wire_model::TEXT) ||
               !rule_type(graph, side, at, "deserialize", goose_wire_model::TEXT) { return false; }
        } else if goose_wire_derive_input::kind(side, at) != goose_wire_model::TEXT { return goose_wire_derive_graph::fail(graph, "rename policy must be a string or directional object"); }
    }
    return true;
}
fn bounds(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, policy: u32) -> bool {
    let value = goose_wire_derive_input::member(side, policy, "bound");
    if value == goose_wire_derive_input::ABSENT { return true; }
    if !allowed(graph, side, value, ["serialize", "deserialize"]) { return false; }
    for direction in ["serialize", "deserialize"] {
        let requirements = goose_wire_derive_input::member(side, value, direction);
        if requirements == goose_wire_derive_input::ABSENT { continue; }
        if goose_wire_derive_input::kind(side, requirements) != goose_wire_model::SEQUENCE { return goose_wire_derive_graph::fail(graph, "bound directions require arrays of concrete compiler type spellings"); }
        var at = requirements + 1;
        while at < side.tokens[requirements].next {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            if goose_wire_derive_input::kind(side, at) != goose_wire_model::TEXT { return goose_wire_derive_graph::fail(graph, "bound entries must name concrete exported types"); }
            var found = false;
            for node in graph.nodes {
                if node.reachable && goose_wire_derive_input::string(meta, node.record, "spelling") == goose_wire_derive_input::text(side, at) { found = true; break; }
            }
            if !found { return goose_wire_derive_graph::fail(graph, "bound type is absent from concrete export reachability; include it with compiler --type"); }
            at = side.tokens[at].next;
        }
    }
    return true;
}
fn crate_name(graph: goose_wire_derive_graph::Graph&, side: goose_wire_tape::DocumentOwner&) -> const u8[:] {
    for node in graph.nodes {
        if !node.reachable { continue; }
        let name = goose_wire_derive_input::string(side, node.policy, "crate");
        if name.len != 0 { return name; }
    }
    return "goose_wire";
}
fn crates(graph: goose_wire_derive_graph::Graph&, side: goose_wire_tape::DocumentOwner&) -> bool {
    let selected = crate_name(graph, side);
    for node in graph.nodes {
        if !node.reachable { continue; }
        let value = goose_wire_derive_input::member(side, node.policy, "crate");
        if value == goose_wire_derive_input::ABSENT { continue; }
        if goose_wire_derive_input::kind(side, value) != goose_wire_model::TEXT || !goose_wire_derive_input::module_name(goose_wire_derive_input::text(side, value)) {
            return goose_wire_derive_graph::fail(graph, "crate must be a package-root-qualified Goose module namespace");
        }
        if goose_wire_derive_input::text(side, value) != selected { return goose_wire_derive_graph::fail(graph, "conflicting crate namespaces in one generation unit"); }
    }
    return true;
}
fn selected_format(side: goose_wire_tape::DocumentOwner&, name: const u8[:]) -> bool {
    let formats = goose_wire_derive_input::member(side, 0, "formats");
    if formats == goose_wire_derive_input::ABSENT { return name == "model"; }
    var at = formats + 1;
    while at < side.tokens[formats].next {
        if goose_wire_derive_input::text(side, at) == name { return true; }
        at = side.tokens[at].next;
    }
    return false;
}
// Direct targets have their own generated stream specializations. All
// document modules share the generated Model writer and ValueRef reader.
fn document_format(name: const u8[:]) -> bool {
    name != "model" && name != "json" && name != "cbor" && name != "msgpack" && name != "postcard"
}
fn uses_model(side: goose_wire_tape::DocumentOwner&) -> bool {
    let formats = goose_wire_derive_input::member(side, 0, "formats");
    if formats == goose_wire_derive_input::ABSENT { return true; }
    var at = formats + 1;
    while at < side.tokens[formats].next {
        let name = goose_wire_derive_input::text(side, at);
        if name == "model" || document_format(name) { return true; }
        at = side.tokens[at].next;
    }
    return false;
}
fn available(name: const u8[:]) -> bool {
    const for <Name, F> in variants<goose_wire_model::Format> {
        if name == goose_wire_model::format_name(F) {
            return F != goose_wire_model::Format.ArrowIPC && F != goose_wire_model::Format.Parquet && F != goose_wire_model::Format.ORC;
        }
    }
    return false;
}
fn select(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    if !allowed(graph, side, 0, ["types", "formats", "effects", "adapters", "roots", "backends", "lookup"]) || !registrations(graph, meta, side) { return false; }
    let formats = goose_wire_derive_input::member(side, 0, "formats");
    if formats != goose_wire_derive_input::ABSENT {
        if goose_wire_derive_input::kind(side, formats) != goose_wire_model::SEQUENCE { return goose_wire_derive_graph::fail(graph, "formats must be an array"); }
        var at = formats + 1;
        while at < side.tokens[formats].next {
            let name = goose_wire_derive_input::text(side, at);
            if !available(name) { return goose_wire_derive_graph::fail(graph, "unknown requested wire format or columnar format without a document mapping"); }
            for prev in (formats + 1)..at {
                if name == goose_wire_derive_input::text(side, prev as u32) { return goose_wire_derive_graph::fail(graph, "duplicate requested wire format"); }
            }
            at = side.tokens[at].next;
        }
    }
    if !select_roots(graph, meta, side) { return false; }
    let types = goose_wire_derive_input::member(side, 0, "types");
    if types == goose_wire_derive_input::ABSENT { return true; }
    if goose_wire_derive_input::kind(side, types) != goose_wire_model::MAP { return goose_wire_derive_graph::fail(graph, "types must be an object keyed by resolved concrete spelling"); }
    var at = types + 1;
    while at < side.tokens[types].next {
        let name = goose_wire_derive_input::text(side, at);
        var selected: i64 = -1;
        for node, id in graph.nodes {
            if goose_wire_derive_input::string(meta, node.record, "spelling") == name { selected = id; break; }
        }
        if selected < 0 { return goose_wire_derive_graph::fail(graph, "policy names a type absent from the resolved concrete export"); }
        let policy = at + 1;
        if !allowed(graph, side, policy, ["derive", "rename", "rename_all", "rename_all_fields", "fields", "variants", "transparent", "deny_unknown_fields", "default", "tag", "content", "untagged", "from", "try_from", "into", "remote", "constructor", "field_identifier", "variant_identifier", "bound", "expecting", "crate"]) || !naming(graph, side, policy) || !bounds(graph, meta, side, policy) { return false; }
        graph.nodes[selected].policy = policy;
        for key in ["transparent", "deny_unknown_fields", "field_identifier", "variant_identifier", "untagged"] { if !rule_type(graph, side, policy, key, goose_wire_model::BOOL) { return false; } }
        if !rule_type(graph, side, policy, "expecting", goose_wire_model::TEXT) { return false; }
        if goose_wire_derive_input::string(side, policy, "expecting").len > 4096 { return goose_wire_derive_graph::fail(graph, "expecting description exceeds owned diagnostic capacity"); }
        let container_default = goose_wire_derive_input::member(side, policy, "default");
        if container_default != goose_wire_derive_input::ABSENT {
            if goose_wire_derive_input::string(meta, graph.nodes[selected].record, "kind") != "struct" {
                return goose_wire_derive_graph::fail(graph, "container default requires a concrete struct");
            }
            if goose_wire_derive_input::kind(side, container_default) == goose_wire_model::TEXT {
                if !callable(graph, meta, side, policy, "default", 0, selected) { return false; }
            } else if goose_wire_derive_input::kind(side, container_default) != goose_wire_model::BOOL || !goose_wire_derive_input::truth(side, policy, "default") {
                return goose_wire_derive_graph::fail(graph, "container default must be true or a qualified factory name");
            }
        }
        let derive = goose_wire_derive_input::member(side, policy, "derive");
        if derive != goose_wire_derive_input::ABSENT {
            if goose_wire_derive_input::kind(side, derive) != goose_wire_model::SEQUENCE { return goose_wire_derive_graph::fail(graph, "derive must be an array"); }
            graph.nodes[selected].serialize = false;
            graph.nodes[selected].deserialize = false;
            var direction = derive + 1;
            while direction < side.tokens[derive].next {
                let value = goose_wire_derive_input::text(side, direction);
                if value == "serialize" {
                    if graph.nodes[selected].serialize { return goose_wire_derive_graph::fail(graph, "duplicate serialize derivation"); }
                    graph.nodes[selected].serialize = true;
                } else if value == "deserialize" {
                    if graph.nodes[selected].deserialize { return goose_wire_derive_graph::fail(graph, "duplicate deserialize derivation"); }
                    graph.nodes[selected].deserialize = true;
                } else { return goose_wire_derive_graph::fail(graph, "unknown derive direction"); }
                direction = side.tokens[direction].next;
            }
        }
        at = side.tokens[policy].next;
    }
    return crates(graph, side);
}
fn add_name(graph: goose_wire_derive_graph::Graph&, plan: Plan&, meta: goose_wire_tape::DocumentOwner&,
            side: goose_wire_tape::DocumentOwner&, shape: Shape, value: const u8[:], field: u32,
            site: goose_wire_derive_diagnostics::Site) -> bool {
    for i in (shape.name_start as i64)..plan.accepted.len {
        if !goose_wire_derive_graph::charge(graph, value.len as u64 + 1) { return false; }
        let other = plan.accepted[i];
        if span(plan, other.start, other.size) == value {
            return goose_wire_derive_diagnostics::fail_two(graph, meta, side,
                "ambiguous accepted name or duplicate alias in a struct/variant", other.site, site);
        }
    }
    let start = plan.strings.len as u32;
    plan.strings.append(value);
    plan.accepted.push(Accepted { start, value.len as u32, field, site });
    return true;
}
fn shape(graph: goose_wire_derive_graph::Graph&, plan: Plan&, meta: goose_wire_tape::DocumentOwner&,
         side: goose_wire_tape::DocumentOwner&, type_id: u32, record: u32, policy: u32, variant: i64 = -1) -> bool {
    var item = Shape { record: record, policy: policy, type_id: type_id, variant: variant,
        field_start: plan.fields.len as u32, name_start: plan.accepted.len as u32,
        transparent: goose_wire_derive_input::truth(side, policy, "transparent"),
        deny_unknown: goose_wire_derive_input::truth(side, policy, "deny_unknown_fields") ||
            (variant >= 0 && goose_wire_derive_input::truth(side, graph.nodes[type_id].policy, "deny_unknown_fields")) };
    let parent_policy = graph.nodes[type_id].policy;
    let representation = goose_wire_derive_input::member(side, policy, "shape");
    if representation != goose_wire_derive_input::ABSENT {
        if variant < 0 || goose_wire_derive_input::kind(side, representation) != goose_wire_model::TEXT { return goose_wire_derive_graph::fail(graph, "shape requires an enum variant and a string"); }
        let value = goose_wire_derive_input::text(side, representation);
        if value != "struct" && value != "newtype" && value != "tuple" { return goose_wire_derive_graph::fail(graph, "variant shape must be struct, newtype or tuple"); }
        if goose_wire_derive_input::string(meta, record, "payload") == "unit" { return goose_wire_derive_graph::fail(graph, "unit variant cannot override its payload shape"); }
        item.payload_kind = if value == "newtype" { goose_wire_model::NEWTYPE } else if value == "tuple" { goose_wire_model::TUPLE } else { goose_wire_model::STRUCT };
        if item.payload_kind != goose_wire_model::STRUCT && goose_wire_derive_input::member(side, parent_policy, "tag") != goose_wire_derive_input::ABSENT &&
           goose_wire_derive_input::member(side, parent_policy, "content") == goose_wire_derive_input::ABSENT &&
           !goose_wire_derive_input::truth(side, parent_policy, "untagged") &&
           !goose_wire_derive_input::truth(side, policy, "untagged") { return goose_wire_derive_graph::fail(graph, "internally tagged variants require struct payload shape"); }
    }
    let output_convention = if variant >= 0 && !specified(side, policy, "rename_all", true) {
        directional(side, parent_policy, "rename_all_fields", true)
    } else { directional(side, policy, "rename_all", true) };
    let input_convention = if variant >= 0 && !specified(side, policy, "rename_all", false) {
        directional(side, parent_policy, "rename_all_fields", false)
    } else { directional(side, policy, "rename_all", false) };
    let fields = goose_wire_derive_input::member(meta, record, "fields");
    let policies = goose_wire_derive_input::member(side, policy, "fields");
    if policies != goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(side, policies) != goose_wire_model::MAP { return goose_wire_derive_graph::fail(graph, "fields policy must be an object"); }
    if policies != goose_wire_derive_input::ABSENT {
        var entry = policies + 1;
        while entry < side.tokens[policies].next {
            let name = goose_wire_derive_input::text(side, entry);
            var known = false;
            var field = fields + 1;
            while field < meta.tokens[fields].next {
                if goose_wire_derive_input::string(meta, field, "name") == name { known = true; break; }
                field = meta.tokens[field].next;
            }
            if !known { return goose_wire_derive_graph::fail(graph, "policy names an unknown declared field"); }
            entry = side.tokens[entry + 1].next;
        }
    }
    var at = fields + 1;
    while at < meta.tokens[fields].next {
        if goose_wire_derive_input::truth(meta, at, "padding") { at = meta.tokens[at].next; continue; }
        let name = goose_wire_derive_input::string(meta, at, "name");
        if !goose_wire_derive_input::identifier(name, false) { return goose_wire_derive_graph::fail(graph, "compiler field name is not an accessible identifier"); }
        let field_policy = goose_wire_derive_input::member(side, policies, name);
        if !allowed(graph, side, field_policy, ["rename", "alias", "wire", "default", "skip", "skip_serializing", "skip_deserializing", "skip_serializing_if", "serialize_with", "deserialize_with", "with", "borrow", "flatten", "as", "bound", "capture"]) || !naming(graph, side, field_policy) || !bounds(graph, meta, side, field_policy) { return false; }
        for key in ["skip", "skip_serializing", "skip_deserializing", "borrow", "flatten", "capture"] {
            if !rule_type(graph, side, field_policy, key, goose_wire_model::BOOL) { return false; }
        }
        let target, target_ok = goose_wire_derive_input::integer(meta, at, "type");
        if !target_ok || target >= graph.nodes.len { return goose_wire_derive_graph::fail(graph, "field has no resolved type"); }
        if !callable(graph, meta, side, field_policy, "skip_serializing_if", 1) ||
           !codecs(graph, meta, side, field_policy, target) { return false; }
        if goose_wire_derive_input::truth(side, field_policy, "skip") &&
           (goose_wire_derive_input::member(side, field_policy, "skip_serializing") != goose_wire_derive_input::ABSENT ||
            goose_wire_derive_input::member(side, field_policy, "skip_deserializing") != goose_wire_derive_input::ABSENT ||
            goose_wire_derive_input::member(side, field_policy, "skip_serializing_if") != goose_wire_derive_input::ABSENT) {
            return goose_wire_derive_graph::fail(graph, "skip conflicts with directional skip policies");
        }
        let default_rule = goose_wire_derive_input::member(side, field_policy, "default");
        let declared = goose_wire_derive_input::member(meta, at, "default");
        if default_rule != goose_wire_derive_input::ABSENT {
            if goose_wire_derive_input::kind(side, default_rule) == goose_wire_model::TEXT {
                if !callable(graph, meta, side, field_policy, "default", 0, target) { return false; }
            } else if goose_wire_derive_input::kind(side, default_rule) != goose_wire_model::BOOL || !goose_wire_derive_input::truth(side, field_policy, "default") {
                return goose_wire_derive_graph::fail(graph, "default must be true or a qualified factory name");
            }
        }
        let native_presence = goose_wire_derive_builtin::semantic_kind(meta, graph.nodes[target].record) == goose_wire_model::NEWTYPE;
        let presence = native_presence && hook(side, field_policy, "serialize_with").len == 0 &&
            goose_wire_derive_input::member(side, graph.nodes[target].policy, "into") == goose_wire_derive_input::ABSENT;
        let auto_missing = native_presence && default_rule == goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(meta, declared) != goose_wire_model::MAP;
        let skip_input = goose_wire_derive_input::truth(side, field_policy, "skip") || goose_wire_derive_input::truth(side, field_policy, "skip_deserializing");
        let capturing = goose_wire_derive_input::truth(side, field_policy, "capture");
        let container_default = variant < 0 && goose_wire_derive_input::member(side, policy, "default") != goose_wire_derive_input::ABSENT;
        if skip_input && !capturing && !container_default && !auto_missing && default_rule == goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(meta, declared) == goose_wire_model::NULL { return goose_wire_derive_graph::fail(graph, "skipped input field requires an explicit, declared or container default"); }
        let wire = goose_wire_derive_input::string(side, field_policy, "wire");
        if !rule_type(graph, side, field_policy, "wire", goose_wire_model::TEXT) { return false; }
        if wire.len != 0 && wire != "text" && wire != "bytes" { return goose_wire_derive_graph::fail(graph, "wire must be text or bytes; other representations require a typed adapter"); }
        if wire.len != 0 {
            let target_record = graph.nodes[target].record;
            let target_kind = goose_wire_derive_input::string(meta, target_record, "kind");
            let element, element_ok = goose_wire_derive_input::integer(meta, target_record, "element");
            if (target_kind != "array" && target_kind != "slice") || !element_ok ||
               goose_wire_derive_input::string(meta, graph.nodes[element].record, "storage") != "u8" { return goose_wire_derive_graph::fail(graph, "text/bytes field policy requires a u8 array or slice"); }
        }
        let output_start = plan.strings.len as u32;
        let explicit_output = directional(side, field_policy, "rename", true);
        if specified(side, field_policy, "rename", true) { plan.strings.append(explicit_output); }
        else if !rename(plan.strings, name, output_convention, false) { return goose_wire_derive_graph::fail(graph, "invalid rename convention or non-ASCII automatic rename; use an explicit name"); }
        let output_size = plan.strings.len as u32 - output_start;
        let input_start = plan.strings.len as u32;
        let explicit_input = directional(side, field_policy, "rename", false);
        if specified(side, field_policy, "rename", false) { plan.strings.append(explicit_input); }
        else if !rename(plan.strings, name, input_convention, false) { return goose_wire_derive_graph::fail(graph, "invalid rename convention or non-ASCII automatic rename; use an explicit name"); }
        let input_size = plan.strings.len as u32 - input_start;
        let index = plan.fields.len as u32 - item.field_start;
        let serializing = !goose_wire_derive_input::truth(side, field_policy, "skip") && !goose_wire_derive_input::truth(side, field_policy, "skip_serializing");
        let flattened = goose_wire_derive_input::truth(side, field_policy, "flatten");
        let output_site = goose_wire_derive_diagnostics::Site {
            type_record: graph.nodes[type_id].record, record: at, parent_record: record,
            policy_token: name_token(side, field_policy, policy, parent_policy, variant, true) };
        var input_site = output_site;
        input_site.policy_token = name_token(side, field_policy, policy, parent_policy, variant, false);
        if serializing && !flattened && !capturing {
            for i in (item.field_start as i64)..plan.fields.len {
                let other = plan.fields[i];
                if other.serialize && !other.flatten && !other.capture && span(plan, other.output_start, other.output_size) == span(plan, output_start, output_size) {
                    return goose_wire_derive_diagnostics::fail_two(graph, meta, side, "conflicting serialized field names", field_site(other, true), output_site);
                }
            }
        }
        if !skip_input && !flattened && !capturing {
            if !add_name(graph, plan, meta, side, item, span(plan, input_start, input_size), index, input_site) { return false; }
            let aliases = goose_wire_derive_input::member(side, field_policy, "alias");
            if aliases != goose_wire_derive_input::ABSENT {
                if goose_wire_derive_input::kind(side, aliases) != goose_wire_model::SEQUENCE { return goose_wire_derive_graph::fail(graph, "alias must be an array of literal names"); }
                var alias = aliases + 1;
                while alias < side.tokens[aliases].next {
                    if goose_wire_derive_input::kind(side, alias) != goose_wire_model::TEXT { return goose_wire_derive_graph::fail(graph, "alias must contain strings"); }
                    var alias_site = input_site; alias_site.policy_token = alias;
                    if !add_name(graph, plan, meta, side, item, goose_wire_derive_input::text(side, alias), index, alias_site) { return false; }
                    alias = side.tokens[alias].next;
                }
            }
        }
        plan.fields.push(Field { at, field_policy, target as u32, index, output_start, output_size, input_start, input_size, serializing, !skip_input,
            container_default && !capturing && default_rule == goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(meta, declared) != goose_wire_model::MAP, flattened, presence, auto_missing, capturing,
            output_site, input_site.policy_token });
        at = meta.tokens[at].next;
    }
    item.field_count = plan.fields.len as u32 - item.field_start;
    item.name_count = plan.accepted.len as u32 - item.name_start;
    if variant >= 0 {
        if !codecs(graph, meta, side, policy, type_id) { return false; }
        if goose_wire_derive_input::truth(side, policy, "borrow") &&
           (item.payload_kind != goose_wire_model::NEWTYPE || item.field_count != 1 ||
            (graph.nodes[plan.fields[item.field_start].type_id].ownership & 6) == 0) {
            return goose_wire_derive_graph::fail(graph, "variant borrow requires a newtype payload with borrowed storage");
        }
        let custom_out = hook(side, policy, "serialize_with").len != 0;
        let custom_in = hook(side, policy, "deserialize_with").len != 0;
        if custom_out || custom_in {
            if goose_wire_derive_input::truth(side, parent_policy, "field_identifier") ||
               goose_wire_derive_input::truth(side, parent_policy, "variant_identifier") ||
               goose_wire_derive_input::truth(side, policy, "other") {
                return goose_wire_derive_graph::fail(graph, "identifier and other variants cannot replace their payload codecs");
            }
            if goose_wire_derive_input::truth(side, policy, "skip") ||
               (custom_out && goose_wire_derive_input::truth(side, policy, "skip_serializing")) ||
               (custom_in && goose_wire_derive_input::truth(side, policy, "skip_deserializing")) {
                return goose_wire_derive_graph::fail(graph, "a skipped variant cannot replace its codec in the skipped direction");
            }
            for i in item.field_count {
                let field = plan.fields[item.field_start + i];
                if field.flatten || field.capture || (custom_out && (!field.serialize || hook(side, field.policy, "serialize_with").len != 0 ||
                   goose_wire_derive_input::member(side, field.policy, "skip_serializing_if") != goose_wire_derive_input::ABSENT)) ||
                   (custom_in && (!field.deserialize || hook(side, field.policy, "deserialize_with").len != 0)) {
                    return goose_wire_derive_graph::fail(graph, "variant codec conflicts with field selection or replacement in the same direction");
                }
            }
        }
    }
    if item.payload_kind != goose_wire_model::STRUCT {
        if item.payload_kind == goose_wire_model::NEWTYPE && item.field_count != 1 { return goose_wire_derive_graph::fail(graph, "newtype variant requires exactly one native field"); }
        for i in item.field_count {
            let field = plan.fields[item.field_start + i];
            if field.flatten || !field.serialize || !field.deserialize || field.presence ||
               goose_wire_derive_input::member(side, field.policy, "skip_serializing_if") != goose_wire_derive_input::ABSENT {
                return goose_wire_derive_graph::fail(graph, "newtype/tuple fields require fixed positional membership without flatten, skip, presence or conditional omission");
            }
        }
    }
    if item.transparent {
        var encoded: u32 = 0;
        var decoded: u32 = 0;
        for i in item.field_count { let field = plan.fields[item.field_start + i]; if field.serialize { encoded++; } if field.deserialize { decoded++; } }
        if encoded != 1 || decoded != 1 { return goose_wire_derive_graph::fail(graph, "transparent requires exactly one effective field in each direction"); }
    }
    plan.shapes.push(item);
    return true;
}
fn build(graph: goose_wire_derive_graph::Graph&, plan: Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    if !select(graph, meta, side) { return false; }
    for node, id in graph.nodes {
        if !node.reachable { continue; }
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        if goose_wire_derive_input::member(side, node.policy, "remote") != goose_wire_derive_input::ABSENT { continue; }
        if goose_wire_derive_builtin::is_builtin(meta, node.record) || goose_wire_derive_capture::kind(meta, node.record) != 0 {
            continue;
        }
        if kind == "struct" {
            if goose_wire_derive_input::member(side, node.policy, "variants") != goose_wire_derive_input::ABSENT ||
               goose_wire_derive_input::member(side, node.policy, "rename_all_fields") != goose_wire_derive_input::ABSENT {
                return goose_wire_derive_graph::fail(graph, "variants and rename_all_fields require an enum declaration");
            }
            if !shape(graph, plan, meta, side, id as u32, node.record, node.policy) { return false; }
        } else if kind == "enum" {
            if goose_wire_derive_input::truth(side, node.policy, "transparent") || goose_wire_derive_input::member(side, node.policy, "fields") != goose_wire_derive_input::ABSENT { return goose_wire_derive_graph::fail(graph, "enum policies require variants, not container fields or transparent"); }
            let variants = goose_wire_derive_input::member(meta, node.record, "variants");
            let policies = goose_wire_derive_input::member(side, node.policy, "variants");
            if policies != goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(side, policies) != goose_wire_model::MAP { return goose_wire_derive_graph::fail(graph, "variants policy must be an object"); }
            var variant = variants + 1;
            var index: i64 = 0;
            while variant < meta.tokens[variants].next {
                let name = goose_wire_derive_input::string(meta, variant, "name");
                let policy = goose_wire_derive_input::member(side, policies, name);
                if !allowed(graph, side, policy, ["rename", "alias", "rename_all", "fields", "deny_unknown_fields", "other", "untagged", "skip", "skip_serializing", "skip_deserializing", "bound", "shape", "serialize_with", "deserialize_with", "with", "borrow"]) || !naming(graph, side, policy) || !bounds(graph, meta, side, policy) { return false; }
                for key in ["other", "untagged", "skip", "skip_serializing", "skip_deserializing", "deny_unknown_fields", "borrow"] { if !rule_type(graph, side, policy, key, goose_wire_model::BOOL) { return false; } }
                if !shape(graph, plan, meta, side, id as u32, variant, policy, index) { return false; }
                variant = meta.tokens[variant].next;
                index++;
            }
            if policies != goose_wire_derive_input::ABSENT {
                var entry = policies + 1;
                while entry < side.tokens[policies].next {
                    var found = false;
                    for item in plan.shapes { if item.type_id == id as u32 && goose_wire_derive_input::string(meta, item.record, "name") == goose_wire_derive_input::text(side, entry) { found = true; } }
                    if !found { return goose_wire_derive_graph::fail(graph, "policy names an unknown enum variant"); }
                    entry = side.tokens[entry + 1].next;
                }
            }
        } else if node.policy != goose_wire_derive_input::ABSENT &&
                  (goose_wire_derive_input::member(side, node.policy, "fields") != goose_wire_derive_input::ABSENT ||
                   goose_wire_derive_input::member(side, node.policy, "variants") != goose_wire_derive_input::ABSENT ||
                   goose_wire_derive_input::member(side, node.policy, "rename_all") != goose_wire_derive_input::ABSENT ||
                   goose_wire_derive_input::member(side, node.policy, "rename_all_fields") != goose_wire_derive_input::ABSENT ||
                   goose_wire_derive_input::member(side, node.policy, "transparent") != goose_wire_derive_input::ABSENT ||
                   goose_wire_derive_input::member(side, node.policy, "deny_unknown_fields") != goose_wire_derive_input::ABSENT) {
            return goose_wire_derive_graph::fail(graph, "container policies require a matching nominal declaration");
        }
    }
    return true;
}
fn registrations(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    let adapters = goose_wire_derive_input::member(side, 0, "adapters");
    if adapters == goose_wire_derive_input::ABSENT { return true; }
    if goose_wire_derive_input::kind(side, adapters) != goose_wire_model::MAP { return goose_wire_derive_graph::fail(graph, "adapters must be an object keyed by qualified registration names"); }
    var at = adapters + 1;
    while at < side.tokens[adapters].next {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let name = goose_wire_derive_input::text(side, at);
        let value = at + 1;
        if !goose_wire_derive_input::identifier(name, true) || !allowed(graph, side, value, ["serialize", "deserialize", "wire_type", "fidelity"]) {
            return goose_wire_derive_graph::fail(graph, "adapter registration requires a qualified identity and supported declaration keys");
        }
        if goose_wire_derive_input::kind(side, goose_wire_derive_input::member(side, value, "serialize")) != goose_wire_model::TEXT ||
           goose_wire_derive_input::kind(side, goose_wire_derive_input::member(side, value, "deserialize")) != goose_wire_model::TEXT {
            return goose_wire_derive_graph::fail(graph, "paired adapter registration requires serialize and deserialize callable names");
        }
        if !callable(graph, meta, side, value, "serialize", 3) || !callable(graph, meta, side, value, "deserialize", 2, -2, true) { return false; }
        let wire = goose_wire_derive_input::member(side, value, "wire_type");
        if wire != goose_wire_derive_input::ABSENT {
            if goose_wire_derive_input::kind(side, wire) != goose_wire_model::TEXT { return goose_wire_derive_graph::fail(graph, "adapter wire_type must be a compiler-resolved concrete spelling"); }
            var found = false;
            for node in graph.nodes { if node.reachable && goose_wire_derive_input::string(meta, node.record, "spelling") == goose_wire_derive_input::text(side, wire) { found = true; break; } }
            if !found { return goose_wire_derive_graph::fail(graph, "export adapter wire_type as a compiler --type root before generation"); }
            let fidelity = goose_wire_derive_input::string(side, value, "fidelity");
            if fidelity != "exact" && fidelity != "approximate" && fidelity != "opaque" { return goose_wire_derive_graph::fail(graph, "adapter wire_type requires explicit fidelity exact, approximate or opaque"); }
        } else if goose_wire_derive_input::member(side, value, "fidelity") != goose_wire_derive_input::ABSENT {
            return goose_wire_derive_graph::fail(graph, "adapter fidelity requires a declared wire_type");
        }
        at = side.tokens[value].next;
    }
    return true;
}
fn select_roots(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    let roots = goose_wire_derive_input::member(side, 0, "roots");
    if roots == goose_wire_derive_input::ABSENT { return true; }
    if goose_wire_derive_input::kind(side, roots) != goose_wire_model::SEQUENCE || side.tokens[roots].c == 0 { return goose_wire_derive_graph::fail(graph, "roots must be a nonempty array of exported concrete spellings"); }
    graph.roots.resize(0, 0);
    var at = roots + 1;
    while at < side.tokens[roots].next {
        if goose_wire_derive_input::kind(side, at) != goose_wire_model::TEXT { return goose_wire_derive_graph::fail(graph, "root identities must be literal concrete type spellings"); }
        var selected: u32 = goose_wire_derive_input::ABSENT;
        for node, id in graph.nodes { if node.reachable && goose_wire_derive_input::string(meta, node.record, "spelling") == goose_wire_derive_input::text(side, at) { selected = id as u32; break; } }
        if selected == goose_wire_derive_input::ABSENT { return goose_wire_derive_graph::fail(graph, "requested root is absent from the compiler root graph"); }
        for previous in graph.roots { if previous == selected { return goose_wire_derive_graph::fail(graph, "duplicate requested root"); } }
        graph.roots.push(selected);
        at = side.tokens[at].next;
    }
    sort(graph.roots);
    return true;
}
fn option_result(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, target: i64) -> bool {
    let record = graph.nodes[id].record;
    if goose_wire_derive_input::string(meta, record, "kind") != "enum" || goose_wire_derive_input::string(meta, record, "origin") != "goose_wire_model::Option" { return false; }
    let args = goose_wire_derive_input::member(meta, record, "arguments");
    if goose_wire_derive_input::kind(meta, args) != goose_wire_model::SEQUENCE || meta.tokens[args].c != 1 { return false; }
    let value, ok = goose_wire_derive_input::number(meta, args + 1);
    return ok && value < graph.nodes.len && (target == -2 || value == target);
}
