namespace goose_wire_xml;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

// Construct documents directly from semantic events. Names and attribute
// values, including xmlns entries, are UTF-8, not markup. Text and attribute
// values are escaped only by the writer. Built events have zero source spans.
struct Attribute { name: const u8[:], value: const u8[:] }
enum Event { Declaration, Doctype, Start, End, Text, CData, Comment, Instruction, Entity }
fn build_begin(p: Parser&, doc: Doc&, ws: WS&, options: Options = Options {}) -> bool {
    if !begin(p, doc, ws, options) { return false; }
    p.building = true; p.encoding = Encoding.UTF8;
    return true;
}
fn building(p: Parser&, doc: Doc&, ws: WS&) -> bool {
    return p.building && !doc.published && matches(p.binding, doc, ws) && ws.state == m::State.Active ||
        w::fail(ws, goose_wire_error::Category.APIState, 0, "XML document builder is not active");
}
fn event_name(x: Context, s: const u8[:], qualified: bool) -> bool {
    var c = Cursor {};
    if !w::work(x.ws, s.len as u64, 0) { return false; }
    let valid = if qualified { qname(s, c, x) } else { ncname(s, c, x) };
    return valid && c.i == s.len;
}
fn start_event(x: Context, p: Parser&, doc: Doc&, name: const u8[:], attrs: const Attribute[:]) -> bool {
    if !event_name(x, name, true) || !start_node(x, p, doc, name) { return false; }
    let index = parent(x);
    for item in attrs {
        if !event_name(x, item.name, true) || !xml_text(item.value, x.ws) { return false; }
        // A non-CDATA attribute has no representation for repeated or edge
        // spaces. Reject rather than change the application's semantic value.
        if tokenized_attr(x, p, name, item.name) {
            for b, i in item.value {
                if i % 128 == 0 && !w::work(x.ws, min(128, item.value.len - i) as u64, 0) { return false; }
                if b == ' ' && (i == 0 || i + 1 == item.value.len || item.value[i - 1] == ' ') { return false; }
            }
        }
        let key = doc.tokens.len as u32;
        if !node(x, doc, ATTRIBUTE, 3) || !field(x, doc, item.name) || !field(x, doc, "") ||
            !field(x, doc, item.value) || !bind_namespace(x, doc, key + 1) { return false; }
    }
    return complete_start(x, p, doc, name, index);
}
fn event_data(x: Context, p: Parser&, doc: Doc&, event: Event, name: const u8[:], value: const u8[:]) -> bool {
    if !xml_text(value, x.ws) { return false; }
    if event == Event.Text {
        if value.len == 0 { return true; }
        if x.ws.frames.len == 0 {
            for b, i in value {
                if b == 13 || i % 128 == 0 && !w::work(x.ws, 1, 0) { return false; }
            }
            return piece(x, p, doc, Mode.Text, value);
        }
        return text(x, doc, value);
    }
    if event == Event.End { return value.len == 0 && x.ws.frames.len != 0 && close_node(x, doc); }
    if event == Event.Declaration {
        return doc.tokens.len == 1 && (value.len == 0 || value == "yes" || value == "no") &&
            node(x, doc, DECLARATION, 3) && field(x, doc, "1.0") && field(x, doc, "UTF-8") && field(x, doc, value);
    }
    if event == Event.Entity {
        return value.len == 0 && x.ws.frames.len != 0 && event_name(x, name, false) &&
            content_entity(x, p, doc, name) && drain_entities(x, p, doc);
    }
    for b, i in value {
        if i % 128 == 0 && !w::work(x.ws, min(128, value.len - i) as u64, 0) { return false; }
        // Carriage returns in unescaped regions would be normalized on read.
        if b == 13 || event == Event.CData && i >= 2 && value[(i - 2)..(i + 1)] == "]]>" ||
            event == Event.Comment && b == '-' && (i + 1 == value.len || value[i + 1] == '-') ||
            event == Event.Instruction && i > 0 && b == '>' && value[i - 1] == '?' { return false; }
    }
    if event == Event.Doctype {
        return value.len >= 10 && value[..9] == "<!DOCTYPE" && piece(x, p, doc, Mode.Doctype, value);
    }
    if event == Event.Comment { return leaf(x, doc, COMMENT, value); }
    if event == Event.CData { return x.ws.frames.len != 0 && leaf(x, doc, CDATA, value); }
    return event == Event.Instruction && event_name(x, name, false) && !insensitive(name, "xml") &&
        (value.len == 0 || !space(value[0])) && node(x, doc, PI, 2) && field(x, doc, name) && field(x, doc, value);
}
// Start takes name + ordered attributes; Instruction takes name + data;
// Entity takes a declared name. Declaration's value is optional standalone,
// Doctype's value is a complete declaration; the remaining leaf events take
// value only. End closes the innermost start without repeating its name.
fn append_event(p: Parser&, doc: Doc&, ws: WS&, event: Event, name: const u8[:] = "",
                value: const u8[:] = "", attrs: const Attribute[:] = []) -> bool {
    let x = Context { ws, 0, 0 };
    var ok = building(p, doc, ws) && w::work(ws, 1, 0);
    if ok && event == Event.Start { ok = value.len == 0 && start_event(x, p, doc, name, attrs); }
    else if ok {
        ok = attrs.len == 0 && (name.len == 0 || event == Event.Instruction || event == Event.Entity) &&
            event_data(x, p, doc, event, name, value);
    }
    if ok && ws.error.category == goose_wire_error::Category.None { return true; }
    if p.done || !bound_to(p.binding, doc, ws) { return false; }
    syntax(x, "invalid XML builder event"); return abandon(p, doc, ws);
}
fn build_finish(p: Parser&, doc: Doc&, ws: WS&) -> bool {
    if building(p, doc, ws) && finish_input(p, doc, ws) { return true; }
    if p.done || !bound_to(p.binding, doc, ws) { return false; }
    return abandon(p, doc, ws);
}
