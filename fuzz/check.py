#!/usr/bin/env python3
"""Consumer checks for the native coverage bridge, properties and reducer.

Uses the supplied executable; never builds or changes the serialization library.
The one intentionally invalid C syntax check proves compiler diagnostics cannot
be mistaken for a reducible native assertion.
"""
import argparse
import json
import os
from pathlib import Path
from types import SimpleNamespace
import subprocess
import tempfile
import random
from collections import Counter

from run import (Coverage, case, decimal_seeds, exact_seed_cases, failure_signature,
                 observe, property_cases, reduce_failure, valid_outcome)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--exe", type=Path, required=True)
    parser.add_argument("--cc", default="clang")
    args = parser.parse_args()
    exe = args.exe.resolve()
    budget = SimpleNamespace(timeout=5, minimize_attempts=128, minimize_seconds=30)
    with tempfile.TemporaryDirectory(prefix="goose_wire-fuzz-check-") as tmp:
        directory = Path(tmp)
        payload, controls = directory / "payload", directory / "controls"
        coverage = Coverage(directory / "coverage")
        environment = dict(os.environ, GOOSE_FUZZ_COVERAGE=str(coverage.path))
        feedback = []
        try:
            # These exercise real scalar/container parser and numeric paths in
            # different native functions, not Python line-coverage proxies.
            entries = [case("json", b"null", expected="accept"),
                       case("json", b"[1]", expected="accept"),
                       case("cbor", b"\x81\x01", b"\x01\xff", "accept"),
                       case("msgpack", b"\x91\x01", b"\x01\xff", "accept"),
                       case("postcard", b"\x01\x01", b"\x01\xff", "accept"),
                       case("numeric", (1).to_bytes(8, "little")),
                       case("numeric", (0x7FEFFFFFFFFFFFFF).to_bytes(8, "little"))]
            for entry in entries:
                coverage.reset()
                observed = observe(exe, entry, payload, controls, budget.timeout, environment)
                if not valid_outcome(entry, observed):
                    raise AssertionError(f"native case failed: {entry!r}, {observed!r}")
                native = coverage.collect()
                if native["new_edges"] == 0:
                    raise AssertionError(f"no new native edges for {entry!r}")
                feedback.append(native)
            properties = list(property_cases(random.Random(20261115), 4))
            properties += [case("field-matcher", bytes((scenario, 63, 255))) for scenario in range(5)]
            properties += [case("untagged", bytes(range(33))), case("limb", b"\xff" * 9)]
            properties += list(decimal_seeds())
            properties += [case("decimal", b"1.000000059604644775390625000000000000000001")]
            properties += [entry for entry in exact_seed_cases(parser) if entry["kind"] == "exact"]
            for kind, data in (("json", b"[1,]"), ("cbor", b"\xff"), ("msgpack", b"\xc1"),
                               ("postcard-u16", b"\x80"), ("postcard-unit", b"\x00")):
                properties.append(case(kind, data, b"\x01\xff", "reject"))
            properties += [case("postcard-unit", b"", b"\x01", "accept"),
                           case("postcard-u16", b"\x80\x00", b"\x01", "accept")]
            for entry in properties:
                observed = observe(exe, entry, payload, controls, budget.timeout, environment)
                if not valid_outcome(entry, observed):
                    raise AssertionError(f"native consumer assertion failed: {entry!r}, {observed!r}")
            # An intentionally false acceptance contract triggers the real native
            # harness assertion. Deletions must retain that exact assertion site,
            # not merely crash elsewhere or cause an invalid CLI invocation.
            failing = case("json", b"  [1,]  ", bytes(range(16)), "accept")
            observed = observe(exe, failing, payload, controls, budget.timeout, environment)
            signature = failure_signature(observed)
            if signature is None or signature[0] != "goose-runtime":
                raise AssertionError(f"expected native assertion, got {observed!r}")
            minimized, reduced, reduction = reduce_failure(
                exe, failing, observed, payload, controls, budget, environment)
            if (failure_signature(reduced) != signature or not reduction["one_minimal"] or
                    len(minimized["payload_hex"]) + len(minimized["controls_hex"]) >=
                    len(failing["payload_hex"]) + len(failing["controls_hex"])):
                raise AssertionError(f"reduction did not preserve/minimize the assertion: {reduction!r}")
            compiler = subprocess.run([args.cc, "-fsyntax-only", "-x", "c", "-"],
                                      input=b"int main( {", capture_output=True,
                                      timeout=budget.timeout)
            if compiler.returncode == 0:
                raise AssertionError("invalid C unexpectedly passed the compiler syntax check")
            compiler_result = {"returncode": compiler.returncode, "stdout": compiler.stdout,
                               "stderr": compiler.stderr, "timeout": False}
            untouched, _, refusal = reduce_failure(
                exe, failing, compiler_result, payload, controls, budget, environment)
            if failure_signature(compiler_result) is not None or refusal["attempts"] != 0 or untouched != failing:
                raise AssertionError("compiler failure was accepted by the assertion reducer")
        finally:
            coverage.close()
    print(json.dumps({"native_feedback": feedback, "consumer_checks": len(properties),
                      "case_kinds": dict(Counter(entry["kind"] for entry in properties)),
                      "assertion_reduction": reduction,
                      "compiler_failure_minimization_refused": True}))


if __name__ == "__main__":
    main()
