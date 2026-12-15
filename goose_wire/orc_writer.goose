namespace goose_wire_orc;
import std;
import columnar;
import workspace;
import model;
import orc_common;
import orc_directory;
import orc_compression;
import orc_schema;
import orc_stats;
import orc_encode;
namespace w = goose_wire_workspace;
namespace c = goose_wire_columnar;
namespace m = goose_wire_model;

root struct StripeBuilder {
    index_directory: u8[>..<] = [], data_directory: u8[>..<] = [], encodings: u8[>..<] = [],
    indexes: u8[>..<] = [], body: u8[>..<] = [], stats: u8[>..<] = []
}
fn live(stripe: StripeBuilder&) -> u64 {
    return stripe.index_directory.len as u64 + stripe.data_directory.len as u64 + stripe.encodings.len as u64 +
        stripe.indexes.len as u64 + stripe.body.len as u64 + stripe.stats.len as u64;
}
fn stream_record(directory_bytes: u8[>..<]&, body: u8[>..<]&, id: i64, kind: u8, bytes: const u8[:], codec: Codec, ws: w::DecodeWorkspace&) -> bool {
    let start = body.len;
    if !encode_stream(body,bytes,codec,true,ws) { return false; }
    var item: u8[>..<] = [];
    return number(item,1,kind,ws) && number(item,2,id as u64,ws) && number(item,3,(body.len-start) as u64,ws) && message(directory_bytes,1,item,ws);
}
// https://orc.apache.org/specification/ORCv1/#row-group-index
// End each stripe at a group boundary: all its streams and runs start at
// zero, even in the compressed case. Dictionary payloads have no positions.
fn write_index(stripe: StripeBuilder&, id: i64, k: u8, enc: Encoded&, stat: const u8[:], codec: Codec, ws: w::DecodeWorkspace&) -> bool {
    var zero: u8[16] = [0;16];
    let shape = index_shape(k,enc.present.len > 0,enc.entries > 0);
    var n = 0;
    for extra in shape { if extra >= 0 { n += extra + (if codec.kind == NONE { 1 } else { 2 }); } }
    var entry: u8[>..<] = [];
    var index: u8[>..<] = [];
    return (n == 0 || message(entry,1,zero[..n],ws)) && message(entry,2,stat,ws) && message(index,1,entry,ws) &&
        stream_record(stripe.index_directory,stripe.indexes,id,ROW_INDEX,index,codec,ws);
}
fn append_column(stripe: StripeBuilder&, plan: Plan&, id: i64, batch: c::Batch&, source: const u8[:], opts: Options, codec: Codec, ws: w::DecodeWorkspace&) -> bool {
    let saved = w::mark(ws);
    let before = live(stripe) + plan.selections.len as u64 * 8;
    var enc = Encoded {};
    if !encode_column(plan,id,batch,source,enc,opts,ws) { return false; }
    let node = plan.nodes[id];
    let k = node.kind;
    var col = c::Column {};
    if id != 0 { col = batch.columns[node.column]; }
    let data = c::view(batch,source,col.data);
    var stat: u8[>..<] = [];
    if !merge_stats(plan.aggregate[id],enc.stats,k,data,ws) || !write_stat(stat,k,col.scale,enc.stats,data,ws) ||
        !message(stripe.stats,1,stat,ws) || (opts.indexes && !write_index(stripe,id,k,enc,stat,codec,ws)) { return false; }
    if enc.bloom_bits.len != 0 {
        var filter: u8[>..<] = [];
        var filters: u8[>..<] = [];
        if !number(filter,1,HASH_COUNT as u64,ws) || !message(filter,3,enc.bloom_bits,ws) || !message(filters,1,filter,ws) ||
           !stream_record(stripe.index_directory,stripe.indexes,id,BLOOM_FILTER_UTF8,filters,codec,ws) { return false; }
    }
    if enc.present.len > 0 && !stream_record(stripe.data_directory,stripe.body,id,PRESENT,enc.present,codec,ws) { return false; }
    if need_data(k) && !stream_record(stripe.data_directory,stripe.body,id,DATA,enc.data,codec,ws) { return false; }
    if need_lengths(k) && !stream_record(stripe.data_directory,stripe.body,id,LENGTH,enc.lengths,codec,ws) { return false; }
    if enc.entries > 0 && !stream_record(stripe.data_directory,stripe.body,id,DICTIONARY_DATA,enc.dictionary,codec,ws) { return false; }
    if need_secondary(k) && !stream_record(stripe.data_directory,stripe.body,id,SECONDARY,enc.secondary,codec,ws) { return false; }
    var encoding: u8[>..<] = [];
    if !number(encoding,1,enc.encoding,ws) || !number(encoding,2,enc.entries as u64,ws) ||
       (enc.bloom_bits.len != 0 && !number(encoding,3,1,ws)) || !message(stripe.encodings,2,encoding,ws) { return false; }
    // All allocations were already admitted. Drop the column-local worksets,
    // retaining just the compressed payload, directory and child selections.
    let retained = live(stripe) + plan.selections.len as u64 * 8 - before;
    return w::restore(ws,saved) && w::reserve(ws,retained,0);
}
fn write_stripe(out: u8[>..<]&, base: i64, footer: u8[>..<]&, metadata_bytes: u8[>..<]&, plan: Plan&, batch: c::Batch&, source: const u8[:],
                opts: Options, codec: Codec, ws: w::DecodeWorkspace&) -> bool {
    let saved = w::mark(ws);
    let before = footer.len + metadata_bytes.len;
    var stripe = StripeBuilder {};
    for id in plan.nodes.len {
        if !append_column(stripe,plan,id,batch,source,opts,codec,ws) { return false; }
    }
    let start = out.len;
    if !emit(out,stripe.indexes,ws) || !emit(out,stripe.body,ws) { return false; }
    let end = out.len;
    if !scratch(stripe.index_directory,stripe.data_directory,ws) || !scratch(stripe.index_directory,stripe.encodings,ws) ||
       !message(stripe.index_directory,3,"UTC",ws) || !encode_stream(out,stripe.index_directory,codec,false,ws) { return false; }
    var info: u8[>..<] = [];
    if !number(info,1,(start-base) as u64,ws) || !number(info,2,stripe.indexes.len as u64,ws) ||
       !number(info,3,stripe.body.len as u64,ws) || !number(info,4,(out.len-end) as u64,ws) ||
       !number(info,5,plan.nodes[0].count as u64,ws) || !message(footer,3,info,ws) || !message(metadata_bytes,1,stripe.stats,ws) { return false; }
    plan.selections.resize(0,0);
    return w::restore(ws,saved) && w::reserve(ws,(footer.len+metadata_bytes.len-before) as u64,0);
}
fn postscript(out: u8[>..<]&, footer: const u8[:], metadata_bytes: const u8[:], v2: bool, codec: Codec, ws: w::DecodeWorkspace&) -> bool {
    let start = out.len;
    if !encode_stream(out,metadata_bytes,codec,false,ws) { return false; }
    let at = out.len;
    if !encode_stream(out,footer,codec,false,ws) { return false; }
    var ps: u8[>..<] = [];
    let version: u8[2] = [0,if v2 { 12 } else { 11 }];
    return number(ps,1,(out.len-at) as u64,ws) && number(ps,2,codec.kind,ws) &&
        (codec.kind == NONE || number(ps,3,codec.block_size as u64,ws)) && message(ps,4,version,ws) &&
        number(ps,5,(at-start) as u64,ws) && number(ps,6,6,ws) && message(ps,8000,"ORC",ws) && emit(out,ps,ws) && emit(out,[ps.len as u8],ws);
}
fn write_file_active(batch: c::Batch&, source: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options) -> bool {
    let codec = Codec { options.compression,options.block_size };
    if options.stripe_rows <= 0 || options.stripe_rows > 0x7FFFFFFF { return bad(ws,0,"invalid ORC stripe row limit"); }
    if options.bloom_filters && !options.indexes { return bad(ws,0,"ORC bloom filters require row indexes"); }
    if !codec_ok(codec,ws) || !c::validate(batch,source,ws) { return false; }
    var plan = Plan {};
    if !make_plan(plan,batch,source,ws) { return false; }
    var footer: u8[>..<] = [];
    var metadata_bytes: u8[>..<] = [];
    let base = out.len;
    if !emit(out,"ORC",ws) || !number(footer,1,3,ws) || !write_schema(footer,plan,batch,source,ws) { return false; }
    var row = 0;
    var stripes: u64 = 0;
    while row < batch.rows {
        if !w::admit_extent(ws,stripes,1,ws.limits.pieces,0,"ORC stripe limit exceeded") { return false; }
        let n = min(options.stripe_rows,batch.rows-row);
        plan.nodes[0].start = row; plan.nodes[0].count = n;
        if !write_stripe(out,base,footer,metadata_bytes,plan,batch,source,options,codec,ws) { return false; }
        row += n; stripes++;
    }
    if !number(footer,2,(out.len-base) as u64,ws) || !number(footer,6,batch.rows as u64,ws) ||
       !number(footer,8,if options.indexes { max(1000,options.stripe_rows) as u64 } else { 0 },ws) ||
       !number(footer,11,2,ws) || !message(footer,12,"Goose",ws) { return false; }
    for node, id in plan.nodes {
        var col = c::Column {};
        if id != 0 { col = batch.columns[node.column]; }
        var stats: u8[>..<] = [];
        if !write_stat(stats,node.kind,col.scale,plan.aggregate[id],c::view(batch,source,col.data),ws) || !message(footer,7,stats,ws) { return false; }
    }
    return postscript(out,footer,metadata_bytes,options.rle_v2,codec,ws);
}
