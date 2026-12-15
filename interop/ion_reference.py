"""Run with amazon.ion==0.16.1; optional argument: path to amazon-ion/ion-tests."""
from pathlib import Path
from random import Random
from subprocess import run
from sys import argv
from tempfile import TemporaryDirectory

from amazon.ion import simpleion
from amazon.ion.equivalence import ion_equals
from amazon.ion.symbols import SymbolTableCatalog, shared_symbol_table

# 0.16.1's optional C writer corrupts the 241-bit integer vector below
# (its own reader reports IERR_UNEXPECTED_EOF). Use the independent Python
# codec throughout and require the reference to read back every fixture.
simpleion.c_ext = False

ROOT = Path(__file__).resolve().parents[1]
GOOSE = [str(ROOT / 'compiler/build/reproducible/goose'), 'run']
FLAGS = ['--offline', '--debug', '--']


def corpus(path):
    folder = path / 'iontestdata'
    files = sorted(f for f in folder.rglob('*') if f.suffix in {'.ion', '.10n'})
    assert files, folder
    result = run(GOOSE + ['goose_wire/ion_test.goose', *FLAGS, *files], cwd=ROOT,
                 check=True, stdout=-1, text=True)
    rows = dict(line.split('\t', 1) for line in result.stdout.splitlines() if '\t' in line)
    assert len(rows) == len(files)
    for f in files:
        expected = 'ok' if f.relative_to(folder).parts[0] == 'good' else 'bad'
        assert rows[str(f)].split('\t')[0] == expected, (f, rows[str(f)])
    print(f'ion-tests: {len(files)} fixtures')


def samples():
    yield ' '.join('null.' + name for name in
                   'null bool int float decimal timestamp string symbol clob blob sexp struct list'.split())
    yield '''a::a::'b c'::{x:1,x:(+ foo bar), x: null.blob, '':{y:"héllo", y:'null'}}'''
    yield '''$ion_symbol_table::{symbols:["x","n"]} $10::{$11:$10} $ion_1_0 [name,version]'''
    yield r'''{{AP8B}} {{"a\x00\x80\xff"}} "a\x00\u1234\U0001F642" 'a\'b' true false'''
    yield '2000T 2000-02T 2000-02-29 2000-02-29T23:59-00:00 2001-01-01T00:01:59.012300+03:30'
    yield 'nan +inf -inf 0e0 -0e0 1.7976931348623157e308 4.9406564584124654e-324 1e-100'
    yield '-0. -0d-10 0.00000 1d-128 127d63 -128d64 99999999999999999999999999999.0001200'
    rng = Random(0x10A)
    for width in [1, 7, 8, 15, 28, 31, 32, 63, 64, 65, 127, 128, 129, 241, 512, 1024, 2048]:
        n = rng.getrandbits(width)
        yield f'[{n},-{n},0x{n:x},-0b{n:b},{n}.00d-7,-{n}d-9]'
    for _ in range(32):
        fields = ','.join(f'f{rng.randrange(10)}:a{rng.randrange(20)}::{rng.randrange(-99999,99999)}'
                          for _ in range(rng.randrange(1, 100)))
        yield 'record::{' + fields + '}'


def differential(tmp):
    sources = {}
    catalog = SymbolTableCatalog()
    shared = shared_symbol_table('locations', 2, ['home', 'city', 'office', 'state'])
    catalog.register(shared)
    record = simpleion.loads('home::{city:office,city:state,other:home}')
    imported = tmp / 'imports'
    imported.write_bytes(simpleion.dumps(record, imports=[shared]))
    assert ion_equals(record, simpleion.loads(imported.read_bytes(), catalog=catalog))
    sources[imported] = [record]
    for i, sample in enumerate(samples()):
        values = simpleion.loads(sample, single_value=False)
        for enc, data in [('text', sample.encode()), ('binary', simpleion.dumps(values, sequence_as_stream=True))]:
            check = simpleion.loads(data.decode() if enc == 'text' else data, single_value=False)
            assert len(values) == len(check) and all(ion_equals(a, b) for a, b in zip(values, check)), i
            path = tmp / f'{i}-{enc}'
            path.write_bytes(data)
            sources[path] = values
    run(GOOSE + ['interop/ion_native.goose', *FLAGS, *sources], cwd=ROOT, check=True)
    for path, expected in sources.items():
        for suffix in ['.ion', '.10n']:
            raw = path.with_suffix(suffix).read_bytes()
            actual = simpleion.loads(raw.decode() if suffix == '.ion' else raw, single_value=False, catalog=catalog)
            assert len(actual) == len(expected), (path, suffix, len(expected), len(actual))
            for a, b in zip(actual, expected):
                assert ion_equals(a, b), (path, suffix, a, b)
    print(f'amazon.ion: {2 * len(sources)} transcodes')


if __name__ == '__main__':
    if len(argv) > 1:
        corpus(Path(argv[1]).resolve())
    with TemporaryDirectory() as tmp:
        differential(Path(tmp))
