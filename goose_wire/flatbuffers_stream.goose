// Incremental size-prefixed transport. Random access is required for the
// signed vtable offsets, so only the current frame is buffered. The caller
// retains unread bytes after ValueComplete, including any further frames.
namespace goose_wire_flatbuffers;
namespace W = goose_wire_workspace;
namespace M = goose_wire_model;
namespace E = goose_wire_error;
namespace T = goose_wire_tape;
import std;
import binary;
import model;
import workspace;
import error;
import tape;

enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
root struct Reader {
    schema: Schema&, doc: T::DocumentOwner&, ws: W::DecodeWorkspace&,
    options: Options = Options { size_prefixed: true },
    state: M::State = M::State.Ready, generation: u64 = 0,
    epoch: u64 = 0, expected: u32 = 0, limits: M::Limits = M::Limits {},
    identifier: u8[..4] = [], emit_defaults: bool = false,
    buffer: u8[>..] = []
}
fn release_frame(r: Reader&) {
    let n = r.buffer.len as u64;
    if r.generation == r.ws.generation && n > 0 {
        assert(W::release_component_scratch(r.ws, M::MemoryComponent.ByteSpool, n, 0));
    }
    r.buffer.resize(0, 0);
    r.state = r.ws.state;
}
fn cancel(r: Reader&) -> bool {
    if r.state != M::State.Suspended || r.generation != r.ws.generation || r.ws.state != M::State.Suspended {
        return W::fail(r.ws, E::Category.APIState, 0, "FlatBuffers reader is not suspended");
    }
    W::fail(r.ws, E::Category.Cancelled, r.buffer.len as u64, "FlatBuffers frame cancelled");
    release_frame(r);
    return false;
}
fn feed(r: Reader&, bytes: const u8[:], final: bool) -> FeedResult {
    if r.state == M::State.Ready {
        if !W::begin(r.ws, M::Format.FlatBuffers, r.ws.limits, 0) || !T::begin(r.doc, r.ws, M::Domain.Wire, 0) {
            return FeedResult { 0, Status.Error };
        }
        if !r.options.size_prefixed {
            W::fail(r.ws, E::Category.APIState, 0, "incremental FlatBuffers requires size prefixes");
            return FeedResult { 0, Status.Error };
        }
        let profile, valid = schema_options(r.schema, r.options, r.ws);
        if !valid { return FeedResult { 0, Status.Error }; }
        if profile.identifier.len != 0 && profile.identifier.len != 4 {
            W::fail(r.ws, E::Category.InvalidLength, 0, "file identifier must be four bytes");
            return FeedResult { 0, Status.Error };
        }
        r.identifier.append(profile.identifier);
        r.emit_defaults = profile.emit_defaults;
        r.generation = r.ws.generation;
        r.limits = r.ws.limits;
        r.epoch = r.doc.epoch;
    } else if r.state != M::State.Suspended || r.generation != r.ws.generation || r.epoch != r.doc.epoch ||
              r.limits != r.ws.limits || !r.options.size_prefixed || r.options.emit_defaults != r.emit_defaults ||
              (r.options.identifier.len != 0 && r.identifier != r.options.identifier) || !W::resume(r.ws, r.generation, 0) {
        W::fail(r.ws, E::Category.APIState, 0, "stale FlatBuffers frame reader");
        release_frame(r);
        return FeedResult { 0, Status.Error };
    }
    r.state = M::State.Active;
    defer { if r.state != M::State.Suspended { release_frame(r); } }
    var used: u64 = 0;
    if !tick(r.ws, r.buffer.len as u32) { return FeedResult { 0, Status.Error }; }
    while used < bytes.len as u64 {
        let end: u32 = if r.expected == 0 { 4 } else { r.expected };
        let offset = r.buffer.len as u64;
        let n = min(256, min(end - offset, bytes.len as u64 - used));
        if !W::admit_input(r.ws, n, offset) || !W::work(r.ws, n, offset) ||
           !W::reserve_component(r.ws, M::MemoryComponent.ByteSpool, n, offset) { return FeedResult { used, Status.Error }; }
        r.buffer.append(bytes[(used as i64)..((used + n) as i64)]);
        used += n;
        if !W::cancellation_probe(r.ws, n, offset + n) { return FeedResult { used, Status.Error }; }
        if r.buffer.len != end { continue; }
        if r.expected == 0 {
            let count = binary::u32le(r.buffer, 0);
            if count < 12 {
                W::fail(r.ws, E::Category.InvalidLength, 0, "FlatBuffers frame smaller than minimal root table");
                return FeedResult { used, Status.Error };
            }
            if !W::admit_extent(r.ws, 4, count, min(MAX_BUFFER, min(r.limits.input_bytes, r.limits.scratch_bytes)), 0, "FlatBuffers frame exceeds input or scratch budget") {
                return FeedResult { used, Status.Error };
            }
            r.expected = count + 4;
        } else {
            let options = Options { size_prefixed: true, identifier: r.identifier, emit_defaults: r.emit_defaults };
            if !walk_admitted(r.buffer, r.schema, r.doc, r.ws, options, true) { return FeedResult { used, Status.Error }; }
            return FeedResult { used, Status.ValueComplete };
        }
    }
    if final {
        W::fail(r.ws, E::Category.UnexpectedEnd, r.buffer.len as u64, "truncated size-prefixed FlatBuffers frame");
        return FeedResult { used, Status.Error };
    }
    r.state = M::State.Suspended;
    r.ws.state = M::State.Suspended;
    return FeedResult { used, Status.NeedInput };
}
