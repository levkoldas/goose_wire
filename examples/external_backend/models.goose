namespace external_count;
import std;
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.integer;
import goose_wire.unicode;

struct Record { enabled: bool, number: u8 }
struct Unsupported { number: u16 }
enum Choice { Idle, Number { value: u8 }, Pair { first: u8, second: u8 }, Masked { number: u16 } }
struct Encoder { events: u32 = 0, workspace: u64 = 0, generation: u64 = 0 }
enum Result { Value { events: u32 }, Error { error: goose_wire_error::Error } }
fn unsupported(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "unsupported count backend operation");
}
fn active(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if encoder.workspace != ws.identity || encoder.generation != ws.generation || ws.state != goose_wire_model::State.Active {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "count operation is not active on this workspace generation");
    }
    return true;
}
fn accept(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !active(encoder, ws) || !goose_wire_workspace::work(ws, 1, 0) { return false; }
    if encoder.events == 0xFFFFFFFF { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "event counter exhausted"); }
    if ws.frames.len == 0 {
        if encoder.events != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "count operation already has a root"); }
    } else {
        let frame .= ws.frames[ws.frames.len - 1];
        if frame.count >= frame.mark { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "count compound exceeds its declared length"); }
        frame.count++;
    }
    encoder.events++;
    return true;
}
fn begin(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, limits, 0) { return false; }
    encoder.events = 0; encoder.workspace = ws.identity; encoder.generation = ws.generation;
    return true;
}
fn position(encoder: Encoder&) -> u32 { return encoder.events; }
fn boolean(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool { return accept(encoder, ws); }
fn unsigned(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, value: goose_wire_integer::UInt128) -> bool {
    if kind != goose_wire_model::U8 { return unsupported(ws); }
    if value.hi != 0 || value.lo > 255 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "U8 count event is out of range"); }
    return accept(encoder, ws);
}
fn scalar(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, a: u64, b: u64) -> bool {
    if kind != goose_wire_model::VARIANT_UNIT { return unsupported(ws); }
    return accept(encoder, ws);
}
fn signed(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, value: i64) -> bool { return unsupported(ws); }
fn signed128(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: goose_wire_integer::Int128) -> bool { return unsupported(ws); }
fn float32(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: f32) -> bool { return unsupported(ws); }
fn float64(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: f64) -> bool { return unsupported(ws); }
fn character(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u32) -> bool { return unsupported(ws); }
fn text(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: const u8[:]) -> bool {
    if value.len as u64 > ws.limits.string_bytes { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "count text exceeds byte limit"); }
    if !goose_wire_unicode::validate(value) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "count Text is not UTF-8"); }
    return accept(encoder, ws);
}
fn bytes(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: const u8[:]) -> bool { return unsupported(ws); }
fn unit(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return unsupported(ws); }
fn none(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return unsupported(ws); }
fn begin_compound(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, exact: bool, count: u64, identity: u64) -> bool {
    if kind != goose_wire_model::STRUCT && kind != goose_wire_model::VARIANT_NEWTYPE && kind != goose_wire_model::VARIANT_TUPLE { return unsupported(ws); }
    if !exact || count > 0x7FFFFFFFFFFFFFFF || (kind == goose_wire_model::VARIANT_NEWTYPE && count != 1) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "count compound requires an exact bounded length"); }
    if count > ws.limits.members { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "count compound member limit exceeded"); }
    if !accept(encoder, ws) { return false; }
    return goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { kind: kind, mark: if kind == goose_wire_model::STRUCT { count * 2 } else { count } }, 0);
}
fn end_compound(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !active(encoder, ws) { return false; }
    if ws.frames.len == 0 || ws.frames[ws.frames.len - 1].count != ws.frames[ws.frames.len - 1].mark { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "count compound has unfinished fields"); }
    ws.frames.resize(ws.frames.len - 1, goose_wire_workspace::Frame {});
    ws.accounting.scratch_bytes -= 30;
    return true;
}
fn identity(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, token: u32, type_name: const u8[:], variant_name: const u8[:]) -> bool {
    if !active(encoder, ws) { return false; }
    if token >= encoder.events || !goose_wire_unicode::validate(type_name) || !goose_wire_unicode::validate(variant_name) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid count identity"); }
    return true;
}
fn finish(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !active(encoder, ws) { return false; }
    if encoder.events == 0 || ws.frames.len != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "count root is incomplete"); }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn abort(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if encoder.workspace != ws.identity || encoder.generation != ws.generation { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "cannot abort unrelated counter"); }
    if !goose_wire_workspace::restore(ws, goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }) { return false; }
    return goose_wire_workspace::fail(ws, if ws.error.category == goose_wire_error::Category.None { goose_wire_error::Category.Cancelled } else { ws.error.category }, 0, "count operation aborted");
}
fn complete(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, success: bool) -> Result.. {
    if !success || ws.state != goose_wire_model::State.Complete || ws.error.category != goose_wire_error::Category.None {
        if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "count completion requires a completed root"); }
        return Result.Error { error: copy(ws.error) };
    }
    return Result.Value { events: encoder.events };
}
fn wrong_boolean(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u8) -> bool { return unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::UInt128 { value as u64, 0 }); }
fn canonical_fixture() -> bool {
    var encoder = Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    if !begin(encoder, ws, goose_wire_model::Limits {}) || !begin_compound(encoder, ws, goose_wire_model::STRUCT, true, 1, 0) ||
       !text(encoder, ws, "enabled") || !boolean(encoder, ws, true) || !end_compound(encoder, ws) || !finish(encoder, ws) { return false; }
    let result = complete(encoder, ws, true);
    match result {
        Value value => { return value.events == 3; },
        Error => { return false; }
    }
}
