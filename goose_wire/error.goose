namespace goose_wire_error;
import std;
import model;

enum Category {
    None, Syntax, UnexpectedEnd, TypeMismatch, Range, MissingField, DuplicateField,
    UnknownField, UnknownVariant, InvalidText, InvalidLength, UnsupportedCapability,
    LimitExceeded, Conversion, NoMatchingVariant, APIState, IO, Cancelled, InternalInvariant
}
enum SegmentKind { Field, Index, Variant, Key }
// DOCX section 19: machine-readable stage, independent of presentation text.
enum Stage { None, Normalization }
struct Segment { kind: SegmentKind, id: u64 = 0, excerpt: u8[..64] = [], truncated: bool = false }
fn set_excerpt(segment: Segment&, name: const u8[:]) {
    segment.excerpt.resize(0, 0);
    segment.excerpt.append(name[..min(name.len, 64)]);
    segment.truncated = name.len > 64;
}
// At most 53 ASCII bytes, independent of a key's payload or nesting depth.
fn describe_key(segment: Segment&, token: const goose_wire_model::Token&) {
    segment.excerpt.resize(0, 0);
    segment.excerpt.append("kind=");
    format(segment.excerpt, token.kind);
    segment.excerpt.append(" a=");
    format(segment.excerpt, token.a);
    segment.excerpt.append(" b=");
    format(segment.excerpt, token.b);
}
struct Cause {
    category: Category,
    variant: u32,
    progress: u32,
    path_depth: u16,
    offset: u64,
    detail_start: u16,
    detail_length: u16
}
struct Error {
    category: Category = Category.None,
    format: goose_wire_model::Format = goose_wire_model::Format.Model,
    offset: u64 = 0,
    has_token: bool = false,
    token: u32 = 0,
    expected: u8 = 0,
    observed: u8 = 0,
    stage: Stage = Stage.None,
    path: Segment[..128] = [],
    detail: u8[..4096] = [],
    causes: Cause[..8] = []
}
fn set(error: Error&, category: Category, format: goose_wire_model::Format,
       offset: u64, detail: const u8[:], max_detail: u32) -> bool {
    if error.category != Category.None { return false; }
    error.category = category;
    error.format = format;
    error.offset = offset;
    let count = min(detail.len, min(max_detail, 4096) as i64);
    for c in detail[..count] { error.detail.push(c); }
    return false;
}
fn clear(error: Error&) { error = Error {}; }
fn append_pointer_text<A>(out: A&, text: const u8[:]) {
    for c in text {
        if c == '~' { out.append("~0"); }
        else if c == '/' { out.append("~1"); }
        else { out.push(c); }
    }
}
// Symbolic variants and non-text keys require the structural representation.
fn json_pointer<A>(out: A&, error: Error&) -> bool {
    for segment in error.path {
        if segment.truncated || segment.kind == SegmentKind.Key || segment.kind == SegmentKind.Variant { return false; }
    }
    for segment in error.path {
        out.push('/');
        if segment.kind == SegmentKind.Index { format(out, segment.id); }
        else { append_pointer_text(out, segment.excerpt); }
    }
    return true;
}
fn candidate_mismatch(category: Category) -> bool {
    category == Category.TypeMismatch || category == Category.Range ||
    category == Category.MissingField || category == Category.UnknownField ||
    category == Category.UnknownVariant || category == Category.InvalidLength ||
    category == Category.Conversion || category == Category.NoMatchingVariant
}
struct CandidateErrors {
    best: Error = Error {},
    have_best: bool = false,
    best_variant: u32 = 0,
    best_progress: u32 = 0,
    causes: Cause[..8] = [],
    detail: u8[..4096] = []
}
fn retain_candidate(set: CandidateErrors&, error: const Error&, variant: u32,
                    progress: u32, max_summaries: u32, max_detail: u32) -> bool {
    if !candidate_mismatch(error.category) { return false; }
    if !set.have_best || progress > set.best_progress ||
       (progress == set.best_progress && (error.path.len > set.best.path.len ||
        (error.path.len == set.best.path.len && variant < set.best_variant))) {
        set.best = error;
        set.best_variant = variant;
        set.best_progress = progress;
        set.have_best = true;
    }
    if set.causes.len < min(max_summaries, 8) as i64 {
        let start = set.detail.len;
        let count = min(error.detail.len, max(0, min(max_detail, 4096) as i64 - start));
        for byte in error.detail[..count] { set.detail.push(byte); }
        set.causes.push(Cause { error.category, variant, progress, error.path.len as u16,
            error.offset, start as u16, count as u16 });
    }
    return true;
}
fn no_matching(set: CandidateErrors&, format: goose_wire_model::Format, offset: u64) -> Error {
    var result = Error { category: Category.NoMatchingVariant, format: format, offset: offset };
    if set.have_best {
        result.offset = set.best.offset;
        result.has_token = set.best.has_token;
        result.token = set.best.token;
        result.expected = set.best.expected;
        result.observed = set.best.observed;
        result.stage = set.best.stage;
        result.path = set.best.path;
    }
    result.causes = set.causes;
    result.detail = set.detail;
    return result;
}

fn name(category: Category) -> const u8[:] {
    match category {
        None => "None", Syntax => "Syntax", UnexpectedEnd => "UnexpectedEnd",
        TypeMismatch => "TypeMismatch", Range => "Range", MissingField => "MissingField",
        DuplicateField => "DuplicateField", UnknownField => "UnknownField",
        UnknownVariant => "UnknownVariant", InvalidText => "InvalidText",
        InvalidLength => "InvalidLength", UnsupportedCapability => "UnsupportedCapability",
        LimitExceeded => "LimitExceeded", Conversion => "Conversion",
        NoMatchingVariant => "NoMatchingVariant", APIState => "APIState",
        IO => "IO", Cancelled => "Cancelled", InternalInvariant => "InternalInvariant",
    }
}

// Lazy 1-based line and UTF-8 byte-column presentation, O(offset) time/O(1)
// space. Byte columns remain defined even for malformed Unicode diagnostics.
fn line_column(input: const u8[:], offset: u64) -> u64, u64, bool {
    if offset > input.len as u64 { return 0, 0, false; }
    var line: u64 = 1;
    var column: u64 = 1;
    for byte in input[..(offset as i64)] {
        if byte == '\n' { line++; column = 1; }
        else { column++; }
    }
    return line, column, true;
}
