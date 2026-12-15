namespace goose_wire_orc;
import std;
import columnar;
import workspace;
import model;
import unicode;
import protobuf_wire;
import orc_common;
import orc_stats;
namespace c = goose_wire_columnar;
namespace w = goose_wire_workspace;
namespace p = goose_wire_protobuf;

// ORC has a synthetic root struct and two direct map children; Arrow maps
// have a non-null entries struct in between. The mapping is not column + 1.
struct Node {
    column: i64 = -1, kind: u8 = 12, parent: i64 = -1, ordinal: i64 = 0,
    first: i64 = -1, last: i64 = -1, next: i64 = -1, children: i64 = 0,
    start: i64 = 0, count: i64 = 0, attributes: i64 = -1, crs: i64 = -1, algorithm: i64 = 0
}
root struct Plan {
    nodes: Node[>..<] = [], aggregate: Aggregate[>..<] = [],
    file_attributes: i64 = -1, attribute_next: i64[>..<] = [], selections: i64[>..<] = []
}
fn wire_kind(col: const c::Column&) -> u8 {
    match col.kind {
        Bool => BOOLEAN, I8 => BYTE, I16 => SHORT, I32 => INT, I64 => LONG, F32 => FLOAT, F64 => DOUBLE,
        Utf8 => STRING, LargeUtf8 => STRING, Binary => BINARY, LargeBinary => BINARY, FixedBinary => BINARY,
        Timestamp => if col.timezone.length == 0 { TIMESTAMP } else { INSTANT },
        Date32 => DATE, Decimal32 => DECIMAL, Decimal64 => DECIMAL, Decimal128 => DECIMAL,
        Struct => STRUCT, List => LIST, LargeList => LIST, FixedList => LIST, Map => MAP,
        SparseUnion => UNION, DenseUnion => UNION, _ => 255,
    }
}
fn large_kind(k: c::Kind) -> bool { k == c::Kind.LargeBinary || k == c::Kind.LargeUtf8 || k == c::Kind.LargeList }
fn make_plan(plan: Plan&, batch: c::Batch&, source: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    let count = batch.columns.len as u64;
    if !w::reserve_array(ws, count + 1, storage_size(Node {}) + storage_size(Aggregate {}) + 8, 0) ||
       !w::reserve_array(ws, batch.metadata.len as u64,8,0) { return false; }
    var ids: i64[>..<] = [];
    plan.nodes.push(Node {}); plan.aggregate.push(Aggregate {});
    for col, index in batch.columns {
        if !w::work(ws,1,index as u64) { return false; }
        let parent = if col.parent < 0 { 0 } else { ids[col.parent] };
        if col.parent >= 0 && batch.columns[col.parent].kind == c::Kind.Map {
            ids.push(parent); continue;
        }
        let kind = wire_kind(col);
        if kind == 255 { return unsupported(ws,"unsupported Arrow physical column for ORC"); }
        if kind == DECIMAL && (col.scale < 0 || col.scale > col.precision) { return bad(ws,index,"invalid ORC decimal scale"); }
        let id = plan.nodes.len;
        let ordinal = plan.nodes[parent].children;
        let last = plan.nodes[parent].last;
        if last < 0 { plan.nodes[parent].first = id; } else { plan.nodes[last].next = id; }
        plan.nodes[parent].last = id; plan.nodes[parent].children++;
        ids.push(id); plan.nodes.push(Node { column: index, parent: parent, kind: kind, ordinal: ordinal }); plan.aggregate.push(Aggregate {});
    }
    plan.attribute_next.resize(batch.metadata.len,-1);
    for rev in batch.metadata.len {
        let index = batch.metadata.len-1-rev;
        let item = batch.metadata[index];
        let id = if item.column < 0 { 0 } else { ids[item.column] };
        let key = c::view(batch,source,item.key);
        let value = c::view(batch,source,item.value);
        if !goose_wire_unicode::validate_text(key,ws) { return false; }
        if id > 0 && key == "orc.type.kind" {
            if value.len != 1 { return bad(ws,index,"invalid ORC logical type"); }
            let k = value[0];
            if !((plan.nodes[id].kind == STRING && (k == CHAR || k == VARCHAR) && batch.columns[item.column].width > 0 && batch.columns[item.column].width <= 0xFFFFFFFF) ||
                 (plan.nodes[id].kind == BINARY && (k == GEOMETRY || k == GEOGRAPHY))) { return bad(ws,index,"ORC logical type disagrees with column"); }
            plan.nodes[id].kind = k;
        } else if id > 0 && key == "orc.type.crs" {
            if !goose_wire_unicode::validate_text(value,ws) { return false; }
            plan.nodes[id].crs = index;
        } else if id > 0 && key == "orc.type.algorithm" {
            if value.len != 1 || value[0] > 4 { return bad(ws,index,"invalid ORC edge interpolation algorithm"); }
            plan.nodes[id].algorithm = value[0];
        } else if id == 0 && !key_prefix(key,ROOT_ATTRIBUTE) {
            plan.attribute_next[index] = plan.file_attributes; plan.file_attributes = index;
        } else {
            if !goose_wire_unicode::validate_text(value,ws) { return false; }
            plan.attribute_next[index] = plan.nodes[id].attributes; plan.nodes[id].attributes = index;
        }
    }
    return true;
}
fn write_attributes(dst: u8[>..<]&, plan: Plan&, id: i64, batch: c::Batch&, source: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    var index = if id < 0 { plan.file_attributes } else { plan.nodes[id].attributes };
    while index >= 0 {
        let item = batch.metadata[index];
        let key = c::view(batch,source,item.key);
        let skip = if id == 0 { ROOT_ATTRIBUTE.len } else if key_prefix(key,RAW_ATTRIBUTE) { RAW_ATTRIBUTE.len } else { 0 };
        var pair_bytes: u8[>..<] = [];
        if !message(pair_bytes,1,key[skip..],ws) || !message(pair_bytes,2,c::view(batch,source,item.value),ws) ||
           !message(dst,if id < 0 { 5 } else { 7 },pair_bytes,ws) { return false; }
        index = plan.attribute_next[index];
    }
    return true;
}
fn write_schema(footer: u8[>..<]&, plan: Plan&, batch: c::Batch&, source: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    for node, id in plan.nodes {
        var data: u8[>..<] = [];
        if !number(data,1,node.kind,ws) { return false; }
        if node.children != 0 {
            var packed: u8[>..<] = [];
            var child = node.first;
            while child >= 0 {
                if !p::emit_bits(packed,0,p::VARINT,child as u64,ws) { return false; }
                child = plan.nodes[child].next;
            }
            if !message(data,2,packed,ws) { return false; }
            if node.kind == STRUCT {
                child = node.first;
                while child >= 0 {
                    let col = batch.columns[plan.nodes[child].column];
                    if !message(data,3,c::view(batch,source,col.name),ws) { return false; }
                    child = plan.nodes[child].next;
                }
            }
        } else if node.kind == UNION { return bad(ws,id,"empty ORC union"); }
        if id > 0 {
            let col = batch.columns[node.column];
            if node.kind == DECIMAL && (!number(data,5,col.precision as u64,ws) || !number(data,6,col.scale as u64,ws)) { return false; }
            if (node.kind == CHAR || node.kind == VARCHAR) && !number(data,4,col.width as u64,ws) { return false; }
            if node.kind >= GEOMETRY {
                if node.crs >= 0 && !message(data,8,c::view(batch,source,batch.metadata[node.crs].value),ws) { return false; }
                if node.kind == GEOGRAPHY && !number(data,9,node.algorithm as u64,ws) { return false; }
            }
        }
        if !write_attributes(data,plan,id,batch,source,ws) { return false; }
        if !message(footer,4,data,ws) { return false; }
    }
    return write_attributes(footer,plan,-1,batch,source,ws);
}
