"""Run from the repository root with capnp and pycapnp on PATH/PYTHONPATH."""
from pathlib import Path
from subprocess import PIPE, run
from tempfile import TemporaryDirectory

import capnp


SCHEMA = Path('interop/capnproto_fixture.capnp')
GOOSE = 'compiler/build/reproducible/goose'


def reference(*args, data=b''):
    return run(['capnp', *args], input=data, stdout=PIPE, check=True).stdout


def main():
    schema = capnp.load(str(SCHEMA.resolve()))
    packet = schema.Packet.new_message(num_first_segment_words=1)
    packet.number = -(1 << 31)
    packet.payload = bytes(range(256)) + bytes(4096) + b'x' * 4096
    packet.flags = [True, False] * 33 + [True]
    packet.children = [dict(key=65535, label='x\u2603', price=-0.75), dict(key=0, label='')]
    packet.matrix = [[-32768, 0, 32767], [], [-1]]
    packet.flavor = 'green'
    packet.address = 'example.org'
    packet.choice.right = (1 << 64) - 1
    packet.ratio = 0.125
    packet.aliases = ['one', 'two', 'three']
    packet.small = -128
    packet.large = [1 << 63, (1 << 64) - 1]
    packet.words = [0, (1 << 32) - 1]
    packet.octets = [0, 253]
    packet.unused = [None] * 4
    packet.opaque.set_as_text('opaque')
    source = packet.to_bytes()
    expected = reference('convert', 'binary:canonical', data=source)
    with TemporaryDirectory() as folder:
        directory = Path(folder)
        request, wire, output, signature = [directory / f for f in ('schema', 'input', 'output', 'canonical')]
        built = directory / 'built'
        request.write_bytes(reference('compile', '-o-', SCHEMA))
        for mode in ('unpacked', 'packed', 'double'):
            packed = mode == 'packed'
            wire.write_bytes(reference('convert', 'binary:packed', data=source) if packed else source)
            run([GOOSE, 'run', 'interop/capnproto_native.goose', '--offline', '--debug', '--',
                 request, wire, output, signature, mode, built], check=True)
            assert signature.read_bytes() == expected
            result = output.read_bytes()
            if packed:
                result = reference('convert', 'packed:binary', data=result)
            assert reference('convert', 'binary:canonical', data=result) == expected
            with schema.Packet.from_bytes(result) as decoded:
                assert decoded.number == packet.number
                assert decoded.name == 'fallback' and decoded.nested.label == 'child'
                assert decoded.payload == packet.payload and list(decoded.flags) == list(packet.flags)
                assert decoded.which() == 'address' and decoded.address == packet.address
                assert decoded.choice.which() == 'right' and decoded.choice.right == packet.choice.right
                assert decoded.opaque.as_text() == 'opaque'
                assert decoded.children[0].label == 'x\u2603'
            fresh = built.read_bytes()
            if packed:
                fresh = reference('convert', 'packed:binary', data=fresh)
            with schema.Packet.from_bytes(fresh) as decoded:
                assert decoded.number == -7 and decoded.name == 'native'
                assert decoded.which() == 'active' and decoded.active
                assert decoded.choice.which() == 'left' and decoded.choice.left == -1
                assert list(decoded.flags) == [False, True]
                assert decoded.children[0].key == 9 and decoded.children[0].label == 'xx'
                assert decoded.children[0].price == 1.25 and decoded.flavor == 'blue'
            print(mode, 'C++/pycapnp -> Goose -> C++/pycapnp canonical match')


if __name__ == '__main__':
    main()
