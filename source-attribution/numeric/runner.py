#!/usr/bin/env python3
"""Exercise preserved Go numeric cases against the real Goose implementation."""
import argparse
from collections import Counter
from decimal import Decimal
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def decimal_key(text):
    """Normalize only notation and insignificant zeroes, never decimal precision."""
    value = Decimal(text)
    require(value.is_finite(), "unexpected nonfinite formatter result: " + text)
    sign, digits, exponent = value.as_tuple()
    digits = list(digits)
    while len(digits) > 1 and digits[-1] == 0:
        digits.pop()
        exponent += 1
    if not any(digits):
        exponent = 0
    return sign, digits, exponent


def check_tables():
    local = (ROOT / "compiler/stdlib/std.goose").read_text()
    upstream = (HERE / "upstream/go1.23.4/src/strconv/eisel_lemire.go").read_text()
    marker = "const float_text::POW10_128: u64[1392] = ["
    require(marker in local, "missing local generated table declaration")
    body = local.split(marker, 1)[1].split("];", 1)[0]
    local_cells = [int(value, 16) for value in re.findall(r"0x[0-9A-Fa-f]+", body)]
    source_body = upstream.split("var detailedPowersOfTen = [...][2]uint64{", 1)[1]
    upstream_rows = re.findall(r"\{(0x[0-9A-Fa-f]+), (0x[0-9A-Fa-f]+)\}", source_body)
    require(len(local_cells) == 1392 and len(upstream_rows) == 696,
            "incomplete generated or upstream power table")
    for index, power in enumerate(range(-348, 348)):
        if power >= 0:
            value = 10 ** power
            shift = value.bit_length() - 128
            expected = value >> shift if shift > 0 else value << -shift
        else:
            divisor = 10 ** -power
            shift = divisor.bit_length() + 127
            expected = (1 << shift) // divisor
            if expected.bit_length() < 128:
                expected = (1 << (shift + 1)) // divisor
        high, low = local_cells[2 * index:2 * index + 2]
        source_low, source_high = (int(cell, 16) for cell in upstream_rows[index])
        require((high << 64) | low == expected, f"generated table differs from exact floor at 1e{power}")
        require((high, low) == (source_high, source_low),
                f"transposed upstream table differs at 1e{power}")
    return {"id": "numeric.generated-power-table", "status": "passed", "cases": 696,
            "assertions": ["exact integer floor", "upstream low/high to local high/low permutation"]}


def check_logarithms():
    source = (ROOT / "goose_wire/numeric_ryu.goose").read_text()
    log2 = re.search(r"q = \(\(-e2 \* (\d+)\) >> (\d+)\) \+ 1;", source)
    log10 = re.findall(r"q \* (\d+)\) >> (\d+)", source)
    require(log2 is not None and len(log10) == 2 and log10[0] == log10[1],
            "cannot identify the actual Ryu source logarithm expressions")
    factors = {"mulByLog2Log10": tuple(map(int, log2.groups())),
               "mulByLog10Log2": tuple(map(int, log10[0]))}
    data = json.loads((HERE / "ryu-log-vectors.json").read_text())
    require(data["schema"] == "goose.numeric-ryu-log-vectors/1", "unsupported Ryu logarithm vectors")
    require(len(data["cases"]) == 4202, "incomplete original Ryu logarithm input ranges")
    counts = Counter()
    for case in data["cases"]:
        x = case["x"]
        if case["family"] == "mulByLog2Log10":
            exact = len(str(1 << x)) - 1 if x >= 0 else -len(str(1 << -x))
        else:
            require(case["family"] == "mulByLog10Log2", "unknown logarithm vector family")
            exact = (10 ** x).bit_length() - 1 if x >= 0 else -(10 ** -x).bit_length()
        multiplier, shift = factors[case["family"]]
        require(case["expected"] == exact == (x * multiplier) >> shift,
                f"Ryu logarithm arithmetic differs: {case}")
        counts[case["family"]] += 1
    require(counts == {"mulByLog2Log10": 3201, "mulByLog10Log2": 1001},
            "original Ryu logarithm loop coverage differs")
    return {"id": "numeric.ryu-log-constant-vectors", "status": "passed", "cases": 4202,
            "scope": "Source-bound integer expression equivalence to expanded upstream loops; not native compiler arithmetic proof."}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    compiler = args.goose.resolve()
    out = args.out.resolve()
    lock_path = HERE / "lock.json"
    vectors_path = HERE / "vectors.json"
    probe = HERE / "probe.goose"
    build_dir = out.parent / (out.stem + "-numeric-build")
    generated_probe = build_dir / "probe.goose"
    native = generated_probe.with_suffix("")
    lock = json.loads(lock_path.read_text())
    require(lock["schema"] == "goose.source-attribution/1", "unsupported attribution schema")
    pins = {}
    local_paths = {Path(__file__).resolve(), probe, lock_path}
    for component in lock["components"]:
        for entry in component["upstream"] + component["preserved_vectors"]:
            pins[entry["path"]] = entry["sha256"]
        for entry in component["local_files"]:
            local_paths.add(ROOT / entry["path"])
    for entry in lock["licenses"]:
        pins[entry["path"]] = entry["sha256"]
    for entry in lock["upstream_file_inventory"] + lock["revision_evidence"]:
        if entry["path"] in pins:
            require(pins[entry["path"]] == entry["sha256"], "conflicting preserved source pins")
        pins[entry["path"]] = entry["sha256"]
    local_paths.add(vectors_path)
    require(out not in local_paths and out != native and out != compiler
            and out not in {ROOT / path for path in pins}
            and not out.is_relative_to(ROOT / "source-attribution"),
            "--out must not overwrite source-attribution inputs")
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps({"schema": "goose.numeric-source-conformance/1",
                               "status": "incomplete", "passed": False}) + "\n")
    for path, expected in pins.items():
        require(sha256(ROOT / path) == expected, "preserved upstream pin differs: " + path)
    vectors = json.loads(vectors_path.read_text())
    require(vectors["schema"] == "goose.numeric-upstream-vectors/1", "unsupported vector schema")
    require(vectors["upstream_revision"] == lock["go_revision"], "vector revision differs")
    for source in vectors["source_files"]:
        require(pins[source["path"]] == source["sha256"], "vector source pin differs")
    local_hashes = {str(path.relative_to(ROOT)): sha256(path) for path in sorted(local_paths)}
    report = {"schema": "goose.numeric-source-conformance/1", "status": "incomplete", "passed": False,
              "compiler": {"path": str(compiler), "sha256": sha256(compiler)},
              "source_sha256": local_hashes, "preserved_sha256": pins,
              "commands": [], "checks": []}
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    report["checks"].append(check_tables())
    report["checks"].append(check_logarithms())
    requests = []
    comparisons = []
    for group in ("parse", "testfp"):
        for case in vectors[group]:
            if "expected" in case:
                requests.append(f"{case['width']} {case['input']}\n")
                comparisons.append((case, "bits"))
    for case in vectors["format"]:
        if case["applicability"] == "shortest-decimal":
            requests.append(f"{case['width']} #{case['bits']}\n")
            comparisons.append((case, "decimal"))
    require(bool(comparisons), "no applicable upstream numeric vectors")
    build_dir.mkdir(parents=True, exist_ok=True)
    template = probe.read_text()
    relative_import = 'import goose_wire from "../../goose_wire";'
    require(template.count(relative_import) == 1, "probe template import differs")
    generated_probe.write_text(template.replace(
        relative_import, f'import goose_wire from {json.dumps(str(ROOT / "goose_wire"))};'))
    generated_hash = sha256(generated_probe)
    report["probe_template"] = {"path": str(probe), "sha256": local_hashes[str(probe.relative_to(ROOT))]}
    report["generated_probe"] = {"path": str(generated_probe), "sha256": generated_hash}

    def run(command, *, input_text=None):
        record = {"argv": command, "cwd": str(ROOT)}
        report["commands"].append(record)
        out.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
        completed = subprocess.run(command, cwd=ROOT, input=input_text, text=True,
                                   capture_output=True, check=False, timeout=180)
        record.update(returncode=completed.returncode, stdout=completed.stdout, stderr=completed.stderr)
        out.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
        completed.check_returncode()
        return completed

    build = [str(compiler), "build", str(generated_probe)]
    run(build)
    native_hash = sha256(native)
    execute = [str(native)]
    request_text = "".join(requests)
    result = run(execute, input_text=request_text)
    results = result.stdout.splitlines()
    require(len(results) == len(comparisons), "native vector result count differs")
    counts = Counter()
    for (case, kind), actual in zip(comparisons, results):
        expected = case["expected"] if kind == "bits" else case["upstream_output"]
        matches = actual == expected if kind == "bits" else decimal_key(actual) == decimal_key(expected)
        require(matches, f"{case['id']}: native {actual!r}, upstream {expected!r}")
        counts[case["applicability"]] += 1
    for path, expected in local_hashes.items():
        require(sha256(ROOT / path) == expected, "local source changed during native conformance: " + path)
    for path, expected in pins.items():
        require(sha256(ROOT / path) == expected, "preserved source changed during native conformance: " + path)
    require(sha256(compiler) == report["compiler"]["sha256"], "compiler changed during conformance")
    require(sha256(generated_probe) == generated_hash, "generated probe changed during conformance")
    require(sha256(native) == native_hash, "native probe changed during conformance")
    report["checks"].append({"id": "numeric.preserved-upstream-native-vectors", "status": "passed",
                             "cases": len(comparisons), "families": dict(counts),
                             "requests_sha256": hashlib.sha256(request_text.encode()).hexdigest(),
                             "stdout_sha256": hashlib.sha256(result.stdout.encode()).hexdigest(),
                             "stderr": result.stderr, "native_sha256": sha256(native)})
    report["preserved_cases"] = {group: len(vectors[group]) for group in ("parse", "format", "testfp")}
    report["not_executed"] = {
        "go_only_syntax": "Go hexadecimal, nonfinite, leading-plus, underscores and malformed tokens are preserved but are not the strict JSON parser language.",
        "fixed_precision_or_nondecimal": "The serializer exposes shortest decimal formatting, not Go's arbitrary fixed-precision, hexadecimal or binary formatting API.",
        "upstream_random_loops": "Full original test files are preserved; their random loops are not executed by this runner.",
        "external_oracles": "The MPFR, shortestness and direct limb oracle commands in lock.json are separate checks, not implied by this result."}
    report.update(status="passed", passed=True)
    out.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print(f"Numeric source conformance: {len(comparisons)} native vector comparisons; {out}")


if __name__ == "__main__":
    main()
