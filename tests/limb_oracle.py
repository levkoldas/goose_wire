#!/usr/bin/env python3
"""Native UInt128/Int128 and numeric-limb differential proof against Python bigint.

Run once after all changes land:
  python3 tests/limb_oracle.py --goose compiler/build/reproducible/goose --output artifacts/limb-oracle.json
  python3 tests/limb_oracle.py --goose compiler/build/reproducible/goose --sanitize --cc clang --output artifacts/limb-oracle-sanitized.json

Sanitizer mode follows fuzz/build.py's Linux standalone-C recipe, compiling the
actual native operations and embedded runtime with Clang ASan and UBSan. It
runs the identical complete corpus; sanitizer diagnostics or any differential
mismatch fail. Generated C and instrumented executable remain beside the report
in limb-sanitizer-build/ as hash-bound evidence, not a substitute implementation.

Builds the real Goose driver, sends deterministic raw operands, and compares
EVERY returned field with an independently computed Python arbitrary-precision
result. Decimal inputs/outputs and wire bytes are tested independently, not just
roundtripped. Failed or interrupted checks cannot produce a passing report.
Algorithm-D tests obey its production preconditions: nonzero divisor,
canonical operands, quotient < 2**54. Remainder/divisor normalization is checked
explicitly, including the no-division dividend-smaller-than-divisor case.
"""

import argparse
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import shutil
import subprocess
import sys

MASK64 = (1 << 64) - 1
MASK128 = (1 << 128) - 1
MIN128 = -(1 << 127)
MAX128 = (1 << 127) - 1
SEED = 0x4C494D4250524F4F


def signed(value):
    return value if value < 1 << 127 else value - (1 << 128)


def checked(value, valid=True):
    value = (value & MASK128) if valid else 0
    return [int(valid), value & MASK64, value >> 64]


def limited(value, signed_result):
    low, high = (MIN128, MAX128) if signed_result else (0, MASK128)
    return checked(value, low <= value <= high)


def words(value, minimum=0):
    count = max(minimum, (value.bit_length() + 31) // 32)
    return [count] + [(value >> (32 * index)) & 0xFFFFFFFF for index in range(count)]


def bounds(value):
    result = []
    for width in (8, 16, 32, 64):
        for signed_result in (False, True):
            low, high = (-(1 << (width - 1)), (1 << (width - 1)) - 1) if signed_result else (0, (1 << width) - 1)
            valid = low <= value <= high
            result.extend((int(valid), value if valid else 0))
    return result


def corpus(random_count, max_bits, max_cases):
    rng = random.Random(SEED)
    samples = []

    def add(op, a, b=0, n=0, expected=None, raw=False):
        if len(samples) >= max_cases:
            raise ValueError(f"corpus exceeds --max-cases {max_cases}")
        left = a if raw else format(a, "x")
        right = b if raw else format(b, "x")
        request = f"{op} {left} {right} {n}"
        assert expected is not None
        response = expected if isinstance(expected, str) else " ".join(map(str, expected))
        samples.append((op, request, response))

    edges = {0, 1, 2, MASK128, MASK128 - 1, MASK128 // 10, MASK128 // 10 + 1,
             MAX128 // 10, MAX128 // 10 + 1, (-((-MIN128) // 10)) & MASK128,
             (-((-MIN128) // 10) - 1) & MASK128}
    for bit in (7, 8, 15, 16, 31, 32, 63, 64, 95, 96, 127):
        for value in ((1 << bit) - 1, 1 << bit, (1 << bit) + 1):
            edges.add(value)
            edges.add((-value) & MASK128)
    ordered = sorted(edges)
    values = ordered + [rng.getrandbits(128) for _ in range(random_count)]
    pairs = [(a, b) for a in ordered for b in ordered]
    pairs.extend((rng.getrandbits(128), rng.getrandbits(128)) for _ in range(random_count))
    for a, b in pairs:
        sa, sb = signed(a), signed(b)
        add("uadd", a, b, expected=limited(a + b, False))
        add("usub", a, b, expected=limited(a - b, False))
        add("sadd", a, b, expected=limited(sa + sb, True))
        add("ssub", a, b, expected=limited(sa - sb, True))
        add("carry", a, b, expected=[int(a + b > MASK128), (a + b) & MASK64, ((a + b) >> 64) & MASK64])
        add("ucmp", a, b, expected=[(a > b) - (a < b)])
        add("scmp", a, b, expected=[(sa > sb) - (sa < sb)])
        add("wide", a, b, expected=checked((a & MASK64) * (b & MASK64)))
    for a in values:
        sa = signed(a)
        quotient = abs(sa) // 10
        if sa < 0:
            quotient = -quotient
        add("umul10", a, expected=limited(a * 10, False))
        add("smul10", a, expected=limited(sa * 10, True))
        add("udiv10", a, expected=checked(a // 10) + [a % 10])
        add("sdiv10", a, expected=checked(quotient) + [sa - 10 * quotient])
        add("sneg", a, expected=limited(-sa, True))
        add("negatebits", a, expected=checked(-a))
        add("magnitude", a, expected=checked(abs(sa)))
        add("signed", a, expected=checked(a, a <= MAX128))
        add("unsigned", a, expected=checked(sa, sa >= 0))
        add("zigenc", a, expected=checked(2 * sa if sa >= 0 else -2 * sa - 1))
        add("zigdec", a, expected=checked(a // 2 if not a & 1 else -(a // 2) - 1))
        add("ufrom", a, expected=checked(a & MASK64))
        low = a & MASK64
        add("sfrom", a, expected=checked(low if low < 1 << 63 else low - (1 << 64)))
        add("ubounds", a, expected=bounds(a))
        add("sbounds", a, expected=bounds(sa))
        add("formatu", a, expected=str(a))
        add("formats", a, expected=str(sa))
        add("parseu", str(a), "0", expected=checked(a), raw=True)
        add("parses", str(sa), "0", expected=checked(sa), raw=True)
        for negative in (0, 1):
            add("signedmag", a, n=negative, expected=limited(-a if negative else a, True))
        for op, endian in (("writeule", "little"), ("writeube", "big"), ("writeile", "little"), ("writeibe", "big")):
            add(op, a, expected=list(a.to_bytes(16, endian)))
    for a in ordered + values[len(ordered):len(ordered) + min(random_count, 32)]:
        for count in (0, 1, 31, 32, 63, 64, 65, 95, 96, 127, 128, 129, 255, 0xFFFFFFFF):
            left = (a << count) & MASK128 if count < 128 else 0
            add("ushl", a, n=count, expected=checked(left))
            add("sshl", a, n=count, expected=checked(left))
            add("ushr", a, n=count, expected=checked(a >> count if count < 128 else 0))
            sa = signed(a)
            add("sshr", a, n=count, expected=checked(sa >> count if count < 128 else (-1 if sa < 0 else 0)))
    tokens = ["", "+", "-", "+1", "1x", "--1", "00", "-0", "000123", "0x10", "1.0",
              str(MASK128), str(MASK128 + 1), str(MAX128), str(MAX128 + 1), str(MIN128), str(MIN128 - 1), "9" * 128]
    for token in tokens:
        for op in ("parseu", "parses"):
            negative = token.startswith("-") and op == "parses"
            digits = token[1:] if negative else token
            valid = bool(digits) and all("0" <= c <= "9" for c in digits)
            value = int(digits) * (-1 if negative else 1) if valid else 0
            low, high = (MIN128, MAX128) if op == "parses" else (0, MASK128)
            add(op, token or "_", "0", expected=checked(value, valid and low <= value <= high), raw=True)
    # Every byte field length near the required 16-byte boundary, both signs,
    # negative/out-of-range positions and an exact trailing-byte offset.
    for length in (0, 1, 7, 8, 15, 16, 17, 31, 32):
        data = bytes(rng.randrange(256) for _ in range(length))
        for offset in (-1, 0, 1, 8, 16, 0x7FFFFFFF):
            for op, endian in (("readule", "little"), ("readube", "big"), ("readile", "little"), ("readibe", "big")):
                valid = 0 <= offset <= length - 16
                value = int.from_bytes(data[offset:offset + 16], endian) if valid else 0
                add(op, data.hex() or "_", "0", n=offset & 0xFFFFFFFF, expected=checked(value, valid), raw=True)

    limb_values = {0, 1, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 1 << 32, (1 << 64) - 1}
    for bits in (min(max_bits, n) for n in (65, 96, 127, 128, 255, 256, 511, 512, 1023, 1024, 2048, 4096)):
        limb_values.update(((1 << bits) - 1, 1 << (bits - 1), (1 << (bits - 1)) + 1))
    limb_values.update(rng.getrandbits(rng.randrange(1, max_bits + 1)) for _ in range(random_count))
    for value in sorted(limb_values):
        length = (value.bit_length() + 31) // 32
        add("lbits", value, expected=[value.bit_length()])
        add("lcopy", value, expected=words(value))
        add("ltrim", value, n=128, expected=words(value))
        for factor, extra in ((0, 0), (0, 0xFFFFFFFF), (1, 0), (10, 9), (0xFFFFFFFF, 0xFFFFFFFF)):
            add("lmul", value, factor, extra, words(value * factor + extra, length))
        for power in (0, 1, 12, 13, 14, 27, 128, 1024):
            add("lpower5", value, n=power, expected=words(value * 5**power))
        for power in (0, 1, 31, 32, 33, 63, 64, 127, 4096):
            add("lshift", value, n=power, expected=words(value << power))
        other = rng.getrandbits(max(1, value.bit_length()))
        for left, right in ((value, value), (value, other), (other, value)):
            add("lcmp", left, right, expected=[(left > right) - (left < right)])

    def division(dividend, divisor):
        quotient, remainder = divmod(dividend, divisor)
        assert quotient < 1 << 54
        # Algorithm D normalizes only when dividend >= divisor. Check the
        # actual native remainder and divisor, not a Python roundtrip identity.
        normalization = (32 - divisor.bit_length() % 32) % 32 if dividend >= divisor else 0
        add("ldiv", dividend, divisor, expected=[quotient] + words(remainder << normalization) + words(divisor << normalization))

    divisors = {1, 2, 3, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 1 << 32, (1 << 32) + 1,
                (1 << 64) - 1, (1 << 64) + 1, (1 << 95) + 1, (1 << 96) - 1}
    # Every normalization count (0..31), with near-zero/maximal low limbs.
    for leading in range(32):
        for low in (0, 1, 0xFFFFFFFF):
            divisors.add(((1 << leading) << 64) | low)
    divisors.update(rng.getrandbits(rng.randrange(1, max(2, max_bits - 54))) | 1 for _ in range(random_count))
    for divisor in sorted(divisors):
        for quotient in (0, 1, 2, 0xFFFFFFFF, 1 << 32, (1 << 53) - 1):
            for remainder in sorted({0, min(1, divisor - 1), divisor // 2, divisor - 1}):
                division(divisor * quotient + remainder, divisor)
    # D3's two-leading-word estimate is exact here while the third word makes
    # it one too high, forcing D6's subtract-borrow/add-back correction.
    for top in (1, 0x40000000, 0x80000000, 0xFFFFFFFF):
        divisor = (top << 64) | 1
        division(2 * divisor - 1, divisor)
        division(3 * divisor - 1, divisor)
    return samples


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", type=Path, default=Path("compiler/build/reproducible/goose"))
    parser.add_argument("--output", type=Path, default=Path("artifacts/limb-oracle.json"))
    parser.add_argument("--sanitize", action="store_true", help="Linux: compile real generated C with Clang ASan+UBSan and run the full corpus")
    parser.add_argument("--cc", default="clang", help="Clang executable for --sanitize, not shell flags")
    parser.add_argument("--random", type=int, default=128, help="deterministic generated samples per family, 0..2048")
    parser.add_argument("--max-limb-bits", type=int, default=4096, help="maximum input limb magnitude width, 128..4096")
    parser.add_argument("--max-cases", type=int, default=150000, help="hard corpus-size admission, 1..250000")
    parser.add_argument("--timeout", type=int, default=180, help="per-process deadline in seconds, 1..3600")
    args = parser.parse_args()
    if not (0 <= args.random <= 2048 and 128 <= args.max_limb_bits <= 4096 and 1 <= args.max_cases <= 250000 and 1 <= args.timeout <= 3600):
        parser.error("controls exceed documented bounds")
    root = Path(__file__).resolve().parent.parent
    compiler = args.goose.resolve()
    native_source = root / "tests/limb_oracle.goose"
    native = native_source.with_suffix("")
    sources = [Path(__file__).resolve(), native_source, root / "goose_wire/integer.goose", root / "goose_wire/numeric_limb.goose", root / "goose_wire/workspace.goose", root / "compiler/stdlib/std.goose", root / "compiler/stdlib/binary.goose"]
    hashes = {str(path.relative_to(root)): sha256(path) for path in sources}
    compiler_hash = sha256(compiler)
    try:
        samples = corpus(args.random, args.max_limb_bits, args.max_cases)
    except ValueError as error:
        parser.error(str(error))
    requests = "".join(request + "\n" for _, request, _ in samples)
    commands = [[str(compiler), "build", str(native_source)], [str(native)]]
    cc = None
    cc_hash = None
    cc_version = None
    cc_version_command = None
    generated = None
    generated_hash = None
    flags = []
    runtime_environment = None
    if args.sanitize:
        if platform.system() != "Linux":
            parser.error("--sanitize uses the verified Linux standalone-C linker recipe")
        resolved_cc = shutil.which(args.cc)
        if resolved_cc is None:
            parser.error("Clang executable not found: " + args.cc)
        cc = Path(resolved_cc).resolve()
        cc_hash = sha256(cc)
        cc_version_command = [str(cc), "--version"]
        cc_version = subprocess.check_output(cc_version_command, text=True, timeout=args.timeout)
        if "clang" not in cc_version.lower():
            parser.error("--sanitize requires Clang")
        build = args.output.resolve().parent / "limb-sanitizer-build"
        build.mkdir(parents=True, exist_ok=True)
        generated, native = build / "limb_oracle.c", build / "limb_oracle"
        # Goose references can point to packed fields. Reject a stronger C
        # alignment requirement even when the sampled addresses happen to fit.
        flags = ["-std=c11", "-O1", "-g", "-fno-omit-frame-pointer", "-Werror=align-mismatch",
                 "-fsanitize=address,undefined", "-fno-sanitize-recover=all"]
        commands = [
            [str(compiler), "-o", str(generated), str(native_source),
             "--standalone", "--debug", "--no-bce", "-O0"],
            [str(cc), *flags, str(generated), "-o", str(native), "-lm", "-pthread", "-ldl"],
            [str(native)],
        ]
        # Do not inherit options that can suppress sanitizer checks. This is the
        # entire native-child environment, recorded verbatim in the report.
        runtime_environment = {"PATH": os.environ.get("PATH", os.defpath), "LC_ALL": "C",
                               "ASAN_OPTIONS": "detect_leaks=1", "UBSAN_OPTIONS": "halt_on_error=1"}
    proof_ids = ["limb.independent-bigint-oracle"]
    if args.sanitize:
        proof_ids.append("limb.ubsan-no-overflow")
    if args.output.resolve() in sources + [compiler, native]:
        parser.error("--output must not overwrite an oracle input or executable")
    args.output.parent.mkdir(parents=True, exist_ok=True)
    # Invalidate any previous pass before launching the current native check.
    # Failures propagate normally; the incomplete report never claims success.
    args.output.write_text(json.dumps({
        "requirement_id": "limb.independent-bigint-oracle", "passed": False,
        "status": "incomplete", "compiler_sha256": compiler_hash,
        "proof_ids": proof_ids, "sanitizer": args.sanitize,
        "c_compiler_path": str(cc) if cc else None, "c_compiler_sha256": cc_hash,
        "c_compiler_flags": flags, "runtime_environment": runtime_environment,
        "driver_source_sha256": hashes["tests/limb_oracle.goose"],
        "source_sha256": hashes, "commands": commands,
    }, indent=2, sort_keys=True) + "\n")
    for command in commands[:-1]:
        subprocess.run(command, cwd=root, check=True, timeout=args.timeout)
    if generated is not None:
        generated_hash = sha256(generated)
    native_hash = sha256(native)
    process = subprocess.run(commands[-1], cwd=root, input=requests, text=True, capture_output=True,
                             timeout=args.timeout, env=runtime_environment)
    if process.returncode:
        sys.stderr.write(process.stderr)
        sys.stderr.write(process.stdout)
        raise RuntimeError(f"native limb oracle exited with {process.returncode}")
    if args.sanitize and process.stderr:
        sys.stderr.write(process.stderr)
        raise RuntimeError("sanitized limb oracle emitted unexpected diagnostics")
    actual = process.stdout.splitlines()
    if len(actual) != len(samples):
        raise AssertionError(f"driver emitted {len(actual)} lines for {len(samples)} requests")
    for index, ((operation, request, expected), result) in enumerate(zip(samples, actual)):
        if result != expected:
            raise AssertionError(f"case {index} {operation}: {request}\nPython bigint: {expected}\nnative Goose: {result}")
    for path in sources:
        if sha256(path) != hashes[str(path.relative_to(root))]:
            raise RuntimeError(f"source changed during oracle: {path}")
    if sha256(compiler) != compiler_hash or sha256(native) != native_hash:
        raise RuntimeError("compiler or native driver changed during oracle")
    if cc is not None and sha256(cc) != cc_hash:
        raise RuntimeError("Clang executable changed during oracle")
    if generated is not None and sha256(generated) != generated_hash:
        raise RuntimeError("generated instrumented C changed during oracle")
    expected_bytes = "".join(expected + "\n" for _, _, expected in samples).encode()
    actual_bytes = process.stdout.encode()
    report = {
        "requirement_id": "limb.independent-bigint-oracle", "passed": True,
        "proof_ids": proof_ids, "sanitizer": args.sanitize,
        "sanitizers": ["address", "undefined"] if args.sanitize else [],
        "sanitizer_diagnostics": process.stderr if args.sanitize else None,
        "c_compiler_path": str(cc) if cc else None, "c_compiler_sha256": cc_hash,
        "c_compiler_version": cc_version, "c_compiler_version_command": cc_version_command,
        "c_compiler_flags": flags, "build_environment": "inherited; explicit C flags only",
        "runtime_environment": runtime_environment if args.sanitize else "inherited",
        "generated_c_path": str(generated) if generated else None,
        "generated_c_sha256": generated_hash, "driver_binary_path": str(native),
        "oracle": "Python arbitrary-precision integers; direct native result comparison",
        "seed": SEED, "cases": len(samples), "operations": dict(sorted(Counter(op for op, _, _ in samples).items())),
        "controls": {"random": args.random, "max_limb_bits": args.max_limb_bits, "max_cases": args.max_cases, "timeout_seconds": args.timeout},
        "compiler_path": str(compiler), "compiler_sha256": compiler_hash,
        "driver_source_sha256": hashes["tests/limb_oracle.goose"], "driver_binary_sha256": native_hash,
        "python_driver_sha256": hashes["tests/limb_oracle.py"], "source_sha256": hashes,
        "requests_sha256": hashlib.sha256(requests.encode()).hexdigest(),
        "expected_sha256": hashlib.sha256(expected_bytes).hexdigest(), "actual_sha256": hashlib.sha256(actual_bytes).hexdigest(),
        "commands": commands,
        "scope": {"integer": "checked unsigned/signed add, subtract, negate, mul10, div10/remainder, carry, compare, shifts, magnitudes, ZigZag, decimal, narrowing, wire bytes and read bounds",
                  "numeric_limb": "mul/add, powers of five, shifts, bit lengths, compare, copy, trim, normalized Algorithm D quotient/remainder/divisor",
                  "division_preconditions": "canonical unsigned limbs, nonzero divisor, quotient below 2**54; no unsupported general 128-by-128 multiplication/division API claimed"},
    }
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print(f"Independent bigint oracle passed: {len(samples)} cases across {len(report['operations'])} native operations; {args.output}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
