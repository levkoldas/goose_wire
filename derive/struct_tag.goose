namespace goose_wire_derive_struct_tag;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .flatten;
import .conversion;
import .flatten_enum;
import .enums;
import .diagnostics;
import goose_wire.model;
import goose_wire.tape;

// Serde emits the discriminator first and includes it in serialize_struct's
// length, including positional binary profiles. Its derived Deserialize ignores
// this attribute; Goose deliberately requires and validates the discriminator.
// https://github.com/serde-rs/serde/blob/v1.0.228/serde_derive/src/ser.rs#L319-L383
// https://github.com/serde-rs/serde/blob/v1.0.228/serde_derive/src/de/struct_.rs
fn selected(meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, node: goose_wire_derive_graph::Node) -> bool {
    return goose_wire_derive_input::string(meta, node.record, "kind") == "struct" &&
        goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT;
}
fn validate(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
            meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    var tagged = false;
    for node, id in graph.nodes {
        if !node.reachable { continue; }
        if !selected(meta, side, node) {
            if goose_wire_derive_flatten_enum::selected(graph, meta, id as u32) &&
               goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT &&
               goose_wire_derive_input::member(side, node.policy, "content") == goose_wire_derive_input::ABSENT { tagged = true; }
            continue;
        }
        tagged = true;
        let at = goose_wire_derive_input::member(side, node.policy, "tag");
        if goose_wire_derive_input::kind(side, at) != goose_wire_model::TEXT { return goose_wire_derive_graph::fail(graph, "named struct tag must be a string"); }
        if goose_wire_derive_input::member(side, node.policy, "content") != goose_wire_derive_input::ABSENT ||
           goose_wire_derive_input::member(side, node.policy, "untagged") != goose_wire_derive_input::ABSENT {
            return goose_wire_derive_graph::fail(graph, "named struct tag cannot be combined with content or untagged");
        }
        let root = goose_wire_derive_emit::shape_for(plan, id as u32);
        if root == goose_wire_derive_input::ABSENT || plan.shapes[root].transparent || plan.shapes[root].payload_kind != goose_wire_model::STRUCT ||
           goose_wire_derive_conversion::replaces(side, node.policy, true) || goose_wire_derive_conversion::replaces(side, node.policy, false) {
            return goose_wire_derive_graph::fail(graph, "named struct tag requires its ordinary named-field representation");
        }
        let tag = goose_wire_derive_input::text(side, at);
        if tag.len > 256 { return goose_wire_derive_graph::fail(graph, "named struct tag exceeds descriptor name capacity"); }
        for encode in [true, false] {
            var value: u8[>..] = [];
            if !goose_wire_derive_emit::wire_name(value, graph, plan, meta, side, id as u32, -1, encode) || value.len > 256 {
                return goose_wire_derive_graph::fail(graph, "named struct tag value exceeds descriptor name capacity");
            }
        }
    }
    return !tagged || validate_flatten_tags(graph, plan, meta, side);
}
struct WireName {
    start: u32 = 0,
    size: u32 = 0,
    tag_token: u32 = 0xFFFFFFFF,
    site: goose_wire_derive_diagnostics::Site = goose_wire_derive_diagnostics::Site {}
}
fn discriminator(node: goose_wire_derive_graph::Node, side: goose_wire_tape::DocumentOwner&) -> WireName {
    let at = goose_wire_derive_input::member(side, node.policy, "tag");
    return WireName { tag_token: at, site: goose_wire_derive_diagnostics::Site { node.record, node.record, node.record, at } };
}
fn collision_name(plan: goose_wire_derive_policy::Plan&, side: goose_wire_tape::DocumentOwner&, value: WireName) -> const u8[:] {
    return if value.tag_token != goose_wire_derive_input::ABSENT { goose_wire_derive_input::text(side, value.tag_token) }
        else { goose_wire_derive_policy::span(plan, value.start, value.size) };
}
// Sort existing name spans, not copied strings. Each named scope is checked
// independently; aliases and virtual tags participate only in their direction.
// Goose std::sort is allocation-free pdqsort with a depth-limited heapsort
// fallback (compiler/stdlib/std.goose): O(N log N) comparisons, each O(L)
// name bytes. This avoids quadratic pairwise field/tag collision scans.
// https://github.com/orlp/pdqsort/blob/master/readme.md
fn validate_flatten_tags(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                         meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    for root, root_index in plan.shapes {
        let owner = graph.nodes[root.type_id];
        if !selected(meta, side, owner) && !goose_wire_derive_flatten::has_fields(plan, root_index as u32) { continue; }
        for encode in [true, false] {
            if root.variant >= 0 && !goose_wire_derive_enums::enabled(side, root.policy, encode) { continue; }
            var pending: u32[>..] = [root_index as u32];
            var names: WireName[>..] = [];
            var tags: u32 = 0;
            var next: i64 = 0;
            while next < pending.len {
                if !goose_wire_derive_graph::charge(graph) { return false; }
                let shape = plan.shapes[pending[next]]; next++;
                let node = graph.nodes[shape.type_id];
                if selected(meta, side, node) || (shape.variant >= 0 &&
                   !goose_wire_derive_enums::speculative(side, node, shape) &&
                   goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT &&
                   goose_wire_derive_input::member(side, node.policy, "content") == goose_wire_derive_input::ABSENT) {
                    names.push(discriminator(node, side));
                    tags++;
                }
                for i in shape.field_count {
                    let field = plan.fields[shape.field_start + i];
                    if !(if encode { field.serialize } else { field.deserialize }) || field.capture { continue; }
                    if field.flatten {
                        if goose_wire_derive_flatten::map(meta, graph.nodes[field.type_id].record) { continue; }
                        // A flattened internal enum always shares its tag with
                        // this scope. Payload names depend on the chosen arm.
                        if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) {
                            names.push(discriminator(graph.nodes[field.type_id], side));
                            tags++;
                            continue;
                        }
                        let child = goose_wire_derive_emit::shape_for(plan, field.type_id);
                        if child != goose_wire_derive_input::ABSENT { pending.push(child); }
                    } else if encode {
                        names.push(WireName { start: field.output_start, size: field.output_size, site: goose_wire_derive_policy::field_site(field, true) });
                    }
                }
                if !encode {
                    for n in shape.name_count {
                        let accepted = plan.accepted[shape.name_start + n];
                        names.push(WireName { start: accepted.start, size: accepted.size, site: accepted.site });
                    }
                }
            }
            if tags == 0 { continue; }
            var levels: u64 = 1;
            var width = names.len as u64;
            while width > 1 { levels++; width = (width + 1) / 2; }
            var name_bytes: u64 = 1;
            for value in names { name_bytes = max(name_bytes, collision_name(plan, side, value).len as u64 + 1); }
            if !goose_wire_derive_graph::charge(graph, names.len as u64 * levels * name_bytes) { return false; }
            sort(names) { a, b => goose_wire_derive_input::compare(collision_name(plan, side, a), collision_name(plan, side, b)) < 0 };
            for i in 1..names.len {
                let previous = names[i - 1]; let current = names[i];
                if (previous.tag_token != goose_wire_derive_input::ABSENT || current.tag_token != goose_wire_derive_input::ABSENT) &&
                   collision_name(plan, side, previous) == collision_name(plan, side, current) {
                    let tag = if previous.tag_token != goose_wire_derive_input::ABSENT { previous } else { current };
                    if goose_wire_derive_input::string(meta, tag.site.type_record, "kind") == "enum" {
                        return goose_wire_derive_diagnostics::fail_two(graph, meta, side,
                            if encode { "flattened enum tag collides with a serialized field name or discriminator" }
                            else { "flattened enum tag collides with an accepted field name, alias or discriminator" }, previous.site, current.site);
                    }
                    return goose_wire_derive_diagnostics::fail_two(graph, meta, side,
                        if encode { "named struct tag collides with a serialized field name or discriminator" }
                        else { "named struct tag collides with an accepted field name, alias or discriminator" }, previous.site, current.site);
                }
            }
        }
    }
    return true;
}
fn writer(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
          meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    goose_wire_derive_emit::write_shape(out, graph, plan, meta, side, goose_wire_derive_emit::shape_for(plan, id), goose_wire_derive_input::string(side, graph.nodes[id].policy, "tag"));
    return true;
}
fn check_tag(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
             meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) {
    out.append("    if tag_index == 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, \"missing struct tag\"); Failure(); }\n    let tag_matches = enum_tag_equal(cursor.value.owner, checked_name(cursor.value.owner, tag_index, ws, Failure), ");
    var value: u8[>..] = [];
    goose_wire_derive_emit::wire_name(value, graph, plan, meta, side, id, -1, false);
    goose_wire_derive_input::literal(out, value);
    out.append(", ws, Failure);\n    if !tag_matches { goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"incorrect struct tag\"); Failure(); }\n");
}
fn flat_write(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
              meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, tracked: bool) {
    let tag = goose_wire_derive_input::string(side, graph.nodes[id].policy, "tag");
    if tracked {
        out.append("    if !flat_name(names, "); goose_wire_derive_input::literal(out, tag); out.append(", ws) { return false; }\n");
    }
    out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, tag);
    out.append(") || !goose_wire_encode::text(doc, ws, ");
    var value: u8[>..] = [];
    goose_wire_derive_emit::wire_name(value, graph, plan, meta, side, id, -1, true);
    goose_wire_derive_input::literal(out, value); out.append(") { return false; }\n");
}
fn flat_read(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
             meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) {
    out.append("    {\n    var tag_index: u32 = 0xFFFFFFFF;\n    var tag_row: i64 = -1;\n    for row, ordinal in bag.rows {\n        if cursor.value.owner.tokens[row.key].kind != goose_wire_model::TEXT { continue; }\n        let key = name_at(cursor.value.owner, checked_name(cursor.value.owner, row.key, ws, Failure));\n        if !goose_wire_workspace::key_work(ws, key.len as u64 + 1, 0) { Failure(); }\n        if key == ");
    goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, graph.nodes[id].policy, "tag"));
    out.append(" {\n            if tag_index != 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, key); Failure(); }\n            tag_index = row.value; tag_row = ordinal;\n        }\n    }\n");
    check_tag(out, graph, plan, meta, side, id);
    out.append("    if !flat_claimed(bag, ws, tag_row as u32, Failure) { flat_claim(bag, ws, tag_row as u32, \"struct tag\", Failure); }\n    }\n");
}
fn flat_known(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, side: goose_wire_tape::DocumentOwner&, id: u32) {
    out.append("    if !goose_wire_workspace::key_work(ws, key.len as u64 + 1, 0) { Failure(); }\n    if key == ");
    goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, graph.nodes[id].policy, "tag"));
    out.append(" { return 0xFFFFFFFE; }\n");
}
fn finish(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
          meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32, matcher: const u8[:]) {
    let item = plan.shapes[index];
    for i in item.field_count {
        let field = plan.fields[item.field_start + i];
        if !field.deserialize || field.capture || goose_wire_derive_emit::has_default(meta, side, field) { continue; }
        format(out, "    let present_", field.index, ", checked_", field.index, " = goose_wire_presence::contains(seen, ws, ", field.index, ");\n    if !checked_", field.index, " { Failure(); }\n    if !present_", field.index, " {\n");
        goose_wire_derive_emit::read_path(out, "Field", field.index as u64, goose_wire_derive_input::string(meta, field.record, "name"));
        out.append("    goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, ");
        goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.input_start, field.input_size));
        out.append("); Failure();\n    }\n");
    }
    goose_wire_derive_emit::container_default(out, graph, meta, side, item);
    out.append("    return "); goose_wire_derive_emit::construct(out, graph, plan, meta, side, index, false, matcher); out.append(";\n");
}
fn reader(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
          meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    let index = goose_wire_derive_emit::shape_for(plan, id);
    let item = plan.shapes[index];
    let tag = goose_wire_derive_input::string(side, graph.nodes[id].policy, "tag");
    var matcher: u8[>..] = []; format(matcher, "struct_tag_match_", id);
    out.append("    fn "); out.append(matcher); out.append("(key: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u32 {\n    if !goose_wire_workspace::key_work(ws, min(key.len, "); format(out, tag.len); out.append(") as u64 + 1, 0) { return 0xFFFFFFFF; }\n    if key == ");
    goose_wire_derive_input::literal(out, tag); format(out, " { return 0xFFFFFFFE; }\n    return field_", index, "(key, ws);\n    }\n");
    out.append("    let token, valid = goose_wire_decode::peek(cursor, ws);\n    if !valid { Failure(); }\n    var tag_index: u32 = 0xFFFFFFFF;\n");
    if !goose_wire_derive_flatten::has_fields(plan, index) {
        format(out, "    if !goose_wire_workspace::reserve(ws, ", item.field_count * 4, ", 0) { Failure(); }\n    var slots: u32[>..] = [];\n    slots.resize(", item.field_count, ", 0xFFFFFFFF);\n    defer ws.accounting.scratch_bytes -= ", item.field_count * 4, ";\n");
        format(out, "    var seen, admitted = goose_wire_presence::open(ws, ", item.field_count, ");\n    if !admitted { Failure(); }\n    defer goose_wire_presence::release(seen, ws);\n");
        var positional_count: u32 = 0;
        for i in item.field_count {
            let field = plan.fields[item.field_start + i];
            if field.deserialize && !field.capture { positional_count++; }
        }
        out.append("    if cursor.value.owner.format == goose_wire_model::Format.MessagePack && cursor.value.owner.profile == 2 && (token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::TUPLE) {\n");
        format(out, "    let positions: u32[", positional_count, "] = ");
        goose_wire_derive_emit::positions(out, plan, item);
        out.append(";\n    if token.c == 0 { goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, \"missing struct tag\"); Failure(); }\n    if token.c > positions.len as u64 + 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"tagged struct has too many positional elements\"); Failure(); }\n    tag_index = cursor.value.index + 1;\n    var position = cursor.value.owner.tokens[tag_index].next;\n    var ordinal: u64 = 1;\n    while ordinal < token.c {\n        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }\n        if position >= token.next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"tagged positional child count mismatch\"); Failure(); }\n        let field = positions[(ordinal - 1) as i64];\n        if !goose_wire_presence::claim(seen, ws, field, \"duplicate positional field ID\") { Failure(); }\n        slots[field] = position;\n        position = cursor.value.owner.tokens[position].next;\n        ordinal++;\n    }\n    if position != token.next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"tagged positional child count mismatch\"); Failure(); }\n    } else {\n");
    }
    out.append("    if token.kind != goose_wire_model::MAP && token.kind != goose_wire_model::STRUCT { goose_wire_decode::mismatch(ws, goose_wire_model::MAP, token.kind); Failure(); }\n    var position = cursor.value.index + 1;\n    while position < token.next {\n        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }\n        let key = name_at(cursor.value.owner, checked_name(cursor.value.owner, position, ws, Failure));\n        let value = cursor.value.owner.tokens[position].next;\n        let field = "); out.append(matcher); out.append("(key, ws);\n        if ws.error.category != goose_wire_error::Category.None { Failure(); }\n        if field == 0xFFFFFFFE {\n            if tag_index != 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, key); Failure(); }\n            tag_index = value;\n        }");
    if !goose_wire_derive_flatten::has_fields(plan, index) {
        out.append(" else if field != 0xFFFFFFFF {\n            if !goose_wire_presence::claim(seen, ws, field, key) { Failure(); }\n            slots[field] = value;\n        } else {\n");
        if item.deny_unknown { out.append("            goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownField, 0, key); Failure();\n"); }
        out.append("            if !goose_wire_model::capabilities(cursor.value.owner.format).self_describing && cursor.value.owner.domain != goose_wire_model::Domain.Model { goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, \"source cannot skip an unknown field\"); Failure(); }\n        }");
    }
    out.append("\n        position = cursor.value.owner.tokens[value].next;\n    }\n");
    if !goose_wire_derive_flatten::has_fields(plan, index) { out.append("    }\n"); }
    check_tag(out, graph, plan, meta, side, id);
    if goose_wire_derive_flatten::has_fields(plan, index) { goose_wire_derive_emit::read_shape(out, graph, plan, meta, side, index, matcher); }
    else {
        out.append("    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n");
        finish(out, graph, plan, meta, side, index, matcher);
    }
    return true;
}
