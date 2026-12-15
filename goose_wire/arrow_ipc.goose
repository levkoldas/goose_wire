// Apache Arrow IPC V5 (and V4 input). The only indirection in a physical
// buffer is an offset in the caller's input or in Batch.bytes. Keep input
// alive, immutable and paired with the batch until all its views are dead.
// FlatBuffers views require stable storage (e.g. u8[>..], not u8[>..<]).
// https://arrow.apache.org/docs/format/Columnar.html#serialization-and-interprocess-communication-ipc
namespace goose_wire_arrow_ipc;
import std;
import columnar;
import model;
import workspace;
import error;
import flatbuffers_view;
import arrow_ipc_schema;
import arrow_ipc_read;
import arrow_ipc_body;
import arrow_ipc_write;
import arrow_ipc_encode;
namespace C = goose_wire_columnar;
namespace W = goose_wire_workspace;
namespace E = goose_wire_error;

enum Container { Auto, Stream, File }
enum Compression { None, LZ4Frame, Zstd }
let ALL_FIELDS: u32[0] = [];
struct KeyValue { key: const u8[:], value: const u8[:] }
let NO_METADATA: KeyValue[0] = [];
struct Options {
    // Auto detects on input, emits a stream on output. Projection ordinals
    // refer to top-level fields, in strictly increasing order; [] keeps all.
    container: Container = Container.Auto,
    compression: Compression = Compression.None,
    projection: const u32[:] = ALL_FIELDS,
    batch_index: i64 = 0,
    alignment: i64 = 8,
    message_metadata: const KeyValue[:] = NO_METADATA,
    footer_metadata: const KeyValue[:] = NO_METADATA
}
struct Block { offset: i64 = 0, metadata: i64 = 0, body: i64 = 0 }
struct Dictionary {
    id: i64, extent: Block, delta: bool = false
}
struct BatchInfo {
    rows: i64 = 0, nodes: u32 = 0, buffers: u32 = 0,
    compression: Compression = Compression.None, extent: Block = Block {}
}
let MAGIC = "ARROW1";
let EOS = "\xff\xff\xff\xff\x00\x00\x00\x00";
let SCHEMA: u8 = 1;
let DICTIONARY: u8 = 2;
let RECORD: u8 = 3;
let V4: u64 = 3;
let V5: u64 = 4;
fn bad(ws: W::DecodeWorkspace&, at: i64, detail: const u8[:]) -> bool {
    return W::fail(ws, E::Category.Syntax, max(0, at) as u64, detail);
}
fn unsupported(ws: W::DecodeWorkspace&, at: i64, detail: const u8[:]) -> bool {
    return W::fail(ws, E::Category.UnsupportedCapability, at as u64, detail);
}
fn union_kind(kind: C::Kind) -> bool { kind == C::Kind.SparseUnion || kind == C::Kind.DenseUnion }
fn variadic(kind: C::Kind) -> bool { kind == C::Kind.Utf8View || kind == C::Kind.BinaryView }
fn list_view(kind: C::Kind) -> bool { kind == C::Kind.ListView || kind == C::Kind.LargeListView }
fn variable(kind: C::Kind) -> bool {
    kind == C::Kind.Binary || kind == C::Kind.Utf8 || kind == C::Kind.LargeBinary || kind == C::Kind.LargeUtf8
}
fn list_offsets(kind: C::Kind) -> bool {
    kind == C::Kind.List || kind == C::Kind.LargeList || kind == C::Kind.Map
}
fn wide_offsets(kind: C::Kind) -> bool {
    kind == C::Kind.LargeBinary || kind == C::Kind.LargeUtf8 || kind == C::Kind.LargeList || kind == C::Kind.LargeListView
}
// Field order in the physical buffer vector, independent of data type tags.
// V4 unions additionally occupy a bitmap slot. Null and REE have no buffers.
// https://arrow.apache.org/docs/format/Columnar.html#buffer-listing-for-each-layout
struct Layout { validity: bool = false, offsets: bool = false, data: bool = false }
fn layout(kind: C::Kind, legacy: bool = false) -> Layout {
    if kind == C::Kind.Null || kind == C::Kind.RunEndEncoded { return Layout {}; }
    if union_kind(kind) { return Layout { legacy, kind == C::Kind.DenseUnion, true }; }
    if kind == C::Kind.Struct || kind == C::Kind.FixedList { return Layout { true }; }
    if list_offsets(kind) { return Layout { true, true }; }
    return Layout { true, variable(kind) || list_view(kind), true };
}
// Linear passes over the physical preorder forest. Jumping over dictionary
// values is essential: only the indices belong in the enclosing RecordBatch.
struct Link { stop: i64, selected: bool = true, mapped: i64 = -1 }
fn index_tree(columns: const C::Column[:], links: Link[>..<]&, ws: W::DecodeWorkspace&,
              projection: const u32[:] = ALL_FIELDS) -> bool {
    if !W::reserve_array(ws, columns.len as u64, storage_size(Link { 0 }), 0) { return false; }
    var ordinal = 0;
    var choice = 0;
    var mapped = 0;
    var selected = true;
    for col, i in columns {
        if !W::work(ws, 1, i as u64) { return false; }
        if col.parent < 0 {
            selected = projection.len == 0 || choice < projection.len && projection[choice] == ordinal;
            if selected && projection.len != 0 { choice++; }
            ordinal++;
        }
        links.push(Link { i + 1, selected, mapped });
        if selected { mapped++; }
    }
    if choice != projection.len { return W::fail(ws, E::Category.Range, 0, "invalid IPC field projection"); }
    var i = columns.len;
    while i > 0 {
        i--;
        if !W::work(ws, 1, i as u64) { return false; }
        let parent = columns[i].parent;
        if parent >= 0 { links[parent].stop = max(links[parent].stop, links[i].stop); }
    }
    return true;
}
// Dictionary IDs name value types, not index types or field names. A single
// schema can refer to the same ID several times. Keep the last field as the
// representative so the writer's reverse traversal emits dependencies first.
// https://github.com/apache/arrow/blob/main/cpp/src/arrow/ipc/dictionary.cc
struct DictionarySlot {
    field: i64 = -1, head: i64 = -1, tail: i64 = -1, count: i64 = 0, loaded: i64 = -1
}
fn dictionary_slot(slots: const DictionarySlot[:], columns: const C::Column[:], id: i64,
                   ws: W::DecodeWorkspace&) -> i64 {
    if slots.len == 0 { bad(ws, 0, "dictionary absent from IPC schema"); return -1; }
    let mask = slots.len - 1;
    var pos = (((id as! u64) * 0x9E3779B97F4A7C15) >> clz(mask as u64)) as i64;
    loop {
        if !W::work(ws, 1, 0) { return -1; }
        let field = slots[pos].field;
        if field < 0 || columns[field].dictionary_id == id { return pos; }
        pos = (pos + 1) & mask;
    }
}
fn same_value_type(batch: C::Batch&, source: const u8[:], links: const Link[:], a: i64, b: i64,
                   ws: W::DecodeWorkspace&) -> bool {
    if links[a].stop - a != links[b].stop - b { return false; }
    for i in 1..links[a].stop - a {
        if !W::work(ws, 1, 0) { return false; }
        let x = batch.columns[a + i];
        let y = batch.columns[b + i];
        if x.parent - a != y.parent - b || !C::same_type(x, y) || x.type_id != y.type_id || x.nullable != y.nullable ||
           !C::same_bytes(C::view(batch, source, x.timezone), C::view(batch, source, y.timezone), ws) ||
           (i > 1 && !C::same_bytes(C::view(batch, source, x.name), C::view(batch, source, y.name), ws)) { return false; }
    }
    return true;
}
fn index_dictionaries(batch: C::Batch&, source: const u8[:], links: const Link[:],
                      slots: DictionarySlot[>..<]&, ws: W::DecodeWorkspace&) -> bool {
    var count = 0;
    for col in batch.columns {
        if !W::work(ws, 1, 0) { return false; }
        if col.kind == C::Kind.Dictionary { count++; }
    }
    if count == 0 { return true; }
    var capacity = 2;
    while capacity / 2 < count { capacity *= 2; }
    if !W::reserve_array(ws, capacity as u64, storage_size(DictionarySlot {}), 0) { return false; }
    slots.resize(capacity, DictionarySlot {});
    var i = batch.columns.len;
    while i > 0 {
        i--;
        if !W::work(ws, 1, 0) { return false; }
        let col = batch.columns[i];
        if col.kind != C::Kind.Dictionary { continue; }
        let pos = dictionary_slot(slots, batch.columns, col.dictionary_id, ws);
        if pos < 0 { return false; }
        let other = slots[pos].field;
        if other < 0 { slots[pos].field = i; }
        else if !same_value_type(batch, source, links, i, other, ws) {
            return bad(ws, i, "conflicting IPC dictionary value types");
        }
    }
    return true;
}
fn materialize_projection(batch: C::Batch&, links: const Link[:], ws: W::DecodeWorkspace&) -> bool {
    var kept = 0;
    for link, i in links {
        if !W::work(ws, 1, i as u64) { return false; }
        if link.selected {
            if !W::reserve_result(ws, storage_size(C::Column {}), i as u64) { return false; }
            var col = batch.columns[i];
            if col.parent >= 0 { col.parent = links[col.parent].mapped; }
            batch.columns[kept] = col;
            kept++;
        }
    }
    var entries = 0;
    for i in batch.metadata.len {
        if !W::work(ws, 1, i as u64) { return false; }
        var entry = batch.metadata[i];
        if entry.column >= 0 {
            if !links[entry.column].selected { continue; }
            entry.column = links[entry.column].mapped;
        }
        if !W::reserve_result(ws, storage_size(entry), i as u64) { return false; }
        batch.metadata[entries] = entry;
        entries++;
    }
    let empty = C::Metadata { -1, C::Buffer {}, C::Buffer {} };
    batch.columns.resize(kept, C::Column {});
    batch.metadata.resize(entries, empty);
    return true;
}
