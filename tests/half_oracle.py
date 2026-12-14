#!/usr/bin/env python3
"""Compare every binary16 pattern with Berkeley SoftFloat; NaN policies explicit."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import tempfile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", type=Path, default=Path("compiler/build/reproducible/goose"))
    parser.add_argument("--softfloat", type=Path, default=Path("fixtures/softfloat"))
    parser.add_argument("--output", type=Path, default=Path("artifacts/half-oracle.json"))
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    source = args.softfloat.resolve()
    build = source / "build/Linux-x86_64-GCC"
    commands = []

    def run(command):
        commands.append([str(item) for item in command])
        subprocess.run(command, check=True)

    with tempfile.TemporaryDirectory(prefix="goose-half-oracle-") as temporary:
        work = Path(temporary)
        native = root / "tests/half_patterns"
        oracle = work / "softfloat_half"
        native_bytes = work / "native.bin"
        reference_bytes = work / "reference.bin"
        run([str(args.goose.resolve()), "build", str(root / "tests/half_patterns.goose")])
        run(["make", "-C", str(build)])
        run(["cc", "-std=c11", "-O2", "-I", str(source / "source/include"),
             str(root / "tests/softfloat_half.c"), str(build / "softfloat.a"), "-o", str(oracle)])
        run([str(native), str(native_bytes)])
        run([str(oracle), str(reference_bytes)])
        actual = native_bytes.read_bytes()
        reference = reference_bytes.read_bytes()
        record = struct.Struct("<IQHB")
        assert len(actual) == len(reference) == 65536 * record.size
        for pattern in range(65536):
            a32, a64, a16, exact = record.unpack_from(actual, pattern * record.size)
            b32, b64, b16, reference_exact = record.unpack_from(reference, pattern * record.size)
            nan = (pattern & 0x7c00) == 0x7c00 and (pattern & 0x03ff) != 0
            if nan:
                # Goose widening retains signaling bits; SoftFloat quiets NaNs.
                # Compare sign/payload after applying that declared quieting only.
                assert (a32 | 0x00400000) == b32, (pattern, a32, b32)
                assert (a64 | 0x0008000000000000) == b64, (pattern, a64, b64)
                assert exact == reference_exact == 0
            else:
                assert (a32, a64, a16, exact) == (b32, b64, b16, reference_exact), (pattern, a32, a64, a16, exact, b32, b64, b16, reference_exact)
                assert a16 == pattern and exact == 1
        report = {"passed": True, "patterns": 65536,
                  "softfloat_revision": "07ebd29db0cfb55723a79fbbffe99103ef38e305",
                  "nan_policy": "compare sign and payload after oracle quieting; exact-narrow rejects NaN",
                  "native_sha256": hashlib.sha256(actual).hexdigest(),
                  "reference_sha256": hashlib.sha256(reference).hexdigest(), "commands": commands}
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print("SoftFloat binary16 oracle passed: 65536 patterns, exact widening and representable narrowing")


if __name__ == "__main__":
    main()
