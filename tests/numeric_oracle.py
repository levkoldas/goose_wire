#!/usr/bin/env python3
"""Compare the native number_test --oracle protocol with target-precision MPFR.

Example (after building goose_wire/number_test.goose as ./number_test):
    python3 tests/numeric_oracle.py --command ./number_test --oracle

No Python binary64 intermediate is used for binary32 expectations. MPFR is
configured for the target's precision/exponent range; mpfr_subnormalize uses
strtofr's ternary rounding result to avoid double rounding at subnormal bounds.
Missing MPFR is reported as an unavailable prerequisite (exit status 77).
"""

import argparse
import ctypes
import ctypes.util
from fractions import Fraction
import random
import struct
import subprocess
import sys


class MPFRValue(ctypes.Structure):
    _fields_ = [
        ("precision", ctypes.c_long),
        ("sign", ctypes.c_int),
        ("exponent", ctypes.c_long),
        ("limbs", ctypes.POINTER(ctypes.c_ulong)),
    ]


class MPFROracle:
    def __init__(self, path):
        self.lib = ctypes.CDLL(path)
        pointer = ctypes.POINTER(MPFRValue)
        signatures = {
            "mpfr_init2": ([pointer, ctypes.c_long], None),
            "mpfr_clear": ([pointer], None),
            "mpfr_strtofr": ([pointer, ctypes.c_char_p, ctypes.POINTER(ctypes.c_char_p), ctypes.c_int, ctypes.c_int], ctypes.c_int),
            "mpfr_subnormalize": ([pointer, ctypes.c_int, ctypes.c_int], ctypes.c_int),
            "mpfr_get_flt": ([pointer, ctypes.c_int], ctypes.c_float),
            "mpfr_get_d": ([pointer, ctypes.c_int], ctypes.c_double),
            "mpfr_inf_p": ([pointer], ctypes.c_int),
            "mpfr_get_emin": ([], ctypes.c_long),
            "mpfr_get_emax": ([], ctypes.c_long),
            "mpfr_set_emin": ([ctypes.c_long], ctypes.c_int),
            "mpfr_set_emax": ([ctypes.c_long], ctypes.c_int),
        }
        for name, (arguments, result) in signatures.items():
            function = getattr(self.lib, name)
            function.argtypes = arguments
            function.restype = result

    def bits(self, width, text):
        precision, emin, emax = (24, -148, 128) if width == 32 else (53, -1073, 1024)
        lib = self.lib
        old_emin, old_emax = lib.mpfr_get_emin(), lib.mpfr_get_emax()
        value = MPFRValue()
        lib.mpfr_init2(ctypes.byref(value), precision)
        try:
            if lib.mpfr_set_emin(emin) or lib.mpfr_set_emax(emax):
                raise RuntimeError("MPFR cannot represent the requested exponent range")
            end = ctypes.c_char_p()
            encoded = text.encode("ascii")
            ternary = lib.mpfr_strtofr(ctypes.byref(value), encoded, ctypes.byref(end), 10, 0)
            if end.value != b"":
                raise ValueError(f"MPFR did not consume {text!r}")
            lib.mpfr_subnormalize(ctypes.byref(value), ternary, 0)
            if lib.mpfr_inf_p(ctypes.byref(value)):
                return "Range"
            if width == 32:
                return str(struct.unpack("<I", struct.pack("<f", lib.mpfr_get_flt(ctypes.byref(value), 0)))[0])
            return str(struct.unpack("<Q", struct.pack("<d", lib.mpfr_get_d(ctypes.byref(value), 0)))[0])
        finally:
            lib.mpfr_clear(ctypes.byref(value))
            if lib.mpfr_set_emin(old_emin) or lib.mpfr_set_emax(old_emax):
                raise RuntimeError("MPFR exponent range restoration failed")


def decimal(value):
    """Exact finite decimal for a binary rational, without float conversion."""
    if value < 0:
        return "-" + decimal(-value)
    denominator = value.denominator
    places = denominator.bit_length() - 1
    if denominator != 1 << places:
        raise ValueError("fixture denominator is not a power of two")
    digits = str(value.numerator * 5**places)
    if places == 0:
        return digits
    digits = digits.zfill(places + 1)
    return digits[:-places] + "." + digits[-places:]


def binary_value(width, bits):
    fraction_bits, bias, minimum = (23, 127, -149) if width == 32 else (52, 1023, -1074)
    exponent = bits >> fraction_bits
    mantissa = bits & ((1 << fraction_bits) - 1)
    if exponent:
        mantissa |= 1 << fraction_bits
    power = exponent - bias - fraction_bits if exponent else minimum
    return Fraction(mantissa << power) if power >= 0 else Fraction(mantissa, 1 << -power)


def fixtures(count):
    rng = random.Random(0x474F4F5345)
    for width in (32, 64):
        fraction_bits, maximum = (23, 0x7F7FFFFF) if width == 32 else (52, 0x7FEFFFFFFFFFFFFF)
        for text in ("0", "-0", "-0.000e999999999999999999999", "1e-999999", "-1e-999999", "1e999999", "0.1"):
            yield width, text
        # Default and explicitly enlarged maximum-length tokens force quadratic
        # digit accumulation/power construction, without trailing-zero collapse.
        for length, digits in ((1024, 1018), (4096, 4090)):
            text = "1" * digits + "e-" + str(digits - 1)
            assert len(text) == length
            yield width, text
        # Short non-Clinger mantissas exercise f32's own 25-to-24-bit product
        # rounding rather than a binary64 cast; the final value is the historic
        # normal-boundary regression from Go go1.23.4 src/strconv/ftoa_test.go.
        for text in ("16777219", "123456789e-17", "9007199254740995", "1.23456789e-35", "2.2250738585072012e-308"):
            yield width, text
        points = {0, 1, (1 << fraction_bits) - 1, 1 << fraction_bits, maximum - 1, maximum}
        # Every representable binade boundary, and randomized significands.
        exponent_count = 254 if width == 32 else 2046
        for exponent in range(1, exponent_count + 1, max(1, exponent_count // 32)):
            points.add(exponent << fraction_bits)
        points.update(rng.randrange(maximum + 1) for _ in range(count))
        for bits in sorted(points):
            lower = binary_value(width, bits)
            upper = binary_value(width, bits + 1) if bits < maximum else Fraction(1 << (128 if width == 32 else 1024))
            midpoint = (lower + upper) / 2
            # The perturbation is far below a binary64 ulp for f32 midpoints.
            epsilon = (upper - lower) / (1 << 80)
            for exact in (lower, midpoint - epsilon, midpoint, midpoint + epsilon):
                text = decimal(exact)
                yield width, text
                yield width, "-" + text
        for _ in range(count):
            digits = str(rng.randrange(1, 10**rng.randrange(1, 100)))
            exponent = rng.randrange(-400, 350) if width == 64 else rng.randrange(-80, 60)
            yield width, digits + "e" + str(exponent)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mpfr", help="MPFR shared-library path (otherwise discovered)")
    parser.add_argument("--random", type=int, default=128, help="random samples per target, in addition to boundaries")
    parser.add_argument("--command", nargs=argparse.REMAINDER, required=True, help="native probe command, including --oracle")
    args = parser.parse_args()
    if not args.command or args.random < 0:
        parser.error("provide a probe command and a nonnegative sample count")
    library = args.mpfr or ctypes.util.find_library("mpfr")
    if not library:
        print("MPFR unavailable: install the MPFR shared library or use --mpfr", file=sys.stderr)
        return 77
    try:
        oracle = MPFROracle(library)
    except (OSError, AttributeError) as error:
        print(f"MPFR unavailable: {error}", file=sys.stderr)
        return 77
    samples = list(dict.fromkeys(fixtures(args.random)))
    expected = [oracle.bits(width, text) for width, text in samples]
    process = subprocess.run(args.command, input="".join(f"{width} {text}\n" for width, text in samples), text=True, capture_output=True)
    if process.returncode:
        sys.stderr.write(process.stderr)
        sys.stderr.write(process.stdout)
        raise RuntimeError(f"native probe exited with {process.returncode}")
    actual = process.stdout.splitlines()
    if len(actual) != len(samples):
        raise AssertionError(f"probe returned {len(actual)} lines for {len(samples)} samples")
    failures = []
    for sample, want, got in zip(samples, expected, actual):
        if want != got:
            failures.append(f"f{sample[0]} {sample[1]}: MPFR={want}, native={got}")
    if failures:
        raise AssertionError("\n".join(failures))
    print(f"MPFR target-precision oracle passed: {len(samples)} deterministic cases")
    return 0


if __name__ == "__main__":
    sys.exit(main())
