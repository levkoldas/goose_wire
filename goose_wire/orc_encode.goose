namespace goose_wire_orc;
import std;
import binary;
import integer;
import columnar;
import workspace;
import delimited_index;
import orc_common;
import orc_directory;
import orc_scalar;
import orc_stats;
import orc_schema;
import orc_rle;
import orc_pack;
import orc_bloom;
namespace w = goose_wire_workspace;
namespace c = goose_wire_columnar;
namespace wide = goose_wire_integer;

root struct Encoded {
    present: u8[>..<] = [], data: u8[>..<] = [], lengths: u8[>..<] = [],
    dictionary: u8[>..<] = [], secondary: u8[>..<] = [],
    bloom_bits: u8[>..<] = [],
    encoding: u8 = 0, entries: i64 = 0, stats: Aggregate = Aggregate {}
}
fn bounds(col: const c::Column&, offsets: const u8[:], row: i64) -> Span {
    if col.kind == c::Kind.FixedBinary || col.kind == c::Kind.FixedList { return Span { row*col.width, (row+1)*col.width }; }
    let large = large_kind(col.kind);
    return Span { c::offset_at(offsets,row,large), c::offset_at(offsets,row+1,large) };
}
fn selected_rows(batch: c::Batch&, source: const u8[:], plan: Plan&, id: i64, selected: i64[>..<]&, enc: Encoded&, ws: w::DecodeWorkspace&) -> bool {
    let node = plan.nodes[id];
    let parent = plan.nodes[node.parent];
    let col = batch.columns[node.column];
    let validity = c::view(batch,source,col.validity);
    var union = c::Column {};
    if parent.kind == UNION { union = batch.columns[parent.column]; }
    let tags = c::view(batch,source,union.data);
    let offsets = c::view(batch,source,union.offsets);
    let tag = if col.type_id < 0 { node.ordinal } else { col.type_id as i64 };
    var present: u8[>..<] = [];
    if !w::reserve_array(ws,parent.count as u64,8,0) || (col.null_count > 0 && !w::reserve(ws,c::bitmap_bytes(parent.count) as u64,0)) { return false; }
    var seen = 0;
    for i in parent.count {
        if !w::work(ws,1,i as u64) { return false; }
        var row = if node.parent == 0 { parent.start+i } else { plan.selections[parent.start+i] };
        if parent.kind == UNION {
            if tags[row] != tag { continue; }
            if union.kind == c::Kind.DenseUnion { row = c::offset_at(offsets,row,false); }
        }
        let valid = c::is_valid(validity,row);
        if col.null_count > 0 { push_msb(present,seen,valid); }
        if valid { selected.push(row); }
        seen++;
    }
    enc.stats.nulls = seen != selected.len;
    return !enc.stats.nulls || byte_encode(present,enc.present,ws);
}
// ORC dictionary entries must be in bytewise order. Sort row ordinals, not
// strings, then assign dictionary IDs in one pass over the sorted permutation.
fn sort_entries(data: const u8[:], spans: const Span[:], order: i64[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !w::reserve_array(ws,spans.len as u64,16,0) { return false; }
    for i in spans.len {
        if !w::work(ws,1,i as u64) { return false; }
        order.push(i);
    }
    var tmp: i64[>..<] = []; tmp.resize(spans.len,0);
    var run = 1;
    while run < spans.len {
        var start = 0;
        while start < spans.len {
            let middle = min(start+run,spans.len);
            let end = min(middle+run,spans.len);
            var left = start; var right = middle;
            for pos in start..end {
                if !w::work(ws,1,pos as u64) { return false; }
                var take_left = right == end;
                if left < middle && right < end {
                    let cmp, ok = goose_wire_delimited_index::compare(slice(data,spans[order[left]]),slice(data,spans[order[right]]),ws,0);
                    if !ok { return false; }
                    take_left = cmp <= 0;
                }
                if take_left { tmp[pos] = order[left]; left++; } else { tmp[pos] = order[right]; right++; }
            }
            start = end;
        }
        for i in spans.len {
            if !w::work(ws,1,i as u64) { return false; }
            order[i] = tmp[i];
        }
        run *= 2;
    }
    return true;
}
fn encode_strings(data: const u8[:], spans: const Span[:], mode: Strings, enc: Encoded&, ws: w::DecodeWorkspace&) -> bool {
    if !w::reserve_array(ws,spans.len as u64,8,0) { return false; }
    var sizes: i64[>..<] = [];
    let v2 = enc.encoding >= 2;
    if mode != Strings.Direct && spans.len > 0 {
        var order: i64[>..<] = [];
        if !sort_entries(data,spans,order,ws) || !w::reserve_array(ws,spans.len as u64,8,0) { return false; }
        var ids: i64[>..<] = []; ids.resize(spans.len,0);
        var previous = Span {};
        var distinct = 0;
        for row, i in order {
            let s = spans[row];
            let cmp, ok = goose_wire_delimited_index::compare(slice(data,s),slice(data,previous),ws,0);
            if !ok { return false; }
            if i == 0 || cmp != 0 { previous = s; order[distinct] = row; distinct++; }
            ids[row] = distinct-1;
        }
        if mode == Strings.Dictionary || distinct*10 <= spans.len*7 {
            enc.encoding++; enc.entries = distinct;
            if !int_encode(ids,false,v2,enc.data,ws) { return false; }
            for i in distinct {
                let s = spans[order[i]];
                if !scratch(enc.dictionary,slice(data,s),ws) { return false; }
                sizes.push(s.end-s.start);
            }
        }
    }
    if enc.entries == 0 {
        for s in spans {
            if !scratch(enc.data,slice(data,s),ws) { return false; }
            sizes.push(s.end-s.start);
        }
    }
    return int_encode(sizes,false,v2,enc.lengths,ws);
}
fn variable_encode(col: const c::Column&, offsets: const u8[:], data: const u8[:], rows: const i64[:],
                   k: u8, enc: Encoded&, opts: Options, plan: Plan&, ws: w::DecodeWorkspace&) -> bool {
    if list_type(k) {
        if !w::reserve_array(ws,rows.len as u64,8,0) { return false; }
        var sizes: i64[>..<] = [];
        var total_rows = 0;
        for row in rows {
            let span = bounds(col,offsets,row);
            let n = span.end-span.start;
            if !w::admit_extent(ws,total_rows as u64,n as u64,min(ws.limits.elements,0x7FFFFFFF),0,"ORC nested column length exceeded") ||
               !w::reserve_array(ws,n as u64,8,0) { return false; }
            observe(enc.stats,n); sizes.push(n); total_rows += n;
            for child in span.start..span.end {
                if !w::work(ws,1,child as u64) { return false; }
                plan.selections.push(child);
            }
        }
        return int_encode(sizes,false,opts.rle_v2,enc.lengths,ws);
    }
    var spans: Span[>..<] = [];
    if !w::reserve_array(ws,rows.len as u64,storage_size(Span {}),0) { return false; }
    for row in rows {
        let s = bounds(col,offsets,row);
        if !w::work(ws,1,row as u64) || !w::admit_extent(ws,0,(s.end-s.start) as u64,ws.limits.string_bytes,0,"ORC byte string exceeds limit") { return false; }
        if text_type(k) && !text_extremes(enc.stats,data,s,s,ws) { return false; }
        if enc.bloom_bits.len != 0 && !insert_bytes(enc.bloom_bits,slice(data,s),ws) { return false; }
        if (k == CHAR || k == VARCHAR) && !char_width(slice(data,s),col.width,row,ws) { return false; }
        observe(enc.stats,s.end-s.start); spans.push(s);
    }
    return encode_strings(data,spans,if text_type(k) { opts.strings } else { Strings.Direct },enc,ws);
}
fn primitive_encode(col: const c::Column&, data: const u8[:], rows: const i64[:], k: u8, enc: Encoded&, ws: w::DecodeWorkspace&) -> bool {
    let width = c::fixed_width(col.kind);
    var values: i64[>..<] = [];
    var extra: i64[>..<] = [];
    var bytes: u8[>..<] = [];
    let rle_data = integer_type(k) || clock_type(k);
    let item_bytes = if k == BOOLEAN || k == BYTE { 1 } else if k == FLOAT || k == DOUBLE { width }
                     else if clock_type(k) { 16 } else { 8 };
    if !w::reserve_array(ws,rows.len as u64,item_bytes as u64,0) { return false; }
    let limit = decimal_limit(if k == DECIMAL { col.precision } else { 0 });
    for row, i in rows {
        if !w::work(ws,1,row as u64) { return false; }
        if k == BOOLEAN {
            let bit = c::bit(data,row); push_msb(bytes,i,bit); observe(enc.stats,if bit { 1 } else { 0 });
            if enc.bloom_bits.len != 0 { bloom_insert(enc.bloom_bits,hash_long(if bit { 1 } else { 0 })); }
        } else if k == BYTE {
            bytes.push(data[row]); observe(enc.stats,data[row] as! i8);
            if enc.bloom_bits.len != 0 { bloom_insert(enc.bloom_bits,hash_long(data[row] as! i8)); }
        }
        else if k == FLOAT || k == DOUBLE {
            let first = row*width;
            enc.data.append(data[first..first+width]);
            let f = if k == FLOAT { binary::f32_of_bits(binary::u32le(data,first)) as f64 } else { binary::f64_of_bits(binary::u64le(data,first)) };
            observe_double(enc.stats,f);
            if enc.bloom_bits.len != 0 { bloom_insert(enc.bloom_bits,hash_long(binary::bits_of_f64(f) as! i64)); }
        } else if k == DECIMAL {
            var decimal = wide::Int128 { 0, 0 };
            if width == 16 {
                let v, ok = wide::read_i128le(data,row*16);
                if !ok { return bad(ws,row,"truncated ORC decimal"); }
                decimal = v;
            } else { decimal = wide::from_i64(signed_at(data,row,width)); }
            if !decimal_write(enc.data,decimal,limit,ws) { return false; }
            extra.push(col.scale); observe_decimal(enc.stats,decimal);
            if enc.bloom_bits.len != 0 && !insert_decimal(enc.bloom_bits,decimal,col.scale,ws) { return false; }
        } else if clock_type(k) {
            let value = signed_at(data,row,width);
            let secs, nanos = timestamp_parts(value,col.unit);
            let factor = ticks(col.unit);
            if factor == 1 && (secs < MIN_INT/1000 || secs > MAX_INT/1000) { return bad(ws,row,"ORC timestamp exceeds millisecond domain"); }
            let millis = if factor == 1 { secs*1000 } else { div_euclid(value,factor/1000) };
            clock_range(enc.stats,millis,nanos%1000000,millis,nanos%1000000);
            enc.stats.count++;
            if enc.bloom_bits.len != 0 { bloom_insert(enc.bloom_bits,hash_long(millis)); }
            let adjusted = secs < 0 && nanos > 999999;
            let seconds = if adjusted { secs+1 } else { secs };
            values.push(seconds - EPOCH);
            // Use Arrow's signed remainder when the adjusted second would
            // collide with a positive timestamp, or when restoring the floor
            // second would overflow Arrow's checked seconds * 1e9 before it
            // adds the fraction (AppendTimestampBatch and TimestampAppender).
            // https://github.com/apache/arrow/blob/main/cpp/src/arrow/adapters/orc/util.cc
            let signed_fraction = adjusted && (seconds == 0 || seconds == MIN_INT / 1000000000);
            extra.push(format_nanos(if signed_fraction { nanos - 1000000000 } else { nanos }));
        } else {
            let value = signed_at(data,row,width);
            values.push(value); observe(enc.stats,value);
            if enc.bloom_bits.len != 0 { bloom_insert(enc.bloom_bits,hash_long(value)); }
        }
    }
    if k == BOOLEAN || k == BYTE { return byte_encode(bytes,enc.data,ws); }
    if rle_data && !int_encode(values,true,enc.encoding >= 2,enc.data,ws) { return false; }
    return !need_secondary(k) || int_encode(extra,k == DECIMAL,enc.encoding >= 2,enc.secondary,ws);
}
fn encode_column(plan: Plan&, id: i64, batch: c::Batch&, source: const u8[:], enc: Encoded&, opts: Options, ws: w::DecodeWorkspace&) -> bool {
    let node = plan.nodes[id];
    if id == 0 { enc.stats.count = node.count; return true; }
    let col = batch.columns[node.column];
    let k = node.kind;
    let data = c::view(batch,source,col.data);
    let offsets = c::view(batch,source,col.offsets);
    var rows: i64[>..<] = [];
    if !selected_rows(batch,source,plan,id,rows,enc,ws) { return false; }
    if opts.bloom_filters && !list_type(k) && k != STRUCT && k != UNION && !bloom_init(enc.bloom_bits,rows.len,ws) { return false; }
    if uses_rle(k) && opts.rle_v2 { enc.encoding = 2; }
    let base = plan.selections.len;
    if need_lengths(k) {
        if !variable_encode(col,offsets,data,rows,k,enc,opts,plan,ws) { return false; }
    } else if k == STRUCT || k == UNION {
        if !w::reserve_array(ws,rows.len as u64,if k == STRUCT { 8 } else { 9 },0) { return false; }
        var codes: u8[256] = [0;256];
        var tags: u8[>..<] = [];
        if k == UNION {
            var child = node.first;
            while child >= 0 {
                let entry = plan.nodes[child];
                let tag = batch.columns[entry.column].type_id;
                codes[if tag < 0 { entry.ordinal } else { tag as i64 }] = entry.ordinal as u8;
                child = entry.next;
            }
        }
        for row in rows {
            if !w::work(ws,1,row as u64) { return false; }
            if k == UNION { tags.push(codes[data[row]]); }
            plan.selections.push(row);
        }
        enc.stats.count = rows.len;
        if k == UNION && !byte_encode(tags,enc.data,ws) { return false; }
    } else if !primitive_encode(col,data,rows,k,enc,ws) { return false; }
    plan.nodes[id].start = base;
    plan.nodes[id].count = plan.selections.len-base;
    return true;
}
