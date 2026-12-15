import std;
import error;
import model;
import workspace;
import tape;
import protobuf;
import descriptor;
import encode;
import capture_primitives;
namespace P = goose_wire_protobuf;
namespace D = goose_wire_descriptor;
namespace M = goose_wire_model;
namespace W = goose_wire_workspace;
namespace T = goose_wire_tape;
namespace E = goose_wire_encode;

fn low_level() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_protobuf::begin(ws));
    var buf: u8[>..<] = [];
    assert(goose_wire_protobuf::write_field(buf, 1, 0, 150, ws));
    assert(goose_wire_protobuf::write_bytes(buf, 2, "abc", ws));
    assert(buf == "\x08\x96\x01\x12\x03abc");
    var at: i64 = 0;
    let a, ok = goose_wire_protobuf::read_field(buf, at, ws);
    assert(ok && a.number == 1 && a.bits == 150 && at == 3);
    let b, valid = goose_wire_protobuf::read_field(buf, at, ws);
    assert(valid && b.number == 2 && buf[b.payload..b.end] == "abc" && at == buf.len);
    assert(goose_wire_protobuf::zigzag(-1) == 1 && goose_wire_protobuf::unzigzag(3) == -2);
}
fn compile_schema() {
    var s = goose_wire_protobuf::Schema {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let source = "syntax='proto3'; package test; message A { repeated sint32 ids=0x10; map<string,A> nested=4; oneof value { string name=1; bytes data=2; } }";
    assert(goose_wire_protobuf::import_proto(source, s, ws));
    assert(goose_wire_protobuf::find_number(s, 0, 16) == 3);
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    assert(goose_wire_protobuf::export_proto(s, out, ws));
    assert(out == "syntax='proto3'; package test; message A { repeated sint32 ids=16; map<string,A> nested=4; oneof value { string name=1; bytes data=2; } }");
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::reset(ws));
    let bytes = "\x0a\x01X\x12\x01Y\x82\x01\x03\x01\x02\x03";
    assert(goose_wire_protobuf::decode_exact(bytes, s, "test.A", doc, ws));
    assert(doc.tokens[0].c == 3 && doc.tokens[2].kind == goose_wire_model::BYTES);
    assert(doc.tokens[6].kind == goose_wire_model::SEQUENCE && doc.tokens[6].c == 3);
    assert((doc.tokens[9].a as! i64) == -2);
    assert(goose_wire_workspace::reset(ws));
    out.resize(0, 0);
    assert(P::encode(goose_wire_tape::root(doc), s, "test.A", out, ws, true));
    assert(out == "\x09\x12\x01Y\x82\x01\x03\x01\x02\x03");
    for split in out.len + 1 {
        assert(goose_wire_workspace::reset(ws));
        var reader = P::FrameReader {};
        assert(P::start_frame(reader, s, "test.A", ws));
        let n, state = P::feed(reader, out[..split], false, s, doc, ws);
        assert(n == split);
        if split < out.len {
            assert(state == P::Status.NeedInput);
            let more, done = P::feed(reader, out[split..], true, s, doc, ws);
            assert(done == P::Status.Complete && more == out.len - split);
        } else { assert(state == P::Status.Complete); }
        assert(doc.published && doc.tokens[6].c == 3 && ws.accounting.scratch_bytes == 0);
    }
    var reader = P::FrameReader {};
    assert(W::reset(ws) && P::start_frame(reader, s, "test.A", ws));
    let n, done = P::feed(reader, "\x03\x0a\x01a\x00", true, s, doc, ws);
    assert(n == 4 && done == P::Status.Complete && ws.accounting.input_bytes == 4);
    assert(W::reset(ws) && P::start_frame(reader, s, "test.A", ws));
    let partial, state = P::feed(reader, "\x05\x0a", true, s, doc, ws);
    assert(partial == 2 && state == P::Status.Error && ws.error.category == goose_wire_error::Category.UnexpectedEnd);
    assert(ws.accounting.scratch_bytes == 0);
}
fn roundtrip(source: const u8[:], name: const u8[:], data: const u8[:], expected: const u8[:]) {
    var s = P::Schema {};
    var ws = W::DecodeWorkspace {};
    var doc = T::DocumentOwner {};
    var out: u8[>..<] = [];
    assert(P::import_proto(source, s, ws));
    assert(W::reset(ws));
    assert(P::parse_document(data, doc, ws, P::Options { s, name }));
    assert(doc.published && doc.format == M::Format.Protobuf && ws.accounting.scratch_bytes == 0);
    assert(W::reset(ws));
    assert(P::write_value(T::root(doc), out, ws, P::Options { s, name }));
    assert(ws.accounting.result_bytes == expected.len as u64);
    assert(out == expected && ws.accounting.output_bytes == expected.len as u64);
}
fn merge_rules() {
    let source = "syntax='proto3'; message Node { optional int32 x=1; int32 y=2; repeated int32 z=3; oneof choice { Node child=4; string name=5; } map<string,int32> map_values=6; }";
    // Explicit zero survives, implicit zero disappears. Mixed packed chunks
    // and expanded occurrences form a single sequence, including zero.
    roundtrip(source, "Node", "\x18\x01\x10\x0a\x1a\x02\x00\x02\x08\x00\x10\x00\x18\x03", "\x08\x00\x1a\x04\x01\x00\x02\x03");
    roundtrip(source, "Node", "\x22\x02\x08\x03\x22\x02\x10\x05", "\x22\x04\x08\x03\x10\x05");
    roundtrip(source, "Node", "\x22\x02\x08\x03\x2a\x00\x22\x02\x10\x05", "\x22\x02\x10\x05");
    // Missing key/value defaults and last-key-wins for equivalent map keys.
    roundtrip(source, "Node", "\x32\x05\x0a\x01z\x10\x04\x32\x00\x32\x05\x0a\x01z\x10\x09",
        "\x32\x04\x0a\x00\x10\x00\x32\x05\x0a\x01z\x10\x09");
    // Wrong wire type, nested unknowns, nonminimal varint and unknown group.
    roundtrip(source, "Node", "\x22\x03\x38\x81\x00\x0a\x01Z\x43\x4b\x4c\x44",
        "\x22\x03\x38\x81\x00\x0a\x01Z\x43\x4b\x4c\x44");
    let proto2 = "message M { required uint32 id=1; optional group Inner=2 { required int32 x=1; required int32 y=2; } enum Code { OK=0; BAD=1; } repeated Code c=3 [packed=true]; map<int32, Code> flags=4; }";
    roundtrip(proto2, "M", "\x08\x00\x13\x08\x05\x14\x13\x10\x07\x14\x1a\x03\x00\x09\x01\x22\x04\x08\x01\x10\x02",
        "\x08\x00\x13\x08\x05\x10\x07\x14\x1a\x02\x00\x01\x18\x09\x22\x04\x08\x01\x10\x02");
    roundtrip("syntax='proto3'; message M { int32 n=536870911; }", "M", "\xf8\xff\xff\xff\x0f\x01", "\xf8\xff\xff\xff\x0f\x01");
    roundtrip("syntax='proto3'; message M { oneof a { int32 y=10; int32 z=1; } oneof b { string s=7; int32 id=2; } }",
        "M", "\x3a\x01x\x08\x01\x50\x02\x10\x00", "\x10\x00\x50\x02");
}
fn invalid_inputs() {
    let invalid: const u8[:][10] = ["message M { int32 x=1; }", "syntax='proto3'; message M { required int32 x=1; }",
        "message M {optional int32 x=19001;}", "message M {optional int32 x=0;}",
        "message M {optional int32 x=1; optional bool y=1;}", "message M {reserved 10 to max; optional bytes x=123;}",
        "message M {optional X f=1;}", "message M {repeated bytes b=1 [packed=true];}",
        "message M {map<float, int32> m=1;}", "message M {oneof a {string x=1;} oneof a {bytes b=2;}}"];
    var s = P::Schema {};
    var ws = W::DecodeWorkspace {};
    for source in invalid {
        assert(W::reset(ws));
        assert(!P::import_proto(source, s, ws) && ws.error.category == goose_wire_error::Category.Syntax);
        assert(!s.ready && ws.accounting.result_bytes == 0);
    }
    assert(W::reset(ws));
    assert(P::import_proto("syntax='proto3'; message M { string text=1; repeated fixed32 x=2; M child=3; }", s, ws));
    let invalid_wire: const u8[:][11] = ["\x00", "\x04", "\x0e", "\x0a\x01\xff", "\x0a\x05a", "\x12\x03abc",
        "\x1a\x01\x80", "\x43\x4c", "\x43", "\x20\xff\xff\xff\xff\xff\xff\xff\xff\xff\x02", "\x80\x80\x80\x80\x10"];
    var doc = T::DocumentOwner {};
    for wire in invalid_wire {
        assert(W::reset(ws));
        assert(!P::decode_exact(wire, s, "M", doc, ws));
        assert(!doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.state == M::State.Failed);
    }
    assert(W::reset(ws));
    ws.limits.depth = 2;
    assert(!P::decode_exact("\x1a\x02\x1a\x00", s, "M", doc, ws) && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(W::reset(ws));
    assert(W::configure_test_cancellation(ws, 1));
    assert(!P::decode_exact("\x0a\x02ok", s, "M", doc, ws) && ws.state == M::State.Cancelled);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(W::reset(ws));
    assert(P::decode_exact("\x0a\x02ok", s, "M", doc, ws));
    assert(W::reset(ws));
    ws.limits.output_bytes = 3;
    var out: u8[>..<] = [77];
    assert(!P::encode(T::root(doc), s, "M", out, ws));
    assert(out == "M" && ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.result_bytes == 0);
    assert(W::reset(ws));
    ws.limits.output_bytes = 4;
    ws.limits.result_bytes = 3;
    assert(!P::write_value(T::root(doc), out, ws, P::Options { s, "M" }));
    assert(out == "M" && ws.accounting.result_bytes == 0 && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(W::reset(ws));
    ws.limits.result_bytes = 4;
    assert(P::write_value(T::root(doc), out, ws, P::Options { s, "M" }));
    assert(out == "M\x0a\x02ok" && ws.accounting.result_bytes == 4 && ws.accounting.output_bytes == 4);
    assert(W::reset(ws));
    ws.limits = M::Limits {};
    assert(P::import_proto("message M {required int32 n=1;}", s, ws));
    assert(W::reset(ws));
    assert(!P::decode_exact("", s, "M", doc, ws) && ws.error.category == goose_wire_error::Category.MissingField);
    assert(!doc.published && ws.accounting.result_bytes == 0);
}
fn defaults() {
    let source = "message M { optional sint32 a=1 [default=-0x80000000]; optional fixed64 b=2 [default=18446744073709551615]; optional Code c=3 [default=YES]; optional double d=4 [default=-.5e+3]; optional bytes e=5 [default='x' 'y']; } enum Code { NO=0; YES=1; }";
    // Absent proto2 fields stay absent even when an accessor has a default.
    roundtrip(source, "M", "", "");
    roundtrip(source, "M", "\x18\x01", "\x18\x01");
    let invalid: const u8[:][11] = ["optional int32 a=1 [default=2147483648];", "optional uint64 b=2 [default=18446744073709551616];",
        "optional fixed32 c=3 [default=-1];", "optional bool d=4 [default=1];", "optional bytes e=5 [default=false];",
        "optional Code f=6 [default=UNKNOWN];", "optional int64 g=7 [default=1,default=2];", "optional double h=8 [default=1e+];",
        "optional string i=9 [default='\\u123'];", "optional bytes j=10 [default='\\x'];", "optional float k=11 [default=09];"];
    var ws = W::DecodeWorkspace {};
    var s = P::Schema {};
    for field in invalid {
        var proto: u8[>..] = [];
        proto.append("message M { enum Code { OK=1; } "); proto.append(field); proto.push('}');
        assert(W::reset(ws) && !P::import_proto(proto, s, ws));
        assert(ws.error.category == goose_wire_error::Category.Syntax && !s.ready && ws.accounting.result_bytes == 0);
    }
    let legacy = P::ProtoFile { "legacy.proto", "syntax='proto2'; enum Code { OK=1; }" };
    let invalid_uses: const u8[:][3] = [
        "syntax='proto3'; import 'legacy.proto'; message M { optional Code c=1; }",
        "edition='2023'; import 'legacy.proto'; message M { Code c=1 [features.field_presence=IMPLICIT]; }",
        "syntax='proto2'; import 'legacy.proto'; message M { map<int32,Code> c=1; }"];
    for use in invalid_uses {
        let files: P::ProtoFile[2] = [P::ProtoFile { "m.proto", use }, legacy];
        assert(W::reset(ws) && !P::import_files(files, s, ws));
        assert(ws.error.category == goose_wire_error::Category.Syntax && !s.ready && ws.accounting.result_bytes == 0);
    }
    roundtrip("edition='2023'; enum Code { option features.enum_type=CLOSED; OK=1; } message M { Code c=1; }",
        "M", "\x08\x02", "\x08\x02");
}
fn package_scope() {
    let source = "syntax='proto2'; message M { required group G=1 { required E code=1 [default=B]; } extensions 10 to max; } extend M { optional E e=10 [default=B]; } package p; enum E { A=0; B=1; }";
    let wire = "\x0b\x08\x01\x0c\x50\x01";
    roundtrip(source, "p.M", wire, wire);
    var ws = W::DecodeWorkspace {}; var s = P::Schema {}; var doc = T::DocumentOwner {};
    assert(P::import_proto(source, s, ws));
    assert(W::reset(ws) && P::decode_exact(wire, s, "p.M", doc, ws));
    assert(P::token_bytes(doc, doc.tokens[5]) == "p.e" && doc.tokens[6].a == 1);
    assert(W::reset(ws) && !P::decode_exact("\x0b\x0c\x50\x01", s, "p.M", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.MissingField && !doc.published);
}
fn edition_presence() {
    // protoc 36.2: file-level IMPLICIT omits ordinary scalar zeroes,
    // never extension, oneof, message or explicit field presence.
    let late = "edition='2023'; message M { int32 n=1; int32 y=2 [features.field_presence=EXPLICIT]; E e=3; M child=4; oneof pick { int32 x=5; } extensions 10 to max; } enum E { A=0; B=1; } extend M { int32 z=10 [default=7]; } option features.field_presence=IMPLICIT;";
    roundtrip(late, "M", "\x08\x00\x10\x00\x18\x00\x22\x02\x08\x00\x28\x00\x50\x00", "\x10\x00\x22\x00\x28\x00\x50\x00");
    roundtrip("edition='2023'; option features.field_presence=IMPLICIT; message M { extensions 10 to max; } extend M { int32 n=10; }",
        "M", "\x50\x00", "\x50\x00");
    roundtrip("edition='2023'; enum E { A=1; } message M { E e=1; repeated int32 n=2; repeated string s=3 [features.repeated_field_encoding=EXPANDED]; } option features.enum_type=CLOSED; option features.repeated_field_encoding=EXPANDED;",
        "M", "\x08\x01\x12\x02\x01\x02\x1a\x00", "\x08\x01\x10\x01\x10\x02\x1a\x00");
    // protoc accepts aggregate FeatureSet options as well as dotted ones.
    // Both must govern presence, packed output and closed-enum unknowns.
    let aggregate = "edition='2023'; enum E { option features={enum_type:CLOSED}; A=1; } message M { int32 x=1; repeated int32 y=2; E e=3 [features={field_presence:EXPLICIT}]; } option features={field_presence:IMPLICIT; repeated_field_encoding:EXPANDED};";
    roundtrip(aggregate, "M", "\x08\x00\x12\x02\x01\x02\x18\x02\x18\x01", "\x10\x01\x10\x02\x18\x01\x18\x02");
    roundtrip("edition='2023'; message M { int32 x=1 [features={field_presence:2}]; repeated int32 y=2 [features={repeated_field_encoding:EXPANDED}]; }",
        "M", "\x08\x00\x12\x02\x01\x02", "\x10\x01\x10\x02");
    roundtrip("edition='2023'; message M { M child=1 [features={message_encoding:DELIMITED}]; string text=2 [features={utf8_validation:NONE}]; int32 n=3 [features.field_presence=IMPLICIT]; }",
        "M", "\x0b\x18\x00\x0c\x12\x01\xff", "\x0b\x0c\x12\x01\xff");
    roundtrip("message M { optional int32 x=1 [packed=false]; }", "M", "\x08\x00", "\x08\x00");
    var ws = W::DecodeWorkspace {}; var s = P::Schema {}; var prior = P::Schema {};
    assert(P::import_proto("edition='2023'; message M { int32 n=1; }", prior, ws));
    assert(W::reset(ws) && P::import_proto("edition='2023'; message M { int32 n=1; } option features.field_presence=IMPLICIT;", s, ws));
    assert(W::reset(ws) && !P::compatible(prior, s, ws) && ws.error.category == goose_wire_error::Category.TypeMismatch);
    let invalid: const u8[:][8] = [
        "edition='2023'; option features={field_presence:IMPLICIT}; option features.field_presence=EXPLICIT;",
        "edition='2023'; message M { int32 x=1 [features={field_presence:LEGACY_REQUIRED, field_presence:IMPLICIT}]; }",
        "syntax='proto3'; option features={field_presence:IMPLICIT};",
        "edition='2023'; option features.field_presence=LEGACY_REQUIRED; message M { int32 n=1; }",
        "edition='2023'; message M { M child=1 [features.field_presence=IMPLICIT]; }",
        "edition='2023'; message M { extensions 10 to max; } extend M { int32 x=10 [features.field_presence=LEGACY_REQUIRED]; }",
        "edition='2023'; message M { int32 x=1 [features.enum_type=CLOSED]; }",
        "edition='2023'; message M { int32 x=1 [features.field_presence=EXPLICIT, features.field_presence=IMPLICIT]; }"];
    for source in invalid {
        assert(W::reset(ws) && !P::import_proto(source, s, ws));
        assert(!s.ready && ws.error.category == goose_wire_error::Category.Syntax && ws.accounting.result_bytes == 0);
    }
}
fn integer_budget() {
    var ws = W::DecodeWorkspace {}; var doc = T::DocumentOwner {}; var s = P::Schema {};
    assert(P::import_proto("message M { required fixed32 n=1; }", s, ws));
    assert(W::reset(ws) && E::begin(doc, ws, M::Limits {}));
    assert(E::begin_compound(doc, ws, M::STRUCT, true, 1, 0));
    assert(E::text(doc, ws, "n") && E::decimal(doc, ws, "4294967295"));
    assert(E::end_compound(doc, ws) && E::finish(doc, ws));
    var out: u8[>..<] = [77];
    assert(W::reset(ws)); ws.limits.numeric_bytes = 9;
    assert(!P::encode(T::root(doc), s, "M", out, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out == "M" && ws.accounting.result_bytes == 0);
    assert(W::reset(ws)); ws.limits.numeric_bytes = 10;
    assert(P::encode(T::root(doc), s, "M", out, ws) && out == "M\x0d\xff\xff\xff\xff");
}
fn evolution() {
    let files: P::ProtoFile[3] = [
        P::ProtoFile { "root.proto", "syntax='proto3'; import 'public.proto'; package p; message M { .a.Child child=1; repeated uint32 n=5; }" },
        P::ProtoFile { "public.proto", "syntax='proto3'; import public 'child.proto';" },
        P::ProtoFile { "child.proto", "syntax='proto3'; package a; message Child { string value=1; }" }];
    var previous = P::Schema {};
    var next = P::Schema {};
    var ws = W::DecodeWorkspace {};
    assert(P::import_files(files, previous, ws) && previous.fields[0].target == 1);
    let changed: const u8[:][4] = ["repeated uint32 n=5 [packed=false]; string more=8;", "repeated uint32 n=6;", "repeated sint32 n=5;", "reserved 5;"];
    for addition, i in changed {
        var source: u8[>..] = [];
        source.append("syntax='proto3'; import 'public.proto'; package p; message M { .a.Child child=1; ");
        source.append(addition); source.push('}');
        let updated: P::ProtoFile[3] = [P::ProtoFile { "root.proto", source }, files[1], files[2]];
        assert(W::reset(ws) && P::import_files(updated, next, ws));
        assert(W::reset(ws));
        assert(P::compatible(previous, next, ws) == (i == 0 || i == 3));
    }
}
fn reservations() {
    var s = P::Schema {}; var ws = W::DecodeWorkspace {};
    let bad: const u8[:][12] = [
        "message M { reserved 'na' 'me'; optional int32 name=1; }",
        "message M { reserved '\\x78'; optional int32 x=1; }",
        "message M { reserved 'x','\\170'; }",
        "enum E { A=0; reserved '\\u0041'; }",
        "message M { reserved 1,'z'; }",
        "edition='2023'; message M { reserved 'x'; }",
        "message M { reserved 7 to max; reserved 1 to 7; }",
        "message M { extensions 9 to 20; reserved 4 to 12; }",
        "message M { extensions 1 to 8, 3 to 5; }",
        "message M { reserved 'old','other'; reserved 'old'; }",
        "enum E { A=0; reserved -5 to -1, -7 to -4; }",
        "message M { reserved 'z','a'; reserved 10 to 20; optional int32 a=8; }"];
    for source in bad {
        assert(W::reset(ws) && !P::import_proto(source, s, ws));
        assert(ws.error.category == goose_wire_error::Category.Syntax && !s.ready && ws.accounting.result_bytes == 0);
    }
    let source = "message M { extensions 10 to 15; reserved 16 to max, 1 to 8; reserved 'z','a'; optional int32 n=9; } message N { reserved 10; } extend M { optional bool x=15; }";
    roundtrip(source, "M", "\x48\x01\x78\x00", "\x48\x01\x78\x00");
    roundtrip("edition='20' '23'; message M { reserved x,y; int32 z=1; }", "M", "\x08\x00", "\x08\x00");
    let files: P::ProtoFile[2] = [
        P::ProtoFile { "m.proto", "syntax='proto\\x32'; import '\\x74y' 'pes.proto'; message M { optional E e=1; }" },
        P::ProtoFile { "types.proto", "enum E { A=1; }" }];
    assert(W::reset(ws) && P::import_files(files, s, ws));
    var exported: u8[>..<] = [];
    assert(W::reset(ws) && P::export_proto(s, exported, ws) && exported == files[0].source);
    var next = P::Schema {};
    assert(W::reset(ws) && P::import_proto(source, s, ws));
    assert(W::reset(ws) && P::import_proto("message M { extensions 10 to 15; reserved 9; optional int32 z=22; } message N {} extend M { optional bool x=15; }", next, ws));
    assert(W::reset(ws) && !P::compatible(s, next, ws) && ws.error.category == goose_wire_error::Category.TypeMismatch);
}
fn model_export() {
    var graph = D::DescriptorGraph {};
    graph.strings.append("Useridname");
    graph.types.push(D::TypeDescriptor { id: 0, kind: M::STRUCT, name_length: 4, field_count: 2 });
    graph.types.push(D::TypeDescriptor { id: 1, kind: M::I32 });
    graph.types.push(D::TypeDescriptor { id: 2, kind: M::TEXT });
    graph.fields.push(D::FieldDescriptor { id: 0, declared_type_id: 1, type_id: 1, name_offset: 4, name_length: 2 });
    graph.fields.push(D::FieldDescriptor { id: 1, declared_type_id: 2, type_id: 2, name_offset: 6, name_length: 4 });
    let tags: P::Binding[2] = [P::Binding { "User", "name", 1 }, P::Binding { "User", "id", 50 }];
    var source: u8[>..<] = [];
    var ws = W::DecodeWorkspace {};
    assert(P::export_model(graph, tags, source, ws));
    var s = P::Schema {};
    assert(W::reset(ws) && P::import_proto(source, s, ws));
    var doc = T::DocumentOwner {};
    assert(W::reset(ws) && E::begin(doc, ws, M::Limits {}));
    assert(E::begin_compound(doc, ws, M::STRUCT, true, 2, 0));
    assert(E::text(doc, ws, "id") && E::signed(doc, ws, M::I32, 150));
    assert(E::text(doc, ws, "name") && E::text(doc, ws, "Ada"));
    assert(E::end_compound(doc, ws) && E::finish(doc, ws));
    var out: u8[>..<] = [];
    assert(W::reset(ws) && P::encode(T::root(doc), s, "User", out, ws));
    assert(out == "\x0a\x03Ada\x90\x03\x96\x01");
    assert(W::reset(ws) && P::import_proto("syntax='proto3'; message User { oneof u { string name=1; int32 id=50; } }", s, ws));
    assert(W::reset(ws) && !P::encode(T::root(doc), s, "User", out, ws));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && ws.accounting.result_bytes == 0);
    assert(out == "\x0a\x03Ada\x90\x03\x96\x01");
}
fn main() {
    low_level();
    compile_schema();
    merge_rules();
    invalid_inputs();
    defaults();
    edition_presence();
    package_scope();
    integer_budget();
    evolution();
    reservations();
    model_export();
    print("Protocol Buffers codec checks passed");
}
