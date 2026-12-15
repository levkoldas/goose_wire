"""Independent protocol checks. Run with Python apache-thrift (thrift==0.25.0)."""

from pathlib import Path
from subprocess import run
from tempfile import TemporaryDirectory
from uuid import UUID

from thrift.Thrift import TMessageType as M, TType as T
from thrift.protocol.TBinaryProtocol import TBinaryProtocol
from thrift.protocol.TCompactProtocol import TCompactProtocol
from thrift.protocol.TJSONProtocol import TJSONProtocol
from thrift.transport.TTransport import TMemoryBuffer


IDL = '''
typedef i64 Id
struct Record {
  1: required bool ok, 2: byte tag, 3: i16 delta, 4: i32 shift, 5: Id index,
  6: double score, 7: string text, 8: binary blob, 9: uuid guid,
  10: list<i32> nums, 11: set<bool> flags, 12: map<i64,string> names,
  40: map<string, list<Record>> missing, 16: optional list<binary> chunks
}
exception Bad {1:string why}
service Api {
  Record exchange(1:Record data) throws (1:Bad err)
  oneway void cancel(1:Id index)
}
'''

# Components are (wire type, protocol method, value), or the recursive
# container forms below. Binary and String deliberately share TType.STRING.
RECORD = (T.STRUCT, [
    (1, (T.BOOL, 'Bool', False)), (2, (T.BYTE, 'Byte', -128)),
    (3, (T.I16, 'I16', -32768)), (4, (T.I32, 'I32', -(2**31))),
    (5, (T.I64, 'I64', -(2**63))), (6, (T.DOUBLE, 'Double', -3.125)),
    (7, (T.STRING, 'String', 'Δ\n"雪\\')), (8, (T.STRING, 'Binary', bytes(range(256)))),
    (9, (T.UUID, 'Uuid', UUID('00112233-4455-6677-8899-aabbccddeeff'))),
    (10, (T.LIST, T.I32, [(T.I32, 'I32', i) for i in range(-8, 12)])),
    (11, (T.SET, T.BOOL, [(T.BOOL, 'Bool', b) for b in (True, False)])),
    (12, (T.MAP, T.I64, T.STRING, [((T.I64, 'I64', 2**63 - 1), (T.STRING, 'String', 'n'))])),
    (40, (T.MAP, T.STRING, T.LIST, [])),
    (16, (T.LIST, T.STRING, [(T.STRING, 'Binary', b'\xff\x00'), (T.STRING, 'Binary', b'')]))
])
MESSAGES = [
    ('Api:exchange', M.CALL, -1, [(1, RECORD)]),
    ('exchange', M.REPLY, -1, [(0, RECORD)]),
    ('exchange', M.REPLY, 3, [(1, (T.STRUCT, [(1, (T.STRING, 'String', 'bad'))]))]),
    ('exchange', M.EXCEPTION, 4, [(1, (T.STRING, 'String', 'protocol')), (2, (T.I32, 'I32', 7))]),
    ('cancel', M.ONEWAY, -(2**31), [(1, (T.I64, 'I64', 27))]),
]


def write(p, node):
    kind = node[0]
    if kind == T.STRUCT:
        p.writeStructBegin('')
        for number, value in node[1]:
            p.writeFieldBegin('', value[0], number)
            write(p, value)
            p.writeFieldEnd()
        p.writeFieldStop()
        p.writeStructEnd()
    elif kind == T.MAP:
        p.writeMapBegin(node[1], node[2], len(node[3]))
        for key, value in node[3]:
            write(p, key)
            write(p, value)
        p.writeMapEnd()
    elif kind in (T.LIST, T.SET):
        name = 'List' if kind == T.LIST else 'Set'
        getattr(p, 'write' + name + 'Begin')(node[1], len(node[2]))
        for value in node[2]:
            write(p, value)
        getattr(p, 'write' + name + 'End')()
    else:
        getattr(p, 'write' + node[1])(node[2])


def check(p, node):
    kind = node[0]
    if kind == T.STRUCT:
        p.readStructBegin()
        for number, value in node[1]:
            assert p.readFieldBegin()[1:] == (value[0], number)
            check(p, value)
            p.readFieldEnd()
        assert p.readFieldBegin()[1] == T.STOP
        p.readStructEnd()
    elif kind == T.MAP:
        header = p.readMapBegin()
        if isinstance(p, TCompactProtocol) and not node[3]:
            assert header == (T.STOP, T.STOP, 0)
        else:
            assert header == (node[1], node[2], len(node[3]))
        for key, value in node[3]:
            check(p, key)
            check(p, value)
        p.readMapEnd()
    elif kind in (T.LIST, T.SET):
        name = 'List' if kind == T.LIST else 'Set'
        assert getattr(p, 'read' + name + 'Begin')() == (node[1], len(node[2]))
        for value in node[2]:
            check(p, value)
        getattr(p, 'read' + name + 'End')()
    else:
        assert getattr(p, 'read' + node[1])() == node[2]


def main():
    root = Path(__file__).resolve().parents[1]
    protocols = [TBinaryProtocol, TCompactProtocol, TJSONProtocol]
    with TemporaryDirectory() as folder:
        schema = Path(folder) / 'types.thrift'
        schema.write_text(IDL)
        args = [schema]
        expected = {}
        for i, protocol in enumerate(protocols):
            transport = TMemoryBuffer()
            p = protocol(transport)
            for method, kind, seq, body in MESSAGES:
                p.writeMessageBegin(method, kind, seq)
                write(p, (T.STRUCT, body))
                p.writeMessageEnd()
            expected[protocol] = transport.getvalue()
            source = Path(folder) / f'{i}.input'
            source.write_bytes(expected[protocol])
            args.extend([source, Path(folder) / f'{i}.output'])
        run([root / 'compiler/build/reproducible/goose', 'run', 'interop/thrift_cross.goose',
             '--offline', '--debug', '--', *args], check=True, cwd=root)
        for i, protocol in enumerate(protocols):
            target = protocols[(i + 1) % len(protocols)]
            data = args[2 + i * 2].read_bytes()
            transport = TMemoryBuffer(data)
            p = target(transport)
            for method, kind, seq, body in MESSAGES:
                assert p.readMessageBegin() == (method, kind, seq)
                check(p, (T.STRUCT, body))
                p.readMessageEnd()
            assert not transport.read(1)
            if target != TJSONProtocol:
                assert data == expected[target]
            print(protocol.__name__, '-> Goose ->', target.__name__, len(MESSAGES), 'messages OK')


if __name__ == '__main__':
    main()
