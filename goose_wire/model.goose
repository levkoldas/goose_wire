namespace goose_wire_model;
import std;
import integer;

// Token tags deliberately fit the wire-independent 32-byte tape record.
let BOOL: u8 = 1;
let I8: u8 = 2;
let I16: u8 = 3;
let I32: u8 = 4;
let I64: u8 = 5;
let I128: u8 = 6;
let U8: u8 = 7;
let U16: u8 = 8;
let U32: u8 = 9;
let U64: u8 = 10;
let U128: u8 = 11;
let F32: u8 = 12;
let F64: u8 = 13;
let CHAR: u8 = 14;
let TEXT: u8 = 15;
let BYTES: u8 = 16;
let NONE: u8 = 17;
let SOME: u8 = 18;
let UNIT: u8 = 19;
let UNIT_STRUCT: u8 = 20;
let NEWTYPE: u8 = 21;
let SEQUENCE: u8 = 22;
let TUPLE: u8 = 23;
let TUPLE_STRUCT: u8 = 24;
let MAP: u8 = 25;
let STRUCT: u8 = 26;
let VARIANT_UNIT: u8 = 27;
let VARIANT_NEWTYPE: u8 = 28;
let VARIANT_TUPLE: u8 = 29;
let VARIANT_STRUCT: u8 = 30;
// Observations below are never guessed typed-model annotations.
let NULL: u8 = 31;
let DECIMAL: u8 = 32;
let TAG: u8 = 33;
let SIMPLE: u8 = 34;
let EXTENSION: u8 = 35;
let F16: u8 = 36;
// Descriptor-only kind: wire readers never infer an application enum.
let ENUM: u8 = 37;

struct Token {
    kind: u8,
    flags: u8 = 0,
    reserved: u16 = 0,
    next: u32 = 0,
    a: u64 = 0,
    b: u64 = 0,
    c: u64 = 0
}

// Worker-local identities bind resumptions to owners without pointer casts.
// Root owners cannot cross workers. Exhaustion permanently closes this counter.
var next_identity: u64 = 1;
fn issue_identity() -> u64 {
    let result = next_identity;
    if next_identity == 0xFFFFFFFFFFFFFFFF { next_identity = 0; }
    else if next_identity != 0 { next_identity++; }
    return result;
}
enum Format {
    Model, JSON, CBOR, MessagePack, Postcard,
    TOML, CSV, TSV, JSON5, JSONC, NDJSON, URLEncoded, INI,
    YAML, XML, Protobuf, BSON,
    Avro, Bincode, Borsh, RON, KDL, Thrift,
    FlatBuffers, CapnProto, FlexBuffers, Ion, Smile, UBJSON,
    ArrowIPC, Parquet, ORC
}
fn format_name(format: Format) -> const u8[:] {
    match format {
        Model => "model", JSON => "json", CBOR => "cbor", MessagePack => "msgpack", Postcard => "postcard",
        TOML => "toml", CSV => "csv", TSV => "tsv", JSON5 => "json5", JSONC => "jsonc", NDJSON => "ndjson",
        URLEncoded => "urlencoded", INI => "ini", YAML => "yaml", XML => "xml", Protobuf => "protobuf", BSON => "bson",
        Avro => "avro", Bincode => "bincode", Borsh => "borsh", RON => "ron", KDL => "kdl", Thrift => "thrift",
        FlatBuffers => "flatbuffers", CapnProto => "capnproto", FlexBuffers => "flexbuffers",
        Ion => "ion", Smile => "smile", UBJSON => "ubjson", ArrowIPC => "arrow-ipc", Parquet => "parquet", ORC => "orc",
    }
}
fn json_family(format: Format) -> bool {
    format == Format.JSON || format == Format.JSON5 || format == Format.JSONC || format == Format.NDJSON
}
// These schemas address variants by declaration ordinal and preserve
// explicit option/newtype boundaries rather than applying named tagging.
fn positional_variants(format: Format) -> bool {
    format == Format.Postcard || format == Format.Bincode || format == Format.Borsh
}
// Only unschematized delimited fields and explicitly strict form records
// offer target-directed numeric and boolean reads of TEXT tokens.
let TEXT_RECORD: u64 = 8;
enum State { Ready, Active, Suspended, Complete, Failed, Cancelled }
// Explicit test instrumentation; ordinary operations leave this disabled.
enum TestFailureMode { Disabled, Observe, FailAt }
enum TestFailurePoint {
    None, Begin, Work, Scratch, Result, RetainTokens, Input, Token, Frame,
    Candidate, OutputPiece, SourcePoll, SinkPoll, Conversion, CancellationProbe
}
struct TestFailurePlan {
    mode: TestFailureMode = TestFailureMode.Disabled,
    fail_at: u64 = 0,
    admissions: u64 = 0,
    last_point: TestFailurePoint = TestFailurePoint.None,
    last_offset: u64 = 0,
    fired: bool = false,
    // Explicit retained-traversal observation, enabled only by its test setup.
    // The trace is workspace-owned, bounded independently of user budgets.
    traversal_limit: u32 = 0,
    traversal_metadata_peeks: u64 = 0
}
struct TestTraversalEdge {
    owner: u64, epoch: u64, parent: u32, child: u32, next: u32
}
// DOCX section 19 requires a declared work-unit bound, not another user limit.
// Long helpers report completed blocks no larger than this fixed bound.
let CANCELLATION_PROBE_WORK: u64 = 256;
struct TestCancellationPlan {
    enabled: bool = false,
    after_work: u64 = 0,
    // Zero selects the existing completed-work threshold; nonzero selects a
    // one-based probe ordinal, including probes that complete zero work.
    after_probe: u64 = 0,
    observed_probes: u64 = 0,
    // Test-only lifetime count of admitted probes (not calls rejected by an
    // existing error). Configure/reset preserve it so cleanup cannot erase
    // an observed probe by clearing the operation's accounting.
    probe_serial: u64 = 0,
    observed_work: u64 = 0,
    fired: bool = false
}
enum Domain { Model, Wire }
enum Fidelity { ExactModel, ExactSourceValue, Transformed }
enum Injectivity { Proven, Noninjective, Unknown }
enum Presence<T> { Missing, Present { value: T } }
enum Option<T> { None, Some { value: T } }
struct Char { scalar: u32 }
struct NonZero<T> { value: T }
struct Text { bytes: u8[] }
struct Bytes { bytes: u8[] }

fn is_scalar(value: u32) -> bool {
    value <= 0x10FFFF && !(value >= 0xD800 && value <= 0xDFFF)
}
fn character(value: u32) -> Char, bool { return Char { value }, is_scalar(value); }

// Only integer domains participate. As with Char, a public struct literal
// can bypass construction, so the codec checks this predicate on write too.
fn is_nonzero(value: i8) -> bool { value != 0 }
fn is_nonzero(value: i16) -> bool { value != 0 }
fn is_nonzero(value: i32) -> bool { value != 0 }
fn is_nonzero(value: i64) -> bool { value != 0 }
fn is_nonzero(value: u8) -> bool { value != 0 }
fn is_nonzero(value: u16) -> bool { value != 0 }
fn is_nonzero(value: u32) -> bool { value != 0 }
fn is_nonzero(value: u64) -> bool { value != 0 }
fn is_nonzero(value: goose_wire_integer::Int128) -> bool { value.lo != 0 || value.hi != 0 }
fn is_nonzero(value: goose_wire_integer::UInt128) -> bool { value.lo != 0 || value.hi != 0 }
fn nonzero<T>(value: T) -> NonZero<T>, bool { return NonZero<T> { value }, is_nonzero(value); }

// Pure payload validation shared by tape publication and format writers.
// Width checks precede casts; i128/u128 already use the full two-limb domain.
fn scalar_payload_valid(token: Token) -> bool {
    if token.kind == BOOL { return token.a <= 1 && token.b == 0; }
    if token.kind == CHAR { return token.a <= 0x10FFFF && is_scalar(token.a as u32) && token.b == 0; }
    if token.kind == F16 { return token.a <= 0xFFFF && token.b == 0; }
    if token.kind == F32 { return token.a <= 0xFFFFFFFF && token.b == 0; }
    if token.kind == F64 { return token.b == 0; }
    if token.kind >= I8 && token.kind <= I64 {
        let value = token.a as! i64;
        let high: u64 = if value < 0 { 0xFFFFFFFFFFFFFFFF } else { 0 };
        return token.b == high &&
            (token.kind != I8 || value >= -128 && value <= 127) &&
            (token.kind != I16 || value >= -32768 && value <= 32767) &&
            (token.kind != I32 || value >= -2147483648 && value <= 2147483647);
    }
    if token.kind >= U8 && token.kind <= U64 {
        return token.b == 0 &&
            (token.kind != U8 || token.a <= 255) &&
            (token.kind != U16 || token.a <= 65535) &&
            (token.kind != U32 || token.a <= 0xFFFFFFFF);
    }
    return true;
}
// Production dynamic-name indexes obtain an immutable worker key from the
// selected host facility. BoundedSort is the explicit no-entropy profile.
// Hashes only filter equality; full comparison and work limits remain active,
// and deterministic/canonical ordering never depends on a secret or fingerprint.
enum DynamicNameProfile { HostSecret, BoundedSort }

struct Capabilities {
    format: Format,
    self_describing: bool,
    native_bytes: bool,
    arbitrary_keys: bool,
    indefinite_output: bool,
    raw_spans: bool,
    human_readable: bool,
    integer_bits: u16,
    tags: bool,
    extensions: bool,
    contiguous_borrow: bool
}
fn capabilities(format: Format) -> Capabilities {
    match format {
        Model => Capabilities { format, true, true, true, true, false, false, 128, true, true, true },
        JSON => Capabilities { format, true, false, false, true, true, true, 128, false, false, true },
        CBOR => Capabilities { format, true, true, true, true, false, false, 128, true, false, true },
        MessagePack => Capabilities { format, true, true, true, false, false, false, 64, false, true, true },
        Postcard => Capabilities { format, false, true, true, false, false, false, 128, false, false, true },
        TOML => Capabilities { format, true, false, false, true, true, true, 64, false, true, true },
        CSV => Capabilities { format, true, false, false, true, true, true, 0, false, false, true },
        TSV => Capabilities { format, true, false, false, true, true, true, 0, false, false, true },
        JSON5 => Capabilities { format, true, false, false, true, true, true, 128, false, false, true },
        JSONC => Capabilities { format, true, false, false, true, true, true, 128, false, false, true },
        NDJSON => Capabilities { format, true, false, false, true, true, true, 128, false, false, true },
        URLEncoded => Capabilities { format, true, false, false, true, true, true, 0, false, false, true },
        INI => Capabilities { format, true, false, false, true, true, true, 0, false, false, true },
        YAML => Capabilities { format, true, true, true, true, true, true, 128, true, false, true },
        XML => Capabilities { format, true, false, false, true, true, true, 0, false, false, true },
        Protobuf => Capabilities { format, false, true, false, false, false, false, 64, false, false, true },
        BSON => Capabilities { format, true, true, false, false, false, false, 64, false, true, true },
        Avro => Capabilities { format, false, true, false, true, false, false, 64, false, false, true },
        Bincode => Capabilities { format, false, true, true, false, false, false, 128, false, false, true },
        Borsh => Capabilities { format, false, true, true, false, false, false, 128, false, false, true },
        RON => Capabilities { format, true, true, true, true, true, true, 128, false, false, true },
        KDL => Capabilities { format, true, false, false, true, true, true, 128, true, false, true },
        Thrift => Capabilities { format, false, true, true, false, false, false, 64, false, false, true },
        FlatBuffers => Capabilities { format, false, true, false, false, false, false, 64, false, false, true },
        CapnProto => Capabilities { format, false, true, false, false, false, false, 64, false, false, true },
        FlexBuffers => Capabilities { format, true, true, false, false, false, false, 64, false, false, true },
        Ion => Capabilities { format, true, true, false, true, false, false, 128, true, true, true },
        Smile => Capabilities { format, true, true, false, true, false, false, 128, false, false, true },
        UBJSON => Capabilities { format, true, true, false, true, false, false, 64, false, false, true },
        ArrowIPC => Capabilities { format, true, true, true, true, false, false, 64, false, true, true },
        Parquet => Capabilities { format, true, true, true, false, false, false, 64, false, false, false },
        ORC => Capabilities { format, true, true, true, false, false, false, 64, false, false, false },
    }
}
fn compound(kind: u8) -> bool {
    kind == SOME || kind == NEWTYPE || kind == SEQUENCE || kind == TUPLE ||
    kind == TUPLE_STRUCT || kind == MAP || kind == STRUCT || kind == VARIANT_NEWTYPE ||
    kind == VARIANT_TUPLE || kind == VARIANT_STRUCT || kind == TAG
}
fn associative(kind: u8) -> bool { kind == MAP || kind == STRUCT || kind == VARIANT_STRUCT }
// One model compound can disappear or introduce two levels on the wire.
// Ordinal formats retain the model boundaries instead of wrapping a name.
fn compound_nesting(kind: u8, format: Format) -> u8 {
    if positional_variants(format) { return 1; }
    if kind == SOME || kind == NEWTYPE || kind == VARIANT_UNIT { return 0; }
    return if kind == VARIANT_TUPLE || kind == VARIANT_STRUCT { 2 } else { 1 };
}

struct Limits {
    input_bytes: u64 = 67108864,
    scratch_bytes: u64 = 134217728,
    output_bytes: u64 = 67108864,
    result_bytes: u64 = 67108864,
    depth: u32 = 128,
    elements: u64 = 1000000,
    members: u64 = 100000,
    string_bytes: u64 = 16777216,
    numeric_bytes: u64 = 1024,
    candidates: u64 = 256,
    work: u64 = 64000000,
    pieces: u64 = 1000000,
    // DOCX section 19: independent caps; key work also consumes total work.
    key_work: u64 = 64000000,
    error_detail: u32 = 4096,
    candidate_errors: u32 = 8
}
// DOCX section 21: semantic live storage, separate from physical capacity.
// Categories are disjoint; unclassified frames/metadata stay in aggregate totals.
enum MemoryComponent { ByteSpool, DecodedText, DuplicateIndexes, NormalizationMetadata }
struct ComponentBytes {
    byte_spool: u64 = 0,
    decoded_text: u64 = 0,
    duplicate_indexes: u64 = 0,
    normalization_metadata: u64 = 0
}
fn component(bytes: const ComponentBytes&, kind: MemoryComponent) -> u64 {
    match kind {
        ByteSpool => bytes.byte_spool, DecodedText => bytes.decoded_text,
        DuplicateIndexes => bytes.duplicate_indexes,
        NormalizationMetadata => bytes.normalization_metadata,
    }
}
fn set_component(bytes: ComponentBytes&, kind: MemoryComponent, amount: u64) {
    match kind {
        ByteSpool => { bytes.byte_spool = amount; },
        DecodedText => { bytes.decoded_text = amount; },
        DuplicateIndexes => { bytes.duplicate_indexes = amount; },
        NormalizationMetadata => { bytes.normalization_metadata = amount; },
    }
}
struct Accounting {
    // Input/output are admitted/produced volumes, not live allocation sizes.
    // Scratch/result are current logical reservations, excluding array capacity.
    input_bytes: u64 = 0,
    output_bytes: u64 = 0,
    scratch_bytes: u64 = 0,
    result_bytes: u64 = 0,
    tokens: u64 = 0, // Monotonic token admissions, including discarded retries.
    model_tokens: u64 = 0,
    wire_tokens: u64 = 0,
    retained_tokens: u64 = 0,
    peak_scratch_bytes: u64 = 0,
    peak_result_bytes: u64 = 0,
    peak_tokens: u64 = 0,
    max_depth: u32 = 0,
    candidates: u64 = 0,
    work: u64 = 0,
    cancellation_probes: u64 = 0,
    cancellation_probe_work: u64 = 0,
    max_probe_block: u64 = 0,
    key_work: u64 = 0, // Monotonic subset of work, never restored.
    candidate_summaries: u64 = 0, // Monotonic retained-summary admissions.
    error_detail_bytes: u64 = 0, // Most recently constructed workspace error.
    peak_error_detail_bytes: u64 = 0,
    scratch_components: ComponentBytes = ComponentBytes {},
    result_components: ComponentBytes = ComponentBytes {},
    // Max of simultaneous scratch+result live bytes within each category.
    peak_components: ComponentBytes = ComponentBytes {},
}
fn within(current: u64, amount: u64, limit: u64) -> bool {
    current <= limit && amount <= limit - current
}
