import std;
import model;
import error;
import workspace;
import tape;
import encode;
import delimited;

fn roundtrip(input: const u8[:], expected: const u8[:], options: goose_wire_delimited::Options) {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_delimited::parse_document(input, doc, ws, options));
    assert(doc.published && doc.domain == goose_wire_model::Domain.Wire && doc.format == options.format);
    assert(doc.validation_flags == 7 && doc.source_length == input.len as u64);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.input_bytes == doc.source_length);
    assert(ws.accounting.result_bytes == doc.billed_bytes && ws.accounting.retained_tokens == doc.tokens.len as u64);
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    out.append("prefix:");
    assert(goose_wire_delimited::write_value(goose_wire_tape::root(doc), out, ws, options));
    assert(out[..7] == "prefix:" && out[7..] == expected);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.output_bytes == expected.len as u64 &&
        ws.accounting.result_bytes == expected.len as u64 && ws.state == goose_wire_model::State.Complete);
}
fn dialects() {
    let csv = goose_wire_delimited::Options {};
    roundtrip("", "", csv);
    roundtrip("z,,\"first,name\"", "z,,\"first,name\"\r\n", goose_wire_delimited::Options { headers: true });
    roundtrip("\r\n", "\r\n", goose_wire_delimited::Options { headers: true });
    roundtrip("\r\n\r\n", "\r\n\r\n", csv);
    roundtrip("abc,,\n, ,x\r1,2,3", "abc,,\r\n, ,x\r\n1,2,3\r\n", csv);
    roundtrip("a,\"b\r\nc\",\"d\"\"e\"\r\n\"aaa\",bbb,ccc", "a,\"b\r\nc\",\"d\"\"e\"\r\naaa,bbb,ccc\r\n", goose_wire_delimited::rfc4180());
    roundtrip("a\tb\n\"a\tb\"\t\"c\nd\"", "a\tb\r\n\"a\tb\"\t\"c\nd\"\r\n", goose_wire_delimited::Options {
        format: goose_wire_model::Format.TSV, headers: true });
    roundtrip("\"a\tb\"\tc\r\n", "\"a\tb\"\tc\r\n", goose_wire_delimited::Options {
        format: goose_wire_model::Format.TSV, strict_ascii: true });
    roundtrip("a\tb\n\"foo\"\tbar", "a\tb\n\"foo\"\tbar\n", goose_wire_delimited::Options {
        format: goose_wire_model::Format.TSV, quote: 0, headers: true, line_ending: goose_wire_delimited::LineEnding.LF });
    roundtrip("x;'y;z';'can''t'", "'x';'y;z';'can''t'\r\n", goose_wire_delimited::Options { separator: ';', quote: 39, quote_all: true });
    roundtrip("a\nb,c\nd,e,f", "a\r\nb,c\r\nd,e,f\r\n", goose_wire_delimited::Options { strict_width: false });
    roundtrip("sep=;\r\na;b\r\n1;2", "﻿sep=;\r\na;b\r\n1;2\r\n", goose_wire_delimited::Options {
        separator: ';', excel: true, separator_directive: true, headers: true });
    var large: u8[>..] = [];
    for i in 160 { large.append("12345678"); }
    large.append(",\"with, \"\"quotes\"\"\"\r\n");
    roundtrip(large, large, csv);
}
struct Rows { seen: u64 = 0, stop: bool = false }
fn on_row(rows: Rows&, reader: const goose_wire_delimited::Reader&) -> bool {
    assert(goose_wire_delimited::width(reader) == 3 && reader.header_count == 3);
    assert(goose_wire_delimited::header(reader, 0) == "Name" && goose_wire_delimited::header(reader, 1) == "Message");
    let item = goose_wire_delimited::field(reader, 1);
    let value = goose_wire_delimited::field(reader, 2).value;
    assert(value.kind == goose_wire_model::I16);
    if rows.seen == 0 {
        assert(goose_wire_delimited::cell(reader, 0) == "Å" && goose_wire_delimited::cell(reader, 1) == "a\r\nb\"c;d");
        assert(item.quoted && item.position.line == 3 && item.position.column == 4 && value.a as! i64 == -1);
    } else {
        assert(rows.seen == 1 && goose_wire_delimited::cell(reader, 0) == "𐀀");
        assert(!item.quoted && item.position.line == 5 && item.position.column == 6 && value.a == 23);
        assert(goose_wire_delimited::cell(reader, 1) == "ok");
    }
    rows.seen++;
    return !rows.stop;
}
fn streaming() {
    let input = "﻿sep=;\r\nName;Message;Age\r\nÅ;\"a\r\nb\"\"c;d\";-1\r\n𐀀;ok;23";
    let columns = [goose_wire_delimited::Column {}, goose_wire_delimited::Column {}, goose_wire_delimited::Column { goose_wire_model::I16 }];
    let options = goose_wire_delimited::Options { headers: true, columns: columns, excel: true, separator_directive: true };
    var reader = goose_wire_delimited::Reader { options: options };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.result_bytes = 0;
    for split in 0..(input.len + 1) {
        var rows = Rows {};
        assert(goose_wire_delimited::begin(reader, ws));
        let a = goose_wire_delimited::feed_rows(reader, input[..split], false, ws, rows, on_row);
        assert(a.status == goose_wire_delimited::Status.NeedInput && a.consumed == split as u64);
        let b = goose_wire_delimited::feed_rows(reader, input[split..], true, ws, rows, on_row);
        assert(b.status == goose_wire_delimited::Status.Complete && b.consumed == (input.len - split) as u64 && b.rows == 2);
        assert(rows.seen == 2 && ws.accounting.input_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0);
        assert(goose_wire_workspace::reset(ws));
    }
    var rows = Rows {};
    assert(goose_wire_delimited::begin(reader, ws));
    for byte, at in input {
        let result = goose_wire_delimited::feed_rows(reader, input[at..(at + 1)], at == input.len - 1, ws, rows, on_row);
        assert(result.consumed == 1 && result.status != goose_wire_delimited::Status.Error);
    }
    assert(rows.seen == 2 && ws.state == goose_wire_model::State.Complete);
    assert(goose_wire_delimited::feed(reader, "", true, ws).status == goose_wire_delimited::Status.Complete);
    let late = goose_wire_delimited::feed(reader, "lost", true, ws);
    assert(late.status == goose_wire_delimited::Status.Error && late.consumed == 0 && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    var reject = Rows { stop: true };
    let rejected = goose_wire_delimited::visit_rows(input, ws, reject, options, on_row);
    assert(rejected.status == goose_wire_delimited::Status.Error && ws.error.category == goose_wire_error::Category.Conversion);
    assert(reject.seen == 1 && ws.accounting.scratch_bytes == 0);
}
fn typed_table() {
    let columns = [goose_wire_delimited::Column { goose_wire_model::U128 }, goose_wire_delimited::Column { goose_wire_model::BOOL },
        goose_wire_delimited::Column { goose_wire_model::F32 }, goose_wire_delimited::Column { goose_wire_model::DECIMAL },
        goose_wire_delimited::Column { goose_wire_model::CHAR }, goose_wire_delimited::Column { goose_wire_model::TEXT, true }];
    let options = goose_wire_delimited::Options { headers: true, columns: columns };
    let input = "id,flag,ratio,amount,char,name\r\n340282366920938463463374607431768211455,true,-0.0,1.2300,水,\r\n2,false,1.5,1e9,𐀀,\"\"\r\n";
    roundtrip(input, input, options);
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_delimited::parse_document(input, doc, ws, options));
    assert(doc.tokens[0].kind == goose_wire_model::SEQUENCE && doc.tokens[0].c == 2);
    assert(doc.tokens[1].kind == goose_wire_model::MAP && doc.tokens[1].c == 6);
    assert(doc.tokens[3].kind == goose_wire_model::U128 && doc.tokens[3].b == 0xFFFFFFFFFFFFFFFF);
    assert(doc.tokens[5].kind == goose_wire_model::BOOL && doc.tokens[5].a == 1);
    assert(doc.tokens[7].kind == goose_wire_model::F32 && doc.tokens[7].a == 0x80000000);
    assert(doc.tokens[9].kind == goose_wire_model::DECIMAL && doc.tokens[9].b == 6);
    assert(doc.tokens[11].kind == goose_wire_model::CHAR && doc.tokens[11].a == 0x6C34);
    assert(doc.tokens[13].kind == goose_wire_model::NULL && doc.tokens[26].kind == goose_wire_model::TEXT && doc.tokens[26].b == 0);
    assert(doc.tokens[2].a == doc.tokens[15].a && doc.spans[2].start == 0 && doc.spans[15].end == 2);
    assert(input[(doc.spans[26].start as i64)..(doc.spans[26].end as i64)] == "\"\"");
}
fn projected_floats() {
    let narrow = goose_wire_delimited::Column { goose_wire_model::F32, true };
    let wide = goose_wire_delimited::Column { goose_wire_model::F64, true };
    let input_columns = [narrow, wide];
    let output_columns = [wide, narrow];
    let source = goose_wire_delimited::Options { columns: input_columns };
    let target = goose_wire_delimited::Options { columns: output_columns };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var out: u8[>..<] = [];
    // The second number is exactly halfway between two binary32 values;
    // its shortest binary64 spelling lies just above the midpoint.
    assert(goose_wire_delimited::parse_document("0.1,1.000000059604644775390625\n,-1e-100", doc, ws, source));
    assert(goose_wire_workspace::reset(ws) && goose_wire_delimited::write_value(goose_wire_tape::root(doc), out, ws, target));
    assert(out == "0.10000000149011612,1.0\r\n,-0.0\r\n");
    assert(goose_wire_workspace::reset(ws) && goose_wire_delimited::parse_document(out, doc, ws, target));
    assert(doc.tokens[2].a == 0x3FB99999A0000000 && doc.tokens[3].a == 0x3F800000);
    assert(doc.tokens[5].kind == goose_wire_model::NULL && doc.tokens[6].a == 0x80000000);
    assert(goose_wire_workspace::reset(ws) && goose_wire_delimited::parse_document("1,1e39", doc, ws, source));
    out.resize(0, 0);
    assert(goose_wire_workspace::reset(ws) && !goose_wire_delimited::write_value(goose_wire_tape::root(doc), out, ws, target));
    assert(ws.error.category == goose_wire_error::Category.Range && out.len == 0 && ws.accounting.result_bytes == 0);
}
fn rejected(input: const u8[:], category: goose_wire_error::Category, options: goose_wire_delimited::Options) {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_delimited::parse_document(input, doc, ws, options));
    assert(ws.error.category == category && ws.error.format == options.format && !doc.published && doc.tokens.len == 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
}
fn errors() {
    let csv = goose_wire_delimited::Options {};
    let named = goose_wire_delimited::Options { headers: true };
    rejected("a,a\n1,2", goose_wire_error::Category.DuplicateField, named);
    rejected("x,\"x\"", goose_wire_error::Category.DuplicateField, named);
    rejected("", goose_wire_error::Category.MissingField, named);
    rejected("x,y\n1", goose_wire_error::Category.InvalidLength, named);
    rejected("x\n1,2", goose_wire_error::Category.InvalidLength, csv);
    rejected("x\n1", goose_wire_error::Category.Syntax, goose_wire_delimited::rfc4180());
    rejected("x\r", goose_wire_error::Category.UnexpectedEnd, goose_wire_delimited::rfc4180());
    rejected("\"abc", goose_wire_error::Category.UnexpectedEnd, csv);
    rejected("a\"b", goose_wire_error::Category.Syntax, csv);
    rejected("\"a\"b", goose_wire_error::Category.Syntax, csv);
    rejected([0xC0, 0x80], goose_wire_error::Category.InvalidText, csv);
    rejected([0xED, 0xA0, 0x80], goose_wire_error::Category.InvalidText, csv);
    rejected([0xF0, 0x90], goose_wire_error::Category.InvalidText, csv);
    rejected("12a", goose_wire_error::Category.TypeMismatch, goose_wire_delimited::Options { columns: [goose_wire_delimited::Column { goose_wire_model::I8 }] });
    rejected("128", goose_wire_error::Category.Range, goose_wire_delimited::Options { columns: [goose_wire_delimited::Column { goose_wire_model::I8 }] });
    rejected("NaN", goose_wire_error::Category.Syntax, goose_wire_delimited::Options { columns: [goose_wire_delimited::Column { goose_wire_model::F64 }] });
    rejected("x", goose_wire_error::Category.APIState, goose_wire_delimited::Options { separator: '"' });
    var reader = goose_wire_delimited::Reader {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_delimited::begin(reader, ws));
    let result = goose_wire_delimited::feed(reader, "a,\"b\r\nc\"x", true, ws);
    assert(result.status == goose_wire_delimited::Status.Error && reader.fault.line == 2 && reader.fault.column == 3 && ws.error.offset == 8);
    let position, located = goose_wire_delimited::position_at("a\rb\r\nc\nd", 7);
    assert(located && position.line == 4 && position.column == 1);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_delimited::begin(reader, ws));
    assert(goose_wire_delimited::feed(reader, "first,", false, ws).status == goose_wire_delimited::Status.NeedInput);
    ws.limits.string_bytes = 1;
    assert(goose_wire_delimited::feed(reader, "x", true, ws).status == goose_wire_delimited::Status.Error);
    assert(ws.accounting.scratch_bytes == 0 && ws.error.category == goose_wire_error::Category.APIState);
}
fn continuation_settings() {
    var reader = goose_wire_delimited::Reader {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    for i in 3 {
        assert(goose_wire_workspace::reset(ws));
        reader.options = goose_wire_delimited::Options {};
        assert(goose_wire_delimited::begin(reader, ws));
        assert(goose_wire_delimited::feed(reader, "a,\"b", false, ws).status == goose_wire_delimited::Status.NeedInput);
        if i == 0 { reader.options.quote = 39; }
        else if i == 1 { ws.name_profile = goose_wire_model::DynamicNameProfile.BoundedSort; }
        else { ws.name_binding++; }
        let result = goose_wire_delimited::feed(reader, if i == 0 { "'" } else { "\"" }, true, ws);
        assert(result.status == goose_wire_delimited::Status.Error && result.consumed == 0 && result.rows == 0);
        assert(ws.error.category == goose_wire_error::Category.APIState && ws.accounting.scratch_bytes == 0);
    }
    var writer = goose_wire_delimited::Writer {};
    var out: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws) && goose_wire_delimited::begin_writer(writer, ws));
    assert(goose_wire_delimited::append_row(writer, ["1", "2"], out, ws));
    writer.options.separator = ';';
    assert(!goose_wire_delimited::append_row(writer, ["3", "4"], out, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState && out == "1,2\r\n" && writer.rows == 1);
    assert(goose_wire_workspace::reset(ws) && goose_wire_delimited::begin_writer(writer, ws));
    assert(goose_wire_delimited::append_row(writer, ["3", "4"], out, ws));
    assert(goose_wire_delimited::finish_writer(writer, ws) && out == "1,2\r\n3;4\r\n");
}
fn direct() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..<] = [];
    let options = goose_wire_delimited::Options { headers: true };
    var writer = goose_wire_delimited::Writer { options: options };
    assert(goose_wire_delimited::begin_writer(writer, ws));
    assert(goose_wire_delimited::append_row(writer, ["id", "name"], out, ws));
    assert(goose_wire_delimited::append_row(writer, ["42", "Alice, \"Bob\""], out, ws));
    assert(goose_wire_delimited::finish_writer(writer, ws));
    assert(out == "id,name\r\n42,\"Alice, \"\"Bob\"\"\"\r\n" && writer.rows == 1);
    let prior = out.len;
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_delimited::write_row(["x", "y\tz"], out, ws, goose_wire_delimited::Options { format: goose_wire_model::Format.TSV, quote: 0 }));
    assert(out.len == prior && ws.accounting.result_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_delimited::write_row(["A", "B"], out, ws));
    assert(out[prior..] == "A,B\r\n");
}
fn send(count: u64&, data: const u8[:]) -> bool {
    if count == 0 { assert(data == "x,y\r\n"); }
    else { assert(data == "a,\"b,c\"\r\n"); }
    count++;
    return count <= 500;
}
fn sink() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.result_bytes = 9;
    var writer = goose_wire_delimited::Writer { options: goose_wire_delimited::Options { headers: true } };
    assert(goose_wire_delimited::begin_writer(writer, ws));
    var calls: u64 = 0;
    assert(goose_wire_delimited::send_row(writer, ["x", "y"], ws, calls, send));
    for i in 499 { assert(goose_wire_delimited::send_row(writer, ["a", "b,c"], ws, calls, send)); }
    assert(!goose_wire_delimited::send_row(writer, ["a", "b,c"], ws, calls, send));
    assert(ws.error.category == goose_wire_error::Category.IO && calls == 501 && writer.rows == 499);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.output_bytes == 4505 && ws.accounting.peak_result_bytes == 9);
}
fn structs() {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, ws, ws.limits));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 2, 0));
    for i in 2 {
        assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::STRUCT, true, 3, 0));
        if i == 0 {
            assert(goose_wire_encode::text(doc, ws, "name") && goose_wire_encode::text(doc, ws, "Alice"));
            assert(goose_wire_encode::text(doc, ws, "age") && goose_wire_encode::signed(doc, ws, goose_wire_model::I32, 30));
        }
        assert(goose_wire_encode::text(doc, ws, "score") && goose_wire_encode::float64(doc, ws, 1.25));
        if i == 1 {
            assert(goose_wire_encode::text(doc, ws, "age") && goose_wire_encode::signed(doc, ws, goose_wire_model::I32, 29));
            assert(goose_wire_encode::text(doc, ws, "name") && goose_wire_encode::text(doc, ws, "Bob"));
        }
        assert(goose_wire_encode::end_compound(doc, ws));
    }
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::finish(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    assert(goose_wire_delimited::write_value(goose_wire_tape::root(doc), out, ws));
    assert(out == "name,age,score\r\nAlice,30,1.25\r\nBob,29,1.25\r\n");
    for limit in 0..out.len {
        var target = goose_wire_workspace::DecodeWorkspace {};
        target.limits.output_bytes = limit as u64;
        var prefix: u8[>..<] = []; prefix.append("kept");
        assert(!goose_wire_delimited::write_value(goose_wire_tape::root(doc), prefix, target));
        assert(prefix == "kept" && target.accounting.result_bytes == 0 && target.accounting.scratch_bytes == 0);
    }
}
fn shared_header() {
    for format in [goose_wire_model::Format.CSV, goose_wire_model::Format.TSV] {
        let options = goose_wire_delimited::Options { format: format, headers: true };
        var input: u8[>..] = [];
        for i in 64 { input.append("longname"); }
        input.append("\r\n");
        for i in 96 { input.append("v\r\n"); }
        var doc = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        // Enough for the input and token tree, not a 512-byte rescan per row.
        ws.limits.work = 20000;
        assert(goose_wire_delimited::parse_document(input, doc, ws, options));
        assert(goose_wire_workspace::reset(ws));
        ws.limits.key_work = 4096;
        var out: u8[>..<] = [];
        assert(goose_wire_delimited::write_value(goose_wire_tape::root(doc), out, ws, options));
        assert(out == input);
    }
}
fn limits() {
    let input = "a,b\n1,2\n3,4";
    let options = goose_wire_delimited::Options { headers: true };
    for i in 8 {
        var doc = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        if i == 0 { ws.limits.input_bytes = 5; }
        if i == 1 { ws.limits.result_bytes = 330; }
        if i == 2 { ws.limits.scratch_bytes = 4; }
        if i == 3 { ws.limits.depth = 1; }
        if i == 4 { ws.limits.members = 1; }
        if i == 5 { ws.limits.elements = 1; }
        if i == 6 { ws.limits.string_bytes = 0; }
        if i == 7 { ws.limits.work = 20; }
        assert(!goose_wire_delimited::parse_document(input, doc, ws, options));
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && !doc.published);
        assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
    }
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_cancellation(ws, 5));
    assert(!goose_wire_delimited::parse_document(input, doc, ws, options));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_delimited::parse_document(input, doc, ws, options) && doc.tokens[0].c == 2);
    assert(goose_wire_workspace::reset(ws));
    var reader = goose_wire_delimited::Reader {};
    ws.limits.result_bytes = 0;
    ws.limits.scratch_bytes = 2 * storage_size(goose_wire_delimited::Field {}) + 2;
    assert(goose_wire_delimited::begin(reader, ws));
    for i in 1000 {
        let result = goose_wire_delimited::feed(reader, "a,b\n", false, ws);
        assert(result.status == goose_wire_delimited::Status.Row && result.rows == (i + 1) as u64);
        assert(goose_wire_delimited::cell(reader, 1) == "b");
    }
    assert(goose_wire_delimited::feed(reader, "", true, ws).status == goose_wire_delimited::Status.Complete);
    assert(ws.accounting.peak_scratch_bytes == ws.limits.scratch_bytes && ws.accounting.scratch_bytes == 0);
}
fn injected_rollbacks() {
    let input = "name,price\r\n\"a,b\",1234\r\n";
    let columns = [goose_wire_delimited::Column {}, goose_wire_delimited::Column { goose_wire_model::U16 }];
    let options = goose_wire_delimited::Options { headers: true, columns: columns };
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.numeric_bytes = 3;
    assert(!goose_wire_delimited::parse_document(input, doc, ws, options));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.path[1].excerpt == "price");
    ws.limits.numeric_bytes = 4;
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(goose_wire_delimited::parse_document(input, doc, ws, options));
    let reads = ws.test_failure_plan.admissions;
    for i in 0..reads as i64 {
        assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, i as u64 + 1));
        assert(!goose_wire_delimited::parse_document(input, doc, ws, options));
        assert(ws.test_failure_plan.fired && !doc.published && ws.accounting.result_bytes == 0);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    }
    assert(goose_wire_workspace::reset(ws) && goose_wire_delimited::parse_document(input, doc, ws, options));
    var out: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(goose_wire_delimited::write_value(goose_wire_tape::root(doc), out, ws, options) && out == input);
    let writes = ws.test_failure_plan.admissions;
    for i in 0..writes as i64 {
        assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, i as u64 + 1));
        assert(!goose_wire_delimited::write_value(goose_wire_tape::root(doc), out, ws, options));
        assert(ws.test_failure_plan.fired && out == input && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
}
fn main() {
    dialects(); streaming(); typed_table(); projected_floats(); errors(); continuation_settings(); direct(); sink(); structs(); shared_header(); limits(); injected_rollbacks();
}
