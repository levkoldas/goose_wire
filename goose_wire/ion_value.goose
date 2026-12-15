namespace goose_wire_ion;
import std;
import binary;
import model;
import workspace;
import error;
import tape;
import ion_types;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;

// Native accessors expose the full Ion data model without asking a caller to
// interpret internal type flags. Returned references use the owner's epoch.
enum Type { Null, Bool, Int, Float, Decimal, Timestamp, Symbol, String, Clob, Blob, List, Sexp, Struct, Datagram }
struct Info { content: t::ValueRef, kind: Type, is_null: bool, annotations: u32 }
fn inspect(value: t::ValueRef, ws: w::DecodeWorkspace&) -> Info, bool {
    var result = Info { value, Type.Null, false, 0 };
    if !t::valid(value) || value.owner.format != m::Format.Ion || value.owner.domain != m::Domain.Wire {
        return result, w::fail(ws, e::Category.APIState, 0, "expected a live Ion value");
    }
    while value.owner.tokens[result.content.index].kind == m::TAG {
        if !w::work(ws, 1, result.content.index) { return result, false; }
        result.content.index++; result.annotations++;
    }
    let token = value.owner.tokens[result.content.index];
    result.is_null = token.kind == m::NULL;
    result.kind = match token.flags {
        0 => Type.Null, 1 => Type.Bool, 2 => Type.Int, 3 => Type.Int, 4 => Type.Float, 5 => Type.Decimal,
        6 => Type.Timestamp, 7 => Type.Symbol, 8 => Type.String, 9 => Type.Clob, 10 => Type.Blob,
        11 => Type.List, 12 => Type.Sexp, 13 => Type.Struct, 16 => Type.Datagram, _ => Type.Symbol,
    };
    return result, true;
}
fn annotation_at(info: Info, index: u32, ws: w::DecodeWorkspace&) -> t::ValueRef, bool {
    if !t::valid(info.content) || index >= info.annotations || info.content.index < info.annotations {
        return info.content, w::fail(ws, e::Category.APIState, index, "invalid Ion annotation index");
    }
    let i = info.content.index - info.annotations + index;
    return t::ValueRef { info.content.owner, info.content.epoch, i }, true;
}
enum SymbolKind { Known, Zero, Import }
struct SymbolInfo { kind: SymbolKind, version: u64 = 0, position: u64 = 0 }
// For Known, return UTF-8 symbol text (possibly empty). For Import, the
// slice names the shared table; position is one-based. Zero is distinct
// from both an empty spelling and a hole in an imported shared table.
fn read_symbol(value: t::ValueRef, ws: w::DecodeWorkspace&) -> SymbolInfo, const u8[:], bool {
    let token, ok = t::read(value, ws);
    let zero = SymbolInfo { SymbolKind.Zero };
    if !ok { return zero, "", false; }
    if value.owner.format != m::Format.Ion || (token.kind != m::TAG && token.kind != m::TEXT && token.kind != m::EXTENSION) ||
       (token.flags != 7 && token.flags != UNKNOWN && token.flags != IMPORTED) {
        return zero, "", w::fail(ws, e::Category.TypeMismatch, value.index, "expected a non-null Ion symbol or annotation");
    }
    if token.flags == UNKNOWN { return zero, "", true; }
    if token.a > value.owner.bytes.len as u64 || token.b > value.owner.bytes.len as u64 - token.a ||
       token.flags == IMPORTED && token.b <= 16 {
        return zero, "", w::fail(ws, e::Category.InvalidLength, value.index, "invalid symbol span");
    }
    let data = span(value.owner, token);
    if token.flags == IMPORTED {
        return SymbolInfo { SymbolKind.Import, binary::u64be(data, 0), binary::u64be(data, 8) }, data[16..], true;
    }
    return SymbolInfo { SymbolKind.Known }, data, true;
}
