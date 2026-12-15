"""Bidirectional ORC checks: python orc_pyarrow.py /path/to/goose (pyarrow + pyorc)."""
from datetime import date, timedelta
from decimal import Decimal
from pathlib import Path
import subprocess
import sys
import tempfile

import pyarrow as pa
import pyarrow.orc as orc
import pyorc


ROOT = Path(__file__).resolve().parents[1]


def table(n):
    def column(fn, typ):
        return pa.array([None if i % 13 == 1 else fn(i) for i in range(n)], type=typ)

    words = ["", "quince", "世界", "β", "embedded\0nul", "a" * 201]
    return pa.table({
        "ints": column(lambda i: -10 if i % 31 else 1_000_000, pa.int32()),
        "long": column(lambda i: [-(1 << 63), 0, (1 << 63) - 1][i % 3], pa.int64()),
        "delta": column(lambda i: i * i + 1, pa.int64()),
        "tiny": column(lambda i: (i % 256) - 128, pa.int8()),
        "short": column(lambda i: i - 1024, pa.int16()),
        "flag": column(lambda i: bool(i % 3), pa.bool_()),
        "a": column(lambda i: i / 8 - 4, pa.float32()),
        "b": column(lambda i: i / 3 - 4, pa.float64()),
        "words": column(lambda i: words[i % len(words)], pa.string()),
        "bytes": column(lambda i: bytes([i % 256, 0, 255]), pa.binary()),
        "dates": column(lambda i: date(1940, 5, 2) + timedelta(i), pa.date32()),
        "nanos": column(lambda i: -2_100_000_003 + i * 100_000_000_003, pa.timestamp("ns")),
        "instants": column(lambda i: 1_600_000_000_000_000_000 + i, pa.timestamp("ns", "UTC")),
        "money": column(lambda i: Decimal(f"-{i + 1}234567890123456789.012345"), pa.decimal128(38, 6)),
        "small": column(lambda i: Decimal(f"{i}.500"), pa.decimal128(9, 3)),
        "struct": column(lambda i: {"x": i, "name": None if i % 2 else "α"},
                         pa.struct([("x", pa.int32()), ("name", pa.string())])),
        "lists": column(lambda i: [None, [i, None], []] if i % 2 else [], pa.list_(pa.list_(pa.int32()))),
        "map": column(lambda i: [("q", None), ("k", i)] if i % 2 else [], pa.map_(pa.string(), pa.int32())),
        "absent": column(lambda i: None, pa.string()),
    })


def run(root):
    exe = root / "orc_native"
    src, dst = root / "in.orc", root / "out.orc"
    goose = Path(sys.argv[1]).resolve(strict=True) if len(sys.argv) > 1 else ROOT / "compiler/build/reproducible/goose"
    subprocess.run([goose, "build", ROOT / "interop/orc_native.goose",
                    "--offline", "--debug", "-o", exe], check=True)
    subprocess.run([exe, dst], check=True)
    generated = orc.read_table(str(dst))
    assert generated["value"].to_pylist() == [10**12 if i in (1, 508) else i % 19 - 8 for i in range(1031)]
    assert generated["time"].cast(pa.int64()).to_pylist() == [i * 1000001 - 500000000 for i in range(1031)]
    codecs = [("uncompressed", 0), ("zlib", 1), ("snappy", 2), ("lz4", 4), ("zstd", 5)]
    expected = table(2103)
    for i, (codec, code) in enumerate(codecs):
        mode = ["direct", "v1", "dict", "direct", "dict"][i]
        orc.write_table(expected, str(src), compression=codec,
                        file_version="0.11" if mode == "v1" else "0.12",
                        row_index_stride=1000, dictionary_key_size_threshold=float(mode != "direct"),
                        batch_size=128, stripe_size=4096 if i in (0, 3) else 1 << 22,
                        bloom_filter_columns=[1])
        subprocess.run([exe, src, dst, str(code), mode], check=True)
        actual = orc.read_table(str(dst))
        assert expected.column_names == actual.column_names
        assert expected.num_rows == actual.num_rows
        for name in expected.column_names:
            assert expected[name].equals(actual[name]), (codec, name, expected[name], actual[name])
        with dst.open("rb") as stream:
            reader = pyorc.Reader(stream)
            assert reader.num_of_stripes == (expected.num_rows + 520) // 521
            assert 1 in reader.read_stripe(0).bloom_filter_columns
            assert reader.seek(1042) == 1042
            assert next(reader)[0] == expected[0][1042].as_py()
        if i in (1, 2, 4):
            for group in (0, 1, 2):
                subprocess.run([exe, src, dst, str(code), mode, str(group)], check=True)
                part = orc.read_table(str(dst))
                for name in expected.column_names:
                    assert part[name].equals(expected[name].slice(group * 1000, 1000)), (codec, group, name)
    # Uncompressed windows and non-byte-aligned PRESENT boundaries.
    orc.write_table(expected, str(src), row_index_stride=1001, bloom_filter_columns=[1])
    for group in (0, 1, 2):
        subprocess.run([exe, src, dst, "0", "direct", str(group)], check=True)
        assert orc.read_table(str(dst)).equals(expected.slice(group * 1001, 1001))
    orc.write_table(table(0), str(src))
    subprocess.run([exe, src, dst, "0", "direct"], check=True)
    assert orc.read_table(str(dst)).equals(table(0))
    schema = "struct<tag:uniontype<int,string>,c:char(6),v:varchar(4)>"
    with src.open("wb") as stream:
        with pyorc.Writer(stream, schema, compression=pyorc.CompressionKind.SNAPPY) as writer:
            writer.set_user_metadata(test=b"\x00\xff")
            writer.writerows([(1, "a", "test"), ("z", "straße", "ββ"), (None, None, None)])
    subprocess.run([exe, src, dst, "2", "dict"], check=True)
    with src.open("rb") as f, dst.open("rb") as g:
        left, right = pyorc.Reader(f), pyorc.Reader(g)
        assert str(left.schema) == str(right.schema)
        assert left.user_metadata == right.user_metadata
        assert list(left) == list(right)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        run(Path(directory))
