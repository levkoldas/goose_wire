// https://arrow.apache.org/docs/format/Columnar.html#encapsulated-message-format
// https://github.com/apache/arrow/blob/main/format/File.fbs
namespace goose_wire_arrow_ipc;
import std;
import binary;
import columnar;
import model;
import workspace;
import error;
import flatbuffers_view;
import lz4;
import zstd;
namespace C = goose_wire_columnar;
namespace M = goose_wire_model;
namespace W = goose_wire_workspace;
namespace E = goose_wire_error;
namespace F = goose_wire_flatbuffers;

// The schema batch and its source are borrowed and must stay unchanged until
// finish_writer. For files its dictionaries also define the shared values.
root struct Writer {
    schema: C::Batch&, source: const u8[:], out: u8[>..<]&, ws: W::DecodeWorkspace&,
    options: Options = Options {}, links: Link[>..<] = [],
    records: u8[>..] = [], dictionaries: u8[>..] = [],
    base: i64 = 0, generation: u64 = 0, live: bool = false, batches: i64 = 0,
    saved: W::Mark = W::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }, slots: DictionarySlot[>..<] = []
}
struct Piece { span: C::Buffer, packed: i64 = -1, size: i64 = 0 }
root struct Plan {
    nodes: u8[>..] = [], buffers: u8[>..] = [], counts: u8[>..] = [],
    pieces: Piece[>..] = [], packed: u8[>..<] = [], size: i64 = 0
}
fn padding(size: i64, alignment: i64) -> i64 { (alignment - size % alignment) % alignment }
fn grow(w: Writer&, amount: i64) -> bool {
    return W::admit_native_bytes(w.ws, w.out.len as u64, amount as u64, w.out.len as u64) &&
           W::admit_output(w.ws, amount as u64, w.out.len as u64);
}
fn emit(w: Writer&, bytes: const u8[:]) -> bool {
    if !grow(w, bytes.len) { return false; }
    var at = 0;
    while at < bytes.len {
        let n = min(256, bytes.len - at);
        w.out.append(bytes[at..at + n]);
        if !W::cancellation_probe(w.ws, n as u64, w.out.len as u64) { return false; }
        at += n;
    }
    return true;
}
fn align_output(w: Writer&, align: i64) -> bool {
    let n = padding(w.out.len - w.base, align);
    if !grow(w, n) { return false; }
    w.out.resize(w.out.len + n, 0);
    return W::cancellation_probe(w.ws, n as u64, w.out.len as u64);
}
fn end_prefix(w: Writer&, at: i64) -> bool {
    if !align_output(w, w.options.alignment) { return false; }
    let len = w.out.len - at - 8;
    if len > 0x7FFFFFFF { return bad(w.ws, at, "IPC metadata exceeds signed int32"); }
    for i in 4 { w.out[at + 4 + i] = (len >> (i * 8)) as! u8; }
    return true;
}
fn write_header(w: Writer&) -> bool {
    if w.options.container == Container.File && !emit(w, "ARROW1\x00\x00") { return false; }
    let at = w.out.len;
    if !emit(w, EOS) { return false; }
    var b = F::Builder { w.out, w.ws };
    if !F::begin_build(b, true) { return false; }
    defer F::discard(b);
    let schema, ok = build_schema(b, w.schema, w.source, w.links, w.options);
    // File custom metadata must also appear on the embedded schema message.
    return ok && finish_message(b, SCHEMA, schema, 0, w.options.footer_metadata) && end_prefix(w, at);
}
fn write_footer(w: Writer&) -> bool {
    let start = w.out.len;
    var b = F::Builder { w.out, w.ws };
    if !F::begin_build(b, true) { return false; }
    defer F::discard(b);
    let schema, ok = build_schema(b, w.schema, w.source, w.links, w.options);
    if !ok { return false; }
    let records, recorded = F::create_vector(b, w.records, 24, 8);
    if !recorded { return false; }
    let dictionaries, encoded = F::create_vector(b, w.dictionaries, 24, 8);
    if !encoded { return false; }
    let metadata, valid = build_metadata(b, w.options.footer_metadata);
    if !valid || !F::start_table(b, 5) || !F::add_scalar(b, 0, 2, V5) || !F::add_offset(b, 1, schema) ||
       !F::add_offset(b, 2, dictionaries) || !F::add_offset(b, 3, records) || !optional_offset(b, 4, metadata) { return false; }
    let footer, built = F::end_table(b);
    if !built || !F::finish(b, footer) || !grow(w, 4) { return false; }
    let size = w.out.len - start;
    for i in 4 { w.out.push((size >> (8 * i)) as! u8); }
    return emit(w, MAGIC);
}
// Do not stage an uncompressed body. Save only descriptors, and for a
// compressed body only frames smaller than their source. The -1 escape is
// also zero-copy on the read side. Lengths exclude inter-buffer padding.
fn plan_buffer(w: Writer&, plan: Plan&, batch: C::Batch&, source: const u8[:], span: C::Buffer) -> bool {
    var piece = Piece { span, -1, span.length };
    if !W::reserve(w.ws, storage_size(piece) + 16, 0) { return false; }
    // Even an empty LZ4 frame needs 4+3+4 bytes. Zstd needs at least
    // 4+2+3. Don't build compressor tables for bitmaps smaller than that.
    // https://github.com/lz4/lz4/blob/dev/doc/lz4_Frame_format.md
    // https://www.rfc-editor.org/rfc/rfc8878.html#section-3.1.1
    let minimum = if w.options.compression == Compression.LZ4Frame { 11 } else { 9 };
    if span.length > minimum && w.options.compression != Compression.None {
        let data = C::view(batch, source, span);
        let mark = W::mark(w.ws);
        let start = plan.packed.len;
        let ok = if w.options.compression == Compression.LZ4Frame { goose_wire_lz4::compress_frame(data, plan.packed, w.ws) }
                 else { goose_wire_zstd::compress(data, plan.packed, w.ws) };
        if !ok { return false; }
        if plan.packed.len - start < span.length {
            piece.packed = start;
            piece.size = plan.packed.len - start;
        } else {
            plan.packed.resize(start, 0);
            if !W::restore(w.ws, mark) { return false; }
        }
    }
    if span.length != 0 && w.options.compression != Compression.None {
        if piece.size > 0x7FFFFFFFFFFFFFFF - 8 { return bad(w.ws, 0, "IPC compression prefix overflow"); }
        piece.size += 8;
    }
    binary::write_i64le(plan.buffers, plan.size);
    binary::write_i64le(plan.buffers, piece.size);
    let extra = padding(piece.size, w.options.alignment);
    if !W::admit_extent(w.ws, plan.size as u64, piece.size as u64 + extra as u64,
        min(w.ws.limits.output_bytes, 0x7FFFFFFFFFFFFFFF), 0, "IPC body exceeds output budget") { return false; }
    plan.size += piece.size + extra;
    plan.pieces.push(piece);
    return true;
}
fn plan_column(w: Writer&, plan: Plan&, batch: C::Batch&, source: const u8[:], field: C::Column) -> bool {
    let col = C::logical_column(batch, source, field);
    if !W::reserve(w.ws, 16, 0) { return false; }
    binary::write_i64le(plan.nodes, col.length);
    binary::write_i64le(plan.nodes, col.null_count);
    let shape = layout(col.kind);
    if shape.validity && !plan_buffer(w, plan, batch, source, col.validity) { return false; }
    if shape.offsets && col.kind != C::Kind.DenseUnion && !plan_buffer(w, plan, batch, source, col.offsets) { return false; }
    if shape.data && !plan_buffer(w, plan, batch, source, col.data) { return false; }
    if col.kind == C::Kind.DenseUnion && !plan_buffer(w, plan, batch, source, col.offsets) { return false; }
    if variadic(col.kind) {
        if !W::reserve(w.ws, 8, 0) { return false; }
        var lengths: i64[>..<] = [];
        defer assert(W::release_scratch(w.ws, lengths.len as u64 * 8, 0));
        if !C::view_lengths(batch, source, col, 0, lengths, w.ws) { return false; }
        binary::write_i64le(plan.counts, lengths.len);
        for length, i in lengths {
            var buf = batch.buffers[col.buffer_start + i];
            buf.length = length;
            if !plan_buffer(w, plan, batch, source, buf) { return false; }
        }
    }
    return true;
}
fn encode_record(w: Writer&, plan: Plan&, rows: i64, dict: bool, id: i64, metadata: const KeyValue[:]) -> bool {
    var b = F::Builder { w.out, w.ws };
    if !F::begin_build(b, true) { return false; }
    defer F::discard(b);
    let nodes, ok = F::create_vector(b, plan.nodes, 16, 8);
    if !ok { return false; }
    let buffers, valid = F::create_vector(b, plan.buffers, 16, 8);
    if !valid { return false; }
    var counts: u32 = 0;
    if plan.counts.len != 0 {
        let list, made = F::create_vector(b, plan.counts, 8, 8);
        if !made { return false; }
        counts = list;
    }
    var compression: u32 = 0;
    if w.options.compression != Compression.None {
        if !F::start_table(b, 2) || !F::add_scalar(b, 0, 1, flag(w.options.compression == Compression.Zstd)) { return false; }
        let codec, built = F::end_table(b);
        if !built { return false; }
        compression = codec;
    }
    if !F::start_table(b, 5) || !F::add_scalar(b, 0, 8, rows as u64) || !F::add_offset(b, 1, nodes) ||
       !F::add_offset(b, 2, buffers) || !optional_offset(b, 3, compression) || !optional_offset(b, 4, counts) { return false; }
    let record, built = F::end_table(b);
    if !built { return false; }
    if !dict { return finish_message(b, RECORD, record, plan.size, metadata); }
    if !F::start_table(b, 3) || !F::add_scalar(b, 0, 8, id as! u64) || !F::add_offset(b, 1, record) { return false; }
    let dictionary, encoded = F::end_table(b);
    return encoded && finish_message(b, DICTIONARY, dictionary, plan.size);
}
fn emit_body(w: Writer&, plan: Plan&, batch: C::Batch&, source: const u8[:]) -> bool {
    for piece in plan.pieces {
        if !W::work(w.ws, 1, 0) { return false; }
        if piece.size == 0 { continue; }
        if w.options.compression != Compression.None {
            if !grow(w, 8) { return false; }
            let prefix = if piece.packed < 0 { -1 } else { piece.span.length };
            for i in 8 { w.out.push((prefix >> (8 * i)) as! u8); }
        }
        if piece.packed < 0 {
            if !emit(w, C::view(batch, source, piece.span)) { return false; }
        } else if !emit(w, plan.packed[piece.packed..piece.packed + piece.size - 8]) { return false; }
        if !align_output(w, w.options.alignment) { return false; }
    }
    return true;
}
fn add_block(out: u8[>..]&, extent: Block, ws: W::DecodeWorkspace&) -> bool {
    if extent.metadata > 0x7FFFFFFF { return bad(ws, extent.offset, "IPC file block metadata exceeds int32"); }
    if !W::reserve(ws, 24, 0) { return false; }
    binary::write_i64le(out, extent.offset);
    binary::write_i32le(out, extent.metadata as i32);
    binary::write_i32le(out, 0);
    binary::write_i64le(out, extent.body);
    return true;
}
fn write_record(w: Writer&, batch: C::Batch&, source: const u8[:], dictionary: i64,
                metadata: const KeyValue[:] = NO_METADATA) -> bool {
    let saved = W::mark(w.ws);
    var plan = Plan {};
    let dict = dictionary >= 0;
    var i = dictionary + 1;
    let stop = if dict { w.links[dictionary].stop } else { batch.columns.len };
    let rows = if dict { batch.columns[i].length } else { batch.rows };
    let id = if dict { batch.columns[dictionary].dictionary_id } else { 0 };
    while i < stop {
        let col = batch.columns[i];
        if !plan_column(w, plan, batch, source, col) { return false; }
        i = if col.kind == C::Kind.Dictionary { w.links[i].stop } else { i + 1 };
    }
    let at = w.out.len;
    if !emit(w, EOS) || !encode_record(w, plan, rows, dict, id, metadata) || !end_prefix(w, at) { return false; }
    let extent = Block { at - w.base, w.out.len - at, plan.size };
    if !emit_body(w, plan, batch, source) || !W::restore(w.ws, saved) { return false; }
    if w.options.container != Container.File { return true; }
    if dict { return add_block(w.dictionaries, extent, w.ws); }
    return add_block(w.records, extent, w.ws);
}
fn matches_schema(w: Writer&, batch: C::Batch&, source: const u8[:]) -> bool {
    if w.links.len != batch.columns.len || w.schema.metadata.len != batch.metadata.len { return false; }
    for col, i in batch.columns {
        if !W::work(w.ws, 1, 0) { return false; }
        let other = w.schema.columns[i];
        if !C::same_field(batch, source, col, w.schema, w.source, other, w.ws) { return false; }
    }
    for pair, i in batch.metadata {
        if !W::work(w.ws, 1, 0) { return false; }
        let other = w.schema.metadata[i];
        if pair.column != other.column || !C::same_bytes(C::view(batch, source, pair.key), C::view(w.schema, w.source, other.key), w.ws) ||
           !C::same_bytes(C::view(batch, source, pair.value), C::view(w.schema, w.source, other.value), w.ws) { return false; }
    }
    return true;
}
fn write_dictionaries(w: Writer&, batch: C::Batch&, source: const u8[:], verify_only: bool) -> bool {
    if w.slots.len == 0 { return true; }
    // Nested dictionaries are dependencies: emit children before parents.
    var i = batch.columns.len;
    while i > 0 {
        i--;
        if !W::work(w.ws, 1, 0) { return false; }
        let col = batch.columns[i];
        if col.kind != C::Kind.Dictionary { continue; }
        if verify_only {
            if !C::same_dictionary(batch, source, i, w.links[i].stop, w.schema, w.source, i, w.ws) { return bad(w.ws, i, "IPC file cannot replace a dictionary"); }
            continue;
        }
        let pos = dictionary_slot(w.slots, batch.columns, col.dictionary_id, w.ws);
        if pos < 0 { return false; }
        let prior = w.slots[pos].field;
        if prior != i {
            if !C::same_dictionary(batch, source, i, w.links[i].stop, batch, source, prior, w.ws) { return bad(w.ws, i, "conflicting IPC dictionary definitions"); }
        } else if !write_record(w, batch, source, i) { return false; }
    }
    return true;
}
fn abort_writer(w: Writer&) {
    if !w.live { return; }
    w.live = false;
    if w.generation == w.ws.generation {
        if w.out.len >= w.base { w.out.resize(w.base, 0); }
        assert(W::restore(w.ws, w.saved));
        if w.ws.state == M::State.Active { W::fail(w.ws, E::Category.Cancelled, 0, "IPC writer abandoned"); }
    }
}
fn begin_writer(w: Writer&) -> bool {
    if w.live || w.links.len != 0 || w.batches != 0 {
        W::fail(w.ws, E::Category.APIState, 0, "IPC writer requires fresh state");
        abort_writer(w);
        return false;
    }
    if !W::begin(w.ws, M::Format.ArrowIPC, w.ws.limits, 0) { return false; }
    let alignment = w.options.alignment;
    if alignment < 8 || alignment > 256 || (alignment & (alignment - 1)) != 0 ||
       (w.options.container != Container.File && w.options.footer_metadata.len != 0) || w.options.projection.len != 0 || w.options.batch_index != 0 {
        return W::fail(w.ws, E::Category.APIState, 0, "invalid IPC output options");
    }
    w.base = w.out.len;
    w.generation = w.ws.generation;
    w.saved = W::mark(w.ws);
    w.live = true;
    if !C::validate(w.schema, w.source, w.ws) || !index_tree(w.schema.columns, w.links, w.ws) ||
       !index_dictionaries(w.schema, w.source, w.links, w.slots, w.ws) || !write_header(w) {
        abort_writer(w);
        return false;
    }
    return true;
}
fn writer_ready(w: Writer&) -> bool {
    if !w.live || w.generation != w.ws.generation || w.ws.state != M::State.Active || w.ws.format != M::Format.ArrowIPC || w.out.len < w.base {
        W::fail(w.ws, E::Category.APIState, 0, "invalid IPC writer state");
        abort_writer(w);
        return false;
    }
    return true;
}
fn append_validated(w: Writer&, batch: C::Batch&, source: const u8[:], metadata: const KeyValue[:], original: bool) -> bool {
    let file = w.options.container == Container.File;
    if !W::admit_extent(w.ws, w.batches as u64, 1, min(w.ws.limits.elements, 0x7FFFFFFFFFFFFFFF), 0, "IPC record count exceeded") ||
       (file && !original && !write_dictionaries(w, batch, source, true)) ||
       ((!file || w.batches == 0) && !write_dictionaries(w, batch, source, false)) ||
       !write_record(w, batch, source, -1, metadata) {
        abort_writer(w);
        return false;
    }
    w.batches++;
    return true;
}
fn append_batch(w: Writer&, batch: C::Batch&, source: const u8[:], metadata: const KeyValue[:] = NO_METADATA) -> bool {
    if !writer_ready(w) { return false; }
    if !C::validate(batch, source, w.ws) || !matches_schema(w, batch, source) {
        bad(w.ws, 0, "IPC batch schema differs from writer schema");
        abort_writer(w);
        return false;
    }
    return append_validated(w, batch, source, metadata, false);
}
fn finish_writer(w: Writer&) -> bool {
    if !writer_ready(w) { return false; }
    if !emit(w, EOS) || (w.options.container == Container.File && !write_footer(w)) {
        abort_writer(w);
        return false;
    }
    if !W::restore(w.ws, w.saved) { abort_writer(w); return false; }
    w.live = false;
    w.ws.state = M::State.Complete;
    return true;
}
// A schema-only container contains zero batches, not a synthetic empty batch.
fn write_schema(batch: C::Batch&, source: const u8[:], out: u8[>..<]&, ws: W::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var writer = Writer { batch, source, out, ws, options };
    return begin_writer(writer) && finish_writer(writer);
}
fn write_batch(batch: C::Batch&, source: const u8[:], out: u8[>..<]&, ws: W::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var writer = Writer { batch, source, out, ws, options };
    return begin_writer(writer) && append_validated(writer, writer.schema, writer.source, writer.options.message_metadata, true) &&
           finish_writer(writer);
}
