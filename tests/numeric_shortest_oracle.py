#!/usr/bin/env python3
"""Prove formatted f32/f64 output shortest using exact rational intervals.

Usage: python3 tests/numeric_shortest_oracle.py --command ./number_test --format-oracle
No float conversion, libc formatting, or production algorithm is an oracle.
For every smaller significant-digit count, intersect the exact IEEE rounding
interval with every relevant decimal lattice. An empty intersection proves
that no shorter significand can round to the input. Endpoint inclusion follows
round-to-nearest/ties-to-even, including the asymmetric binade boundary and
maximum-finite overflow boundary. Surrounding layout, sign and zero are tested
separately from the number of significant digits.
"""

import argparse
from decimal import Decimal
from fractions import Fraction
import random
import subprocess
import sys

from numeric_oracle import binary_value


def ten(power):
    return Fraction(10**power) if power >= 0 else Fraction(1, 10**-power)


def order(value):
    """Exact floor(log10(value)), for value > 0."""
    exponent = len(str(value.numerator)) - len(str(value.denominator))
    if value < ten(exponent):
        exponent -= 1
    return exponent


def integer_bounds(low, high, closed):
    lower = -(-low.numerator // low.denominator)
    upper = high.numerator // high.denominator
    if not closed:
        if low.denominator == 1:
            lower += 1
        if high.denominator == 1:
            upper -= 1
    return lower, upper


def prove(width, raw, text):
    sign = raw >> (width - 1)
    bits = raw & ((1 << (width - 1)) - 1)
    parsed = Decimal(text)
    if not parsed.is_finite() or parsed.is_signed() != bool(sign):
        raise AssertionError(f"sign/classification mismatch f{width} {raw}: {text}")
    if not bits:
        if parsed != 0:
            raise AssertionError(f"zero mismatch: {text}")
        return
    maximum = 0x7F7FFFFF if width == 32 else 0x7FEFFFFFFFFFFFFF
    value = binary_value(width, bits)
    previous = binary_value(width, bits - 1)
    following = binary_value(width, bits + 1) if bits < maximum else Fraction(1 << (128 if width == 32 else 1024))
    low, high = (previous + value) / 2, (value + following) / 2
    closed = bits % 2 == 0
    emitted = abs(Fraction(parsed))
    if not (low <= emitted <= high) or (not closed and emitted in (low, high)):
        raise AssertionError(f"not roundtripping f{width} {raw}: {text}")
    coefficient = list(parsed.as_tuple().digits)
    while coefficient and coefficient[0] == 0:
        coefficient.pop(0)
    while coefficient and coefficient[-1] == 0:
        coefficient.pop()
    count = len(coefficient)
    for shorter in range(1, count):
        # A k-digit decimal in [low, high] must have one of these orders;
        # orders can differ only where the interval crosses a power of ten.
        for exponent in range(order(low) - shorter + 1, order(high) - shorter + 2):
            scale = ten(exponent)
            first, last = integer_bounds(low / scale, high / scale, closed)
            first = max(first, 10**(shorter - 1))
            last = min(last, 10**shorter - 1)
            if first <= last:
                raise AssertionError(f"not shortest f{width} {raw}: {text}; shorter {first}e{exponent}")


def fixtures(count):
    rng = random.Random(0x525955)
    for width, fraction, maximum, exponent_count in ((32, 23, 0x7F7FFFFF, 254), (64, 52, 0x7FEFFFFFFFFFFFFF, 2046)):
        points = {0, 1, 2, (1 << fraction) - 1, 1 << fraction, maximum - 1, maximum}
        # Every normal binade and both neighbors, not only randomly selected
        # easy values. Decimal boundaries catch notation/digit carry cases.
        for exponent in range(1, exponent_count + 1):
            center = exponent << fraction
            points.update((center - 1, center, center + 1))
        points.update(rng.randrange(maximum + 1) for _ in range(count))
        for bits in sorted(points):
            yield width, bits
            yield width, bits | (1 << (width - 1))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--random", type=int, default=256)
    parser.add_argument("--command", nargs=argparse.REMAINDER, required=True)
    args = parser.parse_args()
    if not args.command or args.random < 0:
        parser.error("provide command and nonnegative random count")
    samples = list(fixtures(args.random))
    process = subprocess.run(args.command, input="".join(f"{width} {bits}\n" for width, bits in samples), text=True, capture_output=True)
    if process.returncode:
        sys.stderr.write(process.stderr)
        sys.stderr.write(process.stdout)
        raise RuntimeError(f"native formatter exited with {process.returncode}")
    lines = process.stdout.splitlines()
    if len(lines) != len(samples):
        raise AssertionError(f"formatter returned {len(lines)} lines for {len(samples)} samples")
    for (width, bits), text in zip(samples, lines):
        prove(width, bits, text)
    print(f"Exact interval shortestness proof passed: {len(samples)} signed f32/f64 cases")
    return 0


if __name__ == "__main__":
    sys.exit(main())
