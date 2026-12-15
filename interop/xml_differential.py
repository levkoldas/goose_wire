"""XML event/acceptance differential and independent XML writer round trips."""
from pathlib import Path
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from xml.parsers import expat

ROOT = Path(__file__).resolve().parent.parent


def append(events, tag, *values):
    if tag == 'T' and events and events[-1][0] == 'T':
        events[-1] = ('T', events[-1][1] + values[0])
    else:
        events.append((tag, *values))


def expanded(name):
    return name.split('|', 1) if '|' in name else ['', name]


def reference(data):
    # https://docs.python.org/3/library/pyexpat.html
    parser = expat.ParserCreate(namespace_separator='|')
    parser.ordered_attributes = True
    parser.SetParamEntityParsing(expat.XML_PARAM_ENTITY_PARSING_ALWAYS)
    parser.ExternalEntityRefHandler = lambda *_: 0
    events = []
    cdata = None
    in_dtd = False

    def start(name, attrs):
        append(events, 'S', *expanded(name))
        for i in range(0, len(attrs), 2):
            append(events, 'A', *expanded(attrs[i]), attrs[i + 1])

    def text(value):
        if cdata is None:
            append(events, 'T', value)
        else:
            cdata.append(value)

    def start_cdata():
        nonlocal cdata
        cdata = []

    def end_cdata():
        nonlocal cdata
        append(events, 'D', ''.join(cdata))
        cdata = None

    def start_dtd(*_):
        nonlocal in_dtd
        in_dtd = True

    def end_dtd():
        nonlocal in_dtd
        in_dtd = False

    parser.StartDoctypeDeclHandler = start_dtd
    parser.EndDoctypeDeclHandler = end_dtd
    parser.StartElementHandler = start
    parser.EndElementHandler = lambda _: append(events, 'E')
    parser.CharacterDataHandler = text
    parser.CommentHandler = lambda value: not in_dtd and append(events, 'C', value)
    parser.ProcessingInstructionHandler = lambda target, value: not in_dtd and append(events, 'P', target, value)
    parser.StartCdataSectionHandler = start_cdata
    parser.EndCdataSectionHandler = end_cdata
    try:
        parser.Parse(data, True)
    except expat.ExpatError:
        return None
    return events


def native_events(path):
    events = []
    for line in path.read_text('ascii').splitlines():
        tag, *fields = line.split(' ')
        append(events, tag, *(bytes.fromhex(f).decode('utf-8') for f in fields))
    return events


def cases():
    yield b'<?xml version="1.0"?>\r\n<?a?><!--test--><r>head<a/>tail<![CDATA[<&>]]><![CDATA[]]></r><?b q?>'
    yield b'<r a="&#9; &lt; &#13;" xmlns="urn:a"><s xmlns=""/><s xml:lang="en"/></r>'
    yield b'<p:r p:id="one" xmlns:p="urn:p" id="two"><p:c xmlns:p="urn:q"/><p:c/></p:r>'
    yield b'<!DOCTYPE r [<!ELEMENT r (a|b)*><!ATTLIST r id NMTOKENS #IMPLIED v CDATA "default"><!ENTITY g "<b/>ok">]><r id="  a  b ">s&g;t</r>'
    yield b'<!DOCTYPE r [<!-- ] > --><!ENTITY % d "<!ENTITY e \'fine\'>">%d;]><r a="&e;">&e;</r>'
    yield b'<!DOCTYPE r [<!ENTITY esc "&#38;#xD;">]><r>&esc; and &#13; &#x1D11E;</r>'
    tree = ET.Element('{urn:case}tree', {'quote': '"<&>\t\r\n', '{urn:ns}t': 'ö'})
    tree.text = 'Ω text \n 𝄞 &' * 21
    for i in range(24):
        ET.SubElement(tree, 'child', {'id': str(i)}).tail = 'tail'
    for encoding in ('utf-8', 'utf-16'):
        yield ET.tostring(tree, encoding=encoding, xml_declaration=True)
    yield b'\xfe\xff' + '<r id="12">𝄞</r>'.encode('utf-16-be')
    yield b'\xef\xbb\xbf<r/>'
    for n in (1, 2, 3, 7, 16, 31, 65):
        yield ('<r ' + ' '.join(f'a{i}="{i}"' for i in reversed(range(n))) + '/>').encode()


INVALID = [b'', b'<a>', b'</a>', b'<a><b></a>', b'<a/>x', b'<a/><b/>', b'<a x="1" x="2"/>',
           b'<a a="<"/>', b'<r>]]></r>', b'<r>&undefined;</r>', b'<r>&#x0;</r>', b'<r>&#xFFFF;</r>',
           b'<r>&#1114112;</r>', b'<x>&#X41;</x>', b'<r>\xc0\x80</r>', b'<r>\xed\xa0\x80</r>',
           b'<a:b:c/>', b'<:x/>', b'<p:x/>', b'<a xmlns:p=""/>', b'<r xmlns:xml="wrong"/>',
           b'<r xmlns:a="u" xmlns:b="u" a:z="1" b:z="2"/>', b'<?XmL?><r/>', b'<r><!--a--b--></r>',
           b'<!DOCTYPE r [<!ELEMENT r (a|b,c)>]><r/>', b'<!DOCTYPE r [<!ENTITY x "&x;">]><r>&x;</r>',
           b'<!DOCTYPE r [<!ENTITY x "<a>">]><r>&x;</a></r>']


def main(goose):
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory)
        binary = path / 'xml_native'
        subprocess.run([goose, 'build', 'interop/xml_native.goose', '--debug', '--offline', '-o', binary],
                       check=True, cwd=ROOT)
        valid = list(cases())
        for i, data in enumerate(valid + INVALID):
            source, output, trace = (path / f'{i}.{suffix}' for suffix in ('xml', 'out', 'events'))
            source.write_bytes(data)
            expected = reference(data)
            if (expected is not None) != (i < len(valid)):
                raise AssertionError(('unexpected oracle acceptance', i, data))
            result = subprocess.run([binary, source, output, trace], check=True, capture_output=True)
            if output.exists() != (expected is not None):
                raise AssertionError(('acceptance', i, result.stdout, data))
            if expected is None:
                continue
            actual = native_events(trace)
            reparsed = reference(output.read_bytes())
            if actual != expected or reparsed != expected:
                raise AssertionError((i, expected, actual, reparsed))
        print(f'{expat.EXPAT_VERSION}: {len(valid)} XML event and writer round trips; {len(INVALID)} rejections')


if __name__ == '__main__':
    main(str(Path(sys.argv[1]).resolve(strict=True)))
