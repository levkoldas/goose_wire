namespace goose_wire_piece_stream;
import std;
import model;
import error;
import workspace;
import stream;
import name_index;

// A published graph is an immutable lease until reset_output: its spool is not
// a flattened root. Each frame retains the next child and the accepted offset
// in one leaf. The workspace's version is authoritative, so copying State
// cannot fork an already accepted prefix. No graph or payload copy is made.
struct State {
    identity: u64 = goose_wire_model::issue_identity(),
    version: u64 = 0,
    workspace_id: u64 = 0,
    generation: u64 = 0,
    options_id: u64 = 0,
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    output_id: u64 = 0,
    output_epoch: u64 = 0,
    sink_id: u64 = 0,
    sink_epoch: u64 = 0,
    spool_length: u64 = 0,
    piece_count: u64 = 0,
    child_count: u64 = 0,
    root: u32 = 0,
    end: u32 = 0,
    expected_bytes: u64 = 0,
    bytes_written: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    finalized: bool = false
}
fn push(ws: goose_wire_workspace::DecodeWorkspace&, piece: u32) -> bool {
    if !goose_wire_workspace::reserve(ws, 30, 0) ||
       !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, storage_size(goose_wire_workspace::Frame {}), false, 0) { return false; }
    ws.frames.push(goose_wire_workspace::Frame { token: piece });
    return true;
}
fn fail(progress: State&, ws: goose_wire_workspace::DecodeWorkspace&, category: goose_wire_error::Category,
        detail: const u8[:]) -> goose_wire_stream::DrainStatus {
    goose_wire_workspace::fail(ws, category, progress.bytes_written, detail);
    progress.state = ws.state;
    if progress.workspace_id == ws.identity && progress.generation == ws.generation &&
       ws.output_cursor_identity == progress.identity && ws.output_cursor_version == progress.version {
        goose_wire_workspace::restore(ws, progress.saved);
    }
    return goose_wire_stream::DrainStatus.Error;
}
fn begin<O>(progress: State&, output: const O&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if progress.state != goose_wire_model::State.Ready || progress.identity == 0 || !output.published ||
       output.identity == 0 || output.workspace_id != ws.identity || output.workspace_generation != ws.generation ||
       output.options_id != ws.options_id || output.limits != ws.limits ||
       output.name_profile != ws.name_profile || output.name_binding != ws.name_binding ||
       ws.state != goose_wire_model::State.Active || ws.output_cursor_identity != 0 ||
       output.root >= output.end || output.end as u64 > output.pieces.len as u64 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "piece drain requires a fresh matching published graph");
        return false;
    }
    progress.workspace_id = ws.identity;
    progress.generation = ws.generation;
    progress.options_id = ws.options_id;
    progress.name_profile = ws.name_profile;
    progress.name_binding = ws.name_binding;
    progress.output_id = output.identity;
    progress.output_epoch = output.epoch;
    progress.spool_length = output.spool.len as u64;
    progress.piece_count = output.pieces.len as u64;
    progress.child_count = output.children.len as u64;
    progress.root = output.root;
    progress.end = output.end;
    progress.expected_bytes = output.pieces[output.root].size;
    progress.limits = ws.limits;
    progress.saved = goose_wire_workspace::mark(ws);
    if progress.expected_bytes > ws.limits.output_bytes ||
       (ws.accounting.output_bytes != 0 && ws.accounting.output_bytes != progress.expected_bytes) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "piece output exceeds the operation byte budget");
        progress.state = ws.state;
        return false;
    }
    // Both prepared JSON and CBOR count retained encoded bytes. Accepted
    // transport bytes are independently recorded by bytes_written below.
    ws.accounting.output_bytes = progress.expected_bytes;
    ws.output_cursor_identity = progress.identity;
    progress.version = ws.output_cursor_version;
    if !push(ws, output.root) { progress.state = ws.state; return false; }
    progress.state = goose_wire_model::State.Active;
    return true;
}
fn valid<O>(progress: State&, output: const O&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return progress.workspace_id == ws.identity && progress.generation == ws.generation &&
        progress.options_id == ws.options_id && progress.limits == ws.limits &&
        progress.name_profile == ws.name_profile && progress.name_binding == ws.name_binding &&
        ws.output_cursor_identity == progress.identity && ws.output_cursor_version == progress.version &&
        output.published && output.identity == progress.output_id && output.epoch == progress.output_epoch &&
        output.root == progress.root && output.end == progress.end &&
        output.spool.len as u64 == progress.spool_length && output.pieces.len as u64 == progress.piece_count &&
        output.children.len as u64 == progress.child_count;
}
fn poll<O, S, F>(progress: State&, output: const O&, ws: goose_wire_workspace::DecodeWorkspace&,
                 sink: goose_wire_stream::SinkLease<S>&) -> goose_wire_stream::DrainStatus {
    if !valid(progress, output, ws) || ws.output_polling || !sink.active || sink.identity == 0 ||
       (progress.sink_id != 0 && (progress.sink_id != sink.identity || progress.sink_epoch != sink.epoch)) {
        return fail(progress, ws, goose_wire_error::Category.APIState, "piece graph, cursor, sink or options changed");
    }
    if ws.error.category != goose_wire_error::Category.None {
        return fail(progress, ws, ws.error.category, "piece drain has already failed");
    }
    if progress.state == goose_wire_model::State.Complete {
        if ws.state != goose_wire_model::State.Complete { return fail(progress, ws, goose_wire_error::Category.APIState, "piece completion state changed"); }
        return goose_wire_stream::DrainStatus.Complete;
    }
    if (progress.state != goose_wire_model::State.Active && progress.state != goose_wire_model::State.Suspended) ||
       ws.state != progress.state || ws.output_cursor_version == 0xFFFFFFFFFFFFFFFF {
        return fail(progress, ws, goose_wire_error::Category.APIState, "invalid or exhausted piece continuation");
    }
    ws.output_cursor_version++;
    progress.version = ws.output_cursor_version;
    progress.sink_id = sink.identity;
    progress.sink_epoch = sink.epoch;
    progress.state = goose_wire_model::State.Suspended;
    ws.state = goose_wire_model::State.Suspended;
    let terminator: u8[1] = [255];
    while ws.frames.len > progress.saved.frames {
        if !goose_wire_workspace::work(ws, 1, progress.bytes_written) {
            return fail(progress, ws, ws.error.category, "piece traversal work admission failed");
        }
        let at = ws.frames.len - 1;
        let frame = ws.frames[at];
        if frame.token < progress.root || frame.token >= progress.end {
            return fail(progress, ws, goose_wire_error::Category.InternalInvariant, "piece cursor escaped its graph");
        }
        let piece = output.pieces[frame.token];
        if !goose_wire_model::within(piece.offset, piece.length, output.spool.len as u64) ||
           !goose_wire_model::within(piece.start, piece.count, output.children.len as u64) {
            return fail(progress, ws, goose_wire_error::Category.InternalInvariant, "piece span or child range is invalid");
        }
        if frame.state > 2 || frame.position > piece.count ||
           (frame.state == 0 && frame.mark > piece.length) || (frame.state == 2 && frame.mark > 1) {
            return fail(progress, ws, goose_wire_error::Category.InternalInvariant, "piece cursor offset is outside its span");
        }
        if frame.state == 0 && frame.mark == piece.length { ws.frames[at].state = 1; continue; }
        if frame.state == 1 {
            if frame.position < piece.count {
                let child = output.children[(piece.start + frame.position) as i64];
                if child <= frame.token || child >= progress.end {
                    return fail(progress, ws, goose_wire_error::Category.InternalInvariant, "piece edge is cyclic or incomplete");
                }
                ws.frames[at].position++;
                if !push(ws, child) { return fail(progress, ws, ws.error.category, "piece traversal admission failed"); }
                continue;
            }
            if !piece.stop {
                ws.frames.pop();
                if !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, storage_size(goose_wire_workspace::Frame {}), false, 0) ||
                   !goose_wire_workspace::release_scratch(ws, 30, 0) {
                    return fail(progress, ws, ws.error.category, "piece traversal release failed");
                }
                continue;
            }
            ws.frames[at].state = 2;
            ws.frames[at].mark = 0;
            continue;
        }
        if frame.state == 2 && frame.mark == 1 {
            ws.frames.pop();
            if !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, storage_size(goose_wire_workspace::Frame {}), false, 0) ||
               !goose_wire_workspace::release_scratch(ws, 30, 0) {
                return fail(progress, ws, ws.error.category, "piece traversal release failed");
            }
            continue;
        }
        if !goose_wire_workspace::work(ws, 1, progress.bytes_written) ||
           !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.SinkPoll, progress.bytes_written) {
            return fail(progress, ws, ws.error.category, "piece sink polling admission failed");
        }
        let remaining = if frame.state == 2 { 1 - frame.mark } else { piece.length - frame.mark };
        let count = min(remaining, 256);
        if !goose_wire_model::within(progress.bytes_written, count, progress.expected_bytes) {
            return fail(progress, ws, goose_wire_error::Category.InternalInvariant, "piece drain exceeds its completed root size");
        }
        let offered: const u8[:] = if frame.state == 2 { terminator[(frame.mark as i64)..] }
            else { output.spool[((piece.offset + frame.mark) as i64)..((piece.offset + frame.mark + count) as i64)] };
        if !valid(progress, output, ws) || !goose_wire_name_index::bind(ws) {
            return fail(progress, ws, goose_wire_error::Category.APIState, "piece sink name-policy binding changed");
        }
        ws.output_polling = true;
        let result = F(sink.state, offered);
        ws.output_polling = false;
        if result.accepted > offered.len as u64 {
            return fail(progress, ws, goose_wire_error::Category.APIState, "piece sink accepted more bytes than offered");
        }
        progress.bytes_written += result.accepted;
        if ws.error.category != goose_wire_error::Category.None { return fail(progress, ws, ws.error.category, "piece sink callback failed"); }
        if !valid(progress, output, ws) || ws.frames.len <= at || ws.state != goose_wire_model::State.Suspended {
            return fail(progress, ws, goose_wire_error::Category.APIState, "piece callback changed its active continuation");
        }
        ws.frames[at].mark += result.accepted;
        if result.status == goose_wire_stream::PollStatus.Error {
            return fail(progress, ws, goose_wire_error::Category.IO, "piece sink failed after accepted prefix");
        }
        if result.accepted == 0 && result.status == goose_wire_stream::PollStatus.Ready {
            return fail(progress, ws, goose_wire_error::Category.APIState, "ready piece sink made no progress");
        }
        if result.status == goose_wire_stream::PollStatus.WouldBlock { return goose_wire_stream::DrainStatus.NeedOutput; }
    }
    if progress.bytes_written != progress.expected_bytes {
        return fail(progress, ws, goose_wire_error::Category.InternalInvariant, "piece graph length differs from its completed root");
    }
    if !goose_wire_workspace::restore(ws, progress.saved) { progress.state = ws.state; return goose_wire_stream::DrainStatus.Error; }
    progress.state = goose_wire_model::State.Complete;
    ws.state = goose_wire_model::State.Complete;
    return goose_wire_stream::DrainStatus.Complete;
}
fn cancel(progress: State&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if progress.workspace_id != ws.identity || progress.generation != ws.generation ||
       ws.output_cursor_identity != progress.identity || ws.output_cursor_version != progress.version ||
       (progress.state != goose_wire_model::State.Active && progress.state != goose_wire_model::State.Suspended) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "cannot cancel an unrelated piece cursor");
        return false;
    }
    fail(progress, ws, goose_wire_error::Category.Cancelled, "piece drain cancelled");
    return false;
}
// Hash/sign adapters implement polling plus a typed completion hook. Updating a
// hash with an accepted prefix is allowed; publishing its successful digest is
// not. This gate calls the application's finalizer exactly once, only after the
// entire matching graph and sink lease have completed without an error.
fn complete_sink<O, S, F>(progress: State&, output: const O&, ws: goose_wire_workspace::DecodeWorkspace&,
                          sink: goose_wire_stream::SinkLease<S>&) -> bool {
    if !valid(progress, output, ws) || progress.state != goose_wire_model::State.Complete ||
       ws.state != goose_wire_model::State.Complete || ws.error.category != goose_wire_error::Category.None ||
       progress.bytes_written != progress.expected_bytes || progress.finalized || ws.output_polling ||
       !sink.active || sink.identity != progress.sink_id || sink.epoch != progress.sink_epoch {
        fail(progress, ws, goose_wire_error::Category.APIState, "digest/sign completion requires a successful unfinalized matching drain");
        return false;
    }
    if !goose_wire_name_index::bind(ws) {
        fail(progress, ws, ws.error.category, "digest/sign name-policy binding changed");
        return false;
    }
    progress.finalized = true;
    ws.output_polling = true;
    let ok = F(sink.state);
    ws.output_polling = false;
    if !ok || ws.error.category != goose_wire_error::Category.None {
        fail(progress, ws, if ws.error.category == goose_wire_error::Category.None { goose_wire_error::Category.Conversion } else { ws.error.category }, "digest/sign completion hook failed");
        return false;
    }
    return true;
}
