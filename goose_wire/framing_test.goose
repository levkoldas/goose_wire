import std;
import model;
import error;
import workspace;
import tape;
import framing;

fn begin(ws: goose_wire_workspace::DecodeWorkspace&, format: goose_wire_model::Format) {
    assert(goose_wire_workspace::begin(ws, format, goose_wire_model::Limits {}, 0));
}
fn binary_frames() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    begin(ws, goose_wire_model::Format.Postcard);
    var out: u8[>..<] = [];
    assert(goose_wire_framing::length_encode("", out, 10, ws));
    assert(goose_wire_framing::length_encode("ABC", out, 10, ws));
    assert(out == "\x00\x00\x00\x00\x00\x00\x00\x03ABC");
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.Postcard);
    var reader = goose_wire_framing::Reader {};
    var record = goose_wire_framing::Record {};
    assert(goose_wire_framing::length_next(out[..2], reader, false, 10, record, ws) == goose_wire_framing::Status.NeedInput);
    assert(ws.accounting.input_bytes == 2);
    assert(goose_wire_framing::length_next(out[..4], reader, false, 10, record, ws) == goose_wire_framing::Status.Record);
    assert(record.index == 0 && record.start == 4 && record.end == 4 && record.next == 4);
    assert(goose_wire_framing::length_next(out[..9], reader, false, 10, record, ws) == goose_wire_framing::Status.NeedInput);
    assert(ws.accounting.input_bytes == 9);
    assert(goose_wire_framing::length_next(out, reader, true, 10, record, ws) == goose_wire_framing::Status.Record);
    assert(record.index == 1 && out[record.start..record.end] == "ABC");
    assert(ws.accounting.input_bytes == out.len as u64);
    assert(goose_wire_framing::length_next(out, reader, true, 10, record, ws) == goose_wire_framing::Status.End);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.Postcard);
    reader = goose_wire_framing::Reader {};
    assert(goose_wire_framing::length_next("\x00\x00", reader, true, 10, record, ws) == goose_wire_framing::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.UnexpectedEnd);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.Postcard);
    reader = goose_wire_framing::Reader {};
    assert(goose_wire_framing::length_next("\xFF\xFF\xFF\xFF", reader, true, 10, record, ws) == goose_wire_framing::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.Postcard);
    reader = goose_wire_framing::Reader {};
    assert(goose_wire_framing::length_next("\x00\x00\x00\x03A", reader, true, 10, record, ws) == goose_wire_framing::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.UnexpectedEnd);
}
fn json_records() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    begin(ws, goose_wire_model::Format.JSON);
    var reader = goose_wire_framing::Reader {};
    var record = goose_wire_framing::Record {};
    let input = "{\"x\":\"a\\nb\"}\r\n123";
    assert(goose_wire_framing::json_lines_next(input[..5], reader, false, 128, record, ws) == goose_wire_framing::Status.NeedInput);
    assert(goose_wire_framing::json_lines_next(input, reader, false, 128, record, ws) == goose_wire_framing::Status.Record);
    assert(input[record.start..record.end] == "{\"x\":\"a\\nb\"}");
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_framing::parse_json_record(input, record, owner, parse_ws));
    assert(goose_wire_framing::json_lines_next(input, reader, false, 128, record, ws) == goose_wire_framing::Status.NeedInput);
    assert(goose_wire_framing::json_lines_next(input, reader, true, 128, record, ws) == goose_wire_framing::Status.Record);
    assert(record.index == 1 && input[record.start..record.end] == "123");
    assert(goose_wire_workspace::reset(parse_ws));
    assert(goose_wire_framing::parse_json_record(input, record, owner, parse_ws));
    assert(goose_wire_framing::json_lines_next(input, reader, true, 128, record, ws) == goose_wire_framing::Status.End);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.JSON);
    reader = goose_wire_framing::Reader {};
    assert(goose_wire_framing::json_lines_next(" \r\n", reader, true, 128, record, ws) == goose_wire_framing::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.Syntax);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.JSON);
    reader = goose_wire_framing::Reader {};
    assert(goose_wire_framing::json_lines_next("1234\n", reader, true, 3, record, ws) == goose_wire_framing::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.JSON);
    reader = goose_wire_framing::Reader {};
    let bad = "1\n{\n";
    assert(goose_wire_framing::json_lines_next(bad, reader, true, 128, record, ws) == goose_wire_framing::Status.Record);
    assert(goose_wire_framing::json_lines_next(bad, reader, true, 128, record, ws) == goose_wire_framing::Status.Record);
    assert(goose_wire_workspace::reset(parse_ws));
    assert(!goose_wire_framing::parse_json_record(bad, record, owner, parse_ws));
    let diagnostic = goose_wire_framing::diagnostic(record, parse_ws.error);
    assert(diagnostic.record_index == 1 && diagnostic.absolute_offset == 3);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.JSON);
    var out: u8[>..<] = [];
    assert(goose_wire_framing::json_lines_encode_validated("123", out, 128, ws));
    assert(goose_wire_framing::rfc7464_encode_validated("{}", out, 128, ws));
    assert(out == "123\n\x1E{}\n");
}
fn sequences() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    begin(ws, goose_wire_model::Format.JSON);
    var reader = goose_wire_framing::Reader {};
    var record = goose_wire_framing::Record {};
    let input = "\x1E\x1E123\n\x1E{\n\"a\":1\n}\n";
    assert(goose_wire_framing::rfc7464_next(input[..5], reader, false, 128, record, ws) == goose_wire_framing::Status.NeedInput);
    assert(goose_wire_framing::rfc7464_next(input, reader, false, 128, record, ws) == goose_wire_framing::Status.Record);
    assert(input[record.start..record.end] == "123\n");
    assert(goose_wire_framing::rfc7464_next(input, reader, true, 128, record, ws) == goose_wire_framing::Status.Record);
    assert(record.index == 1 && input[record.start..record.end] == "{\n\"a\":1\n}\n");
    assert(goose_wire_framing::rfc7464_next(input, reader, true, 128, record, ws) == goose_wire_framing::Status.End);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.JSON);
    reader = goose_wire_framing::Reader {};
    let damaged = "\x1E123\x1Etrue\n";
    assert(goose_wire_framing::rfc7464_next(damaged, reader, true, 128, record, ws) == goose_wire_framing::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.UnexpectedEnd && ws.error.offset == 4);
    assert(goose_wire_framing::rfc7464_recover(damaged, reader, ws));
    assert(goose_wire_framing::rfc7464_next(damaged, reader, true, 128, record, ws) == goose_wire_framing::Status.Record);
    assert(record.index == 1 && damaged[record.start..record.end] == "true\n");
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.JSON);
    reader = goose_wire_framing::Reader {};
    assert(goose_wire_framing::rfc7464_next("\x1E{}", reader, true, 128, record, ws) == goose_wire_framing::Status.Record);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.JSON);
    reader = goose_wire_framing::Reader {};
    assert(goose_wire_framing::rfc7464_next("\x1Etrue", reader, true, 128, record, ws) == goose_wire_framing::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.UnexpectedEnd);
}
fn recover_oversized_record() {
    let input = "\x1E123456789\n\x1E{}\n";
    for failure in 0..3 {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        if failure == 2 { assert(goose_wire_workspace::configure_test_cancellation(ws, 8)); }
        begin(ws, goose_wire_model::Format.JSON);
        if failure == 1 { ws.limits.input_bytes = 7; }
        var reader = goose_wire_framing::Reader {};
        var record = goose_wire_framing::Record {};
        assert(goose_wire_framing::rfc7464_next(input[..6], reader, false, 3, record, ws) == goose_wire_framing::Status.Error);
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 1 && reader.scan == 5);
        assert(!goose_wire_framing::rfc7464_recover(input[..6], reader, ws));
        assert(ws.error.offset == 1 && reader.scan == 6 && reader.record_index == 0);
        if failure != 0 {
            let expected = if failure == 1 { goose_wire_error::Category.LimitExceeded } else { goose_wire_error::Category.Cancelled };
            assert(!goose_wire_framing::rfc7464_recover(input, reader, ws));
            assert(ws.error.category == expected && ws.error.offset == (if failure == 1 { 7 } else { 8 }));
            let admitted = ws.accounting.input_bytes;
            assert(!goose_wire_framing::rfc7464_recover(input, reader, ws));
            assert(ws.error.category == expected && ws.accounting.input_bytes == admitted && reader.record_index == 0);
        } else {
            assert(goose_wire_framing::rfc7464_recover(input, reader, ws));
            assert(ws.error.category == goose_wire_error::Category.None && ws.state == goose_wire_model::State.Active);
            assert(reader.position == 11 && ws.accounting.input_bytes == 11 && ws.accounting.work == 11);
            assert(goose_wire_framing::rfc7464_next(input, reader, true, 3, record, ws) == goose_wire_framing::Status.Record);
            assert(record.index == 1 && record.start == 12 && input[record.start..record.end] == "{}\n");
            assert(ws.accounting.input_bytes == input.len as u64);
        }
    }
}
fn cobs() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    begin(ws, goose_wire_model::Format.Postcard);
    var out: u8[>..<] = [];
    assert(goose_wire_framing::cobs_encode("\x00\x00\x11\x22\x00\x33", out, 128, ws));
    assert(out == "\x01\x01\x03\x11\x22\x02\x33\x00");
    var reader = goose_wire_framing::Reader {};
    var record = goose_wire_framing::Record {};
    assert(goose_wire_framing::cobs_next(out[..4], reader, false, 128, record, ws) == goose_wire_framing::Status.NeedInput);
    assert(goose_wire_framing::cobs_next(out, reader, true, 128, record, ws) == goose_wire_framing::Status.Record);
    var decoded: u8[>..<] = [];
    assert(goose_wire_framing::cobs_decode(out[record.start..record.end], decoded, 128, ws));
    assert(decoded == "\x00\x00\x11\x22\x00\x33");
    out.resize(0, 0);
    assert(goose_wire_framing::cobs_encode("", out, 128, ws));
    assert(out == "\x01\x00");
    var full_run: u8[>..<] = [];
    for i in 254 { full_run.push(7); }
    out.resize(0, 0);
    assert(goose_wire_framing::cobs_encode(full_run, out, 254, ws));
    assert(out.len == 256 && out[0] == 255 && out[255] == 0);
    decoded.resize(0, 0);
    assert(goose_wire_framing::cobs_decode(out[..255], decoded, 254, ws));
    assert(decoded == full_run);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.Postcard);
    decoded.resize(0, 0);
    assert(!goose_wire_framing::cobs_decode("\x03\x11", decoded, 128, ws));
    assert(ws.error.category == goose_wire_error::Category.Syntax && decoded.len == 0);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.Postcard);
    assert(!goose_wire_framing::cobs_decode("\x02\x00", decoded, 128, ws));
    assert(ws.error.category == goose_wire_error::Category.Syntax);
    assert(goose_wire_workspace::reset(ws));
    begin(ws, goose_wire_model::Format.Postcard);
    reader = goose_wire_framing::Reader {};
    assert(goose_wire_framing::cobs_next("\x01", reader, true, 128, record, ws) == goose_wire_framing::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.UnexpectedEnd);
}
fn main() {
    binary_frames();
    json_records();
    sequences();
    recover_oversized_record();
    cobs();
    print("length, COBS, JSON Lines and RFC7464 exact framing fixtures passed");
}
