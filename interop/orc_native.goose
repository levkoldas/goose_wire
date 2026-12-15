import std;
import os;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.orc;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.columnar;
namespace o = goose_wire_orc;
namespace w = goose_wire_workspace;
namespace c = goose_wire_columnar;

fn expect(ok: bool, ws: w::DecodeWorkspace&) {
    if !ok { print("ORC failure at ",ws.error.offset,": ",ws.error.detail); }
    assert(ok);
}
// Native construction, independent of the ORC reader. The two large outliers
// straddle a long patch gap, and both integer streams cross packet boundaries.
fn generate(path: const u8[:]) {
    var batch = c::Batch {};
    batch.rows = 1031;
    batch.bytes.append("valuetime");
    var data: u8[>..] = [];
    for i in batch.rows {
        let value = if i == 1 || i == 508 { 1000000000000 } else { i%19-8 };
        binary::write_i64le(data,value);
    }
    for i in batch.rows { binary::write_i64le(data,i*1000001-500000000); }
    let size = batch.rows*8;
    batch.columns.push(c::Column {kind:c::Kind.I64,name:c::Buffer {0,5},length:batch.rows,data:c::Buffer {0,size,true}});
    batch.columns.push(c::Column {kind:c::Kind.Timestamp,name:c::Buffer {5,4},length:batch.rows,data:c::Buffer {size,size,true},unit:c::TimeUnit.Nanosecond});
    var out: u8[>..<] = [];
    var ws = w::DecodeWorkspace {};
    expect(o::write_batch(batch,data,out,ws,o::Options {compression:o::ZSTD,block_size:4096,bloom_filters:true}),ws);
    assert(write_file(path,out));
}
fn main() {
    assert(arg_count() == 2 || arg_count() == 5 || arg_count() == 6);
    var path: u8[>..] = []; arg(1,path);
    if arg_count() == 2 { generate(path); return; }
    var dest: u8[>..] = []; arg(2,dest);
    var codec: u8[>..] = []; arg(3,codec);
    var mode: u8[>..] = []; arg(4,mode);
    var input: u8[>..] = []; assert(read_file(path,input));
    var file = o::File {};
    var ws = w::DecodeWorkspace {};
    expect(o::inspect(input,file,ws),ws);
    if file.stripes.len > 0 && file.stride > 0 && file.types.len > 1 {
        var index = o::Index {};
        assert(w::reset(ws)); expect(o::read_index(input,0,1,index,ws),ws);
        assert(index.groups.len > 0 && index.groups[0].stats.has_count);
        if file.types[1].kind == o::INT {
            assert(index.groups[0].bloom_hashes > 0);
            assert(o::may_contain_long(index,0,1000000) && o::may_contain_long(index,0,-10));
            assert(!o::may_contain_long(index,0,531));
        }
        for id in file.types.len {
            assert(w::reset(ws)); expect(o::read_index(input,0,id,index,ws),ws);
            for group in index.groups {
                for seek in group.seeks {
                    if seek.stream_kind < 0 { continue; }
                    let stream = index.pipeline.streams[seek.stream_kind];
                    assert(stream.start <= seek.file_offset && seek.file_offset <= stream.end);
                }
            }
        }
    }
    var batch = c::Batch {};
    var read_options = o::Options {};
    if arg_count() == 6 {
        var group: u8[>..] = []; arg(5,group);
        read_options.stripe_count = 1;
        read_options.row_group = group[0]-'0';
    }
    assert(w::reset(ws)); expect(o::read_batch(input,batch,ws,read_options),ws);
    assert(batch.rows == (if read_options.row_group < 0 { file.rows } else { min(file.stride,file.stripes[0].rows-read_options.row_group*file.stride) }));
    assert(ws.accounting.scratch_bytes == 0);
    var out: u8[>..<] = [];
    let options = o::Options { compression: codec[0]-'0', stripe_rows: 521, block_size: 4096, bloom_filters: true,
        strings: if mode == "direct" { o::Strings.Direct } else { o::Strings.Dictionary }, rle_v2: mode != "v1" };
    assert(w::reset(ws)); expect(o::write_batch(batch,input,out,ws,options),ws);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.output_bytes == out.len as u64);
    assert(write_file(dest,out));
}
