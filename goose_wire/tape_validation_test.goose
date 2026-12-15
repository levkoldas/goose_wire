import std;
import model;
import error;
import workspace;
import tape;

fn scalar(token: goose_wire_model::Token, bytes: const u8[:], expected: bool, category: goose_wire_error::Category) {
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(owner, ws, bytes, 0));
    assert(goose_wire_tape::append(owner, ws, token));
    assert(goose_wire_tape::finalize(owner, ws) == expected);
    assert(owner.published == expected && ws.error.category == category);
    assert(ws.frames.len == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_tape::reset(owner, ws));
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
}
fn publication_epoch() {
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::UNIT, next: 1 }));
    let stale = goose_wire_tape::root(owner);
    assert(!goose_wire_tape::valid(stale));
    assert(goose_wire_tape::truncate(owner, ws, 0, 0, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 1, a: 1 }));
    assert(goose_wire_tape::finalize(owner, ws));
    let replacement, valid = goose_wire_tape::read(goose_wire_tape::root(owner), ws);
    assert(valid && replacement.kind == goose_wire_model::BOOL && owner.epoch > stale.epoch);
    let prior, readable = goose_wire_tape::read(stale, ws);
    assert(!readable && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    owner.epoch = 0xFFFFFFFFFFFFFFFE;
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::UNIT, next: 1 }));
    assert(!goose_wire_tape::finalize(owner, ws));
    assert(owner.retired && !owner.published && ws.error.category == goose_wire_error::Category.APIState);
}
fn main() {
    publication_epoch();
    pooled_text();
    scalar(goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 1, a: 1 }, "", true, goose_wire_error::Category.None);
    scalar(goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 1, a: 2 }, "", false, goose_wire_error::Category.Range);
    scalar(goose_wire_model::Token { kind: goose_wire_model::CHAR, next: 1, a: 0x1F600 }, "", true, goose_wire_error::Category.None);
    scalar(goose_wire_model::Token { kind: goose_wire_model::CHAR, next: 1, a: 0xD800 }, "", false, goose_wire_error::Category.Range);
    scalar(goose_wire_model::Token { kind: goose_wire_model::U8, next: 1, a: 256 }, "", false, goose_wire_error::Category.Range);
    scalar(goose_wire_model::Token { kind: goose_wire_model::I8, next: 1, a: 128 }, "", false, goose_wire_error::Category.Range);
    scalar(goose_wire_model::Token { kind: goose_wire_model::I64, next: 1, a: 0xFFFFFFFFFFFFFFFF }, "", false, goose_wire_error::Category.Range);
    scalar(goose_wire_model::Token { kind: goose_wire_model::U128, next: 1, a: 0xFFFFFFFFFFFFFFFF, b: 0xFFFFFFFFFFFFFFFF }, "", true, goose_wire_error::Category.None);
    scalar(goose_wire_model::Token { kind: goose_wire_model::F32, next: 1, a: 0x100000000 }, "", false, goose_wire_error::Category.Range);
    scalar(goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 1, b: 1 }, "\xFF", false, goose_wire_error::Category.InvalidText);
    scalar(goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 1, b: 4 }, "😀", true, goose_wire_error::Category.None);
    scalar(goose_wire_model::Token { kind: goose_wire_model::UNIT, next: 1, reserved: 1 }, "", false, goose_wire_error::Category.InvalidLength);
    scalar(goose_wire_model::Token { kind: goose_wire_model::SOME, next: 1 }, "", false, goose_wire_error::Category.InvalidLength);
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::STRUCT, next: 3, c: 1 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 2, a: 1 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::UNIT, next: 3 }));
    assert(!goose_wire_tape::finalize(owner, ws));
    assert(!owner.published && ws.error.category == goose_wire_error::Category.TypeMismatch && ws.frames.len == 0);
    print("public tape rejects invalid scalar bits, text, reserved fields, unary counts and struct keys before publication");
}
fn pooled_text() {
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var header: u8[2048] = ['a'; 2048];
    header[0] = 0xC3; header[1] = 0xA9;
    for mode in 4 {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits { work: 5000 }, 0));
        assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
        assert(goose_wire_tape::append_bytes(owner, ws, header, 0, true));
        assert(goose_wire_tape::append_bytes(owner, ws, "\xffz", 0));
        assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::SEQUENCE, next: 68, c: 67 }));
        for i in 64 {
            assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::TEXT, next: (i + 2) as u32, b: 2048 }));
        }
        assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 66, a: 1 }));
        assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 67, a: 2049, b: 1 }));
        let start: u64 = if mode == 1 { 1 } else if mode == 3 { 2048 } else { 0 };
        let length: u64 = if mode == 0 { 2 } else { 1 };
        assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 68, a: start, b: length }));
        assert(goose_wire_tape::finalize(owner, ws) == (mode == 0));
        if mode != 0 { assert(!owner.published && ws.error.category == goose_wire_error::Category.InvalidText); }
    }
}
