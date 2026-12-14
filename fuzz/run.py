#!/usr/bin/env python3
"""Bounded native parser campaigns, optional Clang edge guidance, and reduction."""
import argparse
import hashlib
import json
import math
import mmap
import os
from pathlib import Path
import random
import re
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from bench.fixtures import documents
sys.path.insert(0, str(ROOT / "tests"))
from numeric_oracle import binary_value, decimal as rational_decimal

CAP = 4096
MAP_BYTES = 1048576
HEADER_BYTES = 32
PROPERTIES = ("property-whitespace", "property-unicode-escape",
              "property-object-permutation", "property-numeric-reformat",
              "property-ordered-map-exception")
SINGLE_MODES = ("numeric", "control", "field-matcher", "untagged", "decimal", "limb")
ORACLE_MODES = ("decimal32", "decimal64", "exact")
STATUSES = ("accepted", "rejected", "normalization-collision", *SINGLE_MODES, *ORACLE_MODES, *PROPERTIES)
LANES = SINGLE_MODES + ("payload",) * 10
POSTCARD_SCHEMAS = ("u16", "i8", "i16", "char", "u128", "unit")
PAYLOAD_KINDS = tuple(documents(0)) + tuple(f"postcard-{schema}" for schema in POSTCARD_SCHEMAS)
EXACT_MANIFEST = ROOT / "fixtures" / "exact" / "vectors.json"


def case(kind, data, controls=b"", expected="either", **metadata):
    return {"kind": kind, "payload_hex": data.hex(), "controls_hex": controls.hex(),
            "expected": expected, **metadata}


def command(exe, entry, payload, controls):
    argv = [str(exe), entry["kind"], str(payload)]
    if entry["kind"] not in SINGLE_MODES:
        argv += [str(controls), entry["expected"]]
    return argv


class Coverage:
    """Collision-free native edge IDs; no Python/subprocess coverage counts."""
    def __init__(self, path):
        self.path = path
        self.file = path.open("w+b")
        self.file.truncate(HEADER_BYTES + MAP_BYTES)
        self.mapping = mmap.mmap(self.file.fileno(), 0)
        self.zero = bytes(HEADER_BYTES + MAP_BYTES)
        self.seen = 0
        self.guards = None

    def reset(self):
        self.mapping[:] = self.zero

    def collect(self):
        magic, version, header, capacity, guards, flags, reserved = struct.unpack(
            "<8s6I", self.mapping[:HEADER_BYTES])
        if (magic, version, header, capacity, flags, reserved) != (
                b"GSCOV001", 1, HEADER_BYTES, MAP_BYTES * 8, 0, 0) or not 0 < guards <= capacity:
            raise RuntimeError("missing/invalid native coverage handshake; rebuild with fuzz/build.py --coverage")
        if self.guards is not None and guards != self.guards:
            raise RuntimeError("native guard count changed within the same campaign")
        self.guards = guards
        bitmap = self.mapping[HEADER_BYTES:]
        observed = int.from_bytes(bitmap, "little")
        if observed >> guards:
            raise RuntimeError("native coverage contains an out-of-range edge ID")
        novel = observed & ~self.seen
        self.seen |= observed
        return {"edges": observed.bit_count(), "new_edges": novel.bit_count(),
                "edge_bitmap_sha256": hashlib.sha256(bitmap).hexdigest()}

    def close(self):
        self.mapping.close()
        self.file.close()


def observe(exe, entry, payload_path, control_path, timeout, environment):
    payload_path.write_bytes(bytes.fromhex(entry["payload_hex"]))
    control_path.write_bytes(bytes.fromhex(entry["controls_hex"]))
    argv = command(exe, entry, payload_path, control_path)
    try:
        result = subprocess.run(argv, capture_output=True, timeout=timeout, env=environment)
        return {"returncode": result.returncode, "stdout": result.stdout,
                "stderr": result.stderr, "timeout": False}
    except subprocess.TimeoutExpired as error:
        return {"returncode": None, "stdout": error.stdout or b"",
                "stderr": error.stderr or b"", "timeout": True}


def valid_outcome(entry, result):
    if result["timeout"] or result["returncode"] != 0 or result["stderr"]:
        return False
    kind = entry["kind"]
    lines = result["stdout"].splitlines()
    if kind in (*SINGLE_MODES, *ORACLE_MODES, *PROPERTIES):
        return lines == [kind.encode("ascii")]
    allowed = [[b"accepted"], [b"rejected"], [b"normalization-collision", b"accepted"]]
    if lines not in allowed:
        return False
    return (entry["expected"] == "either" or
            lines[-1] == {"accept": b"accepted", "reject": b"rejected"}.get(entry["expected"]))


def failure_signature(result):
    """Conservative identities: never reduce toward an arbitrary nonzero exit."""
    if result["timeout"]:
        return ("timeout",)
    stderr = result["stderr"].decode("utf-8", "replace")
    for category, pattern in (
        ("asan", r"^SUMMARY: AddressSanitizer: .+$"),
        ("ubsan", r"^.+:\d+:\d+: runtime error: .+$"),
        ("goose-runtime", r"^goose runtime error: .+$"),
    ):
        match = re.search(pattern, stderr, re.MULTILINE)
        if match:
            # Keep the exact assertion location / sanitizer category AND site.
            # Operand-dependent messages can prevent reduction, never broaden it.
            return (category, result["returncode"], match.group(0))
    return None


def reduce_failure(exe, entry, original, payload_path, control_path, args, environment):
    """Deterministic complement-based ddmin, bounded by probes AND wall time."""
    signature = failure_signature(original)
    report = {"algorithm": "bounded-ddmin-complements", "signature": signature,
              "attempts": 0, "accepted_reductions": 0, "one_minimal": False}
    if signature is None:
        report["stopped"] = "unclassified failure; refusing arbitrary process/compiler errors"
        return entry, original, report
    current, observation = dict(entry), original
    deadline = time.monotonic() + args.minimize_seconds

    def predicate(candidate):
        nonlocal current, observation
        remaining = deadline - time.monotonic()
        if report["attempts"] >= args.minimize_attempts or remaining <= 0:
            return None
        # Do not shorten the observed timeout: that would change its category.
        if remaining < args.timeout:
            return None
        report["attempts"] += 1
        seen = observe(exe, candidate, payload_path, control_path, args.timeout, environment)
        if not valid_outcome(candidate, seen) and failure_signature(seen) == signature:
            current, observation = candidate, seen
            report["accepted_reductions"] += 1
            return True
        return False

    # Require stable reproduction before attempting any deletion.
    if predicate(dict(current)) is not True:
        report["stopped"] = "unstable signature or exhausted budget"
        return entry, original, report
    report["accepted_reductions"] = 0
    changed = True
    while changed:
        changed = False
        for field in ("payload_hex", "controls_hex"):
            data = bytes.fromhex(current[field])
            granularity = 2
            while data:
                width = max(1, (len(data) + granularity - 1) // granularity)
                reduced = False
                for start in range(0, len(data), width):
                    candidate = dict(current)
                    candidate[field] = (data[:start] + data[start + width:]).hex()
                    matched = predicate(candidate)
                    if matched is None:
                        report["stopped"] = "probe or wall-time budget exhausted"
                        return current, observation, report
                    if matched:
                        data = bytes.fromhex(current[field])
                        granularity = max(2, granularity - 1)
                        reduced = changed = True
                        break
                if reduced:
                    continue
                if width == 1:
                    break
                granularity = min(len(data), granularity * 2)
    report["one_minimal"] = True
    report["stopped"] = "no single-byte deletion in either independent buffer preserves signature"
    return current, observation, report


def retain_failure(exe, entry, result, payload_path, control_path, args, environment):
    identity = hashlib.sha256(json.dumps(entry, sort_keys=True).encode()).hexdigest()
    directory = args.failures / identity
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "original-payload").write_bytes(bytes.fromhex(entry["payload_hex"]))
    (directory / "original-controls").write_bytes(bytes.fromhex(entry["controls_hex"]))
    (directory / "original-stderr").write_bytes(result["stderr"])
    reproducer = {key: entry[key] for key in ("kind", "payload_hex", "controls_hex", "expected")}
    minimized, final, reduction = reduce_failure(
        exe, reproducer, result, payload_path, control_path, args, environment)
    (directory / "payload").write_bytes(bytes.fromhex(minimized["payload_hex"]))
    (directory / "controls").write_bytes(bytes.fromhex(minimized["controls_hex"]))
    (directory / "stderr").write_bytes(final["stderr"])
    (directory / "stdout").write_bytes(final["stdout"])
    details = {"seed": args.seed, "original": entry, "minimized": minimized,
               "original_signature": failure_signature(result), "reduction": reduction,
               "command": command(exe, minimized, directory / "payload", directory / "controls"),
               "returncode": final["returncode"], "timeout": final["timeout"],
               "executable_sha256": hashlib.sha256(exe.read_bytes()).hexdigest(),
               "sanitizer_environment": sanitizer_environment()}
    (directory / "failure.json").write_text(json.dumps(details, indent=2) + "\n")
    return str(directory / "failure.json")


def sanitizer_environment():
    return {key: os.environ[key] for key in ("ASAN_OPTIONS", "UBSAN_OPTIONS", "LSAN_OPTIONS")
            if key in os.environ}


def whitespace(data, rng):
    out = bytearray(rng.choice((b" ", b"\n", b"\t", b"\r\n")))
    quoted = escaped = False
    for byte in data:
        if not quoted and byte in b"{}[],:":
            out += rng.choice((b" ", b"\n", b"\t"))
            out.append(byte)
            out += rng.choice((b" ", b"\r\n", b"\t"))
        else:
            out.append(byte)
        if quoted:
            if escaped:
                escaped = False
            elif byte == 92:
                escaped = True
            elif byte == 34:
                quoted = False
        elif byte == 34:
            quoted = True
    return bytes(out + b"\r\n")


def property_cases(rng, count):
    for index in range(count):
        value = {"id": index, "café": ["𝄞", "雪", "\x00", "\\\"", index], "ok": True}
        plain = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()
        escaped = json.dumps(value, ensure_ascii=True, separators=(",", ":")).encode()
        reordered = json.dumps(dict(reversed(list(value.items()))),
                               ensure_ascii=False, separators=(",", ":")).encode()
        yield case("property-whitespace", plain, whitespace(plain, rng), "property")
        yield case("property-unicode-escape", plain, escaped, "property")
        yield case("property-object-permutation", plain, reordered, "property",
                   semantics="unordered unique-key JSON record; sequence order unchanged")
        coefficient = (0, 1, 9007199254740993, rng.getrandbits(96) | (1 << 95))[index % 4]
        exponent = (-63, 36, 0, rng.randrange(-63, 37))[index % 4]
        sign = "-" if index % 2 == 0 else ""
        digits = str(coefficient)
        original = f"{sign}{digits}e{exponent:+d}".encode()
        reformatted = f"{sign}{digits[0]}.{digits[1:]}000E{exponent + len(digits) - 1:+d}".encode()
        yield case("property-numeric-reformat", original, reformatted, "property",
                   semantics="exact decimal coefficient/exponent and signed zero, plus native f32/f64 bits")
    yield case("property-ordered-map-exception", b'{"first":1,"second":2}',
               b'{"second":2,"first":1}', "property",
               semantics="unordered equality holds; first member differs for deliberately ordered maps")

def decimal_seeds():
    # Reuse the exact binary-rational fixture construction from the existing
    # independent MPFR oracle. Expected ties use IEEE even-significand parity,
    # not Python floats or the library's formatter/parser.
    for width, fraction in ((32, 23), (64, 52)):
        one = (127 if width == 32 else 1023) << fraction
        for bits in (0, 1, (1 << fraction) - 1, one, one + 1):
            lower = binary_value(width, bits)
            upper = binary_value(width, bits + 1)
            midpoint = (lower + upper) / 2
            epsilon = (upper - lower) / (1 << 80)
            for exact, expected in ((midpoint - epsilon, bits),
                                    (midpoint, bits + (bits & 1)),
                                    (midpoint + epsilon, bits + 1)):
                text = rational_decimal(exact).encode("ascii")
                yield case(f"decimal{width}", text, expected.to_bytes(width // 8, "little"), "bits",
                           semantics="independent exact-rational IEEE midpoint/adjacent rounding expectation")
        yield case(f"decimal{width}", b"1e999999999999999999999", expected="Range")
        yield case(f"decimal{width}", b"1e+", expected="Syntax")



def exact_seed_cases(parser):
    raw = EXACT_MANIFEST.read_bytes()
    locked = json.loads(raw)
    if locked["schema_revision"] != 1:
        parser.error("unsupported exact fixture schema revision")
    manifest_hash = hashlib.sha256(raw).hexdigest()
    for vector in locked["vectors"]:
        data = bytes.fromhex(vector["input_hex"])
        if hashlib.sha256(data).hexdigest() != vector["sha256"]:
            parser.error(f"exact fixture hash mismatch: {vector['id']}")
        specification = json.dumps(vector, sort_keys=True, ensure_ascii=True).encode("ascii")
        if max(len(data), len(specification)) > CAP:
            parser.error(f"exact fixture exceeds campaign input cap: {vector['id']}")
        metadata = {"fixture": vector["id"], "fixture_backend": vector["backend"],
                    "fixture_profile": vector["profile"], "fixture_type": vector["type"],
                    "fixture_wire_sha256": vector["sha256"],
                    "fixture_manifest_sha256": manifest_hash}
        yield case("exact", data, specification, "vector", **metadata)
        backend = vector["backend"]
        if backend == "model-f64":
            if vector["type"] != "f64" or len(data) != 8:
                parser.error(f"unsupported exact model declaration: {vector['id']}")
            yield case("numeric", int.from_bytes(data, "big").to_bytes(8, "little"),
                       input_projection="big-endian locked IEEE f64 bits to numeric target little-endian bits",
                       **metadata)
        else:
            if backend not in documents(0):
                parser.error(f"unsupported exact fixture backend: {vector['id']}")
            if backend == "postcard":
                if vector["type"] not in POSTCARD_SCHEMAS:
                    parser.error(f"unsupported exact Postcard declaration: {vector['id']}")
                backend = f"postcard-{vector['type']}"
            # Exact assertions execute above. Syntax-only mutation seeds retain
            # their separate parse contract: e.g. typed u64 Range is valid JSON,
            # and deterministic output collisions need not be syntax failures.
            yield case(backend, data, bytes(range(16)),
                       input_projection="wire syntax under explicit declared Postcard schema where required",
                       **metadata)


def seed_cases(corpus, parser):
    seeds = [case(kind, data, bytes(range(16)), "accept") for kind, data in documents(16).items()]
    for kind, data, expected in (
        ("json", b'null', "accept"), ("json", b'[]', "accept"),
        ("json", b'{"a":"\\uD834\\uDD1E","b":[-0,1e+2,null,true]}', "accept"),
        ("json", b'{"a":1,"\\u0061":2}', "reject"),
        ("json", b'"\xed\xa0\x80"', "reject"), ("json", b"[1,]", "reject"),
        ("cbor", b"\x9f\x01\x7f\x61a\xff\xff", "accept"), ("cbor", b"\xff", "reject"),
        ("msgpack", b"\xc1", "reject"), ("msgpack", b"\xa2\xc0\x80", "reject"),
        ("postcard", b"\x01\x80", "reject"), ("postcard", b"\x00\x00", "reject"),
    ):
        seeds.append(case(kind, data, bytes(range(16)), expected))
    for bits in (0, 1, 0x8000000000000000, 0x7FEFFFFFFFFFFFFF, 0x7FF0000000000000, 0x7FF8000000000001):
        seeds.append(case("numeric", bits.to_bytes(8, "little")))
    seeds += [case("control", b"\x00"), case("control", b"\x01")]
    seeds += [case("field-matcher", bytes((scenario, 63, 255))) for scenario in range(5)]
    seeds.append(case("untagged", bytes(range(33))))
    for shift in (0, 31, 32, 63, 64, 95):
        seeds.append(case("limb", b"\xff" * 7 + bytes((shift, 13))))
    for entry in decimal_seeds():
        seeds.append(entry)
        seeds.append(case("decimal", bytes.fromhex(entry["payload_hex"])))
    seeds.extend(exact_seed_cases(parser))
    if corpus:
        for kind in PAYLOAD_KINDS:
            directory = corpus / kind
            if directory.exists():
                for path in sorted(directory.rglob("*")):
                    if path.is_file():
                        with path.open("rb") as stream:
                            data = stream.read(CAP + 1)
                        if len(data) > CAP or len(seeds) >= 1024:
                            parser.error(f"corpus exceeds 4096-byte / 1024-seed campaign cap: {path}")
                        seeds.append(case(kind, data, bytes(range(16)), corpus_path=str(path)))
    return seeds


def mutate(data, rng):
    data = bytearray(data)
    for _ in range(rng.randrange(1, 9)):
        action = rng.randrange(4)
        at = rng.randrange(len(data) + 1)
        if action == 0 and at < len(data):
            data[at] ^= 1 << rng.randrange(8)
        elif action == 1:
            del data[at:at + rng.randrange(1, 17)]
        elif action == 2:
            data[at:at] = rng.randbytes(rng.randrange(1, 17))
        else:
            data[at:at] = data[max(0, at - 16):at]
        del data[CAP:]
    return bytes(data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, required=True)
    parser.add_argument("--cases", type=int, default=256)
    parser.add_argument("--seed", type=int, default=20261115)
    parser.add_argument("--timeout", type=float, default=5)
    parser.add_argument("--guided", action="store_true")
    parser.add_argument("--property-cases", type=int, default=8, help="instances per named metamorphic property")
    parser.add_argument("--max-corpus", type=int, default=1024)
    parser.add_argument("--corpus", type=Path)
    parser.add_argument("--minimize-attempts", type=int, default=128)
    parser.add_argument("--minimize-seconds", type=float, default=30)
    parser.add_argument("--failures", type=Path, default=ROOT / "fuzz" / "failures")
    parser.add_argument("--report", type=Path)
    parser.add_argument("--replay", type=Path, help="campaign report or retained failure.json")
    parser.add_argument("--replay-index", type=int, default=0)
    args = parser.parse_args()
    if (args.cases < 0 or args.timeout <= 0 or not 0 <= args.property_cases <= 256 or
            not 1 <= args.max_corpus <= 4096 or args.minimize_attempts < 0 or
            args.minimize_seconds < 0 or args.replay_index < 0):
        parser.error("invalid campaign, corpus, timeout, property or minimization budget")
    if not math.isfinite(args.timeout) or not math.isfinite(args.minimize_seconds):
        parser.error("invalid campaign, corpus, timeout, property or minimization budget")
    if args.report is None:
        args.report = ROOT / "fuzz" / ("guided-results.json" if args.guided else "results.json")
    exe = args.exe.resolve()
    rng = random.Random(args.seed)
    counts = dict.fromkeys(STATUSES, 0)
    records, pool = [], []
    sources = {str(path.relative_to(ROOT)): hashlib.sha256(path.read_bytes()).hexdigest()
               for folder in ("fuzz", "bench", "goose_wire") for path in sorted((ROOT / folder).iterdir())
               if path.is_file() and (path.suffix in (".goose", ".py", ".c") or path.name == "goose_wire.json")}
    sources["tests/numeric_oracle.py"] = hashlib.sha256((ROOT / "tests" / "numeric_oracle.py").read_bytes()).hexdigest()
    sources["fixtures/exact/vectors.json"] = hashlib.sha256(EXACT_MANIFEST.read_bytes()).hexdigest()
    report = {"schema": 2, "strategy": "native-edge-guided" if args.guided else "seeded-random",
              "seed": args.seed, "requested_mutations": args.cases, "counts": counts, "records": records,
              "python": sys.version, "platform": sys.platform,
              "executable_sha256": hashlib.sha256(exe.read_bytes()).hexdigest(), "source_sha256": sources,
              "budgets": {"payload_bytes": CAP, "timeout_seconds": args.timeout, "max_corpus": args.max_corpus,
                          "minimize_attempts": args.minimize_attempts, "minimize_seconds": args.minimize_seconds},
              "sanitizer_environment": sanitizer_environment(),
              "skip_contract": {"json": "independent raw validate plus validating source discard",
                                "binary": "validating SourceLease/visit/ignored_any; bounded internal parser tape"},
              "property_exceptions": ["object permutations apply only to unique-key unordered records",
                                      "deliberately ordered maps retain insertion order",
                                      "untagged variant declaration order is never permuted or equated"],
              "coverage": {"enabled": args.guided, "scope": "generated native C edges, including embedded runtime",
                           "collision_free_bitmap_bytes": MAP_BYTES} if args.guided else {"enabled": False}}
    provenance = exe.parent / "provenance.json"
    if provenance.exists():
        report["build_provenance"] = json.loads(provenance.read_text())
        report["build_provenance_matches_executable"] = (
            report["build_provenance"].get("executable_sha256") == report["executable_sha256"])
    failed = False
    with tempfile.TemporaryDirectory(prefix="goose_wire-fuzz-") as tmp:
        payload_path, control_path = Path(tmp) / "payload", Path(tmp) / "controls"
        coverage = Coverage(Path(tmp) / "coverage") if args.guided else None
        environment = dict(os.environ)
        # A caller's unrelated feedback file must never contaminate this run.
        environment.pop("GOOSE_FUZZ_COVERAGE", None)
        if coverage:
            environment["GOOSE_FUZZ_COVERAGE"] = str(coverage.path)

        def invoke(entry, source, parent=None, mutation=None):
            nonlocal failed
            if max(len(bytes.fromhex(entry["payload_hex"])), len(bytes.fromhex(entry["controls_hex"]))) > CAP:
                raise RuntimeError("case exceeds native campaign input cap")
            if coverage:
                coverage.reset()
            result = observe(exe, entry, payload_path, control_path, args.timeout, environment)
            record = {**entry, "case": len(records), "seed": args.seed, "source": source,
                      "parent_case": parent, "mutation": mutation,
                      "returncode": result["returncode"], "timeout": result["timeout"],
                      "stdout": result["stdout"].decode("utf-8", "replace")}
            record["sha256"] = hashlib.sha256(json.dumps(entry, sort_keys=True).encode()).hexdigest()
            record["payload_sha256"] = hashlib.sha256(bytes.fromhex(entry["payload_hex"])).hexdigest()
            records.append(record)
            if not valid_outcome(entry, result):
                failed = True
                # Reduction runs only the existing native executable, never a compiler.
                record["failure"] = retain_failure(
                    exe, record, result, payload_path, control_path, args, environment)
                return False
            feedback = coverage.collect() if coverage else None
            record["coverage"] = feedback
            for status in result["stdout"].decode("ascii").splitlines():
                counts[status] += 1
            eligible = entry["kind"] not in (*PROPERTIES, *ORACLE_MODES)
            novel = feedback is not None and feedback["new_edges"] > 0
            admit = eligible and len(pool) < args.max_corpus and (source == "seed" or novel)
            record["corpus_admitted"] = admit
            record["admission_reason"] = ("seed" if source == "seed" else "new-native-edges") if admit else None
            if admit:
                pool.append(record)
            return True

        try:
            if args.replay:
                saved = json.loads(args.replay.read_text())
                if "minimized" in saved:
                    entry = saved["minimized"]
                else:
                    entry = saved["records"][args.replay_index]
                invoke(entry, "replay")
            else:
                seeds = seed_cases(args.corpus, parser)
                if len(seeds) > args.max_corpus:
                    parser.error("--max-corpus is smaller than the bootstrap seed count")
                for entry in seeds:
                    if not invoke(entry, "seed"):
                        break
                if not failed:
                    for entry in property_cases(rng, args.property_cases):
                        if not invoke(entry, "metamorphic"):
                            break
                for index in range(args.cases):
                    if failed:
                        break
                    mode = LANES[index % len(LANES)]
                    eligible = [entry for entry in pool if
                                (entry["kind"] == mode if mode != "payload" else entry["kind"] in PAYLOAD_KINDS)]
                    parent = rng.choice(eligible)
                    original = bytes.fromhex(parent["payload_hex"])
                    # Partition-only mutations leave valid payloads intact.
                    partition_only = mode == "payload" and (index // len(LANES)) % 2 == 0
                    data = original if partition_only else mutate(original, rng)
                    controls = rng.randbytes(16) if mode == "payload" else b""
                    entry = case(parent["kind"], data, controls)
                    if not invoke(entry, "mutation", parent["case"],
                                  "partition-only" if partition_only else "payload-and-independent-controls"):
                        break
        finally:
            if coverage:
                report["coverage"].update({"instrumented_edges": coverage.guards,
                                           "observed_edges": coverage.seen.bit_count()})
                coverage.close()
            report.update({"executed": len(records), "corpus_entries": len(pool),
                           "outcome": "failed" if failed else "complete"})
            # Exceptions are not converted into a passing report.
            if sys.exc_info()[0] is not None:
                report["outcome"] = "runner-error"
            args.report.parent.mkdir(parents=True, exist_ok=True)
            args.report.write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps({"executed": len(records), "counts": counts, "outcome": report["outcome"],
                      "coverage": report["coverage"], "report": str(args.report)}))
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
