import std;
import binary;
import columnar;
import orc;
import workspace;
import model;
namespace o = goose_wire_orc;
namespace w = goose_wire_workspace;
namespace c = goose_wire_columnar;

fn spec_runs() {
    var ws = w::DecodeWorkspace {};
    assert(w::begin(ws, goose_wire_model::Format.ORC, ws.limits, 0));
    // Apache ORCv1 worked examples, not bytes from the writer under test.
    let patched: u8[26] = [0x8e,0x13,0x2b,0x21,7,0xd0,0x1e,0,0x14,0x70,0x28,0x32,0x3c,0x46,0x50,0x5a,0x64,0x6e,0x78,0x82,0x8c,0x96,0xa0,0xaa,0xb4,0xbe];
    var bytes: u8[>..<] = []; bytes.append(patched); bytes.append([0xfc,0xe8]);
    var values: i64[>..<] = [];
    assert(o::int_decode(bytes, 20, false, true, values, ws));
    assert(values[3] == 1000000 && values[0] == 2030 && values[19] == 2190);
    values.resize(0,0);
    assert(o::int_decode([0xc6,9,2,2,0x22,0x42,0x42,0x46], 10, false, true, values, ws));
    assert(values[2] == 5 && values[9] == 29);
    values.resize(0,0);
    assert(o::int_decode([0x61,0xff,0x64], 100, false, false, values, ws));
    assert(values[0] == 100 && values[99] == 1);
    // A 64-bit magnitude is valid when the resulting signed value fits.
    values.resize(0,0);
    assert(o::int_decode([0xfe,2,3,2,128,0,0,0,0,0,0,0],3,true,true,values,ws));
    assert(values[0] == -2 && values[1] == -1 && values[2] == o::MAX_INT);
    values.resize(0,0);
    assert(o::int_decode([0xfe,2,2,1,128,0,0,0,0,0,0,0],3,true,true,values,ws));
    assert(values[0] == 1 && values[1] == 0 && values[2] == o::MIN_INT);
    values.resize(0,0);
    for i in 1025 { values.push(if i == 510 { 1000000 } else { (i % 17) - 5 }); }
    values.push(o::MIN_INT); values.push(o::MAX_INT);
    for v2 in [false,true] {
        bytes.resize(0,0);
        assert(o::int_encode(values, true, v2, bytes, ws));
        var decoded: i64[>..<] = [];
        assert(o::int_decode(bytes, values.len, true, v2, decoded, ws));
        for i in values.len { assert(decoded[i] == values[i]); }
    }
    values.resize(0,0);
    assert(!o::int_decode([0xfe,2,3,2,128,0,0,0,0,0,0,1],3,true,true,values,ws));
    values.resize(0,0);
    assert(w::reset(ws) && w::begin(ws,goose_wire_model::Format.ORC,ws.limits,0));
    assert(!o::int_decode([0xc2,2,0,0,64],3,true,true,values,ws));
}
fn fixture(batch: c::Batch&) {
    batch.rows = 5;
    batch.bytes.append("nsx");
    batch.bytes.push(29);
    var data: u8[>..] = [];
    for v in [7,0,-9,7,20,0,1,1,2,3,4] { binary::write_i32le(data,v as i32); }
    batch.bytes.append(data);
    batch.bytes.append("abba");
    batch.columns.push(c::Column { name: c::Buffer {0,1}, kind: c::Kind.I32, length: 5, null_count: 1,
        validity: c::Buffer {3,1}, data: c::Buffer {4,20} });
    batch.columns.push(c::Column { name: c::Buffer {1,1}, kind: c::Kind.Utf8, length: 5, null_count: 1,
        validity: c::Buffer {3,1}, offsets: c::Buffer {24,24}, data: c::Buffer {48,4} });
    batch.metadata.push(c::Metadata { -1,c::Buffer {2,1},c::Buffer {48,4} });
}
fn check_codec(codec: u8, v2: bool) {
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {}; fixture(batch);
    var bytes: u8[>..<] = [47];
    let opts = o::Options { compression: codec, block_size: 128, stripe_rows: 3, bloom_filters: true, strings: o::Strings.Dictionary, rle_v2: v2 };
    assert(o::write_batch(batch,[],bytes,ws,opts));
    assert(ws.state == goose_wire_model::State.Complete && ws.accounting.scratch_bytes == 0 && ws.accounting.output_bytes == (bytes.len-1) as u64);
    let input = bytes[1..];
    var file = o::File {};
    assert(w::reset(ws) && o::inspect(input,file,ws));
    assert(file.rows == 5 && file.stripes.len == 2 && file.stripes[1].first_row == 3 && file.types.len == 3);
    assert(file.statistics[1].count == 4 && file.statistics[1].has_null && file.statistics[1].minimum == -9 && file.statistics[1].maximum == 20);
    assert(file.statistics[1].sum == 25 && file.stripe_statistics[4].sum == 27);
    assert(o::slice(file.tail,file.statistics[2].lower) == "a" && o::slice(file.tail,file.statistics[2].upper) == "b");
    var index = o::Index {};
    assert(w::reset(ws) && o::read_index(input,0,2,index,ws));
    assert(index.groups.len == 1 && index.groups[0].stats.count == 2 && index.pipeline.dictionary == 2);
    assert(index.groups[0].positions.len == (if codec == o::NONE { 5 } else { 7 }));
    assert(index.groups[0].bloom_hashes == 7);
    let h, hashed = o::hash_bytes("a",ws);
    assert(hashed && o::may_contain_hash(index,0,h));
    assert(w::reset(ws) && o::read_index(input,0,1,index,ws));
    assert(o::may_contain_long(index,0,-9) && o::may_contain_long(index,0,7));
    assert(!o::may_contain_long(index,0,2) && !o::may_contain_long(index,0,25));
    var result = c::Batch {};
    assert(w::reset(ws) && o::read_batch(input,result,ws));
    assert(result.rows == 5 && result.columns.len == 2 && result.metadata.len == 1);
    assert(c::view(result,[],result.metadata[0].value) == "abba");
    for col, i in result.columns {
        assert(col.null_count == 1 && c::view(result,[],col.validity)[0] == 29);
        assert(c::view(result,[],col.data) == c::view(batch,[],batch.columns[i].data));
        assert(c::view(result,[],col.offsets) == c::view(batch,[],batch.columns[i].offsets));
    }
    assert(ws.accounting.scratch_bytes == 0);
    var cursor = 0;
    let projection: i64[1] = [1];
    for i in 3 {
        assert(w::reset(ws));
        let got, ok = o::next_batch(input,cursor,result,ws,o::Options {projection: projection});
        assert(ok && got == (i < 2));
        if got { assert(result.columns.len == 1 && c::view(result,[],result.columns[0].data) == (if i == 0 { "ab" } else { "ba" })); }
    }
    assert(cursor == 2 && result.rows == 2);
    assert(w::reset(ws) && o::read_batch(input,result,ws,o::Options {schema_only:true}));
    assert(result.rows == 0 && result.columns.len == 2 && result.columns[1].offsets.length == 4);
    var seen = 0;
    assert(w::reset(ws) && o::scan(input,seen,ws,o::Options {projection:projection},visit));
    assert(seen == 5 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && o::read_batch(input,result,ws,o::Options {first_stripe:1,stripe_count:1,row_group:0}));
    assert(result.rows == 2 && c::view(result,[],result.columns[1].data) == "ba");
    assert(w::reset(ws) && !o::read_batch(input,result,ws,o::Options {stripe_count:1,row_group:1}));
    assert(result.rows == 2 && c::view(result,[],result.columns[1].data) == "ba");
}
fn visit(seen: i64&, stripe: i64, batch: c::Batch&, input: const u8[:]) -> bool {
    assert(batch.columns.len == 1 && c::view(batch,input,batch.columns[0].name) == "s");
    assert(batch.rows == (if stripe == 0 { 3 } else { 2 }));
    seen += batch.rows;
    return true;
}
fn failures() {
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {}; fixture(batch);
    var bytes: u8[>..<] = [5];
    ws.limits.output_bytes = 4;
    assert(!o::write_batch(batch,[],bytes,ws) && bytes.len == 1 && bytes[0] == 5);
    assert(ws.accounting.scratch_bytes == 0 && w::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    bytes.resize(0,0);
    assert(o::write_batch(batch,[],bytes,ws));
    var result = c::Batch {};
    assert(w::reset(ws)); ws.limits.result_bytes = 32;
    assert(!o::read_batch(bytes,result,ws) && result.columns.len == 0 && result.bytes.len == 0);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    ws.limits = goose_wire_model::Limits {};
    assert(w::reset(ws) && w::configure_test_cancellation_probe(ws,20));
    assert(!o::read_batch(bytes,result,ws) && ws.state == goose_wire_model::State.Cancelled);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    var info = o::Index {};
    assert(w::reset(ws) && o::read_index(bytes,0,1,info,ws));
    let index_start = info.pipeline.streams[o::ROW_INDEX].start;
    let saved = bytes[index_start];
    bytes[index_start] = 0;
    assert(w::reset(ws) && !o::read_index(bytes,0,1,info,ws));
    assert(info.groups.len == 1 && info.groups[0].stats.sum == 25 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && !o::read_batch(bytes,result,ws,o::Options {row_group:0}));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    bytes[index_start] = saved;
    bytes[info.pipeline.streams[o::DATA].start] = 0xff;
    assert(w::reset(ws) && !o::read_batch(bytes,result,ws));
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    let projection: i64[1] = [1];
    assert(w::reset(ws) && o::read_batch(bytes,result,ws,o::Options {projection:projection}));
    assert(result.rows == 5 && !result.columns[0].data.external && c::view(result,[],result.columns[0].data) == "abba");
    assert(w::reset(ws) && !o::read_batch(bytes[..bytes.len-1],result,ws) && result.rows == 5);
}
fn direct_views() {
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {}; fixture(batch);
    batch.columns.push(c::Column {kind:c::Kind.F32,name:c::Buffer {2,1},length:5,data:c::Buffer {batch.bytes.len,20}});
    for i in 5 { batch.bytes.append([0,0,0x80,0x3F]); }
    var bytes: u8[>..<] = [];
    assert(o::write_batch(batch,[],bytes,ws,o::Options {strings:o::Strings.Direct}));
    var result = c::Batch {};
    for group in [-1,0] {
        assert(w::reset(ws) && o::read_batch(bytes,result,ws,o::Options {row_group:group}));
        for i in [1,2] {
            let span = result.columns[i].data;
            assert(span.external && c::view(result,bytes,span) == c::view(batch,[],batch.columns[i].data));
        }
    }
}
fn union_domain() {
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {};
    batch.rows = 2;
    batch.bytes.append([255,128,42,17]);
    batch.columns.push(c::Column { kind: c::Kind.SparseUnion, length: 2, data: c::Buffer {0,2} });
    for tag in 256 {
        batch.columns.push(c::Column { kind: c::Kind.I8, parent: 0, length: 2, data: c::Buffer {2,2}, type_id: tag as i32 });
    }
    var bytes: u8[>..<] = [];
    assert(o::write_batch(batch,[],bytes,ws,o::Options {indexes:false}));
    var result = c::Batch {};
    assert(w::reset(ws) && o::read_batch(bytes,result,ws));
    assert(c::view(result,[],result.columns[0].data) == batch.bytes[..2]);
    assert(result.columns[256].type_id == 255 && result.columns[256].null_count == 1);
    assert(c::view(result,[],result.columns[256].data)[0] == 42);
    assert(c::view(result,[],result.columns[129].data)[1] == 17);
}
fn clock_edges() {
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {};
    var ticks: u8[>..] = [];
    for v in [o::MIN_INT,-2100000003,-500000000,-1,0,1,500000000,o::MAX_INT] { binary::write_i64le(ticks,v); }
    batch.rows = 8;
    batch.columns.push(c::Column {kind:c::Kind.Timestamp, length:8, data:c::Buffer {0,ticks.len,true}, unit:c::TimeUnit.Nanosecond});
    var bytes: u8[>..<] = [];
    assert(o::write_batch(batch,ticks,bytes,ws));
    // Arrow checks the whole seconds product before adding nanoseconds.
    var index = o::Index {};
    assert(w::reset(ws) && o::read_index(bytes,0,1,index,ws));
    var seconds: i64[>..<] = [];
    var fractions: i64[>..<] = [];
    assert(w::reset(ws) && w::begin(ws,goose_wire_model::Format.ORC,ws.limits,0));
    assert(o::int_decode(o::slice(bytes,index.pipeline.streams[o::DATA]),8,true,true,seconds,ws));
    assert(o::int_decode(o::slice(bytes,index.pipeline.streams[o::SECONDARY]),8,false,true,fractions,ws));
    assert(seconds[0]+o::EPOCH == -9223372036 && fractions[0] == -854775808*8);
    var result = c::Batch {};
    assert(w::reset(ws) && o::read_batch(bytes,result,ws));
    assert(c::view(result,[],result.columns[0].data) == ticks);
    assert(w::reset(ws) && !o::read_batch(bytes,result,ws,o::Options {timestamp_unit:c::TimeUnit.Millisecond}));
    assert(c::view(result,[],result.columns[0].data) == ticks);
    let transitions: o::Transition[1] = [o::Transition {o::EPOCH+3600,7200}];
    let zones: o::Zone[1] = [o::Zone {"Test/Wall",3600,transitions}];
    assert(w::reset(ws));
    let value, ok = o::timestamp_read(7200,0,0,o::Options {timestamp_unit:c::TimeUnit.Second,zones:zones},ws);
    assert(ok && value == o::EPOCH+10800);
}
fn split_seek() {
    // Two groups of two rows. Both encoders had two literals buffered at
    // the second group's checkpoint, then moved the last into a repeat.
    // Root and byte encodings use the omitted DIRECT proto2 default.
    var input: u8[>..<] = [];
    input.append("ORC");
    for i in 2 { input.append([10,4,10,2,0,0,10,4,10,2,0,2]); }
    input.append([255,7,0,11,0x40,0,0,0,22]);
    input.append([10,6,8,6,16,1,24,12,10,6,8,6,16,2,24,12]);
    input.append([10,6,8,1,16,1,24,4,10,6,8,1,16,2,24,5]);
    input.append([18,0,18,0,18,2,8,2]);
    input.append([26,10,8,3,16,24,24,9,32,40,40,4]);
    input.append([34,12,8,12,18,2,1,2,26,1,97,26,1,98,34,2,8,1,34,2,8,3,48,4,64,2]);
    input.append([8,38,16,0,4]);
    var ws = w::DecodeWorkspace {};
    var out = c::Batch {};
    for group in 2 {
        assert(w::reset(ws) && o::read_batch(input,out,ws,o::Options {row_group:group}));
        assert(out.rows == 2 && out.columns.len == 2);
        let bytes = c::view(out,input,out.columns[0].data);
        let ints = c::view(out,input,out.columns[1].data);
        assert(bytes[0] == (if group == 0 { 7 } else { 11 }) && bytes[1] == 11);
        assert(binary::u32le(ints,0) == (if group == 0 { 0 } else { 11 }) && binary::u32le(ints,4) == 11);
    }
    var index = o::Index {};
    input[8] = 1;
    assert(w::reset(ws) && !o::read_index(input,0,1,index,ws));
    input[8] = 0; input[13] = 4;
    assert(w::reset(ws) && !o::read_index(input,0,1,index,ws));
    assert(w::reset(ws) && w::begin(ws,goose_wire_model::Format.ORC,ws.limits,0));
    var values: i64[>..<] = [];
    assert(o::decode_ints([255,7,0,1,9],o::Cut {tail:2},2,false,false,values,ws));
    assert(values[0] == 7 && values[1] == 9);
}
fn optional_kind() {
    // Omitted proto2 enum fields: BOOLEAN type, PRESENT stream, DIRECT
    // encoding. The logical values are true, null, false.
    var bytes: u8[>..<] = [];
    bytes.append("ORC");
    bytes.append([255,160,255,128]);
    bytes.append([10,4,16,1,24,2,10,6,8,1,16,1,24,2,18,0,18,0]);
    bytes.append([26,10,8,3,16,0,24,4,32,18,40,3,34,8,8,12,18,1,1,26,1,97,34,0,48,3]);
    bytes.append([8,26,16,0,4]);
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {};
    assert(o::read_batch(bytes,batch,ws));
    assert(batch.rows == 3 && batch.columns[0].kind == c::Kind.Bool);
    assert(c::view(batch,bytes,batch.columns[0].validity)[0] == 5);
    assert(c::view(batch,bytes,batch.columns[0].data)[0] == 1);
}
fn retained_results() {
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {}; fixture(batch);
    var bytes: u8[>..<] = [];
    assert(o::write_batch(batch,[],bytes,ws,o::Options {stripe_rows:3}));
    let projection: i64[1] = [1];
    let opts = o::Options {projection:projection};
    let baseline: u64 = 1048576;
    ws.limits.scratch_bytes = 65536;
    var seen = 0;
    assert(w::reset(ws) && w::reserve_result(ws,baseline,0) && o::scan(bytes,seen,ws,opts,visit));
    assert(seen == 5 && ws.accounting.result_bytes == baseline);
    assert(w::reset(ws) && w::reserve_result(ws,baseline,0) && o::read_batch(bytes,batch,ws,opts));
    assert(batch.rows == 5 && ws.accounting.result_bytes > baseline);
    ws.limits.result_bytes = baseline+2;
    assert(w::reset(ws) && w::reserve_result(ws,baseline,0) && !o::read_batch(bytes,batch,ws,opts));
    assert(ws.accounting.result_bytes == baseline && c::view(batch,bytes,batch.columns[0].data) == "abba");
    assert(w::reset(ws) && w::reserve_result(ws,baseline,0) && !o::scan(bytes,seen,ws,opts,visit));
    assert(ws.accounting.result_bytes == baseline && seen == 5);
}
fn precise_statistics() {
    var ws = w::DecodeWorkspace {};
    // Arrow -2100000003 ns: -2100 ms plus -3 ns, biased by one on wire.
    let raw: u8[16] = [74,14,40,254,255,255,255,255,255,255,255,255,1,24,231,32];
    assert(w::begin(ws,goose_wire_model::Format.ORC,ws.limits,0));
    let stat, ok = o::parse_stats(raw,o::Span {0,raw.len},ws);
    assert(ok && stat.minimum == -2101 && stat.minimum_nanos == 999997);
    assert(w::reset(ws));
    var batch = c::Batch {};
    batch.rows = 4;
    var data: u8[>..] = [];
    for v in [99,101,8,999999] { binary::write_i64le(data,v); }
    batch.columns.push(c::Column {kind:c::Kind.Timestamp,length:4,data:c::Buffer {0,data.len,true},unit:c::TimeUnit.Nanosecond});
    var bytes: u8[>..<] = [];
    assert(o::write_batch(batch,data,bytes,ws,o::Options {stripe_rows:2}));
    var file = o::File {};
    assert(w::reset(ws) && o::inspect(bytes,file,ws));
    assert(file.statistics[1].minimum_nanos == 8 && file.statistics[1].maximum_nanos == 999999);
    assert(file.stripe_statistics[1].minimum_nanos == 99 && file.stripe_statistics[1].maximum_nanos == 101);
    assert(file.stripe_statistics[3].maximum_nanos == 999999);
    var millis: u8[>..] = [];
    for v in [o::MIN_INT,-1,0,o::MAX_INT] { binary::write_i64le(millis,v); }
    batch.columns[0].unit = c::TimeUnit.Millisecond;
    bytes.resize(0,0);
    assert(w::reset(ws) && o::write_batch(batch,millis,bytes,ws));
    assert(w::reset(ws) && o::inspect(bytes,file,ws));
    assert(file.statistics[1].minimum == o::MIN_INT && file.statistics[1].maximum == o::MAX_INT);
    assert(w::reset(ws) && o::read_batch(bytes,batch,ws,o::Options {timestamp_unit:c::TimeUnit.Millisecond}));
    assert(c::view(batch,bytes,batch.columns[0].data) == millis);
    c::clear(batch); batch.rows = 1;
    var text: u8[>..<] = [0,0,0,0,2,4,0,0];
    text.resize(1031,97); text.append("世");
    batch.columns.push(c::Column {kind:c::Kind.Utf8,length:1,offsets:c::Buffer {0,8,true},data:c::Buffer {8,1026,true}});
    bytes.resize(0,0);
    assert(w::reset(ws) && o::write_batch(batch,text,bytes,ws));
    assert(w::reset(ws) && o::inspect(bytes,file,ws));
    let s = file.statistics[1];
    assert(s.present == 56 && s.sum == 1026);
    assert(o::slice(file.tail,s.lower) == text[8..1031]);
    let upper = o::slice(file.tail,s.upper);
    assert(upper.len == 1023 && upper[..1022] == text[8..1030] && upper[1022] == 98);
}
fn compressed_limit(kind: u8, chunk: const u8[:]) {
    var ws = w::DecodeWorkspace {};
    let raw: u8[256] = [42;256];
    var bytes: u8[>..<] = [3,0,0,17];
    bytes.append(chunk);
    var out: u8[>..<] = [];
    assert(w::begin(ws,goose_wire_model::Format.ORC,ws.limits,0));
    assert(o::expand_stream(bytes,o::Codec {kind,256},out,ws) && out[0] == 17 && out[1..] == raw);
    out.resize(0,0);
    assert(w::reset(ws) && w::begin(ws,goose_wire_model::Format.ORC,ws.limits,0));
    // Header fits but the second block inflates beyond the declared cap.
    assert(!o::expand_stream(bytes,o::Codec {kind,64},out,ws));
    assert(out.len == 1 && out[0] == 17 && ws.accounting.scratch_bytes == 1);
}
fn indexed_union() {
    // Apache C++ consumes a physical child slot for each null union. Group
    // starts address the padded stream, but only non-null tags select values.
    var bytes: u8[>..<] = [];
    bytes.append("ORC");
    bytes.append([10,13,10,5,0,0,0,0,0,18,4,8,1,80,1,10,13,10,5,0,0,2,0,1,18,4,8,1,80,1]);
    bytes.append([10,10,10,2,0,0,18,4,8,2,80,0,10,10,10,2,0,2,18,4,8,2,80,0]);
    bytes.append([255,80,254,0,0,252,7,1,9,2]);
    bytes.append([10,6,8,6,16,1,24,30,10,6,8,6,16,2,24,24,10,6,8,0,16,1,24,2]);
    bytes.append([10,6,8,1,16,1,24,3,10,6,8,1,16,2,24,5,18,0,18,0,18,0]);
    bytes.append([26,10,8,3,16,54,24,10,32,46,40,4,34,8,8,12,18,1,1,26,1,97,34,5,8,13,18,1,2,34,2,8,1,48,4,64,2,72,1]);
    bytes.append([8,39,16,0,4]);
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {};
    for group in 2 {
        assert(w::reset(ws) && o::read_batch(bytes,batch,ws,o::Options {row_group:group}));
        assert(batch.rows == 2 && batch.columns[0].null_count == 1 && batch.columns[1].null_count == 1);
        assert(c::view(batch,bytes,batch.columns[1].validity)[0] == 2);
        assert(c::view(batch,bytes,batch.columns[1].data)[1] == 7+2*group);
    }
    bytes[42] = 3;
    assert(w::reset(ws) && !o::read_batch(bytes,batch,ws,o::Options {row_group:0}));
    assert(batch.rows == 2 && c::view(batch,bytes,batch.columns[1].data)[1] == 9);
}
fn masked_union_projection() {
    // struct<a:tinyint,b:struct<c:uniontype<tinyint>>> with stride two.
    // Each group has a null b, one PRESENT bit for c and two physical
    // child values. PyORC reads the non-null prefix from each seek point.
    var bytes: u8[>..<] = [];
    bytes.append("ORC");
    bytes.append([10,11,10,3,0,0,0,18,4,8,1,80,1,10,11,10,3,0,0,2,18,4,8,1,80,1]);
    bytes.append([10,13,10,5,0,0,0,0,0,18,4,8,1,80,1,10,13,10,5,0,0,1,0,1,18,4,8,1,80,1]);
    bytes.append([10,10,10,2,0,0,18,4,8,2,80,0,10,10,10,2,0,2,18,4,8,2,80,0]);
    bytes.append([1,42,255,80,255,192,254,0,0,252,7,1,9,2]);
    bytes.append([10,6,8,6,16,2,24,26,10,6,8,6,16,3,24,30,10,6,8,6,16,4,24,24]);
    bytes.append([10,6,8,1,16,1,24,2,10,6,8,0,16,2,24,2,10,6,8,0,16,3,24,2,10,6,8,1,16,3,24,3,10,6,8,1,16,4,24,5]);
    for i in 5 { bytes.append([18,2,8,0]); }
    bytes.append([10,30,10,4,8,4,80,0,10,4,8,4,80,0,10,4,8,2,80,1,10,4,8,2,80,1,10,4,8,4,80,0]);
    bytes.append([26,10,8,3,16,80,24,14,32,84,40,4,34,12,8,12,18,2,1,2,26,1,97,26,1,98,34,2,8,1]);
    bytes.append([34,8,8,12,18,1,3,26,1,99,34,5,8,13,18,1,4,34,2,8,1,48,4,64,2,72,1,8,57,16,0,40,32,6]);
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {};
    let fields: i64[1] = [1];
    for group in [-1,0,1] {
        assert(w::reset(ws) && o::read_batch(bytes,batch,ws,o::Options {row_group:group,projection:fields}));
        assert(batch.rows == (if group < 0 { 4 } else { 2 }) && batch.columns.len == 3);
        for col in batch.columns {
            assert(c::view(batch,bytes,col.validity)[0] == (if group < 0 { 10 } else { 2 }));
        }
        let values = c::view(batch,bytes,batch.columns[2].data);
        assert(values[1] == (if group == 1 { 9 } else { 7 }));
        if group < 0 { assert(values[3] == 1); }
    }
}
fn nested_union_padding() {
    // PyORC reads [(([1.0], None),), (None,)]. The null union has a
    // physical struct slot containing two more floats and the byte 91.
    var bytes: u8[>..<] = [];
    bytes.append("ORC");
    bytes.append([10,0,10,7,10,5,0,0,0,0,0,10,6,18,4,8,2,80,0,10,4,10,2,0,0,10,3,10,1,0,10,7,10,5,0,0,0,0,0]);
    bytes.append([255,128,255,0,254,1,2,0,0,128,63,0,0,0,64,0,0,64,64,255,64,255,91]);
    bytes.append([10,6,8,6,16,0,24,2,10,6,8,6,16,1,24,9,10,6,8,6,16,2,24,8]);
    bytes.append([10,6,8,6,16,3,24,6,10,6,8,6,16,4,24,5,10,6,8,6,16,5,24,9]);
    bytes.append([10,6,8,0,16,1,24,2,10,6,8,1,16,1,24,2,10,6,8,2,16,3,24,3]);
    bytes.append([10,6,8,1,16,4,24,12,10,6,8,0,16,5,24,2,10,6,8,1,16,5,24,2,18,0,18,0,18,0,18,0,18,0,18,0]);
    bytes.append([10,16,10,0,10,0,10,4,8,2,80,0,10,0,10,0,10,0]);
    bytes.append([26,10,8,3,16,39,24,23,32,108,40,2,34,8,8,12,18,1,1,26,1,97,34,5,8,13,18,1,2]);
    bytes.append([34,12,8,12,18,2,3,5,26,1,108,26,1,120,34,5,8,10,18,1,4,34,2,8,5,34,2,8,1,48,2,64,2,72,1]);
    bytes.append([8,64,16,0,40,18,6]);
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {};
    for group in [-1,0] {
        assert(w::reset(ws) && o::read_batch(bytes,batch,ws,o::Options {row_group:group}));
        assert(batch.rows == 2 && batch.columns[0].null_count == 1 && batch.columns[4].null_count == 2);
        let floats = batch.columns[3];
        assert(floats.length == 1 && floats.data.length == 4 && floats.data.external);
        assert(binary::u32le(c::view(batch,bytes,floats.data),0) == 0x3F800000);
    }
}
fn nested_projection() {
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {};
    var result = c::Batch {};
    var bytes: u8[>..<] = [];
    ws.limits.members = 0;
    assert(o::write_batch(batch,[],bytes,ws));
    assert(w::reset(ws) && o::read_batch(bytes,result,ws) && result.rows == 0 && result.columns.len == 0);
    bytes.resize(0,0);
    ws.limits.members = 3;
    batch.rows = 2;
    batch.bytes.append([0,1,2,0,0,0,0,0,0,0,0,2,0,0,0,0,0,128,63,0,0,0,64]);
    batch.columns.push(c::Column {kind:c::Kind.I8,length:2,data:c::Buffer {0,2}});
    batch.columns.push(c::Column {kind:c::Kind.List,length:2,null_count:1,validity:c::Buffer {2,1},offsets:c::Buffer {3,12}});
    batch.columns.push(c::Column {kind:c::Kind.F32,parent:1,length:2,data:c::Buffer {15,8}});
    assert(w::reset(ws) && o::write_batch(batch,[],bytes,ws));
    let fields: i64[1] = [1];
    assert(w::reset(ws) && o::read_batch(bytes,result,ws,o::Options {projection:fields}));
    assert(result.rows == 2 && result.columns.len == 2 && result.columns[0].null_count == 1);
    let child = result.columns[1];
    assert(child.parent == 0 && child.length == 2 && child.null_count == 0);
    assert(child.data.external && c::view(result,bytes,child.data) == batch.bytes[15..]);
}
fn projected_attributes() {
    // A file key and the root type attribute share a name. Nested user
    // attributes also collide with the logical type and escape markers.
    var input: u8[>..<] = [];
    input.append("ORC");
    input.append([34,23,8,12,18,2,1,2,26,1,97,26,1,98,58,9,10,1,120,18,4]); input.append("root");
    input.append([34,2,8,3,34,8,8,12,18,1,3,26,1,99]);
    input.append([34,42,8,7,58,20,10,13]); input.append("orc.type.kind"); input.append([18,3]); input.append("tag");
    input.append([58,16,10,9]); input.append("orc.raw.x"); input.append([18,3]); input.append("val");
    input.append([42,9,10,1,120,18,4]); input.append("file");
    input.append([42,15,10,10]); input.append("orc.root.x"); input.append([18,1,255,8,111,16,0,4]);
    var ws = w::DecodeWorkspace {};
    var batch = c::Batch {};
    let projection: i64[1] = [1];
    assert(o::read_batch(input,batch,ws,o::Options {projection:projection}));
    var out: u8[>..<] = [];
    assert(w::reset(ws) && o::write_batch(batch,input,out,ws));
    var file = o::File {};
    assert(w::reset(ws) && o::inspect(out,file,ws));
    assert(file.types.len == 3 && file.types[2].kind == o::STRING && file.metadata.len == 5);
    for item in file.metadata {
        let key = o::slice(file.tail,item.key);
        let value = o::slice(file.tail,item.value);
        if key == "x" { assert((item.id == -1 && value == "file") || (item.id == 0 && value == "root")); }
        else if key == "orc.root.x" { assert(item.id == -1 && value.len == 1 && value[0] == 255); }
        else if key == "orc.type.kind" { assert(item.id == 2 && value == "tag"); }
        else { assert(key == "orc.raw.x" && item.id == 2 && value == "val"); }
    }
}
fn projected_statistics() {
    // Two stripes of struct<a:tinyint,b:uniontype<tinyint>>. The eight
    // optional stripe stats exceed the four-item limit; no selected byte
    // column or row index needs the union's physical child counts.
    var input: u8[>..<] = [];
    input.append("ORC");
    for i in 2 {
        input.append([10,4,10,2,0,0,255,42,255,0,255,7]);
        input.append([10,6,8,6,16,1,24,6,10,6,8,1,16,1,24,2,10,6,8,1,16,2,24,2,10,6,8,1,16,3,24,2,18,0,18,0,18,0,18,0]);
    }
    for i in 2 { input.append([10,8,10,0,10,0,10,0,10,0]); }
    input.append([26,10,8,3,16,6,24,6,32,40,40,1,26,10,8,55,16,6,24,6,32,40,40,1]);
    input.append([34,12,8,12,18,2,1,2,26,1,97,26,1,98,34,2,8,1,34,5,8,13,18,1,3,34,2,8,1,48,2,64,1,72,1]);
    input.append([8,59,16,0,40,20,6]);
    var ws = w::DecodeWorkspace {};
    var file = o::File {};
    assert(o::inspect(input,file,ws) && file.stripe_statistics.len == 8);
    ws.limits.pieces = 4;
    var batch = c::Batch {};
    let fields: i64[1] = [0];
    assert(w::reset(ws) && o::read_batch(input,batch,ws,o::Options {projection:fields}));
    assert(batch.rows == 2 && c::view(batch,input,batch.columns[0].data)[1] == 42);
    var index = o::Index {};
    assert(w::reset(ws) && o::read_index(input,1,1,index,ws) && index.groups.len == 1);
    assert(w::reset(ws) && o::read_batch(input,batch,ws,o::Options {first_stripe:1,row_group:0,projection:fields}));
    assert(batch.rows == 1 && c::view(batch,input,batch.columns[0].data)[0] == 42);
}
fn main() {
    spec_runs();
    // Raw DEFLATE (zlib) and PyArrow Snappy, LZ4_RAW and Zstd blocks.
    compressed_limit(o::ZLIB,[12,0,0,211,210,26,217,0,0]);
    compressed_limit(o::SNAPPY,[32,0,0,128,2,0,42,254,1,0,254,1,0,254,1,0,250,1,0]);
    compressed_limit(o::LZ4,[22,0,0,31,42,1,0,231,80,42,42,42,42,42]);
    compressed_limit(o::ZSTD,[38,0,0,40,181,47,253,96,0,0,77,0,0,16,42,42,1,0,123,10,96,1]);
    indexed_union();
    masked_union_projection();
    nested_union_padding();
    nested_projection();
    projected_attributes();
    projected_statistics();
    split_seek();
    optional_kind();
    retained_results();
    precise_statistics();
    direct_views();
    union_domain();
    clock_edges();
    for codec in [o::NONE,o::SNAPPY,o::ZLIB,o::LZ4,o::ZSTD] { check_codec(codec,true); }
    check_codec(o::NONE,false);
    failures();
}
