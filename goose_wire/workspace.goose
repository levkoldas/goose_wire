namespace goose_wire_workspace;
import std;
import model;
import error;
import siphash;

struct Frame {
    kind: u8 = 0,
    state: u8 = 0,
    token: u32 = 0,
    count: u64 = 0,
    mark: u64 = 0,
    position: u64 = 0
}
struct Slot { field: u32, start: u32, end: u32, present: bool }
struct CursorRecord {
    identity: u64 = 0,
    version: u64 = 0,
    position: u32 = 0,
    end: u32 = 0,
    parent: u32 = 0xFFFFFFFF,
    parent_version: u64 = 0,
    remaining: u64 = 0,
    kind: u8 = 0,
    phase: u8 = 0
}
struct Mark {
    tokens: i64, bytes: i64, frames: i64, slots: i64, indices: i64,
    path: i64, cursors: i64, scratch_bytes: u64,
    components: goose_wire_model::ComponentBytes = goose_wire_model::ComponentBytes {}
}
root struct DecodeWorkspace {
    tokens: goose_wire_model::Token[>..<] = [],
    bytes: u8[>..<] = [],
    frames: Frame[>..<] = [],
    slots: Slot[>..<] = [],
    indices: u32[>..<] = [],
    path: goose_wire_error::Segment[>..<] = [],
    cursors: CursorRecord[>..<] = [],
    // Reused caller-owned numeric limb buffers; helpers clear live lengths and
    // release their reservation before returning (including failure).
    numeric_numerator: u32[>..<] = [],
    numeric_denominator: u32[>..<] = [],
    numeric_comparison: u32[>..<] = [],
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    accounting: goose_wire_model::Accounting = goose_wire_model::Accounting {},
    test_failure_plan: goose_wire_model::TestFailurePlan = goose_wire_model::TestFailurePlan {},
    test_cancellation_plan: goose_wire_model::TestCancellationPlan = goose_wire_model::TestCancellationPlan {},
    test_traversal_edges: goose_wire_model::TestTraversalEdge[>..<] = [],
    error: goose_wire_error::Error = goose_wire_error::Error {},
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    format: goose_wire_model::Format = goose_wire_model::Format.Model,
    generation: u64 = 0,
    identity: u64 = goose_wire_model::issue_identity(),
    cursor_identity: u64 = 0,
    options_id: u64 = 0,
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    output_cursor_identity: u64 = 0,
    output_cursor_version: u64 = 0,
    output_polling: bool = false,
    // Internal direct-binary fragment routing; never a public wire profile.
    // Temporary spool growth competes with scratch, not committed output.
    output_is_scratch: bool = false,
    cancelled: bool = false,
    retired: bool = false
}
fn fail(ws: DecodeWorkspace&, category: goose_wire_error::Category, offset: u64,
        detail: const u8[:]) -> bool {
    if ws.error.category == goose_wire_error::Category.None {
        // Error owns its inline path/detail allowance independently of scratch.
        // No reservation, formatting allocation, or recursive failure is needed.
        goose_wire_error::set(ws.error, category, ws.format, offset, detail, ws.limits.error_detail);
        ws.accounting.error_detail_bytes = ws.error.detail.len as u64;
        ws.accounting.peak_error_detail_bytes = max(ws.accounting.peak_error_detail_bytes, ws.accounting.error_detail_bytes);
        let count = min(ws.path.len, 128);
        for segment in ws.path[..count] { ws.error.path.push(segment); }
    }
    ws.state = if ws.error.category == goose_wire_error::Category.Cancelled {
        goose_wire_model::State.Cancelled
    } else { goose_wire_model::State.Failed };
    return false;
}
fn normalization_collision(ws: DecodeWorkspace&, offset: u64, detail: const u8[:]) -> bool {
    let fresh = ws.error.category == goose_wire_error::Category.None;
    fail(ws, goose_wire_error::Category.DuplicateField, offset, detail);
    if fresh { ws.error.stage = goose_wire_error::Stage.Normalization; }
    return false;
}
// DOCX sections 16/19: normalized-key work is independently bounded and is
// part of total operation work. Both admissions precede protected mutation.
fn key_work(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if !goose_wire_model::within(ws.accounting.key_work, amount, ws.limits.key_work) {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "key normalization work budget exceeded");
    }
    if !work(ws, amount, offset) { return false; }
    ws.accounting.key_work += amount;
    return true;
}
fn retain_candidate(set: goose_wire_error::CandidateErrors&, ws: DecodeWorkspace&,
                    variant: u32, progress: u32) -> bool {
    if !goose_wire_error::candidate_mismatch(ws.error.category) { return false; }
    let retain = set.causes.len < min(ws.limits.candidate_errors, 8) as i64;
    if retain && ws.accounting.candidate_summaries == 0xFFFFFFFFFFFFFFFF {
        goose_wire_error::clear(ws.error);
        return fail(ws, goose_wire_error::Category.LimitExceeded, 0, "candidate summary counter exhausted");
    }
    // One bounded diagnostic-copy block (inline capacities are fixed). Clear
    // the mismatch during admission so an injected fatal error is not masked.
    let mismatch = ws.error;
    goose_wire_error::clear(ws.error);
    if !work(ws, 1, mismatch.offset) { return false; }
    ws.error = mismatch;
    if !goose_wire_error::retain_candidate(set, ws.error, variant, progress,
        ws.limits.candidate_errors, ws.limits.error_detail) { return false; }
    if retain { ws.accounting.candidate_summaries++; }
    return true;
}
fn configure_name_profile(ws: DecodeWorkspace&, profile: goose_wire_model::DynamicNameProfile) -> bool {
    if ws.state != goose_wire_model::State.Ready || ws.retired {
        return fail(ws, goose_wire_error::Category.APIState, 0, "name profile requires a ready workspace");
    }
    ws.name_profile = profile;
    ws.name_binding = 0;
    return true;
}
// Test-only, allocation-free admission probes. Nested helpers each count their
// own boundary. Failure precedes that boundary's side effects and uses a fatal
// candidate category, never an ordinary speculative mismatch.
fn configure_test_failure(ws: DecodeWorkspace&, mode: goose_wire_model::TestFailureMode,
                          fail_at: u64 = 0) -> bool {
    if ws.state != goose_wire_model::State.Ready || ws.retired ||
       (mode == goose_wire_model::TestFailureMode.FailAt && fail_at == 0) ||
       (mode != goose_wire_model::TestFailureMode.FailAt && fail_at != 0) {
        return fail(ws, goose_wire_error::Category.APIState, 0, "invalid test failure plan or workspace not ready");
    }
    ws.test_failure_plan = goose_wire_model::TestFailurePlan { mode: mode, fail_at: fail_at };
    return true;
}
// Reuses the explicit Observe plan. No trace storage is acquired until an
// actual structural advance is observed. The hard cap bounds test resources;
// exhaustion is a fatal limit failure and normal decoder rollback still runs.
fn configure_test_traversal(ws: DecodeWorkspace&, max_edges: u32) -> bool {
    if max_edges == 0 || max_edges > 4096 {
        return fail(ws, goose_wire_error::Category.APIState, 0, "test traversal trace bound must be 1..4096");
    }
    if !configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe) { return false; }
    ws.test_failure_plan.traversal_limit = max_edges;
    return true;
}
fn test_traversal_edge(ws: DecodeWorkspace&, owner: u64, epoch: u64,
                       parent: u32, child: u32, next: u32) -> bool {
    if ws.test_failure_plan.traversal_limit == 0 { return true; }
    if ws.error.category != goose_wire_error::Category.None { return false; }
    if ws.test_traversal_edges.len >= ws.test_failure_plan.traversal_limit as i64 {
        return fail(ws, goose_wire_error::Category.LimitExceeded, 0, "test traversal trace bound exceeded");
    }
    ws.test_traversal_edges.push(goose_wire_model::TestTraversalEdge { owner, epoch, parent, child, next });
    return true;
}
fn test_traversal_metadata_peek(ws: DecodeWorkspace&) -> bool {
    if ws.test_failure_plan.traversal_limit == 0 { return true; }
    if ws.error.category != goose_wire_error::Category.None { return false; }
    if ws.test_failure_plan.traversal_metadata_peeks == 0xFFFFFFFFFFFFFFFF {
        return fail(ws, goose_wire_error::Category.LimitExceeded, 0, "test traversal metadata counter exhausted");
    }
    ws.test_failure_plan.traversal_metadata_peeks++;
    return true;
}
fn configure_test_cancellation(ws: DecodeWorkspace&, after_work: u64) -> bool {
    if ws.state != goose_wire_model::State.Ready || ws.retired {
        return fail(ws, goose_wire_error::Category.APIState, 0, "test cancellation requires a ready workspace");
    }
    ws.test_cancellation_plan = goose_wire_model::TestCancellationPlan {
        enabled: true, after_work: after_work, probe_serial: ws.test_cancellation_plan.probe_serial
    };
    return true;
}
fn configure_test_cancellation_probe(ws: DecodeWorkspace&, ordinal: u64) -> bool {
    if ws.state != goose_wire_model::State.Ready || ws.retired || ordinal == 0 {
        return fail(ws, goose_wire_error::Category.APIState, 0, "test cancellation probe requires a ready workspace and nonzero ordinal");
    }
    ws.test_cancellation_plan = goose_wire_model::TestCancellationPlan {
        enabled: true, after_probe: ordinal, probe_serial: ws.test_cancellation_plan.probe_serial
    };
    return true;
}
// Call after each actual completed bounded block, even when work was prepaid.
// Cleanup never calls this helper: cancellation cannot prevent owner release.
fn cancellation_probe(ws: DecodeWorkspace&, completed_work: u64, offset: u64) -> bool {
    if ws.error.category != goose_wire_error::Category.None { return false; }
    if completed_work > goose_wire_model::CANCELLATION_PROBE_WORK {
        return fail(ws, goose_wire_error::Category.InternalInvariant, offset, "cancellation block exceeds declared work bound");
    }
    if !test_failure(ws, goose_wire_model::TestFailurePoint.CancellationProbe, offset) { return false; }
    if ws.accounting.cancellation_probes == 0xFFFFFFFFFFFFFFFF ||
       !goose_wire_model::within(ws.accounting.cancellation_probe_work, completed_work, 0xFFFFFFFFFFFFFFFF) ||
       (ws.test_cancellation_plan.enabled &&
        (ws.test_cancellation_plan.observed_probes == 0xFFFFFFFFFFFFFFFF ||
         ws.test_cancellation_plan.probe_serial == 0xFFFFFFFFFFFFFFFF ||
         !goose_wire_model::within(ws.test_cancellation_plan.observed_work, completed_work, 0xFFFFFFFFFFFFFFFF))) {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "cancellation probe counter exhausted");
    }
    ws.accounting.cancellation_probes++;
    ws.accounting.cancellation_probe_work += completed_work;
    ws.accounting.max_probe_block = max(ws.accounting.max_probe_block, completed_work);
    if ws.test_cancellation_plan.enabled {
        ws.test_cancellation_plan.observed_probes++;
        ws.test_cancellation_plan.probe_serial++;
        ws.test_cancellation_plan.observed_work += completed_work;
        if (ws.test_cancellation_plan.after_probe != 0 &&
            ws.test_cancellation_plan.observed_probes == ws.test_cancellation_plan.after_probe) ||
           (ws.test_cancellation_plan.after_probe == 0 &&
            ws.test_cancellation_plan.observed_work >= ws.test_cancellation_plan.after_work) {
            ws.test_cancellation_plan.fired = true;
            ws.cancelled = true;
        }
    }
    if ws.cancelled { return fail(ws, goose_wire_error::Category.Cancelled, offset, "operation cancelled"); }
    return true;
}
fn test_failure(ws: DecodeWorkspace&, point: goose_wire_model::TestFailurePoint, offset: u64) -> bool {
    if ws.test_failure_plan.mode == goose_wire_model::TestFailureMode.Disabled { return true; }
    if ws.error.category != goose_wire_error::Category.None { return false; }
    if ws.test_failure_plan.admissions == 0xFFFFFFFFFFFFFFFF {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "test admission counter exhausted");
    }
    ws.test_failure_plan.admissions++;
    ws.test_failure_plan.last_point = point;
    ws.test_failure_plan.last_offset = offset;
    if ws.test_failure_plan.mode == goose_wire_model::TestFailureMode.FailAt &&
       ws.test_failure_plan.admissions == ws.test_failure_plan.fail_at {
        ws.test_failure_plan.fired = true;
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "injected library admission failure");
    }
    return true;
}
fn work(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if !test_failure(ws, goose_wire_model::TestFailurePoint.Work, offset) { return false; }
    if !cancellation_probe(ws, 0, offset) { return false; }
    if !goose_wire_model::within(ws.accounting.work, amount, ws.limits.work) {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "work budget exceeded");
    }
    ws.accounting.work += amount;
    return true;
}
fn admit_extent(ws: DecodeWorkspace&, current: u64, amount: u64, limit: u64,
                offset: u64, detail: const u8[:]) -> bool {
    if !goose_wire_model::within(current, amount, limit) {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, detail);
    }
    return true;
}
fn admit_native_bytes(ws: DecodeWorkspace&, current: u64, additional: u64, offset: u64) -> bool {
    return admit_extent(ws, current, additional, 0x7FFFFFFFFFFFFFFF,
        offset, "byte length exceeds native slice extent");
}
fn admit_output(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if !admit_extent(ws, ws.accounting.output_bytes, amount, ws.limits.output_bytes,
        offset, "output byte budget exceeded") || !work(ws, amount, offset) { return false; }
    ws.accounting.output_bytes += amount;
    return true;
}
fn admit_depth(ws: DecodeWorkspace&, current: u64, additional: u64, offset: u64) -> bool {
    return admit_extent(ws, current, additional, ws.limits.depth as u64, offset, "nesting depth exceeded");
}
// A wire projection can introduce containers without pushing a model frame.
fn output_depth(ws: DecodeWorkspace&, current: u64, additional: u64) -> bool {
    if !admit_depth(ws, current, additional, 0) { return false; }
    ws.accounting.max_depth = max(ws.accounting.max_depth, (current + additional) as u32);
    return true;
}
fn admit_pieces(ws: DecodeWorkspace&, current: u64, additional: u64, offset: u64) -> bool {
    return admit_extent(ws, current, additional, min(ws.limits.pieces, 0xFFFFFFFF),
        offset, "output piece count or index exceeded");
}
fn reserve_array(ws: DecodeWorkspace&, count: u64, element_size: u64, offset: u64) -> bool {
    if element_size != 0 && count > 0xFFFFFFFFFFFFFFFF / element_size {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "array byte size overflows u64");
    }
    return reserve(ws, count * element_size, offset);
}
fn reserve(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if !test_failure(ws, goose_wire_model::TestFailurePoint.Scratch, offset) { return false; }
    if !work(ws, 1, offset) { return false; }
    if !goose_wire_model::within(ws.accounting.scratch_bytes, amount, ws.limits.scratch_bytes) {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "scratch budget exceeded");
    }
    ws.accounting.scratch_bytes += amount;
    ws.accounting.peak_scratch_bytes = max(ws.accounting.peak_scratch_bytes, ws.accounting.scratch_bytes);
    return true;
}
fn release_scratch(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if amount > ws.accounting.scratch_bytes {
        return fail(ws, goose_wire_error::Category.APIState, offset, "scratch reservation underflow");
    }
    ws.accounting.scratch_bytes -= amount;
    return true;
}
// Classification is separate from the storage budget: result owners can retain
// decoded text, while scratch owners retain temporary spools and indexes.
fn retain_component(ws: DecodeWorkspace&, kind: goose_wire_model::MemoryComponent,
                    amount: u64, result: bool, offset: u64) -> bool {
    let scratch = goose_wire_model::component(ws.accounting.scratch_components, kind);
    let owned = goose_wire_model::component(ws.accounting.result_components, kind);
    if !goose_wire_model::within(scratch, owned, 0xFFFFFFFFFFFFFFFF) ||
       !goose_wire_model::within(scratch + owned, amount, 0xFFFFFFFFFFFFFFFF) {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "memory component counter exhausted");
    }
    if result {
        goose_wire_model::set_component(ws.accounting.result_components, kind, owned + amount);
    } else {
        goose_wire_model::set_component(ws.accounting.scratch_components, kind, scratch + amount);
    }
    let live = scratch + owned + amount;
    goose_wire_model::set_component(ws.accounting.peak_components, kind,
        max(goose_wire_model::component(ws.accounting.peak_components, kind), live));
    return true;
}
fn release_component(ws: DecodeWorkspace&, kind: goose_wire_model::MemoryComponent,
                     amount: u64, result: bool, offset: u64) -> bool {
    let current = if result { goose_wire_model::component(ws.accounting.result_components, kind) }
        else { goose_wire_model::component(ws.accounting.scratch_components, kind) };
    if amount > current {
        return fail(ws, goose_wire_error::Category.APIState, offset, "memory component reservation underflow");
    }
    if result { goose_wire_model::set_component(ws.accounting.result_components, kind, current - amount); }
    else { goose_wire_model::set_component(ws.accounting.scratch_components, kind, current - amount); }
    return true;
}
fn reserve_component(ws: DecodeWorkspace&, kind: goose_wire_model::MemoryComponent,
                     amount: u64, offset: u64) -> bool {
    if !reserve(ws, amount, offset) { return false; }
    if !retain_component(ws, kind, amount, false, offset) {
        release_scratch(ws, amount, offset);
        return false;
    }
    return true;
}
fn release_component_scratch(ws: DecodeWorkspace&, kind: goose_wire_model::MemoryComponent,
                             amount: u64, offset: u64) -> bool {
    if amount > ws.accounting.scratch_bytes {
        return fail(ws, goose_wire_error::Category.APIState, offset, "scratch reservation underflow");
    }
    if !release_component(ws, kind, amount, false, offset) { return false; }
    return release_scratch(ws, amount, offset);
}
// Result reservations describe live logical payload/tables, not physical capacity.
// Releasing or restoring a reservation never rewinds an operation's high water.
fn reserve_result(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if !test_failure(ws, goose_wire_model::TestFailurePoint.Result, offset) { return false; }
    if !goose_wire_model::within(ws.accounting.result_bytes, amount, ws.limits.result_bytes) {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "result budget exceeded");
    }
    ws.accounting.result_bytes += amount;
    ws.accounting.peak_result_bytes = max(ws.accounting.peak_result_bytes, ws.accounting.result_bytes);
    return true;
}
fn release_result(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if amount > ws.accounting.result_bytes {
        return fail(ws, goose_wire_error::Category.APIState, offset, "result reservation underflow");
    }
    ws.accounting.result_bytes -= amount;
    return true;
}
fn retain_tokens(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if !test_failure(ws, goose_wire_model::TestFailurePoint.RetainTokens, offset) { return false; }
    if !goose_wire_model::within(ws.accounting.retained_tokens, amount, 0xFFFFFFFFFFFFFFFF) {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "retained token count overflow");
    }
    ws.accounting.retained_tokens += amount;
    ws.accounting.peak_tokens = max(ws.accounting.peak_tokens, ws.accounting.retained_tokens);
    return true;
}
fn release_tokens(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if amount > ws.accounting.retained_tokens {
        return fail(ws, goose_wire_error::Category.APIState, offset, "retained token count underflow");
    }
    ws.accounting.retained_tokens -= amount;
    return true;
}
fn mark(ws: DecodeWorkspace&) -> Mark {
    return Mark { ws.tokens.len, ws.bytes.len, ws.frames.len, ws.slots.len,
                  ws.indices.len, ws.path.len, ws.cursors.len, ws.accounting.scratch_bytes,
                  ws.accounting.scratch_components };
}
// Call only after all references to the discarded suffix have ended.
// In particular, work/input/output counters are never rewound by a retry.
// Marks intentionally exclude the test plan/counter as well as cumulative
// work/input/output/tokens/candidates: restoring scratch never replays a probe.
fn restore(ws: DecodeWorkspace&, saved: Mark) -> bool {
    if saved.tokens > ws.tokens.len || saved.bytes > ws.bytes.len ||
       saved.frames > ws.frames.len || saved.slots > ws.slots.len ||
       saved.indices > ws.indices.len || saved.path > ws.path.len || saved.cursors > ws.cursors.len ||
       saved.scratch_bytes > ws.accounting.scratch_bytes ||
       saved.components.byte_spool > ws.accounting.scratch_components.byte_spool ||
       saved.components.decoded_text > ws.accounting.scratch_components.decoded_text ||
       saved.components.duplicate_indexes > ws.accounting.scratch_components.duplicate_indexes ||
       saved.components.normalization_metadata > ws.accounting.scratch_components.normalization_metadata {
        return fail(ws, goose_wire_error::Category.APIState, 0, "invalid workspace mark");
    }
    if !release_tokens(ws, (ws.tokens.len - saved.tokens) as u64, 0) { return false; }
    ws.path.resize(saved.path, goose_wire_error::Segment { goose_wire_error::SegmentKind.Field });
    ws.cursors.resize(saved.cursors, CursorRecord {});
    ws.slots.resize(saved.slots, Slot { 0, 0, 0, false });
    ws.indices.resize(saved.indices, 0);
    ws.tokens.resize(saved.tokens, goose_wire_model::Token { 0 });
    ws.bytes.resize(saved.bytes, 0);
    ws.frames.resize(saved.frames, Frame {});
    ws.accounting.scratch_bytes = saved.scratch_bytes;
    ws.accounting.scratch_components = saved.components;
    return true;
}
fn reset(ws: DecodeWorkspace&) -> bool {
    if ws.generation == 0xFFFFFFFFFFFFFFFF {
        ws.retired = true;
        return fail(ws, goose_wire_error::Category.APIState, 0, "workspace generation exhausted");
    }
    ws.generation++;
    ws.tokens.resize(0, goose_wire_model::Token { 0 });
    ws.bytes.resize(0, 0);
    ws.frames.resize(0, Frame {});
    ws.numeric_numerator.resize(0, 0);
    ws.numeric_denominator.resize(0, 0);
    ws.numeric_comparison.resize(0, 0);
    ws.slots.resize(0, Slot { 0, 0, 0, false });
    ws.indices.resize(0, 0);
    ws.path.resize(0, goose_wire_error::Segment { goose_wire_error::SegmentKind.Field });
    ws.cursors.resize(0, CursorRecord {});
    ws.output_cursor_identity = 0;
    ws.output_cursor_version = 0;
    ws.output_polling = false;
    ws.output_is_scratch = false;
    ws.name_binding = 0;
    // This is the operation boundary: only here are accumulated peaks cleared.
    ws.accounting = goose_wire_model::Accounting {};
    ws.test_traversal_edges.resize(0, goose_wire_model::TestTraversalEdge { 0, 0, 0, 0, 0 });
    ws.test_failure_plan = goose_wire_model::TestFailurePlan {};
    ws.test_cancellation_plan = goose_wire_model::TestCancellationPlan {
        probe_serial: ws.test_cancellation_plan.probe_serial
    };
    ws.error = goose_wire_error::Error {};
    ws.cancelled = false;
    ws.state = goose_wire_model::State.Ready;
    return true;
}
fn begin(ws: DecodeWorkspace&, format: goose_wire_model::Format,
         limits: goose_wire_model::Limits, options_id: u64) -> bool {
    if ws.retired || ws.identity == 0 || ws.state != goose_wire_model::State.Ready {
        return fail(ws, goose_wire_error::Category.APIState, 0, "begin requires a ready workspace");
    }
    ws.format = format;
    ws.limits = limits;
    ws.options_id = options_id;
    if !test_failure(ws, goose_wire_model::TestFailurePoint.Begin, 0) { return false; }
    if ws.name_profile == goose_wire_model::DynamicNameProfile.HostSecret {
        let binding, available = goose_wire_siphash::ensure_host_key();
        if !available {
            return fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "host hash entropy unavailable; supply a host key or select bounded name sorting");
        }
        ws.name_binding = binding;
    } else { ws.name_binding = 0; }
    ws.state = goose_wire_model::State.Active;
    return true;
}
fn resume(ws: DecodeWorkspace&, generation: u64, options_id: u64) -> bool {
    if ws.state != goose_wire_model::State.Suspended || generation != ws.generation || options_id != ws.options_id {
        return fail(ws, goose_wire_error::Category.APIState, 0, "resume token does not match suspended operation");
    }
    ws.state = goose_wire_model::State.Active;
    return true;
}
fn admit_input(ws: DecodeWorkspace&, amount: u64, offset: u64) -> bool {
    if !test_failure(ws, goose_wire_model::TestFailurePoint.Input, offset) { return false; }
    if !goose_wire_model::within(ws.accounting.input_bytes, amount, ws.limits.input_bytes) {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "input byte budget exceeded");
    }
    ws.accounting.input_bytes += amount;
    return true;
}
fn push_token(ws: DecodeWorkspace&, token: goose_wire_model::Token, offset: u64) -> bool {
    if !test_failure(ws, goose_wire_model::TestFailurePoint.Token, offset) { return false; }
    if ws.tokens.len as u64 >= 0xFFFFFFFF {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "token index exceeds u32");
    }
    if ws.accounting.tokens == 0xFFFFFFFFFFFFFFFF {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "token admission counter exhausted");
    }
    if !reserve(ws, 32, offset) { return false; }
    if !retain_tokens(ws, 1, offset) { return false; }
    ws.tokens.push(token);
    ws.accounting.tokens++;
    return true;
}
fn push_frame(ws: DecodeWorkspace&, frame: Frame, offset: u64) -> bool {
    if !test_failure(ws, goose_wire_model::TestFailurePoint.Frame, offset) { return false; }
    if ws.frames.len as u64 >= ws.limits.depth {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "nesting depth exceeded");
    }
    if !reserve(ws, 30, offset) { return false; }
    ws.frames.push(frame);
    ws.accounting.max_depth = max(ws.accounting.max_depth, ws.frames.len as u32);
    return true;
}

fn begin_candidate(ws: DecodeWorkspace&, offset: u64) -> bool {
    if !test_failure(ws, goose_wire_model::TestFailurePoint.Candidate, offset) { return false; }
    if ws.accounting.candidates >= ws.limits.candidates {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "untagged candidate limit exceeded");
    }
    if !work(ws, 1, offset) { return false; }
    ws.accounting.candidates++;
    return true;
}
