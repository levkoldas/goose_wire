"""Bidirectional Parquet checks: python parquet_pyarrow.py /path/to/goose"""
from decimal import Decimal
from pathlib import Path
import subprocess
import sys
import tempfile

import pyarrow as pa
import pyarrow.parquet as pq

ROOT = Path(__file__).resolve().parents[1]


def rich_table():
    columns = {
        'nulls': pa.nulls(6),
        'bool': pa.array([True, False, None, True, True, None]),
        'text': pa.array(['', '東京', None, 'cat', 'catalog', 'cat']),
        'binary': pa.array([b'\x00', None, b'\xff', b'', b'\x00', b'abc']),
        'fixed': pa.array([b'foo', b'bar', None, b'fox', b'foo', b'xyz'], pa.binary(3)),
        'map': pa.array([[('x', 3), ('y', None)], [], None, [('a', 0)], [], [('z', -4)]], pa.map_(pa.string(), pa.int8())),
        'struct': pa.array([{'x': 2, 'a': ['red', None]}, None, {'a': []}, {'x': 5}, {'a': ['blue']}, {}]),
        'nested': pa.array([[[1, None], [], None, [2]], None, [], [[], [3, 4]], [[5]], [None]], pa.list_(pa.list_(pa.int16()))),
        'records': pa.array([[{'id': 3, 'tags': ['a', 'b']}, None], [], None, [{'id': 5}], [{'tags': []}], [{}]]),
    }
    for typ in (pa.int8(), pa.int16(), pa.int32(), pa.int64(), pa.uint8(), pa.uint16(), pa.uint32(), pa.uint64(),
                pa.float32(), pa.float64(), pa.time32('ms'), pa.time64('us'), pa.time64('ns'), pa.date32(),
                pa.timestamp('ms'), pa.timestamp('us', tz='UTC'), pa.timestamp('ns')):
        columns[str(typ)] = pa.array([1, 2, None, 0, 6, 9], typ)
    for prec in (8, 17, 32, 60):
        columns[f'dec{prec}'] = pa.array([Decimal('-3.04'), 0, None, 8, Decimal('12.99'), -1], pa.decimal128(prec, 2) if prec <= 38 else pa.decimal256(prec, 2))
    return pa.table(columns).replace_schema_metadata({b'source': b'pyarrow'})


def encoded_table():
    n = 662
    return pa.table({
        'i': pa.array([None if i % 5 == 0 else (-2**31, 2**31 - 1, -4, i*i)[i % 4] for i in range(n)], pa.int32()),
        'l': pa.array([(-2**63, 2**63 - 1, -1, i*i)[i % 4] for i in range(n)], pa.int64()),
        'b': pa.array([None if i % 8 == 0 else i % 71 > 5 for i in range(n)]),
        's': pa.array([None if i % 8 == 0 else f'prefix/{i // 3}/€' for i in range(n)]),
        'x': pa.array([bytes([0, i % 251]) * (i % 7) for i in range(n)]),
        'f': pa.array([None if i % 4 == 0 else (i - 40.0) * 1.25 for i in range(n)], pa.float32()),
        'd': pa.array([i / 3 for i in range(n)], pa.float64()),
        'fixed': pa.array([i.to_bytes(4, 'big') for i in range(n)], pa.binary(4)),
    })


def run(directory, goose):
    rich = rich_table()
    encoded = encoded_table()
    cases = [
        (rich, 'none', 'plain', '1.0', dict(use_dictionary=False)),
        (rich, 'snappy', 'dictionary', '2.0', dict(store_decimal_as_integer=True)),
        (rich, 'gzip', 'delta', '1.0', dict(use_dictionary=False, use_compliant_nested_type=False)),
        (rich, 'lz4', 'auto', '2.0', dict(use_dictionary=True, write_page_index=True)),
        (encoded, 'zstd', 'delta', '2.0', dict(use_dictionary=False, column_encoding={'i': 'DELTA_BINARY_PACKED', 'l': 'DELTA_BINARY_PACKED', 's': 'DELTA_BYTE_ARRAY', 'x': 'DELTA_LENGTH_BYTE_ARRAY', 'f': 'BYTE_STREAM_SPLIT', 'd': 'BYTE_STREAM_SPLIT', 'fixed': 'DELTA_BYTE_ARRAY'})),
        (encoded, 'gzip', 'length', '1.0', dict(use_dictionary=False, column_encoding={'s': 'DELTA_LENGTH_BYTE_ARRAY', 'x': 'DELTA_BYTE_ARRAY'})),
        (encoded, 'snappy', 'split', '1.0', dict(use_dictionary=False, use_byte_stream_split=['i', 'l', 'f', 'd', 'fixed'])),
        (encoded, 'none', 'rle', '2.0', dict(use_dictionary=False)),
        (encoded, 'lz4', 'dictionary', '2.0', dict(dictionary_pagesize_limit=256, write_batch_size=32)),
        (rich.slice(0, 0), 'none', 'plain', '2.0', {}),
    ]
    args = [goose, 'run', 'interop/parquet_native.goose', '--offline', '--debug', '--']
    generated = directory / 'native.parquet'
    args.extend(['none', 'plain', '1.0', 'generate', generated])
    for i, (table, codec, encoding, version, opts) in enumerate(cases):
        src = directory / f'in{i}.parquet'
        dst = directory / f'out{i}.parquet'
        pq.write_table(table, src, row_group_size=3 if table.num_rows < 10 else 341, data_page_size=512,
                       compression=codec, data_page_version=version, write_page_checksum=True, **opts)
        args.extend([codec, encoding, version, src, dst])
    subprocess.run(args, cwd=ROOT, check=True)
    result = pq.read_table(generated, page_checksum_verification=True)
    assert result.to_pydict() == {'ids': [-1, 0, 9, 0x04030201], 'ok': [True, None, False, True]}
    for i, (expected, codec, encoding, version, _) in enumerate(cases):
        path = directory / f'out{i}.parquet'
        actual = pq.read_table(path, page_checksum_verification=True)
        assert actual.column_names == expected.column_names
        for name in expected.column_names:
            assert actual[name].equals(expected[name]), (i, name, actual[name], expected[name])
        assert actual.schema.metadata == expected.schema.metadata
        if expected.num_rows:
            info = pq.ParquetFile(path).metadata
            assert info.num_row_groups == (expected.num_rows + 312) // 313
            assert info.row_group(0).column(0).has_offset_index
            assert info.row_group(0).column(0).has_column_index
            if 'i' in expected.column_names:
                stats = info.row_group(0).column(0).statistics
                assert stats.min == -2**31 and stats.max == 2**31 - 1
                assert stats.null_count == 63
        print(f'passed {i}: {codec} {encoding} V{version}')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as tmp:
        run(Path(tmp), sys.argv[1])
