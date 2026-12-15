"""Compare a YAML Test Suite data checkout and independent YAML readers/writers.

Run with the path to https://github.com/yaml/yaml-test-suite/tree/data-2022-01-17
and ruamel.yaml + PyYAML installed in the *test* environment only.
"""

from io import StringIO
from pathlib import Path
from struct import pack
from subprocess import run
from sys import argv
from tempfile import TemporaryDirectory

import yaml
from ruamel.yaml import YAML


ROOT = Path(__file__).resolve().parents[1]


def native(fixtures, *mode):
    with TemporaryDirectory() as directory:
        source = Path(directory) / 'input'
        target = Path(directory) / 'output'
        with source.open('wb') as stream:
            for data in fixtures:
                stream.write(pack('<I', len(data)))
                stream.write(data)
        run([ROOT / 'compiler/build/reproducible/goose', 'run', 'interop/yaml_events.goose',
             '--offline', '--debug', '--', source, target, *mode], cwd=ROOT, check=True)
        records = target.read_bytes().split(b'\0')
        assert len(records) == len(fixtures) + 1 and records[-1] == b''
        return records[:-1]


def grammar(checkout):
    files = sorted(checkout.rglob('in.yaml'))
    assert files, f'no test data under {checkout}'
    results = native([file.read_bytes() for file in files])
    for file, actual in zip(files, results, strict=True):
        if (file.parent / 'error').is_file():
            assert actual.startswith(b'error '), (file, actual)
        else:
            expected = (file.parent / 'test.event').read_bytes()
            assert actual == expected, (file, actual, expected)
    print(f'YAML Test Suite: {len(files)} exact event/error checks passed')


def interop():
    reference = YAML(typ='safe', pure=True)
    shared = ['abc', False, 2**96 + 11, {'nested': '7'}]
    values = [
        {'name': 'Zoë', 'count': 2**90, 'enabled': True, 'cost': -3.1e-12,
         'items': [None, 'yes', 'null', '001', '中文', bytes(range(256))]},
        {'first': shared, 'second': shared},
        [[''], [], {}, [1.25, -42, 0.0, 1e20]],
        ['a\n\n  b\nc\n', '\nabc\n\n', "don't", '\x00\t\r', 'a: b', '---', '...'],
    ]
    fixtures = []
    expected = []
    for obj in values:
        result = StringIO()
        reference.dump(obj, result)
        for text in (result.getvalue(), yaml.safe_dump(obj, allow_unicode=True)):
            for encoding in ('utf-8', 'utf-16', 'utf-32', 'utf-16-be', 'utf-32-be'):
                fixtures.append(text.encode(encoding))
                expected.append(obj)
    total = 0
    for mode in ('block', 'flow', 'literal', 'folded'):
        for obj, rendered in zip(expected, native(fixtures, mode), strict=True):
            assert reference.load(rendered) == obj, (mode, obj, rendered)
            assert yaml.safe_load(rendered) == obj, (mode, obj, rendered)
            total += 2
    print(f'ruamel.yaml and PyYAML: {total} independent round-trip checks passed')


if __name__ == '__main__':
    grammar(Path(argv[1]))
    interop()
