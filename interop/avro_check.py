#!/usr/bin/env python3
"""Independent Avro oracle. Run with fastavro 1.14 and cramjam on sys.path."""
import datetime as dt
import io
import json
import subprocess
import sys
import tempfile
from decimal import Decimal
from pathlib import Path
from uuid import UUID

import fastavro as avro

ROOT = Path(__file__).resolve().parents[1]


def record(name, **fields):
    return {"name": name, "type": "record", "fields": [{"name": k, "type": v} for k, v in fields.items()]}


def binary(schema, data):
    buffer = io.BytesIO()
    avro.schemaless_writer(buffer, schema, data)
    return buffer.getvalue()


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: python3 interop/avro_check.py /path/to/goose")
    with tempfile.TemporaryDirectory() as work:
        directory = Path(work)
        native = directory / "avro"
        subprocess.run([sys.argv[1], "build", ROOT / "interop/avro_native.goose", "--offline", "--debug", "-o", native], check=True)

        def goose(action, data, writer=None, reader=None):
            source, target = directory / "source", directory / "target"
            ws, rs = directory / "writer", directory / "reader"
            source.write_bytes(data)
            target.unlink(missing_ok=True)
            ws.write_text(json.dumps(writer))
            rs.write_text(json.dumps(writer if reader is None else reader))
            subprocess.run([native, action, source, target, ws, rs], check=True)
            return target.read_bytes()

        schema = record("example.Event", flag="boolean", ordinal="int", stamp="long", f="float", d="double",
                        raw="bytes", text="string", signature={"type": "fixed", "name": "Sig", "size": 3},
                        priority={"type": "enum", "name": "Priority", "symbols": ["HIGH", "LOW"]},
                        points={"type": "array", "items": {"type": "map", "values": "long"}},
                        next=["null", record("Link", target="string", digest="Sig")])
        rows = [dict(flag=bool(i % 2), ordinal=-(2**31) + i, stamp=2**63 - i - 1, f=-0.25, d=-0.0,
                     raw=bytes(range(256)), text="\0é水𝄞" * 2, signature=b"\0x\xff", priority="LOW",
                     points=[{"x": -(2**63), "y": i}, {}], next=None if i % 2 else {"target": "link", "digest": b"abc"})
                for i in range(17)]
        for row in rows[:2]:
            datum = binary(schema, row)
            assert goose("binary", datum, schema) == datum
            text = io.StringIO()
            avro.json_writer(text, schema, [row])
            assert goose("from-json", text.getvalue().encode(), schema) == datum
            encoded = goose("to-json", datum, schema)
            assert list(avro.json_reader(io.StringIO(encoded.decode()), schema)) == [row]
            pcf = avro.schema.to_parsing_canonical_form(schema)
            fingerprint = bytes.fromhex(avro.schema.fingerprint(pcf, "CRC-64-AVRO"))
            framed = b"\xc3\x01" + fingerprint + datum
            assert goose("single", framed, schema) == framed
        for codec in ["null", "deflate", "snappy", "zstandard"]:
            buf = io.BytesIO()
            avro.writer(buf, schema, rows, codec=codec, sync_interval=1100, metadata={"owner": "avro-test"})
            result = goose("ocf", buf.getvalue())
            check = avro.reader(io.BytesIO(result))
            assert check.codec == codec and check.metadata["owner"] == "avro-test"
            assert list(check) == rows
            assert [block.num_records for block in avro.block_reader(io.BytesIO(result))] == [5, 5, 5, 2]
        logical = record("Ticks", day={"type": "int", "logicalType": "date"},
                         instant={"type": "long", "logicalType": "timestamp-micros"},
                         time={"type": "long", "logicalType": "time-micros"},
                         key={"type": "string", "logicalType": "uuid"},
                         cost={"type": "fixed", "size": 12, "name": "Money", "logicalType": "decimal", "precision": 24, "scale": 3})
        value = dict(day=dt.date(1900, 1, 2), instant=dt.datetime(2024, 1, 1, 2, 3, 4, 5, dt.timezone.utc),
                     time=dt.time(23, 59, 59, 999999), key=UUID(int=7), cost=Decimal("-123456789012345678901.234"))
        result = goose("binary", binary(logical, value), logical)
        assert avro.schemaless_reader(io.BytesIO(result), logical) == value
        old = record("Point", x="int", removed={"type": "array", "items": "long"}, payload="string")
        new = record("Point", payload="bytes", renamed="long", added=["null", "string"])
        new["fields"][1]["aliases"] = ["x"]
        new["fields"][2]["default"] = None
        data = binary(old, {"x": 37, "removed": [1, 3], "payload": "abc"})
        projected = avro.schemaless_reader(io.BytesIO(data), old, new)
        assert goose("binary", data, old, new) == binary(new, projected)
        print(f"fastavro {avro.__version__}: binary, JSON, single-object, logical types, schema projection and four OCF codecs passed")


if __name__ == "__main__":
    main()
