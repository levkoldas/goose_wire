namespace goose_wire_ini_edit;
import std;
import model;
import error;
import workspace;
import tape;
import ini;
import number;

// One source-to-source transaction per call. The input remains caller-owned;
// output must not alias it. No cached ranges survive an edit. Empty section
// selects globals; names are decoded, never the quoted source lexeme. With
// Duplicates.Preserve, occurrence selects first/last section and then key.
// SetText never converts strings to numbers. SetTyped accepts only the exact
// bare scalar grammar. Both upsert, creating a missing section if necessary.
// Removal preserves standalone and inline comments. Copy validates the whole
// source, retaining the BOM, mixed line endings and missing final newline.
// For comparison, https://github.com/pyscaffold/configupdater — here the
// original source plus token spans replace a second mutable syntax tree.
enum Action { Copy, SetText, SetTyped, RenameKey, RenameSection, RemoveKey, RemoveSection }
enum Occurrence { First, Last }
struct Edit {
    action: Action,
    section: const u8[:] = "",
    key: const u8[:] = "",
    value: const u8[:] = "",
    occurrence: Occurrence = Occurrence.Last
}
// Root is always token 0; every actual key has a positive token index.
fn find(doc: goose_wire_tape::DocumentOwner&, scope: u32, name: const u8[:], occurrence: Occurrence,
        ws: goose_wire_workspace::DecodeWorkspace&, preserve: bool, section: bool) -> u32 {
    var found: u32 = 0;
    var i = scope + 1;
    while i < doc.tokens[scope].next {
        let token = doc.tokens[i];
        let offset = doc.spans[i].start;
        if !goose_wire_workspace::key_work(ws, 1, offset) { return 0; }
        // Preserved global entries and sections can have the same name.
        // Select the occurrence among targets of the requested kind only.
        if token.b == name.len as u64 && (!preserve || (doc.tokens[token.next].kind == goose_wire_model::MAP) == section) {
            let key = goose_wire_ini::data(doc, token);
            var at = 0;
            while at < name.len {
                let end = at + min(256, name.len - at);
                if !goose_wire_workspace::key_work(ws, (end - at) as u64, offset) { return 0; }
                if name[at..end] != key[at..end] { break; }
                if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, offset) { return 0; }
                at = end;
            }
            if at == name.len {
                found = i;
                if occurrence == Occurrence.First { break; }
            }
        }
        i = doc.tokens[token.next].next;
    }
    return found;
}
fn line_start(input: const u8[:], at: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    var i = at;
    while i > 0 && input[i - 1] != '\n' {
        i--;
        if !goose_wire_workspace::work(ws, 1, i as u64) { return at; }
    }
    return if i == 0 && goose_wire_ini::bom(input) { 3 } else { i };
}
fn replacement(edit: Edit, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: goose_wire_ini::Options, indent: const u8[:], force_quote: bool) -> bool {
    if edit.action == Action.SetText {
        return goose_wire_ini::emit_text(out, edit.value, ws, options, indent, force_quote);
    }
    let kind = goose_wire_ini::classify(edit.value, ws, 0);
    if kind == 0 { return false; }
    if !goose_wire_ini::typed(options) || kind == goose_wire_model::TEXT {
        return goose_wire_ini::syntax(ws, 0, "SetTyped requires an enabled INI boolean, null or decimal literal");
    }
    if kind == goose_wire_model::DECIMAL && !goose_wire_number::admit_bytes(0, edit.value.len as u64, ws, 0) { return false; }
    return goose_wire_ini::emit(out, edit.value, ws);
}
fn insert(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, scope: u32, edit: Edit,
          out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: goose_wire_ini::Options) -> bool {
    let create = scope == 0 && edit.section.len != 0;
    if !goose_wire_ini::admit_map(ws, if scope == 0 { 1 } else { 2 }, doc.tokens[scope].c + 1, 0) ||
       (create && !goose_wire_ini::admit_map(ws, 2, 1, 0)) { return false; }
    var at = doc.spans[scope].end as i64;
    if scope == 0 && !create {
        var i: u32 = 1;
        while i < doc.tokens[0].next {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            if doc.tokens[i + 1].kind == goose_wire_model::MAP {
                at = line_start(input, doc.spans[i + 1].start as i64, ws);
                break;
            }
            i = doc.tokens[i + 1].next;
        }
    }
    let newline = goose_wire_ini::eol(options);
    let empty = at == 0 || (at == 3 && goose_wire_ini::bom(input));
    let terminated = !empty && input[at - 1] == '\n';
    if !goose_wire_ini::emit(out, input[..at], ws) || (!empty && !terminated && !goose_wire_ini::emit(out, newline, ws)) { return false; }
    if create && (!goose_wire_ini::emit(out, "[", ws) || !goose_wire_ini::emit_name(out, edit.section, true, ws, options) ||
        !goose_wire_ini::emit(out, "]", ws) || !goose_wire_ini::emit(out, newline, ws)) { return false; }
    if !goose_wire_ini::emit_name(out, edit.key, false, ws, options) || !goose_wire_ini::emit(out, "=", ws) ||
       !replacement(edit, out, ws, options, "", false) { return false; }
    if (empty || terminated || at != input.len) && !goose_wire_ini::emit(out, newline, ws) { return false; }
    // Otherwise an indented section header following the inserted entry
    // would be interpreted as a RawConfig continuation.
    if options.dialect == goose_wire_ini::Dialect.RawConfig && at < input.len && goose_wire_ini::space(input[at]) &&
       !goose_wire_ini::emit(out, newline, ws) { return false; }
    return goose_wire_ini::emit(out, input[at..], ws);
}
fn erase(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, key: u32, section: bool,
         out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: goose_wire_ini::Options) -> bool {
    let end_token = doc.tokens[key + 1].next;
    var cursor = 0;
    var i = key;
    while i < end_token {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let header = section && i == key;
        let start = if header { doc.spans[i + 1].start as i64 } else { doc.spans[i].start as i64 };
        var end = if header { doc.spans[i].end as i64 } else { doc.spans[i + 1].end as i64 };
        if header {
            end = goose_wire_ini::skip(input, end, 0, ws);
            end++;
        }
        let after = goose_wire_ini::skip(input, end, 0, ws);
        if ws.error.category != goose_wire_error::Category.None { return false; }
        let inline_note = after < input.len && goose_wire_ini::comment(input[after]);
        let from = if inline_note { start } else { line_start(input, start, ws) };
        if !goose_wire_ini::emit(out, input[cursor..from], ws) { return false; }
        if inline_note { cursor = end; }
        else {
            cursor = after;
            if options.dialect != goose_wire_ini::Dialect.RawConfig {
                if cursor < input.len && input[cursor] == '\r' { cursor++; }
                if cursor < input.len && input[cursor] == '\n' { cursor++; }
                // Keep the line break if erasing the first line would turn
                // a literal U+FEFF in the next key into a file signature.
                if (from == 0 || (from == 3 && goose_wire_ini::bom(input))) && goose_wire_ini::bom(input[cursor..]) {
                    cursor = after;
                }
            }
        }
        i += 2;
    }
    return goose_wire_ini::emit(out, input[cursor..], ws);
}
fn apply(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, edit: Edit, out: u8[>..<]&,
         ws: goose_wire_workspace::DecodeWorkspace&, settings: goose_wire_ini::Options) -> bool {
    if edit.action == Action.Copy { return goose_wire_ini::emit(out, input, ws); }
    let section = edit.action == Action.RenameSection || edit.action == Action.RemoveSection;
    let setting = edit.action == Action.SetText || edit.action == Action.SetTyped;
    if (section && edit.section.len == 0) || (!section && edit.key.len == 0) {
        return goose_wire_ini::syntax(ws, 0, "edit requires a nonempty target name");
    }
    var options = settings;
    options.emit_bom = goose_wire_ini::bom(input);
    if !goose_wire_workspace::work(ws, input.len as u64, 0) { return false; }
    let lf = goose_wire_ini::newline(input, 0, 0, ws);
    if lf < 0 { return false; }
    if lf != input.len { options.crlf = lf > 0 && input[lf - 1] == '\r'; }
    var scope: u32 = 0;
    var key: u32 = 0;
    let preserve = options.duplicates == goose_wire_ini::Duplicates.Preserve;
    if edit.section.len != 0 {
        key = find(doc, 0, edit.section, edit.occurrence, ws, preserve, true);
        if ws.error.category != goose_wire_error::Category.None { return false; }
        if key != 0 && doc.tokens[key + 1].kind != goose_wire_model::MAP {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, doc.spans[key].start, "target is a global entry, not a section");
        }
        if !section && key != 0 { scope = key + 1; }
    }
    if !section && (scope != 0 || edit.section.len == 0) {
        key = find(doc, scope, edit.key, edit.occurrence, ws, preserve, false);
        if ws.error.category != goose_wire_error::Category.None { return false; }
        if key != 0 && doc.tokens[key + 1].kind == goose_wire_model::MAP {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, doc.spans[key].start, "target is a section, not a global entry");
        }
    }
    if key == 0 {
        if setting { return insert(input, doc, scope, edit, out, ws, options); }
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, "INI edit target not found");
    }
    if edit.action == Action.RemoveKey || edit.action == Action.RemoveSection {
        return erase(input, doc, key, section, out, ws, options);
    }
    let label = doc.spans[key];
    if !setting {
        if options.duplicates == goose_wire_ini::Duplicates.Reject {
            let conflict = find(doc, scope, edit.value, Occurrence.First, ws, false, section);
            if ws.error.category != goose_wire_error::Category.None { return false; }
            if conflict != 0 && conflict != key {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, label.start, "rename would create a duplicate");
            }
        }
        return goose_wire_ini::emit(out, input[..label.start as i64], ws) &&
            goose_wire_ini::emit_name(out, edit.value, section, ws, options) && goose_wire_ini::emit(out, input[(label.end as i64)..], ws);
    }
    let value = doc.spans[key + 1];
    let at = value.start as i64;
    let indent = line_start(input, label.start as i64, ws);
    let quoted = value.end > value.start && input[at] == '"';
    return goose_wire_ini::emit(out, input[..at], ws) && (value.start != label.end || goose_wire_ini::emit(out, "=", ws)) &&
        replacement(edit, out, ws, options, input[indent..label.start as i64], quoted) && goose_wire_ini::emit(out, input[(value.end as i64)..], ws);
}
fn rewrite(input: const u8[:], edit: Edit, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
           options: goose_wire_ini::Options = goose_wire_ini::Options {}) -> bool {
    var parser = goose_wire_ini::Parser {};
    var doc = goose_wire_tape::DocumentOwner {};
    if !goose_wire_ini::start_parser(parser, doc, ws, options, goose_wire_tape::Storage.Scratch) { return false; }
    let result = goose_wire_ini::feed(parser, input, true, doc, ws);
    if result.status != goose_wire_ini::Status.ValueComplete { return false; }
    ws.state = goose_wire_model::State.Active;
    let start = out.len;
    let before = ws.accounting.result_bytes;
    let ok = apply(input, doc, edit, out, ws, options);
    let released = goose_wire_tape::reset(doc, ws);
    return goose_wire_ini::commit_output(out, start, before, ws, ok && released);
}
