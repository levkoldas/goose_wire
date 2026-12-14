namespace goose_wire_derive_lookup;
import std;
import .input;
import .graph;
import .policy;
import goose_wire.model;
import goose_wire.tape;

let SEED1: u64 = 14695981039346656037;
let SEED2: u64 = 7809847782465536322;
struct Table {
    algorithm: u8 = 0,
    displacement_start: u32 = 0,
    displacement_count: u32 = 0,
    slot_start: u32 = 0,
    slot_count: u32 = 0,
    work: u64 = 0,
    fallback: bool = false
}
struct Branch { lo: u32, hi: u32, state: u8 = 0 }
root struct Tables {
    linear_max: u32 = 8,
    tree_max: u32 = 64,
    items: Table[>..] = [],
    displacements: u32[>..<] = [],
    slots: u32[>..<] = []
}
fn configure(graph: goose_wire_derive_graph::Graph&, side: goose_wire_tape::DocumentOwner&, tables: Tables&) -> bool {
    let settings = goose_wire_derive_input::member(side, 0, "lookup");
    if settings == goose_wire_derive_input::ABSENT { return true; }
    if !goose_wire_derive_policy::allowed(graph, side, settings, ["linear_max", "tree_max"]) { return false; }
    for key in ["linear_max", "tree_max"] {
        let at = goose_wire_derive_input::member(side, settings, key);
        if at == goose_wire_derive_input::ABSENT { continue; }
        let limit, ok = goose_wire_derive_input::number(side, at);
        if !ok || limit < 0 || limit > 0xFFFFFFFF {
            return goose_wire_derive_graph::fail(graph, "lookup thresholds must be unsigned 32-bit integers");
        }
        if key == "linear_max" { tables.linear_max = limit as u32; }
        else { tables.tree_max = limit as u32; }
    }
    if tables.linear_max > tables.tree_max {
        return goose_wire_derive_graph::fail(graph, "lookup linear_max must not exceed tree_max");
    }
    return true;
}
fn hash(bytes: const u8[:], seed: u64) -> u64 {
    var result = seed;
    for c in bytes { result = (result ^ c) * 1099511628211; }
    return result;
}
// Bounded deterministic displacement construction, with an exact sorted fallback.
// https://www.gnu.org/software/gperf/manual/html_node/Description.html
// https://cmph.sourceforge.net/chd.html
fn build(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, tables: Tables&) -> bool {
    for shape in plan.shapes {
        var item = Table {};
        if shape.payload_kind != goose_wire_model::STRUCT || shape.transparent { tables.items.push(item); continue; }
        if shape.name_count > tables.linear_max { item.algorithm = 1; }
        if shape.name_count <= tables.tree_max { tables.items.push(item); continue; }
        if shape.name_count > 0x40000000 { return goose_wire_derive_graph::fail(graph, "lookup capacity exceeds u32"); }
        var capacity: u32 = 1;
        while capacity < shape.name_count * 2 { capacity *= 2; }
        var heads: u32[>..] = [];
        var links: u32[>..] = [];
        var counts: u32[>..] = [];
        var order: u32[>..] = [];
        counts.resize(shape.name_count as i64, 0);
        heads.resize(shape.name_count as i64, 0xFFFFFFFF);
        links.resize(shape.name_count as i64, 0xFFFFFFFF);
        // Prepend in reverse so each bucket retains declaration order.
        for ordinal in shape.name_count {
            let i = shape.name_count - 1 - ordinal;
            let name = plan.accepted[shape.name_start + i];
            if !goose_wire_derive_graph::charge(graph, name.size as u64 + 1) { return false; }
            let bucket = (hash(goose_wire_derive_policy::span(plan, name.start, name.size), SEED1) % shape.name_count) as u32;
            links[i] = heads[bucket];
            heads[bucket] = i;
            counts[bucket]++;
            order.push(ordinal);
        }
        sort(order) { a, b => counts[a] > counts[b] || (counts[a] == counts[b] && a < b) };
        var slots: u32[>..<] = [];
        let initial = capacity;
        var displacement: u32[>..<] = [];
        displacement.resize(shape.name_count as i64, 0);
        var candidates: u32[>..<] = [];
        var success = false;
        // One doubling at most, with a single shared hash-work budget.
        loop {
            slots.resize(0, 0);
            slots.resize(capacity as i64, 0xFFFFFFFF);
            success = true;
            var exhausted = false;
            for bucket in order {
                if counts[bucket] == 0 { continue; }
                var found = false;
                for attempt: u32 in 1024 {
                    candidates.resize(0, 0);
                    var i = heads[bucket];
                    while i != 0xFFFFFFFF {
                        let name = plan.accepted[shape.name_start + i];
                        let work = name.size as u64 + 1;
                        if work > 262144 - item.work { exhausted = true; break; }
                        item.work += work;
                        if !goose_wire_derive_graph::charge(graph, work) { return false; }
                        let slot = (hash(goose_wire_derive_policy::span(plan, name.start, name.size), SEED2 ^ attempt) & (capacity - 1)) as u32;
                        if slots[slot] != 0xFFFFFFFF { break; }
                        slots[slot] = i;
                        candidates.push(slot);
                        i = links[i];
                    }
                    if i == 0xFFFFFFFF {
                        displacement[bucket] = attempt;
                        found = true;
                        break;
                    }
                    for slot in candidates { slots[slot] = 0xFFFFFFFF; }
                    if exhausted { break; }
                }
                if !found { success = false; break; }
            }
            if success || exhausted || capacity != initial || capacity > 0x7FFFFFFF { break; }
            capacity *= 2;
        }
        if success {
            item.algorithm = 2;
            item.displacement_start = tables.displacements.len as u32;
            item.displacement_count = shape.name_count;
            item.slot_start = tables.slots.len as u32;
            item.slot_count = capacity;
            tables.displacements.append(displacement);
            tables.slots.append(slots);
        } else { item.fallback = true; }
        tables.items.push(item);
    }
    return true;
}
fn helpers(out: u8[>..]&) {
    out.append("fn field_hash(key: const u8[:], seed: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> u64 {\n    if !goose_wire_workspace::work(ws, key.len as u64 + 1, 0) { return 0; }\n    var result = seed;\n    for c in key { result = (result ^ c) * 1099511628211; }\n    return result;\n}\n\n");
    out.append("fn field_compare(left: const u8[:], right: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> i32 {\n    if !goose_wire_workspace::work(ws, min(left.len, right.len) as u64 + 1, 0) { return 0; }\n    if left.len < right.len { return -1; } if left.len > right.len { return 1; }\n    var i = left.len;\n    while i != 0 { i--; if left[i] < right[i] { return -1; } if left[i] > right[i] { return 1; } }\n    return 0;\n}\n\n");
}
// Sort and search in the same length-first, reverse-byte order. This
// discriminates shared prefixes early without ever accepting a suffix alone.
fn before(left: const u8[:], right: const u8[:]) -> bool {
    if left.len != right.len { return left.len < right.len; }
    var i = left.len;
    while i != 0 {
        i--;
        if left[i] != right[i] { return left[i] < right[i]; }
    }
    return false;
}
fn emit(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, tables: Tables&, index: u32) {
    let shape = plan.shapes[index];
    let table = tables.items[index];
    if table.algorithm == 2 {
        format(out, "const field_displacements_", index, ": u32[", table.displacement_count, "] = [");
        for i in table.displacement_count { if i != 0 { out.append(", "); } format(out, tables.displacements[table.displacement_start + i]); }
        format(out, "];\nconst field_slots_", index, ": u32[", table.slot_count, "] = [");
        for i in table.slot_count { if i != 0 { out.append(", "); } format(out, tables.slots[table.slot_start + i]); }
        out.append("];\n");
    }
    format(out, "fn field_", index, "(key: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u32 {\n");
    if table.algorithm == 0 {
        for i in shape.name_count {
            let name = plan.accepted[shape.name_start + i];
            format(out, "    if key.len == ", name.size);
            if name.size != 0 {
                format(out, " && key[", name.size - 1, "] == ", plan.strings[name.start + name.size - 1] as u32);
            }
            format(out, " {\n        if !goose_wire_workspace::work(ws, ", name.size + 1, ", 0) { return 0xFFFFFFFF; }\n        if key == ");
            goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, name.start, name.size));
            format(out, " { return ", name.field, "; }\n    }\n");
        }
        out.append("    return 0xFFFFFFFF;\n");
    } else if table.algorithm == 2 {
        format(out, "    let first = field_hash(key, ", SEED1, ", ws);\n    if ws.error.category != goose_wire_error::Category.None { return 0xFFFFFFFF; }\n    let displacement = field_displacements_", index, "[first % ", shape.name_count, "];\n    let second = field_hash(key, ", SEED2, " as u64 ^ displacement, ws);\n    if ws.error.category != goose_wire_error::Category.None { return 0xFFFFFFFF; }\n    let candidate = field_slots_", index, "[second & ", table.slot_count - 1, "];\n    match candidate {\n");
        for i in shape.name_count {
            let name = plan.accepted[shape.name_start + i];
            format(out, "        ", i, " => {\n            if !goose_wire_workspace::work(ws, ", name.size + 1, ", 0) { return 0xFFFFFFFF; }\n            if key == ");
            goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, name.start, name.size));
            format(out, " { return ", name.field, "; }\n            return 0xFFFFFFFF;\n        },\n");
        }
        out.append("        _ => { return 0xFFFFFFFF; },\n    }\n");
    } else {
        var sorted: u32[>..] = [];
        for i in shape.name_count { sorted.push(shape.name_start + i); }
        sort(sorted) { a, b => before(goose_wire_derive_policy::span(plan, plan.accepted[a].start, plan.accepted[a].size), goose_wire_derive_policy::span(plan, plan.accepted[b].start, plan.accepted[b].size)) };
        var stack: Branch[>..<] = [];
        stack.push(Branch { 0, shape.name_count });
        while stack.len != 0 {
            let frame = stack[stack.len - 1];
            if frame.lo == frame.hi { out.append("    return 0xFFFFFFFF;\n"); stack.resize(stack.len - 1, Branch { 0, 0 }); continue; }
            let mid = frame.lo + (frame.hi - frame.lo) / 2;
            let name = plan.accepted[sorted[mid]];
            if frame.state == 0 {
                format(out, "    let compare_", mid, " = field_compare(key, ");
                goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, name.start, name.size));
                format(out, ", ws);\n    if ws.error.category != goose_wire_error::Category.None { return 0xFFFFFFFF; }\n    if compare_", mid, " == 0 { return ", name.field, "; }\n    if compare_", mid, " < 0 {\n");
                stack[stack.len - 1].state = 1;
                stack.push(Branch { frame.lo, mid });
            } else if frame.state == 1 {
                out.append("    } else {\n");
                stack[stack.len - 1].state = 2;
                stack.push(Branch { mid + 1, frame.hi });
            } else { out.append("    }\n"); stack.resize(stack.len - 1, Branch { 0, 0 }); }
        }
    }
    out.append("}\n\n");
}
