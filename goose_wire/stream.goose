namespace goose_wire_stream;
import std;
import model;
import error;
import workspace;
import encode;

enum PollStatus { Ready, WouldBlock, Error }
struct SinkPoll { accepted: u64, status: PollStatus }
enum DrainStatus { Complete, NeedOutput, Error }
root struct SinkLease<S> {
    state: S&,
    identity: u64 = goose_wire_model::issue_identity(),
    epoch: u64 = 0,
    active: bool = true
}
fn retire<S>(sink: SinkLease<S>&) {
    sink.active = false;
    if sink.epoch != 0xFFFFFFFFFFFFFFFF { sink.epoch++; }
}
// A FIFO byte cursor: O(bytes + polls) work, O(1) metadata (design §18).
// The workspace owns the authoritative version, so copying this fixed record
// cannot fork a committed prefix. No grow-shrink byte slice is stored here.
struct DrainState {
    identity: u64 = goose_wire_model::issue_identity(),
    version: u64 = 0,
    position: i64 = 0,
    length: i64 = 0,
    bytes_written: u64 = 0,
    generation: u64 = 0,
    options_id: u64 = 0,
    workspace_id: u64 = 0,
    workspace_generation: u64 = 0,
    sink_identity: u64 = 0,
    sink_epoch: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    retired: bool = false
}
root struct CapturedWriter {
    pending: u8[>..<] = [],
    progress: DrainState = DrainState {}
}
fn bind(progress: DrainState&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if progress.retired || progress.identity == 0 || progress.state != goose_wire_model::State.Ready ||
       ws.output_cursor_identity != 0 ||
       (ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Complete) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "output cursor requires a fresh operation");
    }
    progress.workspace_id = ws.identity;
    progress.workspace_generation = ws.generation;
    progress.options_id = ws.options_id;
    progress.limits = ws.limits;
    progress.name_profile = ws.name_profile;
    progress.name_binding = ws.name_binding;
    progress.state = goose_wire_model::State.Active;
    return true;
}
fn append(writer: CapturedWriter&, ws: goose_wire_workspace::DecodeWorkspace&, bytes: const u8[:]) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, writer.pending.len as u64, bytes.len as u64, 0) { return false; }
    if writer.progress.state != goose_wire_model::State.Active || ws.state != goose_wire_model::State.Active ||
       ws.identity != writer.progress.workspace_id || ws.generation != writer.progress.workspace_generation ||
       ws.options_id != writer.progress.options_id || ws.limits != writer.progress.limits ||
       ws.name_profile != writer.progress.name_profile || ws.name_binding != writer.progress.name_binding {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "capture writer is not active");
    }
    if !goose_wire_model::within(ws.accounting.output_bytes, bytes.len as u64, ws.limits.output_bytes) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "captured output limit exceeded");
    }
    if bytes.len == 0 { return goose_wire_workspace::work(ws, 0, 0); }
    var at: i64 = 0;
    while at < bytes.len {
        let end = at + min(256, bytes.len - at);
        let count = (end - at) as u64;
        if !goose_wire_workspace::work(ws, count, 0) ||
           !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, count, 0) { return false; }
        writer.pending.append(bytes[at..end]);
        ws.accounting.output_bytes += count;
        at = end;
        if !goose_wire_workspace::cancellation_probe(ws, count, 0) { return false; }
    }
    return true;
}
// Ordinary synchronous custom hooks run once; their capture scope is explicit.
fn capture<V, F>(writer: CapturedWriter&, ws: goose_wire_workspace::DecodeWorkspace&,
                options_id: u64, value: const V&) -> bool {
    if writer.progress.state != goose_wire_model::State.Ready || writer.progress.retired {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "capture requires a ready writer");
    }
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, options_id) ||
       !bind(writer.progress, ws) { return false; }
    let ok = F(value, writer, ws);
    if !ok || ws.error.category != goose_wire_error::Category.None {
        let category = if ws.error.category == goose_wire_error::Category.None { goose_wire_error::Category.APIState } else { ws.error.category };
        goose_wire_workspace::fail(ws, category, 0, "capture codec failed without a diagnostic");
        writer.progress.state = ws.state;
        return false;
    }
    writer.progress.length = writer.pending.len;
    writer.progress.state = goose_wire_model::State.Suspended;
    ws.state = goose_wire_model::State.Suspended;
    return true;
}
fn matches<S>(progress: DrainState&, ws: goose_wire_workspace::DecodeWorkspace&, sink: SinkLease<S>&) -> bool {
    return ws.identity == progress.workspace_id && ws.generation == progress.workspace_generation &&
        ws.options_id == progress.options_id && ws.limits == progress.limits &&
        ws.name_profile == progress.name_profile && ws.name_binding == progress.name_binding &&
        !ws.output_polling && sink.active && sink.identity != 0 &&
        (progress.sink_identity == 0 || (progress.sink_identity == sink.identity && progress.sink_epoch == sink.epoch));
}
fn poll<S, F>(progress: DrainState&, data: const u8[:], finished: bool,
              ws: goose_wire_workspace::DecodeWorkspace&, sink: SinkLease<S>&) -> DrainStatus {
    if !matches(progress, ws, sink) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "output owner, sink lease or options changed");
        return DrainStatus.Error;
    }
    if ws.error.category != goose_wire_error::Category.None {
        progress.state = ws.state;
        return DrainStatus.Error;
    }
    if progress.position > data.len || (progress.state == goose_wire_model::State.Suspended && progress.length != data.len) ||
       (progress.state != goose_wire_model::State.Active && progress.state != goose_wire_model::State.Suspended &&
        progress.state != goose_wire_model::State.Complete) ||
       (progress.state == goose_wire_model::State.Suspended && ws.state != goose_wire_model::State.Suspended) ||
       (progress.state == goose_wire_model::State.Complete && (!finished || data.len != progress.length)) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "invalid output continuation");
        return DrainStatus.Error;
    }
    if (ws.output_cursor_identity != 0 && (ws.output_cursor_identity != progress.identity ||
        ws.output_cursor_version != progress.version)) || ws.output_cursor_version == 0xFFFFFFFFFFFFFFFF {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "stale or exhausted output cursor");
        return DrainStatus.Error;
    }
    if progress.state != goose_wire_model::State.Complete &&
       !goose_wire_workspace::work(ws, 0, progress.bytes_written) {
        progress.state = ws.state;
        return DrainStatus.Error;
    }
    ws.output_cursor_identity = progress.identity;
    ws.output_cursor_version++;
    progress.version = ws.output_cursor_version;
    progress.sink_identity = sink.identity;
    progress.sink_epoch = sink.epoch;
    progress.length = data.len;
    progress.state = goose_wire_model::State.Suspended;
    ws.state = goose_wire_model::State.Suspended;
    while progress.position < data.len {
        // Ready can loop within one poll. Revalidate before EVERY callback,
        // not just the public resume boundary, without replaying accepted bytes.
        if !matches(progress, ws, sink) || ws.state != goose_wire_model::State.Suspended ||
           ws.output_cursor_identity != progress.identity || ws.output_cursor_version != progress.version {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "sink callback changed its output continuation");
            progress.state = ws.state;
            return DrainStatus.Error;
        }
        if !goose_wire_workspace::work(ws, 1, progress.bytes_written) {
            progress.state = ws.state;
            return DrainStatus.Error;
        }
        if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.SinkPoll, progress.bytes_written) {
            progress.state = ws.state;
            return DrainStatus.Error;
        }
        let offered = data[progress.position..];
        ws.output_polling = true;
        let result = F(sink.state, offered);
        ws.output_polling = false;
        if result.accepted > offered.len as u64 {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "sink accepted more bytes than offered");
            progress.state = ws.state;
            return DrainStatus.Error;
        }
        progress.position += result.accepted as i64;
        progress.bytes_written += result.accepted;
        if ws.error.category != goose_wire_error::Category.None { progress.state = ws.state; return DrainStatus.Error; }
        if !matches(progress, ws, sink) || ws.state != goose_wire_model::State.Suspended ||
           ws.output_cursor_identity != progress.identity || ws.output_cursor_version != progress.version {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "sink callback changed its output continuation");
            progress.state = ws.state;
            return DrainStatus.Error;
        }
        if result.status == PollStatus.Error {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.IO, progress.bytes_written, "sink error after accepted prefix");
            progress.state = ws.state;
            return DrainStatus.Error;
        }
        if result.accepted == 0 && result.status != PollStatus.WouldBlock {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "ready sink made no progress");
            progress.state = ws.state;
            return DrainStatus.Error;
        }
        // One bounded package poll step; time spent inside F is trusted host
        // work, not an uninterruptible package-controlled byte loop.
        if !goose_wire_workspace::cancellation_probe(ws, 1, progress.bytes_written) {
            progress.state = ws.state;
            return DrainStatus.Error;
        }
        if result.status == PollStatus.WouldBlock && progress.position < data.len { return DrainStatus.NeedOutput; }
    }
    progress.state = if finished { goose_wire_model::State.Complete } else { goose_wire_model::State.Active };
    ws.state = progress.state;
    return DrainStatus.Complete;
}
fn drain<S, F>(writer: CapturedWriter&, ws: goose_wire_workspace::DecodeWorkspace&,
              generation: u64, options_id: u64, sink: SinkLease<S>&) -> DrainStatus {
    if generation != writer.progress.generation || options_id != writer.progress.options_id {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, writer.progress.bytes_written, "invalid output generation or options");
        return DrainStatus.Error;
    }
    return poll(writer.progress, writer.pending, true, ws, sink, F);
}
// Generated frame dispatchers call this after advancing their codec PC. JSON
// exposes active prefixes; binary encoders explicitly retain a root byte spool.
fn checkpoint<E, S, F>(progress: DrainState&, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&,
                      sink: SinkLease<S>&) -> DrainStatus {
    let bytes, available = goose_wire_encode::output_view(encoder, ws);
    if !available { return DrainStatus.Error; }
    if progress.state == goose_wire_model::State.Ready && !bind(progress, ws) { return DrainStatus.Error; }
    return poll(progress, bytes, goose_wire_encode::output_complete(encoder), ws, sink, F);
}
fn cancel(progress: DrainState&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if progress.workspace_id != ws.identity || progress.workspace_generation != ws.generation ||
       (progress.state != goose_wire_model::State.Active && progress.state != goose_wire_model::State.Suspended) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "cannot cancel an unrelated or terminal output");
    }
    let category = if ws.error.category == goose_wire_error::Category.None { goose_wire_error::Category.Cancelled } else { ws.error.category };
    goose_wire_workspace::fail(ws, category, progress.bytes_written, "output cancelled");
    progress.state = ws.state;
    return false;
}
fn cancel(writer: CapturedWriter&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return cancel(writer.progress, ws); }
fn can_reset(progress: DrainState&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if progress.generation == 0xFFFFFFFFFFFFFFFF {
        progress.retired = true;
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "writer generation exhausted");
    }
    if progress.state == goose_wire_model::State.Active || progress.state == goose_wire_model::State.Suspended {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "cancel active output before reset");
    }
    return true;
}
fn reset(progress: DrainState&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !can_reset(progress, ws) { return false; }
    if progress.workspace_id == ws.identity && progress.workspace_generation == ws.generation &&
       ws.output_cursor_identity == progress.identity {
        if ws.output_cursor_version == 0xFFFFFFFFFFFFFFFF {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, progress.bytes_written, "output cursor version exhausted");
        }
        ws.output_cursor_version++;
    }
    progress = DrainState { identity: progress.identity, generation: progress.generation + 1 };
    return true;
}
fn reset(writer: CapturedWriter&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !can_reset(writer.progress, ws) { return false; }
    if writer.progress.workspace_id == ws.identity && writer.progress.workspace_generation == ws.generation &&
       !goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool, writer.pending.len as u64, writer.progress.bytes_written) { return false; }
    if !reset(writer.progress, ws) { return false; }
    writer.pending.resize(0, 0);
    return true;
}
