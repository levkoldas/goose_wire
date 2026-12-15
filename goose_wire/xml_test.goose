import std;
import xml;
import encode;
namespace x = goose_wire_xml;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace e = goose_wire_error;

fn parse(s: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, opts: x::Options = x::Options {}) {
    if !x::parse_document(s, doc, ws, opts) {
        print(s, " at ", ws.error.offset, ": ", ws.error.detail); assert(false);
    }
    assert(doc.published && doc.format == m::Format.XML && ws.state == m::State.Complete);
    assert(ws.accounting.input_bytes == s.len as u64 && ws.accounting.scratch_bytes == 0);
}
fn reject(s: const u8[:], opts: x::Options = x::Options {}) {
    var doc = t::DocumentOwner {}; var ws = w::DecodeWorkspace {};
    if x::parse_document(s, doc, ws, opts) { print("accepted: ", s); assert(false); }
    assert(ws.error.category != e::Category.None && !doc.published);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
}
fn roundtrip(s: const u8[:], expected: const u8[:], opts: x::Options = x::Options {}) {
    var doc = t::DocumentOwner {}; var ws = w::DecodeWorkspace {}; var out: u8[>..<] = [];
    parse(s, doc, ws, opts); assert(w::reset(ws));
    assert(x::write_value(t::root(doc), out, ws, opts));
    if out != expected { print("expected: ", expected, " got: ", out); assert(false); }
    assert(ws.state == m::State.Complete && ws.accounting.output_bytes == out.len as u64 && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.result_bytes == out.len as u64);
    assert(w::reset(ws)); parse(out, doc, ws, opts);
}
fn mixed() {
    let s = "<?xml version='1.0' encoding='UTF-8' standalone='yes'?>\r\n<!--p--><p:r x='a &#xA; b' p:x='&amp;' xmlns:p='urn:p' xmlns='urn:d'>a&amp;b<![CDATA[<]]><?go   data?><c xml:lang='en'></c></p:r>\r";
    let expected = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<!--p--><p:r x=\"a &#xA; b\" p:x=\"&amp;\" xmlns:p=\"urn:p\" xmlns=\"urn:d\">a&amp;b<![CDATA[<]]><?go data?><c xml:lang=\"en\"/></p:r>\n";
    roundtrip(s, expected);
    var doc = t::DocumentOwner {}; var ws = w::DecodeWorkspace {}; parse(s, doc, ws);
    var it, ok = x::children(t::root(doc), ws); assert(ok);
    let decl, first = t::next(it, ws); assert(first && x::kind(decl) == x::DECLARATION);
    let version, encoding, standalone, declared = x::declaration_fields(decl);
    assert(declared && version == "1.0" && encoding == "UTF-8" && standalone == "yes");
    let whitespace, second = t::next(it, ws); assert(second && x::kind(whitespace) == x::TEXT);
    let comment, third = t::next(it, ws); assert(third && x::kind(comment) == x::COMMENT);
    let element, fourth = t::next(it, ws); assert(fourth);
    let name, uri, found = x::named(element); assert(found && name == "p:r" && uri == "urn:p");
    let prefix, unqualified, expanded, matched = x::expanded_name(element);
    assert(matched && prefix == "p" && unqualified == "r" && expanded == "urn:p");
    var attrs, exists = x::attributes(element, ws); assert(exists && attrs.remaining == 4);
    let a, present = t::next(attrs, ws); assert(present);
    let key, ns, named = x::named(a); assert(named && key == "x" && ns.len == 0);
    let value, read = x::attr_value(a); assert(read && value == "a \n b");
    var items, success = x::children(element, ws); assert(success && items.remaining == 4);
    let text, has = t::next(items, ws); assert(has && x::kind(text) == x::TEXT);
    let bytes, good = t::bytes(text, ws); assert(good && bytes == "a&b");
    let section, has_section = t::next(items, ws); assert(has_section && x::kind(section) == x::CDATA);
    let pi, has_pi = t::next(items, ws); assert(has_pi && x::kind(pi) == x::PI);
    let target, content, instructed = x::processing_instruction(pi);
    assert(instructed && target == "go" && content == "data");
    let child, has_child = t::next(items, ws); assert(has_child);
    let local, inherited, resolved = x::named(child); assert(resolved && local == "c" && inherited == "urn:d");
}
fn chunks() {
    let s = "<?xml version=\"1.0\"?><x>é&#65;<!--a--><![CDATA[><]]></x>";
    var doc = t::DocumentOwner {}; var ws = w::DecodeWorkspace {}; var p = x::Parser {};
    assert(x::begin(p, doc, ws));
    for i in s.len {
        let r = x::feed(p, s[i..(i + 1)], false, doc, ws);
        assert(r.status == x::Status.NeedInput && r.consumed == 1 && !doc.published);
    }
    let r = x::feed(p, "", true, doc, ws); assert(r.status == x::Status.ValueComplete);
    assert(w::reset(ws)); var out: u8[>..<] = []; var v = x::Writer {};
    assert(x::write_begin(v, t::root(doc), ws));
    while !v.done { assert(x::pull(v, t::root(doc), out, 1, ws)); }
    assert(out == "<?xml version=\"1.0\"?><x>éA<!--a--><![CDATA[><]]></x>");
    let utf16: u8[20] = [255,254,60,0,120,0,62,0,52,216,30,221,60,0,47,0,120,0,62,0];
    assert(w::reset(ws)); assert(x::begin(p, doc, ws));
    for i in utf16.len {
        let part = x::feed(p, utf16[i..(i + 1)], false, doc, ws);
        assert(part.status == x::Status.NeedInput);
    }
    let done = x::feed(p, "", true, doc, ws);
    assert(done.status == x::Status.ValueComplete && x::data(doc, 4) == "𝄞");
    assert(w::reset(ws)); out.resize(0, 0); assert(x::write_document(doc, out, ws));
    assert(out == utf16);
    var brackets: u8[>..<] = [];
    brackets.append("<r>");
    for i in 1024 { brackets.push(']'); }
    brackets.append("x</r>");
    assert(w::reset(ws)); ws.limits.scratch_bytes = 192;
    parse(brackets, doc, ws);
    assert(x::data(doc, 4) == brackets[3..1028] && doc.spans[4].start == 3 && doc.spans[4].end == 1028);
    brackets.resize(131, 0); brackets.append("></r>");
    reject(brackets);
    brackets.resize(131, 0); brackets.append("&gt;</r>");
    assert(w::reset(ws)); parse(brackets, doc, ws);
    assert(x::data(doc, 4)[128] == '>');
    brackets.resize(130, 0); brackets.append("\r\n</r>");
    assert(w::reset(ws) && x::begin(p, doc, ws));
    assert(x::feed(p, brackets[..131], false, doc, ws).status == x::Status.NeedInput);
    assert(x::feed(p, brackets[131..], true, doc, ws).status == x::Status.ValueComplete);
    assert(x::data(doc, 4).len == 128 && x::data(doc, 4)[127] == '\n');
    assert(doc.spans[4].start == 3 && doc.spans[4].end == 132);
}
fn namespace_scopes() {
    var doc = t::DocumentOwner {}; var ws = w::DecodeWorkspace {};
    var s: u8[>..<] = []; s.append("<r xmlns='base'");
    for i in 256 {
        s.append(" xmlns:p"); format(s, 255 - i); s.append("='uri"); format(s, 255 - i); s.push('\'');
    }
    s.append("><a xmlns:p1='shadow' xmlns=''><b><p1:c p2:x='y'/></b></a>");
    for i in 256 { s.append("<p"); format(s, i); s.append(":c/>"); }
    s.append("</r>");
    ws.limits.key_work = 80000;
    parse(s, doc, ws);
    assert(x::data(doc, 3) == "base");
    let a = 4 + 257 * 4;
    let b = a + 3 + 2 * 4;
    assert(x::data(doc, b + 2) == "" && x::data(doc, b + 5) == "shadow" && x::data(doc, b + 8) == "uri2");
    let first = doc.tokens[a].next;
    assert(x::data(doc, first + 2) == "uri0" && x::data(doc, first + 5) == "uri1");
    assert(x::data(doc, doc.tokens.len - 1) == "uri255");

    // Unrelated prefixed declarations must not force an ancestor walk
    // for every unprefixed child. Shadowing and undeclaration are local.
    s.resize(0, 0); s.append("<r xmlns='urn:r'>");
    for i in 32 { s.append("<x xmlns:p='urn:p'>"); }
    s.append("<a xmlns='urn:shadow'><inner/></a><b xmlns=''><none/></b>");
    for i in 64 { s.append("<outer/>"); }
    for i in 32 { s.append("</x>"); }
    s.append("</r>");
    ws.limits.key_work = 2000;
    assert(w::reset(ws)); parse(s, doc, ws);
    for item, i in doc.tokens {
        if item.flags != x::ELEMENT { continue; }
        let name = x::data(doc, i + 1);
        let uri = x::data(doc, i + 2);
        if name == "a" || name == "inner" { assert(uri == "urn:shadow"); }
        else if name == "b" || name == "none" { assert(uri == ""); }
        else { assert(uri == "urn:r"); }
    }
}
fn dtd() {
    let s = "<!DOCTYPE r [<!ELEMENT r (#PCDATA|b)*><!ELEMENT b EMPTY><!ENTITY % pe \"<!ENTITY hello 'Hi'>\">%pe;<!ENTITY a '&hello;<b/>'><!ATTLIST r ids NMTOKENS #IMPLIED x CDATA '&hello;'>]><r ids=' a  b '>&a;</r>";
    var doc = t::DocumentOwner {}; var ws = w::DecodeWorkspace {}; parse(s, doc, ws);
    assert(x::data(doc, 8) == "a b" && x::data(doc, 12) == "Hi");
    assert(doc.tokens[13].flags == x::ENTITY && doc.tokens[15].flags == x::ENTITY);
    assert(x::data(doc, 17) == "Hi" && doc.tokens[18].flags == x::ELEMENT);
    let alias, found = x::entity_name(t::ValueRef { doc, doc.epoch, 13 });
    assert(found && alias == "a");
    let scoped = "<!DOCTYPE r [<!ENTITY e '<child>inside</child>'><!ATTLIST r xmlns CDATA 'urn:r'>]><r>&e;out&amp;side</r>";
    assert(w::reset(ws)); parse(scoped, doc, ws);
    assert(x::data(doc, 13) == "urn:r" && x::data(doc, 14) == "inside" && x::data(doc, 15) == "out&side");
    let ext = "<!DOCTYPE r PUBLIC '-//Example//DTD Example//EN' 'file:///never'><r/>";
    roundtrip(ext, ext, x::Options { dtd: x::DTDPolicy.AllowExternalDeclarations });
    reject("<!DOCTYPE r [<!ENTITY e ''>]><r>&e;&e;</r>", x::Options { entity_references: 1 });
    let defaults = "<!DOCTYPE r [<!ATTLIST b label CDATA ''>]><r><b/><b/></r>";
    reject(defaults, x::Options { expansion_bytes: 9 });
    assert(w::reset(ws)); parse(defaults, doc, ws, x::Options { expansion_bytes: 10 });
    reject("<!DOCTYPE r [<!ENTITY a '<a/>'>]><r id='&a;'/>");
    reject("<!DOCTYPE r [<!ENTITY % p SYSTEM 'file:///never'>%p;]><r/>", x::Options { dtd: x::DTDPolicy.AllowExternalDeclarations });
    reject(s, x::Options { entity_depth: 1 });
    reject(s, x::Options { expansion_bytes: 8 });
    reject(s, x::Options { dtd: x::DTDPolicy.Forbid });
    reject("<!DOCTYPE r SYSTEM 'file:///never'><r/>");
    reject("<!DOCTYPE r [<!ENTITY e SYSTEM 'file:///never'>]><r>&e;</r>", x::Options { dtd: x::DTDPolicy.AllowExternalDeclarations });
    reject("<!DOCTYPE r [<!ENTITY a '&b;'><!ENTITY b '&a;'>]><r>&a;</r>");
    reject("<!DOCTYPE r [<!ENTITY a '<a>'>]><r>&a;</r>");
}
fn model() {
    var a = t::DocumentOwner {}; var b = t::DocumentOwner {}; var ws = w::DecodeWorkspace {};
    assert(goose_wire_encode::begin(a, ws, ws.limits));
    assert(goose_wire_encode::begin_compound(a, ws, m::STRUCT, true, 2, 99));
    assert(goose_wire_encode::identity(a, ws, 0, "Book", ""));
    assert(goose_wire_encode::text(a, ws, "title")); assert(goose_wire_encode::text(a, ws, "A & B"));
    assert(goose_wire_encode::text(a, ws, "page")); assert(goose_wire_encode::signed(a, ws, m::I64, -1));
    assert(goose_wire_encode::end_compound(a, ws)); assert(goose_wire_encode::finish(a, ws));
    var out: u8[>..<] = []; assert(w::reset(ws)); assert(x::write_document(a, out, ws));
    assert(w::reset(ws)); assert(x::parse_model(out, b, ws));
    assert(b.tokens[0].a == 99 && b.tokens[4].a == 0xFFFFFFFFFFFFFFFF && x::data(b, 2) == "A & B");
    assert(b.annotations.len == 1 && b.annotations[0].type_length == 4 && b.bytes[..4] == "Book");
    assert(ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); assert(goose_wire_encode::begin(a, ws, ws.limits));
    assert(goose_wire_encode::begin_compound(a, ws, m::SEQUENCE, true, 2, 0));
    let bytes: u8[3] = [0, 255, 128]; let text: u8[2] = [0, 97];
    assert(goose_wire_encode::bytes(a, ws, bytes));
    assert(goose_wire_encode::text(a, ws, text));
    assert(goose_wire_encode::end_compound(a, ws) && goose_wire_encode::finish(a, ws));
    out.resize(0, 0); assert(w::reset(ws)); assert(x::write_document(a, out, ws));
    assert(w::reset(ws)); assert(x::parse_model(out, b, ws));
    assert(b.tokens[1].kind == m::BYTES && x::data(b, 1) == bytes);
    assert(b.tokens[2].kind == m::TEXT && x::data(b, 2) == text);
    assert(w::reset(ws)); assert(!x::parse_model("<text xmlns=\"urn:goose:wire:model:1\" hex=\"1\">gg</text>", b, ws));
    assert(!b.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    let prefixed = "<w:sequence xmlns:w='urn:goose:wire:model:1' xmlns='urn:other'><w:text>a&#xD;&amp;b</w:text><w:u8 a='42'/></w:sequence>";
    assert(w::reset(ws) && x::parse_model(prefixed, b, ws));
    assert(b.tokens[0].kind == m::SEQUENCE && b.tokens[0].c == 2 && x::data(b, 1) == "a\r&b" && b.tokens[2].a == 42);
    assert(w::reset(ws) && !x::parse_model("<w:text xmlns:w='urn:other'>x</w:text>", b, ws));
    assert(w::reset(ws) && !x::parse_model("<w:u8 xmlns:w='urn:goose:wire:model:1' w:a='1'/>", b, ws));
    assert(w::reset(ws)); assert(x::parse_model("<decimal xmlns=\"urn:goose:wire:model:1\">123</decimal>", b, ws));
    assert(w::reset(ws)); ws.limits.numeric_bytes = 2; out.resize(0, 0);
    assert(!x::write_document(b, out, ws) && ws.error.category == e::Category.LimitExceeded);
    assert(out.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn limits() {
    var ws = w::DecodeWorkspace {}; var doc = t::DocumentOwner {};
    let s = "<a key=\"v\">&amp;</a>";
    var out: u8[>..<] = []; out.append("kept");
    parse(s, doc, ws); assert(w::reset(ws));
    ws.limits.result_bytes = s.len as u64 - 1;
    assert(!x::write_document(doc, out, ws));
    assert(out == "kept" && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(ws.error.category == e::Category.LimitExceeded);
    assert(w::reset(ws)); ws.limits.result_bytes++;
    assert(x::write_document(doc, out, ws));
    assert(out[4..] == s && ws.accounting.result_bytes == s.len as u64);
    assert(w::reset(ws)); ws.limits = m::Limits { input_bytes: 5 };
    assert(!x::parse_document(s, doc, ws) && !doc.published && ws.error.offset == 5);
    assert(w::reset(ws)); ws.limits = m::Limits { members: 0 };
    assert(!x::parse_document(s, doc, ws) && ws.error.category == e::Category.LimitExceeded);
    assert(w::reset(ws)); ws.limits = m::Limits { depth: 2 };
    assert(!x::parse_document("<a><b><c/></b></a>", doc, ws) && ws.error.category == e::Category.LimitExceeded);
    let subset = "<!DOCTYPE r [<!ENTITY x 'unfinished";
    var dtd_parser = x::Parser {};
    assert(w::reset(ws) && x::begin(dtd_parser, doc, ws, x::Options { dtd: x::DTDPolicy.Forbid }));
    let disabled = x::feed(dtd_parser, subset, false, doc, ws);
    assert(disabled.status == x::Status.Error && ws.error.category == e::Category.UnsupportedCapability);
    assert(!doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits { string_bytes: 16 };
    assert(x::begin(dtd_parser, doc, ws));
    let over = x::feed(dtd_parser, subset, false, doc, ws);
    assert(over.status == x::Status.Error && ws.error.category == e::Category.LimitExceeded);
    assert(!doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(w::configure_test_cancellation(ws, 6));
    assert(!x::parse_document(s, doc, ws) && ws.error.category == e::Category.Cancelled);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    var parser = x::Parser {};
    assert(w::reset(ws) && x::begin(parser, doc, ws));
    let part = x::feed(parser, "<r><child", false, doc, ws);
    assert(part.status == x::Status.NeedInput);
    ws.limits.depth--;
    let failed = x::feed(parser, "/></r>", true, doc, ws);
    assert(failed.status == x::Status.Error && ws.error.category == e::Category.APIState);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); parse(s, doc, ws);
    var v = x::Writer {};
    assert(w::reset(ws) && x::write_begin(v, t::root(doc), ws));
    assert(x::pull(v, t::root(doc), out, 1, ws));
    ws.limits.depth--;
    let size = out.len;
    assert(!x::pull(v, t::root(doc), out, 1, ws));
    assert(ws.error.category == e::Category.APIState && ws.accounting.scratch_bytes == 0);
    assert(out.len == size && ws.accounting.result_bytes == 1);
}
fn builder() {
    var doc = t::DocumentOwner {}; var ws = w::DecodeWorkspace {}; var p = x::Parser {};
    assert(x::build_begin(p, doc, ws));
    assert(x::append_event(p, doc, ws, x::Event.Declaration, "", "yes"));
    assert(x::append_event(p, doc, ws, x::Event.Doctype, "", "<!DOCTYPE r [<!ENTITY e 'E'>]>"));
    assert(x::append_event(p, doc, ws, x::Event.Start, "r", "", [
        x::Attribute { "p:id", "\"&\r\n" }, x::Attribute { "xmlns:p", "urn:p" }]));
    assert(x::append_event(p, doc, ws, x::Event.Text, "", "<&\r"));
    assert(x::append_event(p, doc, ws, x::Event.Entity, "e"));
    assert(x::append_event(p, doc, ws, x::Event.Instruction, "go", "q"));
    assert(x::append_event(p, doc, ws, x::Event.CData, "", "x<y"));
    assert(x::append_event(p, doc, ws, x::Event.Comment, "", "ok"));
    assert(x::append_event(p, doc, ws, x::Event.End));
    assert(x::build_finish(p, doc, ws));
    assert(w::reset(ws)); var out: u8[>..<] = []; assert(x::write_document(doc, out, ws));
    assert(out == "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><!DOCTYPE r [<!ENTITY e 'E'>]><r p:id=\"&quot;&amp;&#xD;&#xA;\" xmlns:p=\"urn:p\">&lt;&amp;&#xD;&e;<?go q?><![CDATA[x<y]]><!--ok--></r>");
    assert(w::reset(ws)); assert(x::build_begin(p, doc, ws));
    assert(x::append_event(p, doc, ws, x::Event.Start, "r"));
    assert(!x::append_event(p, doc, ws, x::Event.Comment, "", "bad--comment"));
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && x::build_begin(p, doc, ws));
    assert(x::append_event(p, doc, ws, x::Event.Start, "r"));
    ws.limits.members--;
    assert(!x::append_event(p, doc, ws, x::Event.End) && ws.error.category == e::Category.APIState);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn failures() {
    let s = "<r xmlns:p='u' p:k='&amp;'>value</r>";
    var ws = w::DecodeWorkspace {}; var doc = t::DocumentOwner {};
    assert(w::configure_test_failure(ws, m::TestFailureMode.Observe));
    parse(s, doc, ws);
    let reads = ws.test_failure_plan.admissions;
    for i in reads as i64 {
        assert(w::reset(ws)); assert(w::configure_test_failure(ws, m::TestFailureMode.FailAt, i as u64 + 1));
        assert(!x::parse_document(s, doc, ws) && ws.test_failure_plan.fired);
        assert(!doc.published && ws.accounting.retained_tokens == 0);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
    assert(w::reset(ws)); parse(s, doc, ws);
    var out: u8[>..<] = []; out.append("prefix");
    assert(w::reset(ws)); assert(w::configure_test_failure(ws, m::TestFailureMode.Observe));
    assert(x::write_document(doc, out, ws)); out.resize(6, 0);
    let writes = ws.test_failure_plan.admissions;
    for i in writes as i64 {
        assert(w::reset(ws)); assert(w::configure_test_failure(ws, m::TestFailureMode.FailAt, i as u64 + 1));
        assert(!x::write_document(doc, out, ws) && ws.test_failure_plan.fired);
        assert(out == "prefix" && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
}
fn main() {
    mixed(); chunks(); namespace_scopes(); dtd(); model(); limits(); builder(); failures();
    roundtrip("<𐀀:r xmlns:𐀀='urn:a'>𝄞</𐀀:r>", "<𐀀:r xmlns:𐀀=\"urn:a\">𝄞</𐀀:r>");
    reject(""); reject("<x/><y/>"); reject("<p:r/>"); reject("<r a='1' a='2'/>");
    reject("<r xmlns:a='u' xmlns:b='u' a:x='1' b:x='2'/>"); reject("<r xmlns:p=''/>");
    reject("<r xmlns:xml='other'/>"); reject("<r>&#xD800;</r>"); reject("<r>]]></r>");
    reject("<r><!--a--b--></r>"); reject("<r><?XML?></r>"); reject("<r></a>"); reject("<r>&bogus;</r>");
    print("XML tests passed");
}
