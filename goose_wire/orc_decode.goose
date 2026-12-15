namespace goose_wire_orc;
import std;
import binary;
import integer;
import columnar;
import workspace;
import model;
import orc_common;
import orc_compression;
import orc_directory;
import orc_streams;
import orc_scalar;
import orc_rle;
import orc_seek;
namespace w = goose_wire_workspace;
namespace c = goose_wire_columnar;
namespace m = goose_wire_model;

fn arrow_kind(k: u8) -> c::Kind {
    if k == BOOLEAN { return c::Kind.Bool; }
    if k == BYTE { return c::Kind.I8; }
    if k == SHORT { return c::Kind.I16; }
    if k == INT { return c::Kind.I32; }
    if k == LONG { return c::Kind.I64; }
    if k == FLOAT { return c::Kind.F32; }
    if k == DOUBLE { return c::Kind.F64; }
    if text_type(k) { return c::Kind.Utf8; }
    if binary_type(k) { return c::Kind.Binary; }
    if clock_type(k) { return c::Kind.Timestamp; }
    if k == DATE { return c::Kind.Date32; }
    if k == LIST { return c::Kind.List; }
    if k == MAP { return c::Kind.Map; }
    if k == UNION { return c::Kind.SparseUnion; }
    if k == DECIMAL { return c::Kind.Decimal128; }
    return c::Kind.Struct;
}
fn pair(batch: c::Batch&, id: i64, name: const u8[:], value: const u8[:], ws: w::DecodeWorkspace&, prefix: const u8[:] = "") -> bool {
    let start = batch.bytes.len;
    if prefix.len > 0 {
        let part, stored = c::store(batch,prefix,ws);
        if !stored { return false; }
    }
    let key = c::Buffer { start, prefix.len+name.len };
    let suffix, ok = c::store(batch, name, ws);
    if !ok { return false; }
    let data, valid = c::store(batch, value, ws);
    let entry = c::Metadata { id, key, data };
    if !valid || !w::reserve_result(ws, storage_size(entry), 0) { return false; }
    batch.metadata.push(entry); return true;
}
fn column_name(file: File&, t: Type) -> const u8[:] {
    let kind = file.types[t.parent].kind;
    if kind == MAP { if t.ordinal == 0 { return "key"; } return "value"; }
    if kind == LIST { return "item"; }
    return slice(file.tail, t.name);
}
fn schema(file: File&, batch: c::Batch&, ids: i64[>..<]&, options: Options, ws: w::DecodeWorkspace&) -> bool {
    if !w::reserve_array(ws, file.types.len as u64, 8, 0) { return false; }
    ids.resize(file.types.len, -1);
    for ordinal in options.projection {
        if !w::work(ws, 1, 0) { return false; }
        if ordinal < 0 || ordinal >= file.types[0].children { return bad(ws, 0, "ORC projection ordinal outside schema"); }
        let id = file.children[ordinal];
        if ids[id] != -1 { return bad(ws, 0, "duplicate ORC projection ordinal"); }
        ids[id] = 0;
    }
    for t, id in file.types {
        if id == 0 { continue; }
        if !w::work(ws, 1, id as u64) { return false; }
        if t.parent == 0 {
            if options.projection.len != 0 && ids[id] < 0 { continue; }
        } else if ids[t.parent] < 0 { continue; }
        let parent_kind = file.types[t.parent].kind;
        let parent = ids[t.parent] + (if parent_kind == MAP { 1 } else { 0 });
        let name, ok = c::store(batch, column_name(file,t), ws);
        if !ok { return false; }
        ids[id] = batch.columns.len;
        var col = c::Column { kind: arrow_kind(t.kind), name: name, parent: parent, width: t.width, precision: t.precision, scale: t.scale };
        if parent_kind == MAP && t.ordinal == 0 { col.nullable = false; }
        if parent_kind == UNION { col.type_id = t.ordinal as i32; }
        if clock_type(t.kind) { col.unit = options.timestamp_unit; }
        if t.kind == INSTANT {
            let zone, stored = c::store(batch, "UTC", ws);
            if !stored { return false; }
            col.timezone = zone;
        }
        if !c::add(batch, col, ws) { return false; }
        if t.kind == MAP {
            let entries, stored = c::store(batch, "entries", ws);
            if !stored || !c::add(batch, c::Column { kind: c::Kind.Struct, name: entries, parent: ids[id], nullable: false }, ws) { return false; }
        }
        if t.kind == CHAR || t.kind == VARCHAR || t.kind == GEOMETRY || t.kind == GEOGRAPHY {
            if !pair(batch, ids[id], "orc.type.kind", [t.kind], ws) { return false; }
            if t.kind >= GEOMETRY && (!pair(batch, ids[id], "orc.type.crs", slice(file.tail, t.crs), ws) ||
               !pair(batch, ids[id], "orc.type.algorithm", [t.algorithm], ws)) { return false; }
        }
    }
    for a in file.metadata {
        if a.id > 0 && ids[a.id] < 0 { continue; }
        let column = if a.id <= 0 { -1 } else { ids[a.id] };
        let key = slice(file.tail,a.key);
        if !pair(batch, column, key, slice(file.tail, a.value), ws, attribute_prefix(a.id,key)) { return false; }
    }
    return true;
}
fn set_bit(batch: c::Batch&, span: c::Buffer, row: i64) {
    batch.bytes[span.offset + (row >> 3)] |= 1 as u8 << (row & 7);
}
fn valid_at(batch: c::Batch&, col: const c::Column&, row: i64) -> bool {
    return col.validity.length == 0 || c::bit(batch.bytes[col.validity.offset..], row);
}
fn parent_active(batch: c::Batch&, parent: const c::Column&, row: i64, tag: i32) -> bool {
    return valid_at(batch, parent, row) && (tag < 0 || batch.bytes[parent.data.offset+row] == tag);
}
fn filtered_parent(batch: c::Batch&, col: const c::Column&, parent_kind: u8) -> bool {
    return col.parent >= 0 && (parent_kind == UNION || (parent_kind == STRUCT && batch.columns[col.parent].null_count > 0));
}
fn presence(input: const u8[:], codec: Codec, pipe: Pipeline&, parent_kind: u8, batch: c::Batch&, col: c::Column&,
            start: i64, n: i64, padding: i64&, window: Window, ws: w::DecodeWorkspace&) -> i64, bool {
    let span = pipe.streams[PRESENT];
    let filtered = filtered_parent(batch,col,parent_kind);
    if col.validity.length == 0 && span.start == 0 { return n, true; }
    var parent = c::Column {};
    var rows = n;
    if filtered {
        parent = batch.columns[col.parent]; rows = 0;
        for i in n {
            if !w::work(ws, 1, i as u64) { return 0, false; }
            if parent_active(batch, parent, start+i, col.type_id) { rows++; }
        }
    }
    var decoded: u8[>..<] = [];
    if span.start != 0 {
        var buffer: u8[>..<] = [];
        let data, cut, ok = open_window(input,span,window,codec,buffer,ws);
        if !ok || !decode_bytes(data,cut,c::bitmap_bytes(rows+padding+cut.bit),decoded,ws) { return 0, false; }
    }
    var seen = window.begin.run_skip*8 + window.begin.bit_skip;
    var count = 0;
    for i in n {
        if !w::work(ws, 1, i as u64) { return 0, false; }
        if filtered && !parent_active(batch, parent, start+i, col.type_id) { continue; }
        if span.start == 0 || msb_bit(decoded,seen) { set_bit(batch, col.validity, start+i); count++; }
        seen++;
    }
    col.null_count += n - count;
    if col.kind == c::Kind.SparseUnion {
        // StructColumnWriter forwards its entire batch to UnionColumnWriter.
        // The struct mask removes PRESENT bits, not physical child slots.
        // A union parent, by contrast, dispatches only the selected variant.
        let slots = if parent_kind == UNION { rows } else { n };
        pipe.padding = (slots-count) as u32;
    }
    // A padded struct or collection also supplies physical slots to each
    // descendant. Only non-null slots continue into its value streams.
    if padding != 0 && span.start != 0 {
        var nulls = 0;
        for i in padding {
            if !w::work(ws,1,i as u64) { return 0,false; }
            if !msb_bit(decoded,seen+i) { nulls++; }
        }
        if col.kind == c::Kind.SparseUnion { pipe.padding += nulls as u32; }
        padding -= nulls;
    }
    return count, true;
}
fn integer_stream(input: const u8[:], codec: Codec, span: Span, count: i64, signed: bool, v2: bool,
                  values: i64[>..<]&, window: Window, ws: w::DecodeWorkspace&) -> bool {
    var buffer: u8[>..<] = [];
    let bytes, cut, ok = open_window(input,span,window,codec,buffer,ws);
    return ok && decode_ints(bytes,cut,count,signed,v2,values,ws);
}
fn dict_offsets(lengths: i64[>..<]&, data: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    var pos = 0;
    if !w::reserve(ws, 8, 0) { return false; }
    for i in lengths.len {
        if !w::work(ws, 1, pos as u64) { return false; }
        let size = lengths[i];
        if size < 0 || size > data.len - pos { return bad(ws, pos, "invalid ORC dictionary lengths"); }
        lengths[i] = pos; pos += size;
    }
    lengths.push(pos);
    return pos == data.len || bad(ws, pos, "trailing ORC dictionary bytes");
}
fn variable(input: const u8[:], codec: Codec, pipe: Pipeline&, k: u8, batch: c::Batch&, col: c::Column&,
            start: i64, n: i64, count: i64, ranges: const Window[:], ws: w::DecodeWorkspace&) -> bool {
    let dict = (pipe.encoding & 1) != 0;
    let v2 = pipe.encoding >= 2;
    let items = if dict { pipe.dictionary } else { count };
    var sizes: i64[>..<] = [];
    if !integer_stream(input,codec,pipe.streams[LENGTH],items,false,v2,sizes,ranges[2],ws) { return false; }
    var buffer: u8[>..<] = [];
    let data, cut, ok = open_window(input,pipe.streams[if dict { DICTIONARY_DATA } else { DATA }],
        if dict { Window {} } else { ranges[1] },codec,buffer,ws);
    if !ok { return false; }
    var indices: i64[>..<] = [];
    if dict && (!dict_offsets(sizes,data,ws) || !integer_stream(input,codec,pipe.streams[DATA],count,false,v2,indices,ranges[1],ws)) { return false; }
    let nested = list_type(k);
    var offset: i64 = binary::u32le(batch.bytes, col.offsets.offset + start*4);
    let before = offset;
    let prefix = ranges[if dict { 1 } else { 2 }].begin.run_skip;
    var j = prefix;
    for i in n {
        if !w::work(ws, 1, i as u64) { return false; }
        if valid_at(batch, col, start+i) {
            var size = 0;
            if dict {
                let id = indices[j];
                if id < 0 || id >= pipe.dictionary { return bad(ws, i, "ORC dictionary ID out of range"); }
                size = sizes[id+1] - sizes[id];
                if size > 0x7FFFFFFF - offset { return bad(ws, i, "ORC string offset overflow"); }
                if !w::admit_extent(ws, 0, size as u64, ws.limits.string_bytes, i as u64, "ORC byte string exceeds limit") { return false; }
                if (k == CHAR || k == VARCHAR) && !char_width(data[sizes[id]..sizes[id+1]],col.width,i,ws) { return false; }
                let stored, copied = c::store(batch, data[sizes[id]..sizes[id+1]], ws);
                if !copied { return false; }
            } else {
                size = sizes[j];
                if size < 0 || size > 0x7FFFFFFF - offset { return bad(ws, i, "invalid ORC length"); }
            }
            if !dict && !nested && !w::admit_extent(ws, 0, size as u64, ws.limits.string_bytes, i as u64, "ORC byte string exceeds limit") { return false; }
            if !dict && (k == CHAR || k == VARCHAR) {
                let at = offset-before;
                if size > data.len-at { return bad(ws,i,"invalid ORC character length"); }
                if !char_width(data[at..at+size],col.width,i,ws) { return false; }
            }
            offset += size; j++;
        }
        store_bits(batch, col.offsets.offset + (start+i+1)*4, 4, offset as u64);
    }
    var physical_size = offset - before;
    while j < prefix+count {
        if !w::work(ws,1,j as u64) { return false; }
        if dict {
            if indices[j] < 0 || indices[j] >= pipe.dictionary { return bad(ws,j,"ORC dictionary ID out of range"); }
        } else {
            if sizes[j] < 0 || sizes[j] > 0x7FFFFFFF-physical_size { return bad(ws,j,"invalid ORC length"); }
            physical_size += sizes[j];
        }
        j++;
    }
    if nested {
        pipe.rows = offset - before;
        pipe.padding = (physical_size-pipe.rows) as u32;
        return check_rows(ws,max(offset,physical_size));
    }
    if !dict {
        if physical_size != data.len { return bad(ws, start, "ORC lengths do not cover data"); }
        if !col.data.external {
            let stored, copied = c::store(batch, data[..offset-before], ws);
            if !copied { return false; }
        }
    }
    col.data.length = offset;
    return true;
}
fn fixed(input: const u8[:], codec: Codec, pipe: const Pipeline&, t: Type, batch: c::Batch&, col: const c::Column&,
         start: i64, n: i64, count: i64, options: Options, ranges: const Window[:], ws: w::DecodeWorkspace&) -> bool {
    let k = t.kind;
    var buffer: u8[>..<] = [];
    let data, cut, ok = open_window(input,pipe.streams[DATA],ranges[1],codec,buffer,ws);
    if !ok { return false; }
    let width = if k == UNION { 1 } else { c::fixed_width(col.kind) };
    let v2 = pipe.encoding >= 2;
    var values: i64[>..<] = [];
    var extra: i64[>..<] = [];
    var bytes: u8[>..<] = [];
    if k == BOOLEAN || k == BYTE || k == UNION {
        if !decode_bytes(data,cut,if k == BOOLEAN { c::bitmap_bytes(count+cut.bit) } else { count },bytes,ws) { return false; }
    } else if integer_type(k) || clock_type(k) {
        if !decode_ints(data,cut,count,true,v2,values,ws) { return false; }
    } else if (k == FLOAT || k == DOUBLE) && data.len != count * width { return bad(ws, start, "invalid ORC floating point stream size"); }
    if need_secondary(k) && !integer_stream(input,codec,pipe.streams[SECONDARY],count,k == DECIMAL,v2,extra,ranges[2],ws) { return false; }
    let secondary = ranges[2].begin.run_skip;
    let limit = decimal_limit(t.precision);
    var j = 0;
    var pos = 0;
    for i in n {
        if !w::work(ws, 1, i as u64) { return false; }
        let row = start+i;
        if !valid_at(batch,col,row) { continue; }
        let at = col.data.offset + row*width;
        if k == BOOLEAN { if msb_bit(bytes,j+cut.prefix*8+cut.bit) { set_bit(batch, col.data, row); } }
        else if k == BYTE || k == UNION {
            if k == UNION && bytes[j+cut.prefix] >= t.children { return bad(ws, row, "ORC union tag outside schema"); }
            batch.bytes[at] = bytes[j+cut.prefix];
        } else if k == FLOAT || k == DOUBLE {
            for b in width { batch.bytes[at+b] = data[j*width+b]; }
        } else if k == DECIMAL {
            let value, valid = decimal_read(data, pos, extra[j+secondary], t.scale, limit, ws);
            if !valid { return false; }
            store_bits(batch, at, 8, value.lo); store_bits(batch, at+8, 8, value.hi);
        } else if clock_type(k) {
            let value, valid = timestamp_read(values[j+cut.prefix], extra[j+secondary], pipe.zone, options, ws);
            if !valid { return false; }
            store_bits(batch, at, 8, value as! u64);
        } else {
            let value = values[j+cut.prefix];
            if (width == 2 && (value < -32768 || value > 32767)) || (width == 4 && (value < -2147483648 || value > 2147483647)) {
                return bad(ws, row, "ORC integer outside column domain");
            }
            store_bits(batch, at, width, value as! u64);
        }
        j++;
    }
    while k == UNION && j < count {
        if !w::work(ws,1,j as u64) { return false; }
        if bytes[j+cut.prefix] >= t.children { return bad(ws,j,"ORC union tag outside schema"); }
        j++;
    }
    while k == DECIMAL && j < count {
        let value, valid = decimal_read(data,pos,extra[j+secondary],t.scale,limit,ws);
        if !valid || !w::work(ws,1,j as u64) { return false; }
        j++;
    }
    return k != DECIMAL || pos == data.len || bad(ws, pos, "trailing ORC decimal bytes");
}
fn allocate_column(batch: c::Batch&, col: c::Column&, k: u8, mask: bool, ws: w::DecodeWorkspace&) -> bool {
    if !check_rows(ws, col.length) { return false; }
    if mask {
        let bits, ok = c::allocate(batch, c::bitmap_bytes(col.length), 1, ws);
        if !ok { return false; }
        col.validity = bits;
    }
    if need_lengths(k) {
        let offsets, ok = c::allocate(batch, col.length+1, 4, ws);
        if !ok { return false; }
        col.offsets = offsets; col.data.offset = batch.bytes.len;
    } else if k != STRUCT && !col.data.external {
        let width = if k == UNION || k == BOOLEAN { 1 } else { c::fixed_width(col.kind) };
        let data, ok = c::allocate(batch, if k == BOOLEAN { c::bitmap_bytes(col.length) } else { col.length }, width, ws);
        if !ok { return false; }
        col.data = data;
    }
    return true;
}
fn read_column(input: const u8[:], file: File&, id: i64, index: i64, pipes: Pipeline[>..<]&, batch: c::Batch&, options: Options, ws: w::DecodeWorkspace&) -> bool {
    let t = file.types[id];
    let parent_kind = file.types[t.parent].kind;
    var col = batch.columns[index];
    let stride = file.types.len;
    let stripes = pipes.len / stride;
    var mask = filtered_parent(batch,col,parent_kind);
    for i in stripes {
        let base = i*stride;
        if !w::work(ws, 1, base as u64) { return false; }
        mask = mask || pipes[base+id].streams[PRESENT].start != 0;
        let n = pipes[base+t.parent].rows;
        if n > 0x7FFFFFFF - col.length { return bad(ws, id, "ORC combined column too long"); }
        col.length += n;
    }
    let floating = t.kind == FLOAT || t.kind == DOUBLE;
    let strings = need_lengths(t.kind) && !list_type(t.kind);
    col.data.external = stripes == 1 && file.codec.kind == NONE && col.length > 0 &&
        ((floating && !mask) || (strings && (pipes[id].encoding & 1) == 0));
    if !allocate_column(batch, col, t.kind, mask, ws) { return false; }
    var start = 0;
    for i in stripes {
        let saved = w::mark(ws);
        let base = i*stride;
        let n = pipes[base+t.parent].rows;
        let slot = base+id;
        pipes[slot].rows = n;
        var ranges: Window[3] = [Window {};3];
        var declared: u64 = 0;
        if options.row_group >= 0 {
            if !windows(input,file,file.stripes[options.first_stripe+i],pipes[slot],t.kind,options.row_group,ranges,declared,ws) { return false; }
        } else if parent_kind == UNION && file.stripe_statistics.len != 0 {
            declared = physical_count(file.stripe_statistics[(options.first_stripe+i)*stride+id]);
        }
        var padding: i64 = if parent_kind == UNION { 0 } else { pipes[base+t.parent].padding };
        let active, ok = presence(input,file.codec,pipes[slot],parent_kind,batch,col,start,n,padding,ranges[0],ws);
        if !ok || !w::restore(ws, saved) { return false; }
        var count = active + padding;
        if parent_kind == UNION && file.writer == 1 && pipes[base+t.parent].padding > 0 {
            let last = t.ordinal+1 == file.types[t.parent].children;
            let physical, valid = union_slots(pipes[base+t.parent],declared,active,last,ws);
            if !valid { return false; }
            count = physical;
        }
        if t.kind == STRUCT || t.kind == UNION { pipes[slot].padding += (count-active) as u32; }
        if col.data.external {
            let span = pipes[slot].streams[DATA];
            let from = if ranges[1].begin.stream_kind < 0 { span.start } else { ranges[1].begin.file_offset };
            col.data.offset = from;
            if floating {
                let end = if ranges[1].end.stream_kind < 0 { span.end } else { ranges[1].end.file_offset };
                if end-from != count*c::fixed_width(col.kind) { return bad(ws,from,"invalid ORC floating point stream size"); }
                col.data.length = n*c::fixed_width(col.kind);
                continue;
            }
        }
        if need_lengths(t.kind) {
            if !variable(input,file.codec,pipes[slot],t.kind,batch,col,start,n,count,ranges,ws) { return false; }
        } else if t.kind != STRUCT && !fixed(input,file.codec,pipes[slot],t,batch,col,start,n,count,options,ranges,ws) { return false; }
        if !w::restore(ws, saved) { return false; }
        start += n;
    }
    batch.columns[index] = col;
    if t.kind == MAP { batch.columns[index+1].length = binary::u32le(batch.bytes, col.offsets.offset+col.length*4); }
    return true;
}
// The C++ writer counts a child slot even for a null union, but omits
// that tag. Its reader consumes only the prefix addressed by non-null tags.
// Use the declared physical counts only when they account for exactly one
// slot per parent, and still validate the entire stream, including padding.
// https://github.com/apache/orc/blob/main/c%2B%2B/src/ColumnWriter.cc (UnionColumnWriter::add)
// https://github.com/apache/orc/blob/main/c%2B%2B/src/ColumnReader.cc (UnionColumnReader::nextInternal)
fn union_slots(parent: Pipeline&, declared: u64, active: i64, last: bool, ws: w::DecodeWorkspace&) -> i64, bool {
    var count = active;
    if declared > active as u64 {
        if declared - active as u64 > (parent.padding-parent.union_count) as u64 {
            return 0,bad(ws,0,"invalid ORC union child count");
        }
        count = declared as i64;
        parent.union_count += count-active;
    }
    if last && parent.union_count != 0 && parent.union_count != parent.padding {
        return 0,bad(ws,0,"incomplete ORC union child padding");
    }
    return count,true;
}
fn materialize(input: const u8[:], file: File&, batch: c::Batch&, options: Options, ws: w::DecodeWorkspace&) -> bool {
    let first = options.first_stripe;
    if first < 0 || first > file.stripes.len || options.stripe_count < -1 || options.stripe_count > file.stripes.len-first { return bad(ws, 0, "invalid ORC stripe range"); }
    let count = if options.schema_only { 0 } else if options.stripe_count < 0 { file.stripes.len-first } else { options.stripe_count };
    if options.row_group < -1 || (options.row_group >= 0 && (count != 1 || file.stride <= 0)) {
        return bad(ws,0,"ORC row-group selection requires one indexed stripe");
    }
    var ids: i64[>..<] = [];
    if !valid_zones(options.zones,ws) || !schema(file, batch, ids, options, ws) { return false; }
    var pipes: Pipeline[>..<] = [];
    for i in count {
        let stripe = file.stripes[first+i];
        var rows = stripe.rows;
        if options.row_group >= 0 {
            if rows == 0 || options.row_group > (rows-1)/file.stride { return bad(ws,stripe.offset,"ORC row group outside stripe"); }
            rows = min(file.stride,rows-options.row_group*file.stride);
        }
        batch.rows += rows;
        if !check_rows(ws, batch.rows) || !load_directory(input, file, stripe, pipes, ws, options.zones) { return false; }
        pipes[i*file.types.len].rows = rows;
    }
    for index, id in ids {
        if index >= 0 && !read_column(input, file, id, index, pipes, batch, options, ws) { return false; }
    }
    return c::validate(batch, input, ws);
}
