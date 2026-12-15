"""Bidirectional Apache Arrow IPC fixtures. Usage: python arrow_ipc_pyarrow.py /path/to/goose"""
from decimal import Decimal
from pathlib import Path
import subprocess
import sys
import tempfile

import pyarrow as pa
import pyarrow.ipc as ipc


ROOT = Path(__file__).resolve().parents[1]


def rich_batch():
    arrays = {}
    for typ in (pa.int8(), pa.int16(), pa.int32(), pa.int64(), pa.uint8(),
                pa.uint16(), pa.uint32(), pa.uint64(), pa.float16(), pa.float32(),
                pa.float64(), pa.date32(), pa.time32('s'), pa.time32('ms'),
                pa.time64('us'), pa.time64('ns'), pa.timestamp('s'),
                pa.timestamp('ns', tz='Europe/Paris'), pa.duration('us')):
        arrays[str(typ)] = pa.array([10, None, 0, 32], type=typ)
    for typ in (pa.decimal32(7, -1), pa.decimal64(14, 2),
                pa.decimal128(30, 4), pa.decimal256(71, 6)):
        arrays[str(typ)] = pa.array([Decimal('-10'), None, 0, 1000], type=typ)
    arrays.update({
        'null': pa.nulls(4),
        'bool': pa.array([True, False, None, True]),
        'dates': pa.array([0, None, -86400000, 86400000], type=pa.date64()),
        'intervals': pa.array([(1, -2, 3), (0, 0, 0), None, (-3, 4, 5)], type=pa.month_day_nano_interval()),
        'fixed_binary': pa.array([b'abc', b'def', None, b'ghi'], type=pa.binary(3)),
        'zero_width': pa.array([b'', None, b'', b''], type=pa.binary(0)),
        'fixed_list': pa.array([[1, 2], [3, 4], None, [5, 6]], type=pa.list_(pa.int32(), 2)),
        'map': pa.array([[('a', 1), ('b', None)], [], None, [('z', 2)]], type=pa.map_(pa.string(), pa.int8(), keys_sorted=True)),
        'struct': pa.array([{'a': 3, 'b': [None]}, None, {'a': 5, 'b': [1, 2]}, {'b': []}]),
        'lists': pa.array([[1, 2], [], None, [3]], type=pa.large_list(pa.int32())),
        'list_view': pa.ListViewArray.from_arrays([1, 0, 0, 1], [2, 0, 2, 1], pa.array(['a', 'b', 'c'])),
        'large_list_view': pa.array([[0, 1], [], [2], None], type=pa.large_list_view(pa.uint64())),
        'dictionary': pa.DictionaryArray.from_arrays(pa.array([1, 0, None, 0], type=pa.int16()), pa.array(['red', 'blue']), ordered=True),
        'nested_dict': pa.array([['a', 'b'], None, ['c'], []], type=pa.list_(pa.dictionary(pa.int32(), pa.string()))),
        'runs': pa.RunEndEncodedArray.from_arrays(pa.array([1, 4], type=pa.int16()), pa.array(['one', None])),
    })
    for typ in (pa.string(), pa.large_string(), pa.string_view()):
        arrays[str(typ)] = pa.array(['Ω', None, '', 'abcdef' * 700], type=typ)
    for typ in (pa.binary(), pa.large_binary(), pa.binary_view()):
        arrays[str(typ)] = pa.array([b'abc', None, b'', b'\xff\x00' * 2100], type=typ)
    ids = pa.array([4, 9, 4, 9], type=pa.int8())
    arrays['sparse'] = pa.UnionArray.from_sparse(ids, [pa.array([1, None, 3, None]), pa.array([None, 'a', None, 'b'])], type_codes=[4, 9])
    arrays['dense'] = pa.UnionArray.from_dense(ids, pa.array([0, 0, 1, 1], type=pa.int32()), [pa.array([1, 3]), pa.array(['a', 'b'])], type_codes=[4, 9])
    fields = [pa.field(name, arr.type, metadata={b'field': b'\xfe\x00'} if name == 'struct' else None) for name, arr in arrays.items()]
    schema = pa.schema(fields, metadata={b'opaque': b'\x00\xff', b'lang': 'Ω'.encode()})
    return pa.RecordBatch.from_arrays(list(arrays.values()), schema=schema)


def dict_batch(dictionary, indices):
    values = pa.DictionaryArray.from_arrays(pa.array(indices, type=pa.int32()), pa.array(dictionary))
    return pa.record_batch([values], names=['dictionary'])


def read(path, form):
    if form == 'file':
        reader = ipc.open_file(str(path))
        return [reader.get_batch(i) for i in range(reader.num_record_batches)]
    return list(ipc.open_stream(str(path)))


def check(directory):
    rich = rich_batch()
    rich.validate(full=True)
    delta = [dict_batch(['a', 'b'], [0, 1]), dict_batch(['a', 'b', 'c'], [2, 1]),
             dict_batch(['a', 'b', 'c', 'd'], [3, 0])]
    replacement = [delta[0], dict_batch(['z', 'b'], [0, 1])]
    legacy = pa.record_batch([rich.column('dense'), rich.column('sparse'), rich.column('int32')], names=['d', 's', 'i'])
    empty = pa.record_batch([pa.array([], type=pa.string()), pa.array([], type=pa.int32())], names=['empty', 'numbers'])
    cmd = [Path(sys.argv[1]).resolve(strict=True), 'run', ROOT / 'interop/arrow_ipc_native.goose', '--offline', '--debug', '--']
    cases = []
    generated = []
    for form in ('file', 'stream'):
        write = ipc.new_file if form == 'file' else ipc.new_stream
        for codec in (None, 'lz4', 'zstd'):
            generated_path = directory / f'generated-{form}-{codec}'
            cmd.extend([form, str(codec), 'generate', generated_path])
            generated.append((form, generated_path))
            for name, batches in [('rich', [rich]), ('delta', delta), ('empty', [empty])]:
                path = directory / f'{name}-{form}-{codec}'
                opts = ipc.IpcWriteOptions(compression=codec, emit_dictionary_deltas=True)
                with write(str(path), batches[0].schema, options=opts) as writer:
                    for batch in batches:
                        writer.write_batch(batch)
                output = directory / f'{path.name}-native-'
                cmd.extend([form, str(codec), path, output])
                cases.append((form, path, output))
        for name, batches in [('legacy', [legacy]), ('replacement', replacement)]:
            if form == 'file' and name == 'replacement':
                continue
            path = directory / f'{name}-{form}'
            opts = ipc.IpcWriteOptions(metadata_version=ipc.MetadataVersion.V4, use_legacy_format=True)
            with write(str(path), batches[0].schema, options=opts) as writer:
                for batch in batches:
                    writer.write_batch(batch)
            output = directory / f'{path.name}-native-'
            cmd.extend([form, 'none', path, output])
            cases.append((form, path, output))
    subprocess.run(cmd, cwd=ROOT, check=True)
    count = 0
    for form, path, output in cases:
        for i, expected in enumerate(read(path, form), start=1):
            [actual] = read(f'{output}{i}', form)
            actual.validate(full=True)
            assert actual.schema.equals(expected.schema, check_metadata=True), (path, actual.schema, expected.schema)
            assert actual.equals(expected), (path, i, [field.name for field, a, b in zip(expected.schema, actual.columns, expected.columns) if not a.equals(b)])
            count += 1
    for form, path in generated:
        if form == 'file':
            reader = ipc.open_file(str(path))
            pairs = [reader.get_batch_with_custom_metadata(i) for i in range(reader.num_record_batches)]
        else:
            pairs = list(ipc.open_stream(str(path)).iter_batches_with_custom_metadata())
        assert len(pairs) == 2
        for i, (batch, metadata) in enumerate(pairs):
            batch.validate(full=True)
            assert batch.to_pydict() == {'flags': [True, False, None, True], 'words': ['a', 'Ω', '', 'z']}
            assert metadata[b'index'] == str(i).encode()
            count += 1
    print(f'PyArrow {pa.__version__}: {count} cross-language record batches passed')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp))
