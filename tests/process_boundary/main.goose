// Subprocess-only boundary probes. Growth is real parser tape allocation;
// conversion waiting is real application code, not a fabricated abort.
import std;
import os;
import goose_wire from "../../goose_wire";
import goose_wire.api;
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.decode;
import goose_wire.descriptor;

struct Sequence { count: u64 }
enum SequenceOutcome { Value { value: Sequence }, Error { error: goose_wire_error::Error } }
struct Positive { value: u8 }
enum PositiveOutcome { Value { value: Positive }, Error { error: goose_wire_error::Error } }
var decode_calls: u32 = 0;
var conversions: u32 = 0;
var wait_in_conversion = false;

fn decode_sequence(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> SequenceOutcome.. {
    decode_calls++;
    fn failure() {
        goose_wire_decode::decorate_error(value, ws);
        return SequenceOutcome.Error { error: copy(ws.error) } from decode_sequence;
    }
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) { failure(); }
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made || !goose_wire_decode::open(cursor, ws, false) { failure(); }
    let count = value.owner.tokens[value.index].c;
    if !goose_wire_decode::skip_remaining(cursor, ws) || !goose_wire_decode::complete(cursor, ws) { failure(); }
    return SequenceOutcome.Value { value: Sequence { count } };
}

// A handwritten conversion extension with the same owned-outcome entry contract
// as generated codecs. The library cannot interpose while this callback waits.
fn convert_positive(value: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> Positive {
    assert(value > 0);
    conversions++;
    let work = ws.accounting.work;
    let scratch = ws.accounting.scratch_bytes;
    let result = ws.accounting.result_bytes;
    assert(ws.error.category == goose_wire_error::Category.None && ws.state == goose_wire_model::State.Active);
    print("CALLBACK entered conversions=", conversions, " work=", work, " scratch=", scratch, " result=", result);
    flush_stdout();
    sleep_ms(if wait_in_conversion { 30000 } else { 10 });
    assert(ws.accounting.work == work && ws.accounting.scratch_bytes == scratch && ws.accounting.result_bytes == result);
    assert(ws.error.category == goose_wire_error::Category.None && ws.state == goose_wire_model::State.Active);
    print("CALLBACK returned ledger_unchanged=1");
    return Positive { value };
}
fn decode_positive(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> PositiveOutcome.. {
    decode_calls++;
    fn failure() {
        goose_wire_decode::decorate_error(value, ws);
        return PositiveOutcome.Error { error: copy(ws.error) } from decode_positive;
    }
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) { failure(); }
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { failure(); }
    let number, accepted = goose_wire_decode::unsigned(cursor, ws, 8);
    if !accepted { failure(); }
    if number == 0 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "positive value required");
        failure();
    }
    let converted = convert_positive(number as u8, ws);
    if !goose_wire_decode::complete(cursor, ws) { failure(); }
    return PositiveOutcome.Value { value: converted };
}
fn main() {
    let arguments = args();
    assert(arguments.len == 3);
    let mode = arguments[1];
    var input: u8[>..] = [];
    assert(read_file(arguments[2], input));
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(parse_ws.test_failure_plan.mode == goose_wire_model::TestFailureMode.Disabled);
    assert(decode_ws.test_failure_plan.mode == goose_wire_model::TestFailureMode.Disabled);
    print("BEGIN");
    flush_stdout();
    if mode == "callback-control" || mode == "callback-deadline" {
        wait_in_conversion = mode == "callback-deadline";
        // Small library budgets admit the scalar but do not impose wall time on
        // application code after dispatch. Neither cancellation nor injection is used.
        decode_ws.limits.work = 32;
        decode_ws.limits.scratch_bytes = 128;
        decode_ws.limits.result_bytes = 0;
        let outcome = goose_wire_api::decode_exact<PositiveOutcome..>(input, goose_wire_model::Format.JSON,
            graph, 0, parse_ws, decode_ws, goose_wire_api::Options {}, decode_positive);
        match outcome {
            Value item => {
                assert(item.value.value == 7 && conversions == 1 && decode_calls == 1);
                assert(decode_ws.state == goose_wire_model::State.Complete);
                assert(parse_ws.accounting.result_bytes == 0 && parse_ws.accounting.retained_tokens == 0);
                print("OUTCOME Value positive=", item.value.value);
            },
            Error => assert(false)
        }
    } else {
        assert(mode == "control" || mode == "roomy-control" || mode == "budget" || mode == "runtime");
        if mode == "budget" { parse_ws.limits.result_bytes = 4096; }
        let outcome = goose_wire_api::decode_exact<SequenceOutcome..>(input, goose_wire_model::Format.JSON,
            graph, 0, parse_ws, decode_ws, goose_wire_api::Options {}, decode_sequence);
        match outcome {
            Value item => {
                assert((mode == "control" && item.value.count == 8 || mode == "roomy-control" && item.value.count == 40000) && decode_calls == 1);
                assert(parse_ws.accounting.result_bytes == 0 && parse_ws.accounting.retained_tokens == 0);
                print("OUTCOME Value count=", item.value.count);
            },
            Error failure => {
                assert(mode == "budget" && decode_calls == 0);
                assert(failure.error.category == goose_wire_error::Category.LimitExceeded);
                assert(failure.error.format == goose_wire_model::Format.JSON && failure.error.detail.len > 0);
                assert(parse_ws.accounting.peak_result_bytes <= 4096);
                assert(parse_ws.accounting.result_bytes == 0 && parse_ws.accounting.retained_tokens == 0);
                assert(parse_ws.accounting.scratch_bytes == 0 && parse_ws.frames.len == 0 && parse_ws.path.len == 0);
                let offset = failure.error.offset;
                let detail = copy(failure.error.detail);
                assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
                assert(failure.error.category == goose_wire_error::Category.LimitExceeded && failure.error.offset == offset);
                assert(failure.error.detail == detail);
                print("OUTCOME Error LimitExceeded owned=1 decode_calls=0 retained=0");
            }
        }
    }
    print("END");
}
