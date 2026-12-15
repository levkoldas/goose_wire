namespace goose_wire_orc;
import std;
import columnar;
import workspace;
import model;
import orc_common;
import orc_directory;
import orc_streams;
import orc_decode;
import orc_writer;
namespace c = goose_wire_columnar;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;

// ORC 0.11/0.12: https://orc.apache.org/specification/ORCv1/
// Append a complete file; offsets are relative to this operation's magic.
fn write_batch(batch: c::Batch&, source: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws,m::Format.ORC,ws.limits,0) { return false; }
    let base = out.len;
    let saved = w::mark(ws);
    ws.output_is_scratch = true;
    let ok = write_file_active(batch,source,out,ws,options);
    ws.output_is_scratch = false;
    if !w::restore(ws,saved) || !ok { out.resize(base,0); return false; }
    ws.state = m::State.Complete; return true;
}
fn read_active(input: const u8[:], file: File&, batch: c::Batch&, ws: w::DecodeWorkspace&, options: Options) -> bool {
    // An empty destination is the fast path. Decode replacement batches into
    // an isolated owner so an interrupted iteration leaves the last one valid.
    if batch.rows == 0 && batch.bytes.len == 0 && batch.columns.len == 0 && batch.metadata.len == 0 && batch.buffers.len == 0 {
        if materialize(input,file,batch,options,ws) { return true; }
        c::clear(batch); return false;
    }
    var next = c::Batch {};
    let baseline = ws.accounting.result_bytes;
    if !materialize(input,file,next,options,ws) { return false; }
    let size = ws.accounting.result_bytes - baseline;
    if !w::reserve(ws,size,0) || !w::work(ws,size,0) { return false; }
    c::clear(batch);
    batch.rows = next.rows; batch.bytes.append(next.bytes); batch.columns.append(next.columns); batch.metadata.append(next.metadata);
    return true;
}
fn finish_read(input: const u8[:], file: File&, batch: c::Batch&, ws: w::DecodeWorkspace&, options: Options) -> bool {
    let baseline = ws.accounting.result_bytes;
    if !read_active(input,file,batch,ws,options) {
        assert(w::release_result(ws,ws.accounting.result_bytes-baseline,0));
        return false;
    }
    ws.state = m::State.Complete; return true;
}
// A single uncompressed stripe can expose its direct byte strings and
// contiguous IEEE values without copying. Pass input to columnar::view (or
// as source to write_batch) while using the returned batch.
fn read_batch(input: const u8[:], batch: c::Batch&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !begin_read(input,ws) { return false; }
    let saved = w::mark(ws);
    defer { w::restore(ws,saved); }
    var file = File {};
    return tail(input,file,ws,false,options) && finish_read(input,file,batch,ws,options);
}
// Returns (has_batch, success); EOF and errors do not advance the cursor.
// Reset the workspace between calls. A cursor counts stripes relative to
// options.first_stripe. External buffer offsets refer to input as above.
fn next_batch(input: const u8[:], cursor: i64&, batch: c::Batch&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool, bool {
    if !begin_read(input,ws) { return false,false; }
    let saved = w::mark(ws);
    defer { w::restore(ws,saved); }
    var file = File {};
    if !tail(input,file,ws,false,options) { return false,false; }
    let start = options.first_stripe;
    if start < 0 || start > file.stripes.len || options.stripe_count < -1 || options.stripe_count > file.stripes.len-start || cursor < 0 {
        return false,bad(ws,0,"invalid ORC iteration range");
    }
    let count = if options.stripe_count < 0 { file.stripes.len-start } else { options.stripe_count };
    if cursor >= count { ws.state = m::State.Complete; return false,true; }
    var one = options; one.first_stripe += cursor; one.stripe_count = 1;
    if !finish_read(input,file,batch,ws,one) { return false,false; }
    cursor++;
    return true,true;
}
// Forward scan: parse the tail once, then reuse a single output arena. Visit
// borrows (state, stripe ordinal, batch, input) and returns false to stop.
fn scan<State, Visit>(input: const u8[:], state: State&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !begin_read(input,ws) { return false; }
    let saved = w::mark(ws);
    defer { w::restore(ws,saved); }
    var file = File {};
    if !tail(input,file,ws,false,options) { return false; }
    let start = options.first_stripe;
    if start < 0 || start > file.stripes.len || options.stripe_count < -1 || options.stripe_count > file.stripes.len-start {
        return bad(ws,0,"invalid ORC iteration range");
    }
    var batch = c::Batch {};
    let count = if options.stripe_count < 0 { file.stripes.len-start } else { options.stripe_count };
    var one = options; one.stripe_count = 1;
    for i in count {
        let mark = w::mark(ws);
        let baseline = ws.accounting.result_bytes;
        one.first_stripe = start+i;
        if !materialize(input,file,batch,one,ws) || !w::restore(ws,mark) {
            assert(w::release_result(ws,ws.accounting.result_bytes-baseline,0));
            return false;
        }
        let more = Visit(state,start+i,batch,input);
        c::clear(batch);
        if !w::release_result(ws,ws.accounting.result_bytes-baseline,0) { return false; }
        if !more { break; }
    }
    ws.state = m::State.Complete; return true;
}
