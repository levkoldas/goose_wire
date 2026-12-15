"""flatc -> native Goose BFBS + wire decode/encode -> C++ verifier + flatc JSON."""
import json
from pathlib import Path
from subprocess import run
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
SCHEMA = HERE / 'flatbuffers_sample.fbs'
PACKETS = [
    {'name': ''},
    {'name': 'explicit defaults', 'serial': 0, 'counter': -77, 'weight': 2.5},
    {'name': 'empty', 'labels': [], 'points': [], 'values': [], 'bytes': [], 'children': [], 'option': 0},
    {
        'serial': 2**64 - 1, 'name': 'Buffér', 'option': 0,
        'points': [{'x': -2.25, 'y': 3.5}],
        'sample': {'position': {'x': 2.25, 'y': 0}, 'bins': [-32768, 0, 32767], 'enabled': True},
        'values': [-(2**63), 2**63 - 1], 'bytes': [255, 127, 0], 'labels': ['a', '', '\0'],
        'children': [{'code': -7, 'label': 'kid'}],
        'payload_type': 'Leaf', 'payload': {'code': 999, 'label': 'a'},
        'many_type': ['Point', 'Text', 'Leaf'],
        'many': [{'x': 9, 'y': 7}, 'a string', {'code': 3, 'label': 'union'}],
        'next': {'name': 'nested'},
    },
    {
        'name': 'multiple', 'weight': -0.125, 'counter': -2147483648, 'option': 2147483647,
        'payload_type': 'Text', 'payload': 'string union',
        'next': {'name': 'deep', 'payload_type': 'Point', 'payload': {'x': 0.125, 'y': 0.5}},
        'children': [{'code': i + 1, 'label': str(i)} for i in range(20)],
    },
]


def main():
    if len(sys.argv) != 4:
        raise SystemExit('usage: python3 interop/flatbuffers_run.py GOOSE FLATC FLATBUFFERS_INCLUDE_DIR')
    goose, flatc, include = [Path(arg).resolve(strict=True) for arg in sys.argv[1:]]
    with TemporaryDirectory() as tmp:
        work = Path(tmp)
        native = work / 'native'
        verifier = work / 'verify'
        run([flatc, '--version'], check=True)
        run([flatc, '-b', '--schema', '-o', work, SCHEMA], check=True)
        run([flatc, '--cpp', '-o', work, SCHEMA], check=True)
        run(['g++', '-std=c++17', '-I', include, '-I', work, HERE / 'flatbuffers_verify.cpp', '-o', verifier], check=True)
        run([goose, 'build', HERE / 'flatbuffers_native.goose', '--offline', '--debug', '-o', native], check=True)
        for profile in ('plain', 'prefixed'):
            flags = ['--size-prefixed'] if profile == 'prefixed' else []
            for packet in PACKETS:
                source = work / 'source.json'
                source.write_text(json.dumps(packet), encoding='utf-8')
                run([flatc, '-b', '--strict-json', '--force-defaults', *flags, '-o', work, SCHEMA, source], check=True)
                generated = work / 'native.bin'
                run([native, work / 'flatbuffers_sample.bfbs', work / 'source.bin', generated, profile], check=True)
                run([verifier, generated, profile], check=True)
                run([flatc, '-t', '--strict-json', *flags, '-o', work, SCHEMA, '--', generated], check=True)
                actual = json.loads((work / 'native.json').read_text(encoding='utf-8'))
                if actual != packet:
                    raise AssertionError((profile, packet, actual))
        print(f'{2 * len(PACKETS)} FlatBuffers interop cases passed')


if __name__ == '__main__':
    main()
