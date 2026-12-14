#!/usr/bin/env python3
"""Pinned msgspec JSON reference; see msgspec.lock.json for policy and provenance.

The independent stdlib guard is part of every timed decode, not a setup-only
policy check. Encoding accepts only the strictly decoded, verified source.
"""
import json
import math
from pathlib import Path
import sys
from time import perf_counter_ns
from typing import Annotated, Any

# This required CLI filename matches the dependency's import name. Never import
# this file as the third-party package when Python adds its directory to sys.path.
_reference_directory = Path(__file__).resolve().parent
sys.path = [entry for entry in sys.path if Path(entry).resolve() != _reference_directory]
import msgspec


PINNED_VERSION = "0.22.0"
U64 = Annotated[int, msgspec.Meta(ge=0)]


class Record(msgspec.Struct):
    id: U64
    text: str


class StrictJSONError(ValueError):
    """A document violates the benchmark's independent strict policy."""


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise StrictJSONError(f"duplicate decoded object key: {key!r}")
        result[key] = value
    return result


def reject_constant(token):
    raise StrictJSONError(f"nonfinite JSON constant: {token}")


def finite_float(token):
    value = float(token)
    if not math.isfinite(value):
        raise StrictJSONError(f"JSON number exceeds finite float range: {token}")
    return value


def validate_scalars(value):
    # Python's JSON decoder accepts unpaired escaped surrogates. Strict UTF-8
    # encoding rejects those in both keys and values, including skipped fields.
    if isinstance(value, str):
        value.encode("utf-8", errors="strict")
    elif isinstance(value, list):
        for child in value:
            validate_scalars(child)
    elif isinstance(value, dict):
        for key, child in value.items():
            key.encode("utf-8", errors="strict")
            validate_scalars(child)


def strict_guard(data):
    # Decode explicitly as UTF-8: json.loads(bytes) also accepts UTF-16/32.
    value = json.loads(
        data.decode("utf-8", errors="strict"),
        object_pairs_hook=unique_object,
        parse_constant=reject_constant,
        parse_float=finite_float,
    )
    validate_scalars(value)
    return value


def materialize(decoder, data):
    value = decoder.decode(data)
    # msgspec 0.22 Meta upper bounds must fit int64. Its int decoder can
    # materialize u64; enforce the remaining bound inside the timed operation.
    if isinstance(value, Record) and value.id > 2**64 - 1:
        raise StrictJSONError("Record.id exceeds u64")
    if isinstance(value, list) and decoder.type == list[U64]:
        for element in value:
            if element > 2**64 - 1:
                raise StrictJSONError("sequence element exceeds u64")
    return value


def strict_decode(decoder, data):
    strict_guard(data)
    return materialize(decoder, data)


def decoder_for(shape):
    return msgspec.json.Decoder(
        {"sequence": list[U64], "record": Record, "dynamic": Any}[shape], strict=True
    )


GUARD_POLICY = {
    "parser_passes": 2,
    "pass_1": "CPython json.loads after strict UTF-8 decode: JSON grammar and trailing data, decoded-key duplicates at every object depth, explicit nonfinite tokens and float overflow; decoded tree UTF-8 validation rejects surrogate scalars in keys and values",
    "pass_2": "msgspec.json.Decoder(strict=True): materialization, JSON syntax/trailing data, UTF-8 and escaped surrogate pairs, finite numbers, required Record fields and exact integer/string types; native nonnegative constraints plus explicit timed u64 upper-bound checks for every sequence element and Record.id; dynamic uses builtin JSON types",
    "native_duplicate_policy": "last value wins; independent guard is mandatory",
    "record_unknown_fields": "ignored by typed decoder; still fully checked by guard",
}
ENCODER_POLICY = {
    "api": "msgspec.json.Encoder(order='deterministic').encode_into(value, bytearray, 0)",
    "format": "compact UTF-8 JSON; deterministic dictionary key order; Record declaration field order id,text; floats use msgspec Ryu formatting, not canonical JSON",
    "nonfinite": "native encoder converts nonfinite floats to null; benchmark never admits them: source is independently strict-decoded and scalar-verified before timing",
    "verification": "one semantic comparison of the final encoded output against the strict input model outside timing; decode result reencoding occurs once outside timing",
}


def policy():
    decoder = decoder_for("dynamic")
    invalid = {
        "decoded_duplicate": b'{"a":1,"\\u0061":2}',
        "nested_duplicate": b'{"nested":{"x":1,"x":2}}',
        "surrogate_value": b'"\\ud800"',
        "surrogate_key": b'{"\\udfff":0}',
        "invalid_utf8": b'"\xff"',
        "overlong_utf8": b'"\xc0\xaf"',
        "utf8_surrogate": b'"\xed\xa0\x80"',
        "trailing_data": b'[] true',
        "trailing_comma": b'[1,]',
        "unescaped_control": b'"\x01"',
        "nan": b'NaN',
        "infinity": b'Infinity',
        "negative_infinity": b'-Infinity',
        "float_overflow": b'1e9999',
        "utf16": '[]'.encode('utf-16'),
    }
    for name, data in invalid.items():
        try:
            strict_decode(decoder, data)
        except (ValueError, msgspec.DecodeError):
            continue
        raise RuntimeError(f"strict JSON policy probe accepted {name}")
    for shape, data in (
        ("sequence", b'[-1]'),
        ("sequence", b'[18446744073709551616]'),
        ("sequence", b'[true]'),
        ("sequence", b'[1.0]'),
        ("record", b'{"id":18446744073709551616,"text":"x"}'),
        ("record", b'{"id":-1,"text":"x"}'),
        ("record", b'{"id":1}'),
        ("record", b'{"id":true,"text":"x"}'),
        ("record", b'{"id":1,"text":null}'),
        ("record", b'{"id":1,"text":"x","unused":{"a":1,"a":2}}'),
    ):
        try:
            strict_decode(decoder_for(shape), data)
        except (ValueError, msgspec.DecodeError):
            continue
        raise RuntimeError(f"typed strict policy probe accepted {shape}: {data!r}")
    # Positive boundary probes ensure rejection isn't achieved by rejecting all
    # inputs. Any exception propagates and causes a nonzero exit.
    strict_decode(decoder_for("sequence"), b'[0,4294967296,18446744073709551615]')
    strict_decode(decoder_for("record"), b'{"id":18446744073709551615,"text":"\\ud834\\udd1e"}')
    strict_decode(decoder, b'{"a":1,"b":[null,true,"\\ud834\\udd1e"]}')
    return {
        "policy_probes": "passed",
        "invalid_json_probes": list(invalid),
        "typed_rejection_probes": 10,
        "positive_boundary_probes": 3,
        "strict_policy": GUARD_POLICY,
        "encoder_policy": ENCODER_POLICY,
        "msgspec_version": msgspec.__version__,
    }


def benchmark(shape, operation, mode, input_path, iterations, output_path, sample_id):
    data = Path(input_path).read_bytes()
    expected = strict_guard(data)
    decoder = decoder_for(shape)
    source = materialize(decoder, data)
    if shape == "record":
        expected = {"id": expected["id"], "text": expected["text"]}
    # Ensure the materializer has not changed input semantics (e.g. integer
    # precision) before using its source in a timed encode.
    if msgspec.to_builtins(source) != expected:
        raise RuntimeError("msgspec source differs from independent strict JSON model")
    encoder = msgspec.json.Encoder(order="deterministic")
    buffer = bytearray()
    encoder.encode_into(source, buffer, 0)
    output_size = len(buffer)
    times = [0] * iterations
    checksum = 0
    value = source
    for index in range(iterations):
        if operation == "decode":
            # Destroy the previous result outside the interval, as in native
            # references. Reused mode does not claim in-place decoded storage.
            del value
            start = perf_counter_ns()
            strict_guard(data)
            value = materialize(decoder, data)
            elapsed = perf_counter_ns() - start
            checksum += output_size
        else:
            if mode == "cold":
                buffer = bytearray()
            start = perf_counter_ns()
            encoder.encode_into(source, buffer, 0)
            elapsed = perf_counter_ns() - start
            checksum += len(buffer)
        times[index] = elapsed
    if operation == "decode":
        encoder.encode_into(value, buffer, 0)
    if strict_guard(buffer) != expected:
        raise RuntimeError("msgspec encoded result differs from independent strict JSON model")
    Path(output_path).write_bytes(buffer)
    return {
        "native_ns": sum(times),
        "latencies_ns": times,
        "iterations": iterations,
        "source_bytes": len(data),
        "checksum": checksum,
        "sample_id": sample_id,
        "requested_storage_mode": mode,
        "storage_policy": "encoder/decoder state initialized outside timing; cold encode uses a fresh bytearray, reused encode overwrites a warmed bytearray without clearing; every decode allocates a fresh result in either mode",
        "output_bytes": len(buffer),
        "output_vec_high_water_capacity_bytes": None,
        "output_vec_retained_capacity_after_clear_bytes": None,
        "capacity_available": False,
        "capacity_instrumentation": "not measured; bytearray length is not allocation capacity and no Vec capacity is claimed",
        "parser_passes_per_operation": 2 if operation == "decode" else 0,
        "strict_policy": GUARD_POLICY,
        "encoder_policy": ENCODER_POLICY,
        "payload_copy_bytes_total": None,
        "payload_copy_instrumentation": "not exposed by selected msgspec APIs",
        "msgspec_version": msgspec.__version__,
    }


def main():
    if msgspec.__version__ != PINNED_VERSION:
        raise RuntimeError(f"expected msgspec {PINNED_VERSION}, got {msgspec.__version__}")
    if sys.argv[1:] == ["policy"]:
        result = policy()
    else:
        if len(sys.argv) != 8:
            raise ValueError("usage: msgspec.py record|sequence|dynamic decode|encode cold|reused INPUT ITERATIONS OUTPUT SAMPLE-ID")
        shape, operation, mode, input_path, count, output_path, sample_id = sys.argv[1:]
        if shape not in ("sequence", "record", "dynamic"):
            raise ValueError(f"unsupported reference shape: {shape}")
        if operation not in ("decode", "encode"):
            raise ValueError(f"unsupported reference operation: {operation}")
        if mode not in ("cold", "reused"):
            raise ValueError(f"unsupported storage mode: {mode}")
        iterations = int(count)
        if iterations < 1:
            raise ValueError("iterations must be positive")
        result = benchmark(shape, operation, mode, input_path, iterations, output_path, sample_id)
    print(json.dumps(result, allow_nan=False, separators=(",", ":")))


if __name__ == "__main__":
    main()
