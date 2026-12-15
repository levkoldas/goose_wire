import std;
import transcode;
import model;
import error;
import workspace;
import tape;
import json_format;

fn main() {
    var source_ws = goose_wire_workspace::DecodeWorkspace {};
    var destination_ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var output: u8[>..<] = [];
    let result = goose_wire_transcode::transcode_wire("{\"a\":1}", goose_wire_model::Format.JSON,
        goose_wire_model::Format.CBOR, doc, source_ws, destination_ws, output, goose_wire_transcode::Options {});
    assert(result.success && output == "\xA1\x61a\x01");
    assert(result.fidelity == goose_wire_model::Fidelity.Transformed);
    assert(result.input_consumed == 7 && result.bytes_written == 4);
    assert(goose_wire_workspace::reset(source_ws) && goose_wire_workspace::reset(destination_ws));
    var back: u8[>..<] = [];
    let reverse = goose_wire_transcode::transcode_wire(output, goose_wire_model::Format.CBOR,
        goose_wire_model::Format.JSON, doc, source_ws, destination_ws, back, goose_wire_transcode::Options {});
    assert(reverse.success && back == "{\"a\":1}");
    assert(reverse.fidelity == goose_wire_model::Fidelity.Transformed);
    assert(goose_wire_workspace::reset(source_ws) && goose_wire_workspace::reset(destination_ws));
    output.resize(0, 0);
    output.push(42);
    let unsupported = goose_wire_transcode::transcode_wire("0.1", goose_wire_model::Format.JSON,
        goose_wire_model::Format.CBOR, doc, source_ws, destination_ws, output, goose_wire_transcode::Options {});
    assert(!unsupported.success && output == "*");
    assert(destination_ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    assert(goose_wire_workspace::reset(source_ws) && goose_wire_workspace::reset(destination_ws));
    let converted = goose_wire_transcode::transcode_wire("0.1", goose_wire_model::Format.JSON,
        goose_wire_model::Format.CBOR, doc, source_ws, destination_ws, output,
        goose_wire_transcode::Options { numeric: goose_wire_transcode::NumericPolicy.Binary64 });
    assert(converted.success && converted.fidelity == goose_wire_model::Fidelity.Transformed);
    assert(output == "*\xFB\x3F\xB9\x99\x99\x99\x99\x99\x9A");
    assert(goose_wire_workspace::reset(source_ws) && goose_wire_workspace::reset(destination_ws));
    let no_schema = goose_wire_transcode::transcode_wire("", goose_wire_model::Format.Postcard,
        goose_wire_model::Format.JSON, doc, source_ws, destination_ws, output, goose_wire_transcode::Options {});
    assert(!no_schema.success && no_schema.input_consumed == 0);
    assert(source_ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    fidelity_and_rollback();
    owned_projection_paths();
    projected_bignums();
    print("wire projection fidelity, numeric policy and whole-output rollback passed");
}

fn fidelity_and_rollback() {
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var write_ws = goose_wire_workspace::DecodeWorkspace {};
    var document = goose_wire_tape::DocumentOwner {};
    var output: u8[>..<] = "!";
    let ordinary = goose_wire_transcode::transcode_wire(" [1.00,-0] ", goose_wire_model::Format.JSON,
        goose_wire_model::Format.JSON, document, parse_ws, write_ws, output, goose_wire_transcode::Options {});
    assert(ordinary.success && ordinary.fidelity == goose_wire_model::Fidelity.ExactSourceValue);
    assert(output == "![1.00,-0]");
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
    output.resize(1, 0);
    let canonical = goose_wire_transcode::transcode_wire("[-0,1.00]", goose_wire_model::Format.JSON,
        goose_wire_model::Format.JSON, document, parse_ws, write_ws, output,
        goose_wire_transcode::Options { json: goose_wire_json::WriteOptions {
            style: goose_wire_json::Style.JCS, decimal_binary64: true
        } });
    assert(canonical.success && canonical.fidelity == goose_wire_model::Fidelity.Transformed && output == "![0,1]");
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
    output.resize(1, 0);
    let half = goose_wire_transcode::transcode_wire("\xF9\x3C\x00", goose_wire_model::Format.CBOR,
        goose_wire_model::Format.MessagePack, document, parse_ws, write_ws, output, goose_wire_transcode::Options {});
    assert(half.success && half.fidelity == goose_wire_model::Fidelity.Transformed && output == "!\xCA\x3F\x80\x00\x00");
    assert(write_ws.accounting.retained_tokens == 0 && write_ws.accounting.result_bytes == 0);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
    output.resize(1, 0);
    let bytes = goose_wire_transcode::transcode_wire("\x42\x01\x02", goose_wire_model::Format.CBOR,
        goose_wire_model::Format.JSON, document, parse_ws, write_ws, output, goose_wire_transcode::Options {});
    assert(bytes.success && bytes.fidelity == goose_wire_model::Fidelity.Transformed && output == "![1,2]");
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
    output.resize(1, 0);
    let width = goose_wire_transcode::transcode_wire("\x18\x01", goose_wire_model::Format.CBOR,
        goose_wire_model::Format.CBOR, document, parse_ws, write_ws, output, goose_wire_transcode::Options {});
    assert(width.success && width.fidelity == goose_wire_model::Fidelity.Transformed && output == "!\x01");
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
    output.resize(1, 0);
    let key = goose_wire_transcode::transcode_wire("\xA1\x01\x02", goose_wire_model::Format.CBOR,
        goose_wire_model::Format.JSON, document, parse_ws, write_ws, output, goose_wire_transcode::Options {});
    assert(!key.success && key.bytes_written == 0 && output == "!");
    assert(write_ws.error.category == goose_wire_error::Category.TypeMismatch ||
        write_ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
    write_ws.limits.output_bytes = 2;
    let capacity = goose_wire_transcode::transcode_wire("[1,2,3]", goose_wire_model::Format.JSON,
        goose_wire_model::Format.JSON, document, parse_ws, write_ws, output, goose_wire_transcode::Options {});
    assert(!capacity.success && capacity.bytes_written == 0 && output == "!");
    assert(write_ws.error.category == goose_wire_error::Category.LimitExceeded && write_ws.accounting.output_bytes <= 2);
}

fn owned_projection_paths() {
    for scenario in 0..4 {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var write_ws = goose_wire_workspace::DecodeWorkspace {};
        var document = goose_wire_tape::DocumentOwner {};
        var output: u8[>..<] = "prefix";
        let source = if scenario == 0 { goose_wire_model::Format.JSON }
            else if scenario == 2 { goose_wire_model::Format.MessagePack } else { goose_wire_model::Format.CBOR };
        let target = if scenario == 0 || scenario == 2 { goose_wire_model::Format.CBOR } else { goose_wire_model::Format.JSON };
        let input: const u8[:] = if scenario == 0 { "{\"a/b\":[0.1]}" }
            else if scenario == 1 { "\xA1\x63a/b\x81\xC1\x00" }
            else if scenario == 2 { "\x81\xA3a/b\x91\xD4\x01\x00" }
            else { "\xA1\x63a/b\x81\xA1\x01\x02" };
        let result = goose_wire_transcode::transcode_wire(input, source, target, document, parse_ws, write_ws,
            output, goose_wire_transcode::Options {});
        assert(!result.success && result.bytes_written == 0 && output == "prefix");
        assert(write_ws.error.category == goose_wire_error::Category.UnsupportedCapability);
        assert(write_ws.error.path.len == (if scenario == 3 { 3 } else { 2 }));
        let owned = copy(write_ws.error);
        assert(goose_wire_tape::reset(document, parse_ws));
        assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
        var diagnostic = owned;
        var pointer: u8[..64] = [];
        if scenario == 3 {
            assert(!goose_wire_error::json_pointer(pointer, diagnostic));
            assert(diagnostic.path[2].kind == goose_wire_error::SegmentKind.Key && diagnostic.path[2].id == 0);
        } else {
            assert(goose_wire_error::json_pointer(pointer, diagnostic) && pointer == "/a~1b/0");
        }
    }
}

fn projected_bignums() {
    for negative in [false, true] {
        let input = if negative { "[-18446744073709551617]" } else { "[18446744073709551616]" };
        for scenario in 3 {
            var parser = goose_wire_workspace::DecodeWorkspace {};
            var writer = goose_wire_workspace::DecodeWorkspace {};
            writer.limits.depth = if scenario == 0 { 1 } else { 2 };
            writer.limits.string_bytes = if scenario == 1 { 8 } else { 9 };
            var doc = goose_wire_tape::DocumentOwner {};
            var output: u8[>..<] = "!";
            let result = goose_wire_transcode::transcode_wire(input, goose_wire_model::Format.JSON,
                goose_wire_model::Format.CBOR, doc, parser, writer, output, goose_wire_transcode::Options {});
            if scenario == 2 {
                assert(result.success && writer.accounting.max_depth == 2);
                assert(output.len == 13 && output[1] == 0x81 && output[2] == (if negative { 0xC3 } else { 0xC2 }));
                assert(output[3..] == "\x49\x01\x00\x00\x00\x00\x00\x00\x00\x00");
            } else {
                assert(!result.success && writer.error.category == goose_wire_error::Category.LimitExceeded && output == "!");
            }
            assert(writer.accounting.scratch_bytes == 0 && writer.accounting.result_bytes == 0);
        }
    }
}
