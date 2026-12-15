namespace goose_wire_orc;
import std;
import workspace;
import orc_common;
import orc_directory;
import orc_compression;
import orc_streams;
import orc_rle;
namespace w = goose_wire_workspace;

// https://orc.apache.org/specification/ORCv1/#row-group-index
// A position records buffered literals, not necessarily a single run: a
// writer can move trailing literals to a repeat run after recording a seek.
// https://github.com/apache/orc/blob/main/java/core/src/java/org/apache/orc/impl/RunLengthIntegerReaderV2.java
struct Window { begin: Seek = Seek {}, end: Seek = Seek {} }
struct Cut { boundary: i64 = 0, tail: i64 = 0, prefix: i64 = 0, bit: i64 = 0 }
// A count of non-null values is a physical slot count only for a
// child with no nulls of its own. Never retain spans into a group buffer.
fn physical_count(stats: const Statistics&) -> u64 {
    return if stats.has_count && !stats.has_null { stats.count } else { 0 };
}
fn windows(input: const u8[:], file: File&, stripe: Stripe, pipe: const Pipeline&, kind: u8,
           group: i64, dst: Window[:], declared: u64&, ws: w::DecodeWorkspace&) -> bool {
    let mark = w::mark(ws);
    defer { w::restore(ws,mark); }
    let span = pipe.streams[ROW_INDEX];
    if span.start == 0 && kind == STRUCT && pipe.streams[PRESENT].start == 0 { return true; }
    var buffer: u8[>..<] = [];
    var groups: RowGroup[>..<] = [];
    let data, ok = stream(input,span,file.codec,buffer,ws);
    if !ok || !read_groups(data,stripe,pipe,kind,file.codec,file.stride,group,groups,ws) { return false; }
    if groups.len == 0 { return bad(ws,stripe.offset,"missing ORC row group positions"); }
    declared = physical_count(groups[0].stats);
    for i in 3 {
        let start = groups[0].seeks[i];
        if start.stream_kind < 0 { continue; }
        var end = Seek { stream_kind: start.stream_kind, file_offset: pipe.streams[start.stream_kind].end };
        if groups.len > 1 { end = groups[1].seeks[i]; }
        dst[i] = Window { start,end };
    }
    return true;
}
fn open_window(input: const u8[:], span: Span, window: Window, codec: Codec, buffer: u8[>..<]&, ws: w::DecodeWorkspace&) -> const u8[:], Cut, bool {
    if window.begin.stream_kind < 0 {
        let data, ok = stream(input,span,codec,buffer,ws);
        return data,Cut { boundary: data.len },ok;
    }
    let start = window.begin;
    let end = window.end;
    let extra = end.run_skip + (if end.bit_skip == 0 { 0 } else { 1 });
    var cut = Cut { tail: extra, prefix: start.run_skip, bit: start.bit_skip };
    if codec.kind == NONE {
        cut.boundary = end.file_offset-start.file_offset;
        let limit = if extra == 0 { end.file_offset } else { span.end };
        return input[start.file_offset..limit],cut,true;
    }
    var at = start.file_offset;
    // Before the last, possibly partial, run, a complete run costs at
    // most 28 bytes/value (patched base: 4 header + 8 base + 8 data + 8
    // patch). The last run needs at most 12 + 512*8 + 31*8 bytes.
    let lookahead = if extra == 0 { 0 } else { (extra-1)*28 + 4356 };
    var boundary = -1;
    while at < span.end {
        if at == end.file_offset {
            if end.uncompressed_skip > MAX_INT-buffer.len { return input[..0],cut,malformed(ws,at); }
            boundary = buffer.len + end.uncompressed_skip;
        }
        if boundary >= 0 && buffer.len-boundary >= lookahead { break; }
        if at > end.file_offset && boundary < 0 { return input[..0],cut,bad(ws,at,"ORC seek is not a chunk boundary"); }
        if span.end-at < 3 { return input[..0],cut,bad(ws,at,"short ORC block header"); }
        let size = (input[at] >> 1) | (input[at+1] as i64 << 7) | (input[at+2] as i64 << 15);
        if size > span.end-at-3 { return input[..0],cut,bad(ws,at,"ORC seek outside stream"); }
        let before = buffer.len;
        if !expand_stream(input[at..at+size+3],codec,buffer,ws) { return input[..0],cut,false; }
        if (at == start.file_offset && start.uncompressed_skip > buffer.len-before) ||
           (at == end.file_offset && end.uncompressed_skip > buffer.len-before) { return input[..0],cut,bad(ws,at,"ORC seek outside inflated block"); }
        at += size+3;
    }
    if end.file_offset == span.end { boundary = buffer.len; }
    if boundary < start.uncompressed_skip || boundary > buffer.len { return input[..0],cut,bad(ws,at,"invalid ORC compressed window"); }
    cut.boundary = boundary-start.uncompressed_skip;
    let limit = if extra == 0 { boundary } else { buffer.len };
    return buffer[start.uncompressed_skip..limit],cut,true;
}
fn decode_bytes(data: const u8[:], cut: Cut, count: i64, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let n = count + cut.prefix - cut.tail;
    if n < 0 { return rle_error(ws,cut.boundary); }
    if !byte_decode(data[..cut.boundary],n,out,ws) { return false; }
    if cut.tail == 0 { return true; }
    if !w::reserve(ws,cut.tail as u64,0) || !w::work(ws,cut.tail as u64,0) { return false; }
    var at = cut.boundary;
    while out.len < n+cut.tail {
        if data.len-at < 2 { return rle_error(ws,at); }
        let head = data[at] as i64; at++;
        let run = if head < 128 { head+3 } else { 256-head };
        let take = min(run,n+cut.tail-out.len);
        if head < 128 { out.resize(out.len+take,data[at]); at++; }
        else {
            if run > data.len-at { return rle_error(ws,at); }
            out.append(data[at..at+take]); at += run;
        }
    }
    return true;
}
fn decode_ints(data: const u8[:], cut: Cut, count: i64, signed: bool, v2: bool, out: i64[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    // Charge physical RLE overlap as scratch, not as extra logical rows.
    if !check_rows(ws,count) { return false; }
    let n = count + cut.prefix - cut.tail;
    if n < 0 { return rle_error(ws,cut.boundary); }
    if !int_decode(data[..cut.boundary],n,signed,v2,out,ws) { return false; }
    if cut.tail == 0 { return true; }
    var at = cut.boundary;
    let room = if v2 { 512 } else { 130 };
    let capacity = (cut.tail-1+room) as u64;
    if !w::reserve_array(ws,capacity,8,0) || !w::work(ws,capacity,0) { return false; }
    while out.len < n+cut.tail {
        if at == data.len { return rle_error(ws,at); }
        if v2 { if !run_v2(data,at,room,signed,out,ws) { return false; } }
        else if !run_v1(data,at,room,signed,out,ws) { return false; }
    }
    return true;
}
